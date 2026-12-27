// イベントのアーカイブ・復元と、テストイベントの区分(システム管理者専用。認可は index.js の confirmedCallable("systemAdmin"))。
//
//   getStatus   … 現在の区分・アーカイブできない理由・操作履歴(読み取り専用)
//   archive     … アーカイブする。処理中の業務がある場合は拒否して理由を返す
//   restore     … 元に戻す。区分(通常・テスト)はそのままなので、元の一覧へ戻る
//   setCategory … 通常イベント・テストイベントの区分を変える(一覧の分け方だけ。集計・受付・メールの動作は変わらない)
//
// ■ 書き込むのは events/{eventId} の archive・isTestEvent・lifecycleSequence、その lifecycleHistory、
//   アーカイブ時の受付キー(receptionStaffKeys)の失効だけ。参加者・受付・メール・集計・クローク・権限の記録は変更も移動も削除もしない。
// ■ 復元は状態を戻すだけ。メールの送信・予約・受付キーの再有効化はしない(受付キーは、必要になったときに新しく発行される)。
// ■ 開催日による自動アーカイブはしない。実行するのは、このcallableを呼んだシステム管理者だけ。
// ■ 確認と更新は1つのtransactionで行う。送信開始・預かりなどの変更系の処理も、同じイベントの文書をtransactionで読むため
//   (event_archive.js)、確認の直後に業務が始まってアーカイブされることはない。

const {ApiError} = require("./api_error");
const {retryTransaction} = require("./transaction_retry");
const {isConfirmedFlow} = require("../flow");
const {isArchived, isTestEvent, archivedError} = require("../event_archive");

const EVENT_ID_PATTERN = /^[A-Za-z0-9_-]{1,128}$/;
const CLAIM_WITHOUT_LEASE_MS = 5 * 60 * 1000; // 期限(lease)を持たない送信記録を「送信中」とみなす時間
const HISTORY_LIMIT = 50;

const invalid = (code) => new ApiError("invalid-argument", "リクエストが不正です。", {code});
const refuse = (code, message, extra) => new ApiError("failed-precondition", message, {code, ...extra});
const millis = (v) => (v && typeof v.toMillis === "function" ? v.toMillis() : v instanceof Date ? v.getTime() : typeof v === "number" ? v : 0);
const iso = (v) => (millis(v) ? new Date(millis(v)).toISOString() : null);
const sequenceOf = (event) => (Number.isInteger(event.lifecycleSequence) ? event.lifecycleSequence : 0);

function parse(data, keys) {
  if (!data || typeof data !== "object" || Array.isArray(data) || Object.keys(data).some((k) => !["eventId", ...keys].includes(k))) throw invalid("invalid-request");
  if (typeof data.eventId !== "string" || !EVENT_ID_PATTERN.test(data.eventId)) throw invalid("invalid-event-id");
  if (keys.includes("confirmed") && data.confirmed !== true) throw invalid("confirmation-required");
  if (keys.includes("expectedSequence") && (!Number.isInteger(data.expectedSequence) || data.expectedSequence < 0)) throw invalid("invalid-sequence");
  return data;
}

