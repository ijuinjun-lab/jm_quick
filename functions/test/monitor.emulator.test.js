// 主催者向けモニター(改修E)と社内テスト参加者の指定。ローカルのFirestore Emulator(demo-jm-quick)・架空データだけで検証する。
const assert = require("node:assert/strict");
const {after, before, beforeEach, describe, test} = require("node:test");
const {skipReason, startAdminEmulator} = require("../test_support/emulator_admin");
const {buildImportRequest} = require("../test_support/import_request_builder");
const {makeRecord, HEADERS} = require("../confirmed/test_support/synthetic");
const {createImportApi} = require("../confirmed/import_api");
const {withValidatedCommit} = require("../test_support/validated_commit");
const {createPassApi} = require("../confirmed/pass_api");
const {createMonitorApi, hashOf, CACHE_MS} = require("../confirmed/monitor_api");
const {createTestParticipantsApi} = require("../confirmed/test_participants_api");
const {createAttendanceReportApi} = require("../confirmed/attendance_report_api");
const {confirmedEventCallable} = require("../auth");
const {EVENT_SCOPES} = require("../event_scope");
const {assignmentDocId} = require("../event_access");
const {loadIndex} = require("../test_support/load_index");
const {publicRequest} = require("../test_support/app_check");

const silent = {warn: () => {}, info: () => {}};
const DAY = 86400000;
const codeOf = (promise) => promise.then(() => "ok", (e) => (e.details && e.details.code) || e.code);

// 集計のための読み取り(participants)の回数を数えるdb
function countingDb(db) {
  const counter = {participantQueries: 0};
  const proxy = new Proxy(db, {
    get(target, prop) {
      if (prop === "collection") {
        return (name) => {
          const ref = target.collection(name);
          if (name !== "participants") return ref;
          return new Proxy(ref, {get(t, p) {
            if (p === "where") return (...args) => { counter.participantQueries += 1; return t.where(...args); };
            const v = t[p]; return typeof v === "function" ? v.bind(t) : v;
          }});
        };
      }
      const v = target[prop]; return typeof v === "function" ? v.bind(target) : v;
    },
  });
  return {db: proxy, counter};
}

