// イベントのアーカイブ・復元・テストイベントの区分を、実際の公開設定(functions/index.jsのexport)で検証する。
// ローカルのFirestore Emulator + 実際のFirebase Admin SDK。メールAPIはスタブ(実メール0通)。データはすべて架空。
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const {after, before, beforeEach, describe, test} = require("node:test");
const {skipReason, startAdminEmulator} = require("../test_support/emulator_admin");
const {loadIndex} = require("../test_support/load_index");
const {buildImportRequest} = require("../test_support/import_request_builder");
const {validatedCommitRun} = require("../test_support/validated_commit");
const {makeTable} = require("../confirmed/test_support/synthetic");
const {assignmentDocId} = require("../event_access");
const {isArchived, isTestEvent, listFlags} = require("../event_archive");
const {createDeliveryWorker, HALT} = require("../confirmed/delivery_worker");

const EV = "evArchiveA0123456789";
const OTHER = "evArchiveB0123456789";
const TEMPLATE = {subject: "【ご参加確定】架空イベント", introBody: "当選おめでとうございます。", closingBody: "お待ちしております。", notesBody: null, version: 1, updatedBy: "u-admin"};
const realFetch = globalThis.fetch;
const codeOf = (promise) => promise.then(() => "ok", (e) => (e.details && e.details.code) || e.code || String(e));