function createEventArchiveApi({getDb, serverTimestamp, now = () => Date.now(), logger}) {
  const log = logger || console;
  const eventRef = (db, eventId) => db.collection("events").doc(eventId);
  const historyRef = (ref) => ref.collection("lifecycleHistory");

  function confirmedEvent(snapshot) {
    const event = snapshot.exists ? snapshot.data() : null;
    if (!event || !isConfirmedFlow(event)) throw refuse("event-not-confirmed", "対象のイベントを確認できませんでした。");
    return event;
  }

  // アーカイブできない理由。read: 文書参照・クエリを読む関数(transactionの中ではtx.get)
  async function blockersOf(db, eventId, event, read) {
    const of = (name) => db.collection(name).where("eventId", "==", eventId);
    const t = now();
    const leased = (d) => millis(d.leaseUntil) > t;
    const recent = (at) => millis(at) > t - CLAIM_WITHOUT_LEASE_MS;
    const [stored, jobs, deliveries, schedules, notices, testMails, invitations, batches, reports] = await Promise.all([
      read(of("cloakItems").where("status", "==", "stored").select("status")),
      read(of("sendJobs").select("status", "dispatchActive", "dispatchWorkerLeaseUntil")),
      read(of("mailDeliveries").where("status", "==", "sending").select("leaseUntil")),
      read(of("broadcastSchedules").select("status")),
      read(of("qualificationNotices").where("status", "==", "sending").select("leaseUntil")),
      read(of("testMailDeliveries").where("status", "==", "sending").select("startedMs")),
      read(of("eventInvitations").where("mailStatus", "==", "sending").select("updatedAt")),
      read(of("importBatches").where("status", "==", "committing").select("status")),
      read(of("deliveryConfirmationReports").select("status")),
    ]);
    const notifying = (await Promise.all(reports.docs.map((d) => read(d.ref.collection("deliveries").where("status", "==", "sending").select("leaseUntil")))))
      .flatMap((s) => s.docs).filter((d) => leased(d.data())).length;
    const sending = jobs.docs.map((d) => d.data()).filter((j) => j.dispatchActive === true || j.status === "preparing" || millis(j.dispatchWorkerLeaseUntil) > t).length +
      [...deliveries.docs, ...notices.docs].filter((d) => leased(d.data())).length + notifying +
      testMails.docs.filter((d) => recent(d.data().startedMs)).length + invitations.docs.filter((d) => recent(d.data().updatedAt)).length;
    const reserved = schedules.docs.filter((d) => ["scheduled", "starting"].includes(d.data().status)).length;
    const importing = Math.max(batches.size, event.activeImportBatch ? 1 : 0);
    return [
      stored.size > 0 && {code: "cloak-items-stored", count: stored.size, message: `クロークに未返却の預かり品が${stored.size}点あります。返却または取消を済ませてください。`},
      sending > 0 && {code: "mail-in-progress", count: sending, message: "処理中のメール送信があります。送信が終わってから、もう一度実行してください。"},
      reserved > 0 && {code: "mail-scheduled", count: reserved, message: `一斉メールの予約が${reserved}件あります。送信の完了を待つか、予約を取り消してください。`},
      importing > 0 && {code: "import-in-progress", count: importing, message: "参加者ファイルの取込が完了していません。取込を完了するか、取込画面で中止してください。"},
    ].filter(Boolean);
  }

  const view = (eventId, event) => ({
    eventId, eventName: typeof event.eventName === "string" ? event.eventName : "", startAt: iso(event.startAt),
    venue: typeof event.venue === "string" ? event.venue : "",
    archived: isArchived(event), isTestEvent: isTestEvent(event), sequence: sequenceOf(event),
    archivedAt: isArchived(event) ? iso(event.archive.archivedAt) : null,
    archivedByEmail: (isArchived(event) && event.archive.archivedByEmail) || null,
  });

  async function getStatus({data}) {
    const {eventId} = parse(data, []);
    const db = getDb();
    const ref = eventRef(db, eventId);
    const event = confirmedEvent(await ref.get());
    const [blockers, history] = await Promise.all([
      isArchived(event) ? [] : blockersOf(db, eventId, event, (q) => q.get()),
      historyRef(ref).orderBy("sequence", "desc").limit(HISTORY_LIMIT).get(),
    ]);
    return {...view(eventId, event), blockers, history: history.docs.map((d) => d.data())
      .map((h) => ({sequence: h.sequence, action: h.action, at: iso(h.at), byEmail: h.byEmail || null}))};
  }

  // change({event, tx, db, ref}) → {update, action} または null(既にその状態)。同じ操作の再送は、書き込まずに現在の状態を返す。
  async function apply({identity, request, eventId, expectedSequence, already, change}) {
    const db = getDb();
    const ref = eventRef(db, eventId);
    // 画面と履歴の表示用。権限の判定には使わない(実行者の正本はuid)
    const email = request && request.auth && request.auth.token && request.auth.token.email;
    const byEmail = typeof email === "string" && email.length <= 254 ? email : null;
    const changed = await retryTransaction(db, async (tx) => {
      const event = confirmedEvent(await tx.get(ref));
      if (already(event)) return false;
      if (sequenceOf(event) !== expectedSequence) throw new ApiError("aborted", "ほかの操作で状態が変わりました。画面を更新してください。", {code: "event-lifecycle-changed"});
      const {update, action, write} = await change({event, tx, db, stamp: serverTimestamp(), byEmail});
      const sequence = expectedSequence + 1;
      tx.update(ref, {...update, lifecycleSequence: sequence});
      if (write) write();
      tx.create(historyRef(ref).doc(`lifecycle-${sequence}`), {sequence, eventId, action, at: serverTimestamp(), by: identity.uid, byEmail});
      return action;
    });
    if (changed) log.info("event lifecycle", {eventId, action: changed, uid: identity.uid});
    return {...view(eventId, (await ref.get()).data()), changed: Boolean(changed)};
  }

  async function archive({identity, data, request}) {
    const {eventId, expectedSequence} = parse(data, ["expectedSequence", "confirmed"]);
    return apply({identity, request, eventId, expectedSequence, already: isArchived, change: async ({event, tx, db, stamp, byEmail}) => {
      const keyRef = db.collection("receptionStaffKeys").doc(eventId);
      const [blockers, key] = await Promise.all([blockersOf(db, eventId, event, (q) => tx.get(q)), tx.get(keyRef)]);
      if (blockers.length > 0) throw refuse("archive-blocked", blockers.map((b) => b.message).join("\n"), {blockers});
      return {
        action: "archived",
        update: {archive: {archived: true, archivedAt: stamp, archivedBy: identity.uid, archivedByEmail: byEmail}},
        // 発行済みの受付スタッフ用QRを失効させる。復元しても有効に戻らない。
        write: () => {
          if (key.exists) tx.update(keyRef, {expiresAt: 0, revokedAt: stamp, revokedBy: identity.uid, revokedReason: "event-archived"});
        },
      };
    }});
  }

  async function restore({identity, data, request}) {
    const {eventId, expectedSequence} = parse(data, ["expectedSequence", "confirmed"]);
    return apply({identity, request, eventId, expectedSequence, already: (event) => !isArchived(event), change: async ({event, stamp, byEmail}) => ({
      action: "restored",
      update: {archive: {...event.archive, archived: false, restoredAt: stamp, restoredBy: identity.uid, restoredByEmail: byEmail}},
    })});
  }

  async function setCategory({identity, data, request}) {
    const {eventId, expectedSequence, isTestEvent: test} = parse(data, ["expectedSequence", "confirmed", "isTestEvent"]);
    if (typeof test !== "boolean") throw invalid("invalid-category");
    return apply({identity, request, eventId, expectedSequence, already: (event) => !isArchived(event) && isTestEvent(event) === test, change: async ({event}) => {
      if (isArchived(event)) throw archivedError();
      return {action: test ? "marked-test" : "marked-normal", update: {isTestEvent: test}};
    }});
  }

  return {getStatus, archive, restore, setCategory};
}

module.exports = {createEventArchiveApi};
