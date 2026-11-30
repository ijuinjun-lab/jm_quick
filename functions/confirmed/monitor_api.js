// 主催者向けリアルタイムモニター(改修E)。イベントごとの閲覧専用URL(ログイン不要)を発行し、個人情報を含まない集計値だけを返す。
//
// ■ 閲覧URL: `/m#<token>`。tokenは256bitの乱数(base64url 43文字)。URLのフラグメントに置くため、サーバーのアクセスログ・
//   Refererに残らない。保存先 monitorLinks/{sha256(token)}(クライアントからは読めない。Rulesで全拒否)。
//   管理画面でURL・QRを再表示できるよう、tokenはサーバー側の文書にだけ保持する(集計値しか見られないtokenのため)。
// ■ 状態: active(公開中) → ended(公開終了。URLはそのままで、イベント名・開催日・「このイベントは終了しました。」だけを返す)。
//   revoked(無効化。URLを使えなくする)。期限(expiresAt)を過ぎたactiveは expired として扱う(集計は返さない)。
//   公開終了・無効化・期限切れでは、集計のための読み取りを一切しない(リンク文書1件だけ)。
// ■ 費用と負荷: 集計はイベントごとに30秒だけインスタンス内で共有する(同時の取得は1回にまとめる)。画面は30秒ごとに取得し、
//   非表示の間は取得しない(閲覧者がいなければ読み取りは0)。取得に失敗したら直前の値を「更新できていない」として返す。
// ■ 公開終了後に同じイベントで新しいURLを発行することはできない(終了したモニターの再公開を防ぐ)。開催から1日以上たった
//   イベントにも発行できない。
// ■ 集計の定義は monitor_aggregate.js(受付状況一覧・最終実績Excelと同じ buildAttendanceReport を入力にする)。
// ■ ログにtokenを出さない。

const crypto = require("node:crypto");
const {ApiError} = require("./api_error");
const {isConfirmedFlow} = require("../flow");
const {buildAttendanceReport, MAX_REPORT_PARTICIPANTS, MAX_REPORT_ATTENDANCES} = require("./attendance_report_api");
const {aggregateMonitor, assertNoPersonalData} = require("./monitor_aggregate");
const {toDate, formatEventDateTime} = require("./mail_view_model");

const EVENT_ID_PATTERN = /^[A-Za-z0-9_-]{1,128}$/;
const TOKEN_PATTERN = /^[A-Za-z0-9_-]{43}$/;
const CACHE_MS = 30 * 1000;
const REFRESH_SECONDS = 30;
const MAX_EXPIRY_DAYS = 14;
const ISSUE_GRACE_MS = 24 * 60 * 60 * 1000; // 開催終了から1日を過ぎたら新規発行しない
const LINKS = "monitorLinks";
const TEST_PARTICIPANTS = "eventTestParticipants";

const invalid = (code) => new ApiError("invalid-argument", "リクエストが不正です。", {code});
const precondition = (message, code) => new ApiError("failed-precondition", message, {code});
const hashOf = (token) => crypto.createHash("sha256").update(token).digest("hex");
const iso = (value) => { const d = toDate(value); return d ? d.toISOString() : null; };

function parse(data, keys) {
  if (data === null || typeof data !== "object" || Array.isArray(data)) throw invalid("not-object");
  if (Object.keys(data).some((key) => !keys.includes(key))) throw invalid("unknown-key");
  return data;
}

function eventDisplay(event) {
  const start = toDate(event.startAt);
  return {
    eventName: typeof event.eventName === "string" ? event.eventName : "",
    dateText: start ? formatEventDateTime(start, toDate(event.endAt)) : "",
  };
}