const source = fs.readFileSync(path.join(__dirname, "..", "index.js"), "utf8");
const exportsInIndex = [...source.matchAll(/^exports\.(\w+)\s*=\s*(.*)$/gm)].map((m) => ({name: m[1], rhs: m[2]}));
const eventScoped = exportsInIndex.filter((e) => /^confirmedEventCallable\(/.test(e.rhs));
const readable = eventScoped.filter((e) => /READABLE_WHEN_ARCHIVED/.test(e.rhs)).map((e) => e.name).sort();
const blocked = eventScoped.filter((e) => !/READABLE_WHEN_ARCHIVED/.test(e.rhs)).map((e) => e.name).sort();

test("アーカイブ・テストイベントの判定は明示した項目だけで行う。イベント名・開催日では判定しない", () => {
  for (const event of [undefined, null, {}, {archive: null}, {archive: {archived: false}}, {archive: {archived: "true"}}, {archived: true}]) assert.equal(isArchived(event), false);
  assert.equal(isArchived({archive: {archived: true}}), true);
  for (const event of [undefined, {}, {eventName: "【社内テスト専用】テストイベント"}, {isTestEvent: "true"}, {isTestEvent: false}]) assert.equal(isTestEvent(event), false);
  assert.equal(isTestEvent({isTestEvent: true}), true);
  assert.deepEqual(listFlags({eventName: "テスト"}), {}, "既存イベントの応答には項目を加えない");
});

// 閲覧・出力として許可する入口の正本。増やすときは、書込み・送信がないことを確認してこの表へ加える。
test("アーカイブ済みでも使える入口は、閲覧・出力だけの固定一覧。それ以外のイベント単位の入口は既定で拒否する", () => {
  assert.deepEqual(readable, ["getConfirmedAttendanceReport", "getConfirmedBroadcastJob", "getConfirmedBroadcastSettings", "getConfirmedCloakBoard", "getConfirmedCloakHistory",
    "getConfirmedCloakSettings", "getConfirmedEventSettings", "getConfirmedEventSummary", "getConfirmedImportRecovery", "getConfirmedMonitorLink", "getConfirmedMonitorReport",
    "getConfirmedParticipantCard", "getConfirmedQualificationChange", "getConfirmedReminderJob", "getConfirmedReminderSettings", "getConfirmedTestMailSettings",
    "getConfirmedTestParticipants", "getConfirmedWinnerMailJob", "getConfirmedWinnerMailSettings", "getDeliveryConfirmationReport", "getDeliveryConfirmationSettings", "getEventKind",
    "listConfirmedBroadcastSchedules", "listConfirmedWinnerMailBatches", "listEventAssignments", "lookupConfirmedCloak", "searchConfirmedParticipants"].sort());
  assert.equal(readable.length + blocked.length, eventScoped.length);
  assert.ok(blocked.length > 50);
  // イベント単位の入口を通らない、イベントごとの変更(システム管理者の設定)も対象にする
  for (const name of ["updateConfirmedTestMailPolicy", "updateDeliveryConfirmationPolicy"]) {
    assert.match(exportsInIndex.find((e) => e.name === name).rhs, /archiveScope: EVENT_SCOPES\.dataEventId/, name);
  }
});

describe("イベントのアーカイブ(実際のindex.js + Emulator)", {skip: skipReason()}, () => {
  let env; let db; let index; let mails;
  const run = (name, uid, data, token) => index[name].run({auth: uid ? {uid, token} : undefined, data, app: {appId: "test"}});
  const eventOf = async (id = EV) => (await db.collection("events").doc(id).get()).data();
  const sequence = async (id = EV) => (await eventOf(id)).lifecycleSequence || 0;
  const archive = async (id = EV, uid = "u-admin") => run("archiveConfirmedEvent", uid, {eventId: id, expectedSequence: await sequence(id), confirmed: true}, {email: `${uid}@example.invalid`});
  const restore = async (id = EV, uid = "u-admin") => run("restoreConfirmedEvent", uid, {eventId: id, expectedSequence: await sequence(id), confirmed: true}, {email: `${uid}@example.invalid`});
  const category = async (value, id = EV, uid = "u-admin") => run("setConfirmedEventCategory", uid, {eventId: id, isTestEvent: value, expectedSequence: await sequence(id), confirmed: true});

  const seedEvent = (eventId, eventName) => db.collection("events").doc(eventId).set({
    eventId, eventName, senderName: "架空事務局", flow: "confirmed", contact: "架空事務局",
    startAt: env.Timestamp.fromDate(new Date("2026-11-01T01:00:00Z")), endAt: env.Timestamp.fromDate(new Date("2026-11-01T07:00:00Z")),
    venue: "架空会場", venueInfo: {address: "架空県架空市1-2-3", access: "架空駅から徒歩5分"},
    programs: [{programId: "alpha", name: "プログラムA", order: 0}, {programId: "beta", name: "プログラムB", order: 1}, {programId: "gamma", name: "トーク", order: 2}],
    winnerMailTemplate: TEMPLATE, reminderEnabled: false,
  });
  const assign = (eventId, uid, role) => db.collection("eventAssignments").doc(assignmentDocId(eventId, uid)).set({
    eventId, uid, role, active: true, email: `${uid}@example.invalid`, assignedBy: "u-admin",
    assignedAt: env.FieldValue.serverTimestamp(), updatedAt: env.FieldValue.serverTimestamp(),
  });
  const importInto = (eventId, clientRequestId, n = 3) =>
    validatedCommitRun(index)({auth: {uid: "u-admin"}, data: buildImportRequest({table: makeTable(n), eventId, clientRequestId})});
  async function target(eventId = EV) {
    const doc = (await db.collection("participants").where("eventId", "==", eventId).get()).docs.sort((a, b) => (a.id < b.id ? -1 : 1))[0];
    const attendance = (await db.collection("programAttendances").where("participantId", "==", doc.id).get()).docs[0].data();
    return {eventId, participantId: doc.id, publicId: doc.data().publicId, programId: attendance.programId};
  }
  async function dump() {
    const out = {};
    const walk = async (collections) => {
      for (const c of collections) {
        if (c.id === "rateLimits") continue; // 公開入口の回数制限の記録
        for (const ref of await c.listDocuments()) {
          out[ref.path] = (await ref.get()).data() || null;
          await walk(await ref.listCollections());
        }
      }
    };
    await walk(await db.listCollections());
    return out;
  }
  let opCounter = 0;
  const op = () => `archive-operation-${String(++opCounter).padStart(12, "0")}`;
  async function enableCloak(eventId = EV) {
    const s = await run("getConfirmedCloakSettings", "u-admin", {eventId});
    const saved = await run("updateConfirmedCloakSettings", "u-admin", {eventId, enabled: true, capacity: 60, itemTypes: [{name: "ベビーカー"}], expectedRevision: s.revision});
    await run("issueConfirmedCloakTags", "u-admin", {eventId, from: 1, to: 50});
    return saved.itemTypes[0].itemTypeId;
  }
  const deposit = (t, itemTypeId, tagNumber = "001", uid = "u-staff") => run("depositConfirmedCloakItems", uid,
    {eventId: t.eventId, operationId: op(), participantId: t.participantId, publicId: t.publicId, programId: t.programId, items: [{tagNumber, itemTypeId}]});
  const giveBack = (t, tagNumber = "001") => run("returnConfirmedCloakItem", "u-staff", {eventId: t.eventId, operationId: op(), stubTag: {tagNumber}, itemTag: {tagNumber},
    participantId: t.participantId, publicId: t.publicId, expectedSequence: 1});

  before(async () => {
    env = await startAdminEmulator();
    db = env.db;
    index = loadIndex(db, {FieldValue: env.FieldValue});
  });
  after(() => { globalThis.fetch = realFetch; env?.stop(); });
  beforeEach(async () => {
    await env.clear();
    mails = [];
    globalThis.fetch = async (url, init) => {
      const text = String(url);
      if (text.startsWith(env.origin)) return realFetch(url, init);
      if (!text.startsWith("https://mail-api.invalid")) throw new Error(`unexpected outbound request blocked by test: ${text}`);
      mails.push(text);
      return {ok: false, status: 503, json: async () => ({})};
    };
    await db.collection("accessRoles").doc("u-admin").set({role: "admin", active: true});
    await db.collection("accessRoles").doc("u-legacy-staff").set({role: "staff", active: true});
    await Promise.all([seedEvent(EV, "架空イベントA"), seedEvent(OTHER, "【社内テスト専用】架空イベントB")]);
    await Promise.all([assign(EV, "u-manager", "event_manager"), assign(EV, "u-staff", "staff"), assign(OTHER, "u-manager", "event_manager")]);
    await importInto(EV, "batchA1");
  });

  test("アーカイブ・復元: 変わるのは状態・操作履歴だけで、ほかのデータはすべて同じまま。実行者と日時を記録する", async () => {
    const t = await target();
    const type = await enableCloak();
    await deposit(t, type);
    await giveBack(t);
    assert.equal(await codeOf(run("checkInConfirmedProgram", "u-staff", {...t, attendedCount: 1})), "ok");
    const key = await run("issueReceptionStaffKey", "u-staff", {eventId: EV});
    const beforeAll = await dump();

    const status = await run("getConfirmedEventArchiveStatus", "u-admin", {eventId: EV});
    assert.deepEqual([status.archived, status.isTestEvent, status.sequence, status.blockers, status.history], [false, false, 0, [], []]);
    const done = await archive();
    assert.deepEqual([done.archived, done.changed, done.sequence, done.archivedByEmail], [true, true, 1, "u-admin@example.invalid"]);
    assert.ok(done.archivedAt);

    const archivedDump = await dump();
    const {archive: state, lifecycleSequence, ...eventRest} = archivedDump[`events/${EV}`];
    assert.deepEqual(eventRest, beforeAll[`events/${EV}`], "イベントの設定は同じまま(追加した項目を除く)");
    assert.deepEqual([state.archived, state.archivedBy, lifecycleSequence], [true, "u-admin", 1]);
    const history = archivedDump[`events/${EV}/lifecycleHistory/lifecycle-1`];
    assert.deepEqual([history.action, history.by, history.byEmail, history.sequence], ["archived", "u-admin", "u-admin@example.invalid", 1]);
    assert.ok(history.at.toDate());
    const changed = [`events/${EV}`, `receptionStaffKeys/${EV}`];
    for (const [p, value] of Object.entries(beforeAll)) if (!changed.includes(p)) assert.deepEqual(archivedDump[p], value, p);
    assert.deepEqual(Object.keys(archivedDump).filter((p) => !(p in beforeAll)), [`events/${EV}/lifecycleHistory/lifecycle-1`]);

    const back = await restore();
    assert.deepEqual([back.archived, back.changed, back.sequence], [false, true, 2]);
    const restored = await dump();
    for (const [p, value] of Object.entries(beforeAll)) if (!changed.includes(p)) assert.deepEqual(restored[p], value, p);
    assert.deepEqual([restored[`events/${EV}`].archive.restoredBy, restored[`events/${EV}/lifecycleHistory/lifecycle-2`].action], ["u-admin", "restored"]);
    assert.equal(mails.length, 0, "復元・アーカイブでメールAPIを呼ばない");
    // 失効した受付キーは復元しても使えない。新しく発行したキーだけが使える
    assert.equal(await codeOf(run("getReceptionStaffSessionByStaffKey", null, {eventId: EV, receptionKey: key.key})), "reception-key-invalid");
    const fresh = await run("issueReceptionStaffKey", "u-staff", {eventId: EV});
    assert.notEqual(fresh.key, key.key);
    assert.equal(await codeOf(run("getReceptionStaffSessionByStaffKey", null, {eventId: EV, receptionKey: fresh.key})), "ok");
    assert.equal(await codeOf(run("cancelConfirmedProgramCheckIn", "u-staff", {...t, reason: "架空の訂正", expectedHistorySequence: 1})).then((c) => c === "event-archived"), false, "復元後は変更操作が使える");
    assert.deepEqual((await run("getConfirmedEventArchiveStatus", "u-admin", {eventId: EV})).history.map((h) => h.action), ["restored", "archived"]);
  });

  test("実行できるのはシステム管理者だけ。確認なし・古い画面・対象外のイベントは拒否し、同じ操作の再送は1回分だけ記録する", async () => {
    for (const uid of ["u-manager", "u-staff", "u-legacy-staff", "u-nobody"]) {
      for (const name of ["getConfirmedEventArchiveStatus", "archiveConfirmedEvent", "restoreConfirmedEvent", "setConfirmedEventCategory"]) {
        assert.equal(await codeOf(run(name, uid, {eventId: EV, expectedSequence: 0, confirmed: true})), "permission-denied", `${uid} ${name}`);
      }
    }
    assert.equal(await codeOf(run("archiveConfirmedEvent", null, {eventId: EV, expectedSequence: 0, confirmed: true})), "unauthenticated");
    for (const [data, code] of [[{eventId: EV, expectedSequence: 0}, "confirmation-required"], [{eventId: EV, confirmed: true}, "invalid-sequence"],
      [{eventId: "a/b", expectedSequence: 0, confirmed: true}, "invalid-event-id"], [{eventId: EV, expectedSequence: 0, confirmed: true, by: "x"}, "invalid-request"],
      [{eventId: EV, expectedSequence: 5, confirmed: true}, "event-lifecycle-changed"], [{eventId: "missing", expectedSequence: 0, confirmed: true}, "event-not-confirmed"]]) {
      assert.equal(await codeOf(run("archiveConfirmedEvent", "u-admin", data)), code);
    }
    await db.collection("events").doc("legacy1").set({eventId: "legacy1", eventName: "従来方式"});
    assert.equal(await codeOf(run("archiveConfirmedEvent", "u-admin", {eventId: "legacy1", expectedSequence: 0, confirmed: true})), "event-not-confirmed");
    const results = await Promise.all([1, 2, 3].map(() => run("archiveConfirmedEvent", "u-admin", {eventId: EV, expectedSequence: 0, confirmed: true})));
    assert.deepEqual(results.map((r) => r.archived), [true, true, true]);
    assert.equal(results.filter((r) => r.changed).length, 1);
    assert.equal((await db.collection("events").doc(EV).collection("lifecycleHistory").get()).size, 1);
  });

  test("アーカイブ済みのイベントでは、変更系の全入口を管理者・担当者・受付キーのどれでも拒否し、何も書き込まない", async () => {
    const t = await target();
    await enableCloak();
    await db.collection("sendJobs").doc("job-1").set({eventId: EV, type: "winner", status: "ready", dispatchActive: false, targetCount: 0});
    const key = await run("issueReceptionStaffKey", "u-staff", {eventId: EV});
    const keyDoc = (await db.collection("receptionStaffKeys").doc(EV).get()).data();
    await archive();
    // 失効だけに頼らないことの確認: 有効な受付キーが残っていたとしても拒否する
    await db.collection("receptionStaffKeys").doc(EV).set(keyDoc);
    const beforeCalls = await dump();
    const args = (rhs) => (/sendJobEventId/.test(rhs) ? {jobId: "job-1"} : {eventId: EV});
    for (const {name, rhs} of eventScoped.filter((e) => blocked.includes(e.name))) {
      for (const uid of ["u-admin", "u-manager"]) assert.equal(await codeOf(run(name, uid, args(rhs))), "event-archived", `${uid} ${name}`);
      if (/"eventStaff"/.test(rhs)) assert.equal(await codeOf(run(name, "u-staff", args(rhs))), "event-archived", `u-staff ${name}`);
      assert.equal(await codeOf(run(name, "u-nobody", args(rhs))), "permission-denied", `権限のない人には状態を伝えない: ${name}`);
    }
    for (const name of ["updateConfirmedTestMailPolicy", "updateDeliveryConfirmationPolicy"]) assert.equal(await codeOf(run(name, "u-admin", {eventId: EV})), "event-archived", name);
    for (const [name, extra] of [["getReceptionStaffSessionByStaffKey", {}], ["getConfirmedReceptionViewByStaffKey", {participantId: t.participantId, publicId: t.publicId}],
      ["checkInConfirmedProgramByStaffKey", {participantId: t.participantId, publicId: t.publicId, programId: t.programId, attendedCount: 1}]]) {
      assert.equal(await codeOf(run(name, null, {eventId: EV, receptionKey: key.key, ...extra})), "event-archived", name);
    }
    assert.equal(await codeOf(category(true)), "event-archived", "区分の変更も、復元してから行う");
    // 従来方式の入口からも変更できない
    for (const name of ["deleteEvent", "updateLegacyEventSettings", "sendParticipantMail", "startBulkInvitationMail"]) {
      assert.notEqual(await codeOf(run(name, "u-admin", {eventId: EV, participantId: t.participantId, publicId: t.publicId, type: "invitation"})), "ok", name);
    }
    assert.deepEqual(await dump(), beforeCalls, "拒否した操作は何も書き込まない");
    assert.equal(mails.length, 0);
    // 他のイベントには影響しない
    assert.equal(await codeOf(run("issueReceptionStaffKey", "u-manager", {eventId: OTHER})), "ok");
  });

  test("アーカイブ後も、参加者・受付・メール・クロークの閲覧と集計・帳票の取得が、アーカイブ前と同じ内容でできる(書込みなし)", async () => {
    const t = await target();
    const type = await enableCloak();
    await deposit(t, type);
    await giveBack(t);
    await run("checkInConfirmedProgram", "u-staff", {...t, attendedCount: 1});
    const batchId = (await db.collection("importBatches").where("eventId", "==", EV).get()).docs[0].id;
    const job = await run("createConfirmedWinnerMailJob", "u-admin", {eventId: EV, batchId});
    await db.collection("deliveryConfirmationReports").doc("a".repeat(64)).set({eventId: EV, status: "ready", kind: "normal", sourceJobId: job.jobId, sourceCompletedAt: new Date("2026-11-01T00:00:00Z")});
    const data = {
      getConfirmedWinnerMailJob: {jobId: job.jobId},
      getConfirmedBroadcastJob: null, getConfirmedReminderJob: null, // 送信ジョブがないと、アーカイブ前から取得できない(下でエラーの種類だけ確認)
      getDeliveryConfirmationReport: {eventId: EV, reportId: "a".repeat(64)},
      searchConfirmedParticipants: {eventId: EV, query: "架空"},
      getConfirmedParticipantCard: {eventId: EV, participantId: t.participantId},
      getConfirmedQualificationChange: {eventId: EV, participantId: t.participantId},
      lookupConfirmedCloak: {eventId: EV, tagNumber: "001"},
      getConfirmedCloakHistory: {eventId: EV, tagNumber: "001"},
    };
    const comparable = (r) => JSON.parse(JSON.stringify(r, (k, v) => (["generatedAt", "serverTime", "asOf"].includes(k) ? undefined : v)));
    const readAll = async () => {
      const out = {};
      for (const name of readable) {
        if (data[name] === null) continue;
        out[name] = comparable(await run(name, "u-manager", data[name] || {eventId: EV}).catch((e) => ({failed: `${e.code} ${JSON.stringify(e.details)}`})));
      }
      delete out.getConfirmedMonitorReport.updatedAt; // 集計を取得した時刻
      return out;
    };
    const beforeArchive = await readAll();
    for (const [name, r] of Object.entries(beforeArchive)) assert.equal(r.failed, undefined, `${name}: ${r.failed}`);
    await archive();
    const beforeRead = await dump();
    const afterArchive = await readAll();
    for (const name of Object.keys(beforeArchive)) {
      const {eventArchived, archived, ...rest} = afterArchive[name];
      assert.equal(eventArchived, true, `${name}: 画面を閲覧専用にするための印`);
      assert.deepEqual(rest, beforeArchive[name], name);
    }
    for (const name of ["getConfirmedBroadcastJob", "getConfirmedReminderJob"]) assert.notEqual(await codeOf(run(name, "u-manager", {eventId: EV, jobId: "missing"})), "event-archived", name);
    assert.equal(await codeOf(run("searchConfirmedParticipants", "u-staff", {eventId: EV, query: "架空"})), "ok");
    assert.deepEqual(await dump(), beforeRead, "閲覧系の入口は何も書き込まない");
    assert.equal(afterArchive.getConfirmedAttendanceReport.participants?.length ?? 3, 3);
  });

  test("未返却品・処理中や予約中のメール・取込中があるとアーカイブを拒否し、理由を返す。解消すると実行できる", async () => {
    const t = await target();
    const type = await enableCloak();
    const blockers = async () => (await run("getConfirmedEventArchiveStatus", "u-admin", {eventId: EV})).blockers.map((b) => b.code);
    const refused = async (code) => {
      assert.deepEqual(await blockers(), [code]);
      const beforeTry = await dump();
      const error = await archive().then(() => null, (e) => e);
      assert.deepEqual([error.details.code, error.details.blockers.map((b) => b.code)], ["archive-blocked", [code]]);
      assert.equal(error.message, error.details.blockers[0].message);
      assert.deepEqual(await dump(), beforeTry);
    };
    await deposit(t, type);
    await refused("cloak-items-stored");
    await giveBack(t);

    const future = new Date(Date.now() + 60000); const past = new Date(Date.now() - 60000);
    const cases = [
      ["sendJobs", {status: "ready", dispatchActive: true}, {status: "completed", dispatchActive: false}, "mail-in-progress"],
      ["sendJobs", {status: "preparing"}, {status: "failed"}, "mail-in-progress"],
      ["sendJobs", {status: "ready", dispatchActive: false, dispatchWorkerLeaseUntil: future}, {status: "ready", dispatchActive: false, dispatchWorkerLeaseUntil: null}, "mail-in-progress"],
      ["mailDeliveries", {status: "sending", leaseUntil: future}, {status: "sending", leaseUntil: past}, "mail-in-progress"],
      ["qualificationNotices", {status: "sending", leaseUntil: future}, {status: "sent", leaseUntil: null}, "mail-in-progress"],
      ["testMailDeliveries", {status: "sending", startedMs: Date.now()}, {status: "sending", startedMs: Date.now() - 3600000}, "mail-in-progress"],
      ["eventInvitations", {mailStatus: "sending", updatedAt: new Date()}, {mailStatus: "sent", updatedAt: new Date()}, "mail-in-progress"],
      ["broadcastSchedules", {status: "scheduled"}, {status: "cancelled"}, "mail-scheduled"],
      ["broadcastSchedules", {status: "starting"}, {status: "started"}, "mail-scheduled"],
      ["importBatches", {status: "committing"}, {status: "abandoned"}, "import-in-progress"],
    ];
    for (const [collection, busy, settled, code] of cases) {
      const ref = db.collection(collection).doc("case");
      await ref.set({eventId: OTHER, ...busy});
      assert.deepEqual(await blockers(), [], "他のイベントの処理は理由にしない");
      await ref.set({eventId: EV, ...busy});
      await refused(code);
      await ref.set({eventId: EV, ...settled});
      assert.deepEqual(await blockers(), [], `${collection} ${JSON.stringify(settled)}`);
      await ref.delete();
    }
    const report = db.collection("deliveryConfirmationReports").doc("r1");
    await report.set({eventId: EV, status: "ready"});
    await report.collection("deliveries").doc("d1").set({status: "sending", leaseUntil: future});
    await refused("mail-in-progress");
    await report.collection("deliveries").doc("d1").set({status: "sent"});
    await db.collection("events").doc(EV).update({activeImportBatch: "b1"});
    await refused("import-in-progress");
    await db.collection("events").doc(EV).update({activeImportBatch: null});
    assert.equal((await archive()).archived, true);
  });

  test("アーカイブと同時の預かり・受付・送信開始: どちらか一方だけが成立し、未返却品や送信中のままアーカイブされない", async () => {
    const t = await target();
    const type = await enableCloak();
    const outcomes = new Set();
    for (let i = 1; i <= 12; i += 1) {
      const wait = (ms) => new Promise((r) => setTimeout(r, ms));
      const [a, d] = await Promise.all([wait((i % 4) * 6).then(() => codeOf(archive())), wait((i % 3) * 6).then(() => codeOf(deposit(t, type, String(i).padStart(3, "0"))))]);
      const archived = isArchived(await eventOf());
      const stored = (await db.collection("cloakItems").where("eventId", "==", EV).where("status", "==", "stored").get()).size;
      outcomes.add(`${a}/${d}`);
      assert.ok(!(archived && stored > 0), `アーカイブ済みに未返却品が残った: ${a}/${d}`);
      assert.ok((a === "ok") !== (d === "ok"), `${a}/${d}`);
      if (archived) await restore();
      if (stored) await giveBack(t, String(i).padStart(3, "0"));
    }
    // 送信開始(希望の記録)とアーカイブ
    const batchId = (await db.collection("importBatches").where("eventId", "==", EV).get()).docs[0].id;
    const {jobId} = await run("createConfirmedWinnerMailJob", "u-admin", {eventId: EV, batchId});
    for (let i = 0; i < 6; i += 1) {
      const [a, s] = await Promise.all([codeOf(archive()), codeOf(run("startConfirmedWinnerMailDelivery", "u-admin", {jobId}))]);
      const job = (await db.collection("sendJobs").doc(jobId).get()).data();
      assert.ok(!(isArchived(await eventOf()) && job.dispatchActive === true), `${a}/${s}`);
      if (isArchived(await eventOf())) await restore();
      await db.collection("sendJobs").doc(jobId).update({dispatchActive: false});
    }
  });

  test("入口の確認の直後にアーカイブされても、処理中のtransactionは確定しない", async () => {
    const {runWithArchiveGuard, guardedFirestore} = require("../event_archive");
    const getDb = guardedFirestore(() => db);
    const probe = db.collection("participants").doc("probe");
    const write = () => getDb().runTransaction(async (tx) => { await tx.get(probe); tx.set(probe, {eventId: EV}); return "written"; });
    assert.equal(await runWithArchiveGuard(EV, write), "written");
    const writeOnly = () => getDb().runTransaction(async (tx) => { tx.set(probe, {eventId: EV, only: true}); return "written"; });
    assert.equal(await runWithArchiveGuard(EV, writeOnly), "written", "読み取りをしない処理も通常どおり動く");
    await probe.delete();
    await runWithArchiveGuard(EV, async () => {
      await archive(); // 入口を通過した後にアーカイブされた状態
      assert.equal(await codeOf(write()), "event-archived");
      await assert.rejects(getDb().runTransaction(async (tx) => { await tx.get(probe); throw new Error("業務エラー"); }), /アーカイブ済み/);
    });
    assert.equal((await probe.get()).exists, false);
    assert.equal(await write(), "written", "対象イベントのない処理(定期実行など)には影響しない");
  });

  test("定期実行・配信確認: アーカイブ済みイベントのメールは送らず、復元しても自動では送らない", async () => {
    const batchId = (await db.collection("importBatches").where("eventId", "==", EV).get()).docs[0].id;
    const {jobId} = await run("createConfirmedWinnerMailJob", "u-admin", {eventId: EV, batchId});
    await db.collection("events").doc(EV).update({reminderEnabled: true, reminderSendAt: new Date(Date.now() - 1000)});
    await archive();
    const snapshot = await dump();
    await index.sweepConfirmedMailDelivery.run({});
    assert.deepEqual(await dump(), snapshot);
    await restore();
    await index.sweepConfirmedMailDelivery.run({});
    const job = (await db.collection("sendJobs").doc(jobId).get()).data();
    assert.notEqual(job.dispatchActive, true, "未開始の送信ジョブは、復元しても開始されない");
    assert.equal((await db.collection("sendJobs").where("eventId", "==", EV).get()).size, 1, "リマインド等のジョブも作られない");
    assert.equal(mails.length, 0);

    // 万一、送信中の状態でアーカイブされていた場合の最終防御
    await db.collection("sendJobs").doc(jobId).update({dispatchActive: true});
    await db.collection("events").doc(EV).update({"archive.archived": true});
    const worker = createDeliveryWorker({engine: {processJob: () => { throw new Error("must not run"); }}, serverTimestamp: () => env.FieldValue.serverTimestamp()});
    assert.equal((await worker.runJob({db, jobId, getTransport: () => { throw new Error("must not run"); }})).halted, HALT.EVENT_ARCHIVED);

    // 配信確認(送信完了を受けて動く内部トリガー)も送らず、再試行もさせない
    await db.collection("deliveryConfirmationPolicies").doc(EV).set({eventId: EV, enabled: true, version: 1, activatedAt: new Date("2026-01-01T00:00:00Z"),
      recipients: [{email: "check@example.invalid", name: "架空", enabled: true, kinds: ["normal"]}]});
    const completed = {...(await db.collection("sendJobs").doc(jobId).get()).data(), status: "completed", sentCount: 0, failedCount: 3, unknownCount: 0, targetCount: 3, completedAt: env.Timestamp.now()};
    await index.notifyDeliveryConfirmationCompleted.run({params: {jobId}, data: {before: {data: () => ({...completed, status: "ready"})}, after: {data: () => completed}}});
    assert.equal((await db.collection("deliveryConfirmationReports").get()).size, 0);
    assert.equal(mails.length, 0);
  });

  test("一覧: 状態と区分が付くのは該当イベントだけ。区分は明示した操作でだけ変わり、復元すると元の区分へ戻る", async () => {
    const lists = async () => {
      const admin = (await run("listLegacyEvents", "u-admin", {})).events;
      const mine = (await run("listMyEvents", "u-manager", {})).events;
      return Object.fromEntries([EV, OTHER].map((id) => {
        const a = admin.find((e) => e.eventId === id); const m = mine.find((e) => e.eventId === id);
        assert.deepEqual([m.archived, m.isTestEvent], [a.archived, a.isTestEvent]);
        return [id, [a.archived, a.isTestEvent]];
      }));
    };
    assert.deepEqual(await lists(), {[EV]: [undefined, undefined], [OTHER]: [undefined, undefined]}, "名前に「テスト」を含んでいても通常イベントのまま");
    const report = JSON.stringify((await run("getConfirmedAttendanceReport", "u-manager", {eventId: EV})), (k, v) => (k === "generatedAt" ? undefined : v));
    await category(true);
    assert.deepEqual(await lists(), {[EV]: [undefined, true], [OTHER]: [undefined, undefined]});
    assert.equal((await run("getConfirmedEventSummary", "u-manager", {eventId: EV})).isTestEvent, true);
    assert.equal(JSON.stringify((await run("getConfirmedAttendanceReport", "u-manager", {eventId: EV})), (k, v) => (k === "generatedAt" ? undefined : v)), report, "区分は集計に影響しない");
    assert.equal(await codeOf(run("issueReceptionStaffKey", "u-staff", {eventId: EV})), "ok", "区分は受付に影響しない");
    await archive();
    assert.deepEqual((await lists())[EV], [true, true]);
    const listed = (await run("listLegacyEvents", "u-admin", {})).events.find((e) => e.eventId === EV);
    assert.ok(listed.archivedAt); assert.equal(listed.archivedByEmail, "u-admin@example.invalid");
    await restore();
    assert.deepEqual((await lists())[EV], [undefined, true], "テストイベントの一覧へ戻る");
    await category(false);
    assert.deepEqual((await lists())[EV], [undefined, undefined]);
    assert.deepEqual((await run("getConfirmedEventArchiveStatus", "u-admin", {eventId: EV})).history.map((h) => h.action), ["marked-normal", "restored", "archived", "marked-test"]);
    for (const value of ["true", 1, null, undefined]) assert.equal(await codeOf(category(value)), "invalid-category");
  });
});