describe("主催者向けモニター・社内テスト参加者(Emulator + 実Admin SDK)", {skip: skipReason()}, () => {
  let env; let db; let clock; let counted; let monitor; let tests; let pass; let manager; let people;
  const serverTimestamp = () => env.FieldValue.serverTimestamp();
  const wrap = (level, handler, database) => {
    const callable = confirmedEventCallable(level, EVENT_SCOPES.dataEventId, handler, {db: database, logger: silent});
    return (uid, data) => callable.run({auth: uid ? {uid} : undefined, data});
  };
  const iso = (ms) => new Date(ms).toISOString();

  before(async () => { env = await startAdminEmulator(); db = env.db; });
  after(() => env?.stop());
  beforeEach(async () => {
    await env.clear();
    clock = Date.parse("2026-11-29T00:00:00Z");
    await db.collection("accessRoles").doc("u-admin").set({role: "admin", active: true});
    for (const [uid, role] of [["u-mgr", "event_manager"], ["u-staff", "staff"]]) {
      await db.collection("eventAssignments").doc(assignmentDocId("event1", uid)).set({eventId: "event1", uid, role, active: true});
    }
    await db.collection("events").doc("event1").set({
      eventId: "event1", eventName: "架空イベント", flow: "confirmed",
      startAt: env.Timestamp.fromDate(new Date("2026-11-29T01:00:00Z")), endAt: env.Timestamp.fromDate(new Date("2026-11-29T07:00:00Z")),
      programs: [{programId: "alpha", name: "プログラムA", order: 0}, {programId: "beta", name: "プログラムB", order: 1}, {programId: "gamma", name: "トーク", order: 2}],
    });
    const records = [1, 2, 3].map((i) => makeRecord(i, {"氏名": `架空参加者${i}`, "メールアドレス": `person${i}@example.invalid`}));
    await withValidatedCommit(createImportApi({getDb: () => db, serverTimestamp}))
      .commit({identity: {uid: "u-admin"}, data: buildImportRequest({table: {headers: HEADERS, records}, clientRequestId: "batchA"})});
    people = (await db.collection("participants").get()).docs.map((d) => d.data()).sort((a, b) => a.importRow - b.importRow);
    counted = countingDb(db);
    let n = 0;
    monitor = createMonitorApi({getDb: () => counted.db, serverTimestamp, now: () => clock,
      randomToken: () => `tok${String(++n).padStart(40, "0")}`});
    tests = createTestParticipantsApi({getDb: () => db, serverTimestamp});
    pass = createPassApi({getDb: () => db, serverTimestamp, getAppBaseUrl: () => "https://app.invalid", logger: silent});
    manager = {
      issue: wrap("eventManager", monitor.issue, db), end: wrap("eventManager", monitor.end, db), revoke: wrap("eventManager", monitor.revoke, db),
      expiry: wrap("eventManager", monitor.updateExpiry, db), status: wrap("eventManager", monitor.getStatus, db),
      setTest: wrap("eventManager", tests.set, db),
    };
  });
  const checkIn = (p, programId, attendedCount) => pass.checkIn({identity: {uid: "u-staff"}, data: {eventId: "event1", participantId: p.participantId, publicId: p.publicId, programId, attendedCount}});

  test("発行→閲覧: 集計値だけを返し、個人情報(氏名・メール・参加者ID)を含まない。tokenはハッシュを文書IDにする", async () => {
    const {link} = await manager.issue("u-mgr", {eventId: "event1", expiresAt: iso(clock + DAY)});
    assert.match(link.token, /^[A-Za-z0-9_-]{43}$/);
    assert.equal((await db.collection("monitorLinks").doc(hashOf(link.token)).get()).data().eventId, "event1");
    await checkIn(people[0], "alpha", 3);
    const r = await monitor.summary({data: {token: link.token}});
    assert.equal(r.status, "active");
    assert.equal(r.summary.total.applications, 3);
    assert.equal(r.summary.total.checked, 1);
    assert.equal(r.summary.total.actual, 3);
    assert.equal(r.refreshSeconds, 30);
    const text = JSON.stringify(r);
    for (const p of people) for (const v of [p.name, p.email, p.participantId, p.publicId]) assert.equal(text.includes(v), false, v);
    assert.equal(Object.hasOwn(r.summary, "excluded"), false, "除外の内訳も出さない");
  });

  test("30秒キャッシュ: 同時の50件は1回の読み取りを共有し、期限内は読み直さない。期限後は最新を反映する", async () => {
    const {link} = await manager.issue("u-mgr", {eventId: "event1", expiresAt: iso(clock + DAY)});
    const before = counted.counter.participantQueries;
    const results = await Promise.all(Array.from({length: 50}, () => monitor.summary({data: {token: link.token}})));
    assert.equal(counted.counter.participantQueries - before, 1);
    assert.ok(results.every((r) => r.summary.total.checked === 0));
    await checkIn(people[1], "alpha", 2);
    clock += CACHE_MS - 1;
    assert.equal((await monitor.summary({data: {token: link.token}})).summary.total.checked, 0, "期限内は同じ値");
    assert.equal(counted.counter.participantQueries - before, 1);
    clock += 2;
    assert.equal((await monitor.summary({data: {token: link.token}})).summary.total.checked, 1, "期限後は最新");
  });

  test("社内テスト参加者の指定は、モニター・最終実績(名簿の元)に反映される。参加者・資格には書き込まない", async () => {
    await checkIn(people[2], "alpha", 5);
    const before = JSON.stringify((await db.collection("participants").doc(people[2].participantId).get()).data());
    assert.equal(await codeOf(manager.setTest("u-staff", {eventId: "event1", participantId: people[2].participantId, isTest: true})), "permission-denied");
    assert.equal((await manager.setTest("u-mgr", {eventId: "event1", participantId: people[2].participantId, isTest: true})).changed, true);
    assert.equal((await manager.setTest("u-mgr", {eventId: "event1", participantId: people[2].participantId, isTest: true})).changed, false);
    assert.equal(JSON.stringify((await db.collection("participants").doc(people[2].participantId).get()).data()), before);
    const {link} = await manager.issue("u-mgr", {eventId: "event1", expiresAt: iso(clock + DAY)});
    const r = await monitor.summary({data: {token: link.token}});
    assert.deepEqual([r.summary.total.applications, r.summary.total.checked, r.summary.total.actual], [2, 0, 0]);
    const report = await createAttendanceReportApi({getDb: () => db}).getReport({data: {eventId: "event1"}});
    assert.deepEqual(report.testParticipantIds, [people[2].participantId]);
    assert.ok(report.participants.every((p) => typeof p.sourceReference === "string"));
    assert.equal(await codeOf(manager.setTest("u-mgr", {eventId: "event1", participantId: "other-000001", isTest: true})), "participant-not-in-event");
    // テストの可能性がある申込の目安(自動では除外しない)。登録済みのテスト参加者は目安に含めない
    await db.collection("participants").doc(people[0].participantId).update({name: "テスト 太郎"});
    const hinted = await createAttendanceReportApi({getDb: () => db}).getReport({data: {eventId: "event1"}});
    assert.ok(hinted.testCandidateIds.includes(people[0].participantId));
    assert.equal(hinted.testCandidateIds.includes(people[2].participantId), false);
    assert.equal(hinted.participants.length, 3, "目安があっても最終実績から除かない");
  });

  test("期限切れ・無効化・公開終了では集計のための読み取りをしない。公開終了は同じURLで終了の案内だけを返す", async () => {
    const {link} = await manager.issue("u-mgr", {eventId: "event1", expiresAt: iso(clock + DAY)});
    const before = counted.counter.participantQueries;
    clock += DAY + 1;
    assert.deepEqual(await monitor.summary({data: {token: link.token}}), {status: "expired"});
    clock -= DAY;
    await manager.end("u-mgr", {eventId: "event1"});
    const ended = await monitor.summary({data: {token: link.token}});
    assert.equal(ended.status, "ended");
    assert.equal(ended.eventName, "架空イベント");
    assert.match(ended.dateText, /2026年11月29日/);
    assert.deepEqual(Object.keys(ended).sort(), ["dateText", "eventName", "status"]);
    assert.equal(counted.counter.participantQueries - before, 0);
    // 公開終了後は、同じイベントで新しいURLを発行できない(終了したモニターの再公開を防ぐ)
    assert.equal(await codeOf(manager.issue("u-mgr", {eventId: "event1", expiresAt: iso(clock + DAY)})), "monitor-ended");
    assert.equal((await manager.status("u-mgr", {eventId: "event1"})).link.status, "ended");
  });

  test("再発行は前のURLを無効にする。無効化したURLは使えない。期限は14日以内・未来だけ", async () => {
    const first = (await manager.issue("u-mgr", {eventId: "event1", expiresAt: iso(clock + DAY)})).link;
    const second = (await manager.issue("u-mgr", {eventId: "event1", expiresAt: iso(clock + DAY)})).link;
    assert.notEqual(first.token, second.token);
    assert.equal(await codeOf(monitor.summary({data: {token: first.token}})), "invalid-link");
    assert.equal(await codeOf(manager.expiry("u-mgr", {eventId: "event1", expiresAt: iso(clock + 15 * DAY)})), "expires-too-far");
    assert.equal(await codeOf(manager.expiry("u-mgr", {eventId: "event1", expiresAt: iso(clock - 1)})), "expires-in-past");
    assert.equal((await manager.expiry("u-mgr", {eventId: "event1", expiresAt: iso(clock + 2 * DAY)})).link.expiresAt, iso(clock + 2 * DAY));
    await manager.revoke("u-mgr", {eventId: "event1"});
    assert.equal(await codeOf(monitor.summary({data: {token: second.token}})), "invalid-link");
    assert.equal(await codeOf(monitor.summary({data: {token: "short"}})), "invalid-link");
    assert.equal(await codeOf(monitor.summary({data: {token: "x".repeat(43)}})), "invalid-link");
  });

  test("開催から1日以上たったイベントには発行できない。管理はイベント管理者以上だけ", async () => {
    assert.equal(await codeOf(manager.issue("u-staff", {eventId: "event1", expiresAt: iso(clock + DAY)})), "permission-denied");
    clock = Date.parse("2026-12-01T00:00:00Z");
    assert.equal(await codeOf(manager.issue("u-mgr", {eventId: "event1", expiresAt: iso(clock + DAY)})), "event-finished");
  });

  test("公開の入口(実際のindex.js): App Checkが無ければ拒否、tokenで閲覧できる", async () => {
    const future = Date.now() + 30 * DAY;
    await db.collection("events").doc("event1").update({startAt: env.Timestamp.fromMillis(future), endAt: env.Timestamp.fromMillis(future + 3600000)});
    const index = loadIndex(db, {FieldValue: env.FieldValue});
    const issued = await index.issueConfirmedMonitorLink.run({auth: {uid: "u-mgr"}, data: {eventId: "event1", expiresAt: new Date(Date.now() + DAY).toISOString()}});
    const token = issued.link.token;
    assert.equal(await codeOf(index.getConfirmedMonitorSummary.run({data: {token}, rawRequest: {headers: {}, ip: "203.0.113.9"}})), "unauthenticated");
    const ok = await index.getConfirmedMonitorSummary.run(publicRequest({data: {token}}));
    assert.equal(ok.status, "active");
    assert.equal(ok.summary.total.applications, 3);
  });
});