function createMonitorApi({getDb, serverTimestamp, now = () => Date.now(), randomToken = () => crypto.randomBytes(32).toString("base64url"), cacheMs = CACHE_MS}) {
  const cache = new Map(); // eventId → {at, promise, value}

  async function loadEvent(db, eventId) {
    const snap = await db.collection("events").doc(eventId).get();
    const event = snap.exists ? snap.data() : null;
    if (!event || !isConfirmedFlow(event)) throw precondition("新方式のイベントを確認できませんでした。", "event-unavailable");
    return event;
  }

  async function linksOf(db, eventId) {
    const snap = await db.collection(LINKS).where("eventId", "==", eventId).get();
    return snap.docs.map((d) => ({ref: d.ref, ...d.data()}));
  }

  const view = (link) => (link ? {
    status: link.status === "active" && toDate(link.expiresAt).getTime() <= now() ? "expired" : link.status,
    token: link.token,
    expiresAt: iso(link.expiresAt),
    createdAt: iso(link.createdAt),
    endedAt: iso(link.endedAt),
  } : null);

  // 管理画面: 現在のURL(公開中・期限切れ・公開終了。無効化したものは表示しない)
  async function getStatus({data}) {
    const input = parse(data, ["eventId"]);
    if (!EVENT_ID_PATTERN.test(input.eventId || "")) throw invalid("invalid-event-id");
    const links = (await linksOf(getDb(), input.eventId)).filter((l) => l.status !== "revoked");
    links.sort((a, b) => (toDate(b.createdAt)?.getTime() || 0) - (toDate(a.createdAt)?.getTime() || 0));
    return {link: view(links[0] || null), maxExpiryDays: MAX_EXPIRY_DAYS};
  }

  function parseExpiry(value) {
    const at = typeof value === "string" ? Date.parse(value) : NaN;
    if (!Number.isFinite(at)) throw invalid("invalid-expires-at");
    if (at <= now()) throw invalid("expires-in-past");
    if (at > now() + MAX_EXPIRY_DAYS * 86400000) throw invalid("expires-too-far");
    return new Date(at);
  }

  // 発行(すでに公開中のURLがあれば無効化して作り直す)。公開終了済みのイベントには発行できない。
  async function issue({identity, data}) {
    const input = parse(data, ["eventId", "expiresAt"]);
    if (!EVENT_ID_PATTERN.test(input.eventId || "")) throw invalid("invalid-event-id");
    const expiresAt = parseExpiry(input.expiresAt);
    const db = getDb();
    const event = await loadEvent(db, input.eventId);
    const end = toDate(event.endAt) || toDate(event.startAt);
    if (end && end.getTime() + ISSUE_GRACE_MS < now()) throw precondition("開催から1日以上たったイベントには発行できません。", "event-finished");
    const token = randomToken();
    if (!TOKEN_PATTERN.test(token)) throw new Error("token-generation-failed");
    const ref = db.collection(LINKS).doc(hashOf(token));
    await db.runTransaction(async (tx) => {
      const existing = await tx.get(db.collection(LINKS).where("eventId", "==", input.eventId));
      if (existing.docs.some((d) => d.data().status === "ended")) {
        throw precondition("このイベントのモニターは公開終了済みのため、新しいURLは発行できません。", "monitor-ended");
      }
      for (const d of existing.docs) {
        if (d.data().status === "active") tx.update(d.ref, {status: "revoked", revokedAt: serverTimestamp(), revokedBy: identity.uid});
      }
      tx.create(ref, {
        eventId: input.eventId, token, status: "active", expiresAt,
        createdAt: serverTimestamp(), createdBy: identity.uid, updatedAt: serverTimestamp(),
      });
    });
    return getStatus({data: {eventId: input.eventId}});
  }

  async function activeLink(db, eventId) {
    const link = (await linksOf(db, eventId)).find((l) => l.status === "active");
    if (!link) throw precondition("公開中のURLがありません。", "no-active-link");
    return link;
  }

  async function updateExpiry({identity, data}) {
    const input = parse(data, ["eventId", "expiresAt"]);
    if (!EVENT_ID_PATTERN.test(input.eventId || "")) throw invalid("invalid-event-id");
    const expiresAt = parseExpiry(input.expiresAt);
    const db = getDb();
    const link = await activeLink(db, input.eventId);
    await link.ref.update({expiresAt, updatedAt: serverTimestamp(), updatedBy: identity.uid});
    return getStatus({data: {eventId: input.eventId}});
  }

  // 無効化: URLを使えなくする(画面は「このURLは使用できません」)。
  async function revoke({identity, data}) {
    const input = parse(data, ["eventId"]);
    if (!EVENT_ID_PATTERN.test(input.eventId || "")) throw invalid("invalid-event-id");
    const db = getDb();
    const link = await activeLink(db, input.eventId);
    await link.ref.update({status: "revoked", revokedAt: serverTimestamp(), revokedBy: identity.uid, updatedAt: serverTimestamp()});
    cache.delete(input.eventId);
    return getStatus({data: {eventId: input.eventId}});
  }

  // 公開終了: 同じURLのまま、イベント名・開催日・終了の案内だけを表示する。集計の取得は止まる。データは削除しない。
  async function end({identity, data}) {
    const input = parse(data, ["eventId"]);
    if (!EVENT_ID_PATTERN.test(input.eventId || "")) throw invalid("invalid-event-id");
    const db = getDb();
    const event = await loadEvent(db, input.eventId);
    const links = (await linksOf(db, input.eventId)).filter((l) => l.status === "active" || l.status === "ended");
    if (links.length === 0) throw precondition("公開中のURLがありません。", "no-active-link");
    const display = eventDisplay(event);
    for (const link of links.filter((l) => l.status === "active")) {
      await link.ref.update({status: "ended", endedAt: serverTimestamp(), endedBy: identity.uid, updatedAt: serverTimestamp(),
        endedEventName: display.eventName, endedDateText: display.dateText});
    }
    cache.delete(input.eventId);
    return getStatus({data: {eventId: input.eventId}});
  }

  async function loadSummary(db, eventId) {
    const event = await loadEvent(db, eventId);
    const [participantSnap, attendanceSnap, testSnap] = await Promise.all([
      db.collection("participants").where("eventId", "==", eventId)
        .select("status", "importBatchId", "hebelResidence", "importRow").limit(MAX_REPORT_PARTICIPANTS + 1).get(),
      db.collection("programAttendances").where("eventId", "==", eventId)
        .select("eventId", "participantId", "programId", "importBatchId", "identityVersion", "entitlementStatus", "plannedCount",
          "checkedIn", "attendedCount", "checkedInAt", "slotLabel", "startAt", "endAt", "notificationType").limit(MAX_REPORT_ATTENDANCES + 1).get(),
      db.collection(TEST_PARTICIPANTS).doc(eventId).get(),
    ]);
    if (participantSnap.size > MAX_REPORT_PARTICIPANTS || attendanceSnap.size > MAX_REPORT_ATTENDANCES) throw new Error("too-large");
    const participants = participantSnap.docs.map((d) => ({id: d.id, data: d.data()}));
    const attendances = attendanceSnap.docs.map((d) => d.data());
    const batchIds = [...new Set([...participants.map((p) => p.data.importBatchId), ...attendances.map((a) => a.importBatchId)]
      .filter((id) => typeof id === "string" && id !== ""))];
    const batches = new Map();
    if (batchIds.length > 0) {
      const snaps = await db.getAll(...batchIds.map((id) => db.collection("importBatches").doc(id)));
      snaps.forEach((s, i) => batches.set(batchIds[i], s.exists ? s.data() : null));
    }
    const report = buildAttendanceReport({eventId, event, participants, batches, attendances});
    const testIds = testSnap.exists && Array.isArray(testSnap.data().participantIds) ? testSnap.data().participantIds : [];
    const summary = aggregateMonitor(report, {testParticipantIds: testIds});
    assertNoPersonalData(summary, report);
    delete summary.excluded; // 除外の内訳(テスト参加者の人数など)も主催者向けには出さない
    return {display: eventDisplay(event), programs: report.programs.map((p) => p.name), summary};
  }

  function cachedSummary(eventId) {
    const entry = cache.get(eventId);
    const fresh = entry && now() - entry.at < cacheMs;
    if (fresh) return entry.promise;
    if (entry && entry.loading) return entry.promise; // 取得中は同じ結果を待つ
    const next = {at: now(), loading: true, value: entry ? entry.value : null};
    next.promise = loadSummary(getDb(), eventId).then((value) => {
      next.value = value;
      next.loading = false;
      return {...value, updatedAt: new Date(next.at).toISOString(), stale: false};
    }, (error) => {
      next.loading = false;
      const last = entry && entry.value;
      if (!last) { cache.delete(eventId); throw error; }
      // 取得に失敗した: 直前の集計値を「更新できていない」として返す(30秒後に再試行)
      next.value = last;
      return {...last, updatedAt: entry.updatedAt || new Date(entry.at).toISOString(), stale: true};
    });
    next.updatedAt = new Date(next.at).toISOString();
    cache.set(eventId, next);
    return next.promise;
  }

  // 公開(ログイン不要・App Check必須): 閲覧URLのtokenで集計値を返す。
  async function summary({data}) {
    const input = parse(data, ["token"]);
    if (!TOKEN_PATTERN.test(input.token || "")) throw new ApiError("not-found", "このURLは使用できません。", {code: "invalid-link"});
    const db = getDb();
    const snap = await db.collection(LINKS).doc(hashOf(input.token)).get();
    const link = snap.exists ? snap.data() : null;
    // 文書IDはtokenのハッシュ。保存したtokenとも一致することを確かめる(念のため)。
    if (!link || link.status === "revoked" || typeof link.token !== "string" ||
      !crypto.timingSafeEqual(Buffer.from(link.token), Buffer.from(input.token))) {
      throw new ApiError("not-found", "このURLは使用できません。", {code: "invalid-link"});
    }
    if (link.status === "ended") {
      return {status: "ended", eventName: link.endedEventName || "", dateText: link.endedDateText || ""};
    }
    if (toDate(link.expiresAt).getTime() <= now()) {
      return {status: "expired"};
    }
    const result = await cachedSummary(link.eventId);
    return {
      status: "active", eventName: result.display.eventName, dateText: result.display.dateText,
      updatedAt: result.updatedAt, stale: result.stale, refreshSeconds: REFRESH_SECONDS, expiresAt: iso(link.expiresAt),
      summary: result.summary,
    };
  }

  // 管理画面: 主催者向け実績報告書(集計のみ)。閲覧URLの有無に関係なく、その時点の正本から作る(キャッシュしない)。
  async function report({data}) {
    const input = parse(data, ["eventId"]);
    if (!EVENT_ID_PATTERN.test(input.eventId || "")) throw invalid("invalid-event-id");
    const result = await loadSummary(getDb(), input.eventId);
    return {eventName: result.display.eventName, dateText: result.display.dateText, updatedAt: new Date(now()).toISOString(), summary: result.summary};
  }

  // loadSummary: 照合用(読み取りのみ。公開の入口には使わない)
  return {getStatus, issue, updateExpiry, revoke, end, summary, report, loadSummary: (eventId) => loadSummary(getDb(), eventId)};
}

module.exports = {createMonitorApi, hashOf, CACHE_MS, REFRESH_SECONDS, MAX_EXPIRY_DAYS, LINKS, TEST_PARTICIPANTS};
