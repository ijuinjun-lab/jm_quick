// 一斉メールの拡充(改修G)と予約送信(改修H)。ローカルEmulator(demo-jm-quick)・架空データ・偽の送信先だけで検証する(実メールは送らない)。
const assert = require("node:assert/strict");
const {after, before, beforeEach, describe, test} = require("node:test");
const {skipReason, startAdminEmulator} = require("../test_support/emulator_admin");
const {buildImportRequest} = require("../test_support/import_request_builder");
const {makeRecord, HEADERS} = require("../confirmed/test_support/synthetic");
const {createImportApi} = require("../confirmed/import_api");
const {withValidatedCommit} = require("../test_support/validated_commit");
const {createWinnerSendApi} = require("../confirmed/winner_send_api");
const {createBroadcastApi} = require("../confirmed/broadcast_api");
const {createBroadcastScheduleApi} = require("../confirmed/broadcast_schedule_api");
const {createPassApi} = require("../confirmed/pass_api");
const {createTestParticipantsApi} = require("../confirmed/test_participants_api");
const {collectBroadcastRecipients} = require("../confirmed/broadcast_message");
const {generateQrPng} = require("../qr_png");

const identity = {uid: "u-manager"};
const silent = {warn() {}, info() {}};
const codeOf = (promise) => promise.then(() => "ok", (e) => (e.details && e.details.code) || e.code);

describe("一斉メールの対象選択・形式・送信元と予約送信(Emulator)", {skip: skipReason(), timeout: 300000}, () => {
  let env; let db; let clock; let captured; let transport; let sendApi; let api; let schedules; let pass; let people; let tests;
  const eventId = "event1";
  const serverTimestamp = () => env.FieldValue.serverTimestamp();
  const sweep = () => sendApi.worker.sweep({db, getTransport: () => transport});
  const draft = (extra = {}) => ({subject: "架空のお知らせ", body: "本文です。詳細は[こちら](https://example.invalid/info)をご覧ください。", includeDetails: false, includeQr: false, ...extra});
  const targets = (d) => api.targets({data: {eventId, draft: d}});
  const ids = (r) => r.recipients.map((x) => x.participantId).sort();
  const pid = (i) => people[i].participantId;

  before(async () => { env = await startAdminEmulator(); db = env.db; });
  after(() => env?.stop());
  beforeEach(async () => {
    await env.clear();
    clock = Date.parse("2026-12-10T00:00:00Z");
    captured = [];
    transport = {
      capabilities: async () => ({ok: true}),
      senders: async () => ({supported: true, defaultFrom: "noreply@jmcom.co.jp", allowedFrom: ["noreply@jmcom.co.jp", "event@jmcom.co.jp"]}),
      send: async (m) => { assert.ok(m.to.endsWith("@example.invalid")); captured.push(m); return {outcome: "sent", messageId: `fake-${captured.length}`}; },
    };
    const deps = {getDb: () => db, serverTimestamp, generateQrPng, getAppBaseUrl: () => "https://app.invalid"};
    sendApi = createWinnerSendApi(deps);
    api = createBroadcastApi({...deps, winnerSendApi: sendApi, getTransport: () => transport});
    schedules = createBroadcastScheduleApi({getDb: () => db, serverTimestamp, broadcastApi: api, now: () => clock, logger: silent});
    pass = createPassApi({...deps, logger: silent});
    tests = createTestParticipantsApi({getDb: () => db, serverTimestamp});
    await db.collection("events").doc(eventId).set({
      eventId, eventName: "架空イベント", senderName: "架空事務局", flow: "confirmed", venue: "架空会場",
      startAt: env.Timestamp.fromDate(new Date("2026-12-20T01:00:00Z")), endAt: env.Timestamp.fromDate(new Date("2026-12-20T07:00:00Z")),
      programs: [{programId: "alpha", name: "プログラムA", order: 0}, {programId: "beta", name: "プログラムB", order: 1}, {programId: "gamma", name: "トーク", order: 2}],
    });
    // p0・p1: 午前(alpha 10:00-11:00)+トーク / p2: 午後(beta 13:00-14:00)だけ / p3: 午前+午後+トーク(複数プログラム)
    const records = [
      makeRecord(1), makeRecord(2),
      makeRecord(3, {"午前参加時間": "参加を希望しない", "午前参加人数": "", "午後参加時間": "13:00-14:00", "午後参加人数": "2", "トークショー": "参加を希望しない", "トークショー人数": ""}),
      makeRecord(4, {"午後参加時間": "13:00-14:00", "午後参加人数": "1"}),
    ];
    await withValidatedCommit(createImportApi({getDb: () => db, serverTimestamp}))
      .commit({identity, data: buildImportRequest({table: {headers: HEADERS, records}, clientRequestId: "batchA"})});
    people = (await db.collection("participants").get()).docs.map((d) => d.data()).sort((a, b) => a.importRow - b.importRow);
    await db.collection("participants").doc(people[0].participantId).update({hebelResidence: {category: "hebelHaus", label: "ヘーベルハウス"}});
  });
  const checkIn = (i, programId) => pass.checkIn({identity: {uid: "u-staff"}, data: {eventId, participantId: pid(i), publicId: people[i].publicId, programId, attendedCount: 1}});

  test("従来の原稿(新しい項目なし)は、宛先・確認値が従来と同じ", async () => {
    const event = (await db.collection("events").doc(eventId).get()).data();
    const legacy = await collectBroadcastRecipients(db, eventId, event);
    const r = await targets(draft());
    assert.deepEqual(ids(r), legacy.targets.slice().sort());
    assert.equal(r.targetCount, 4);
  });

  test("対象の絞り込み: 実来場者・未来場者・プログラム・時間枠・属性。社内テスト参加者は除く", async () => {
    await checkIn(0, "alpha");
    await checkIn(3, "beta");
    assert.deepEqual(ids(await targets(draft({audience: {kind: "attended"}}))), [pid(0), pid(3)].sort());
    assert.deepEqual(ids(await targets(draft({audience: {kind: "absent"}}))), [pid(1), pid(2)].sort());
    assert.deepEqual(ids(await targets(draft({audience: {kind: "all", programIds: ["beta"]}}))), [pid(2), pid(3)].sort());
    assert.deepEqual(ids(await targets(draft({audience: {kind: "all", slots: [{programId: "alpha", timeText: "10:00-11:00"}]}}))), [pid(0), pid(1), pid(3)].sort());
    assert.deepEqual(ids(await targets(draft({audience: {kind: "all", attributes: {hebelResidence: ["hebelHaus"]}}}))), [pid(0)]);
    assert.deepEqual(ids(await targets(draft({audience: {kind: "attended", programIds: ["alpha"]}}))), [pid(0)], "プログラムAを受付済みの人だけ");
    assert.deepEqual(ids(await targets(draft({audience: {kind: "absent", programIds: ["beta"]}}))), [pid(2)], "プログラムBが未受付の人だけ");
    await tests.set({identity, data: {eventId, participantId: pid(1), isTest: true}});
    const all = await targets(draft({audience: {kind: "all"}}));
    assert.equal(all.recipients.some((x) => x.participantId === pid(1)), false);
    assert.equal(all.testExcludedCount, 1);
    assert.equal(await codeOf(targets(draft({audience: {kind: "everyone"}}))), "invalid-broadcast-draft");
  });

  test("1申込者1通(複数プログラムでも重複しない)・氏名の差し込み・リンク・送信元の指定・テキスト形式", async () => {
    const d = draft({audience: {kind: "all"}, sender: {senderName: "架空の主催者", fromEmail: "event@jmcom.co.jp", replyTo: "reply@example.invalid"}});
    const t = await targets(d);
    await api.start({identity, data: {eventId, draft: d, operationId: "broadcast-extended-0001", confirmation: t.confirmation, recipientsConfirmed: true}});
    await sweep();
    assert.equal(captured.length, 4);
    assert.equal(new Set(captured.map((m) => m.to)).size, 4, "1申込者に1通");
    const m3 = captured.find((m) => m.to === people[3].email);
    assert.ok(m3.text.includes(`${people[3].name} 様`));
    assert.ok(m3.html.includes('<a href="https://example.invalid/info"'));
    assert.ok(m3.text.includes("こちら（https://example.invalid/info）"));
    assert.deepEqual([m3.senderName, m3.fromEmail, m3.replyTo], ["架空の主催者", "event@jmcom.co.jp", "reply@example.invalid"]);
    // テキストだけの形式: html・添付を送らない。QRはテキスト形式に入れられない
    captured.length = 0;
    const text = draft({audience: {kind: "all", programIds: ["beta"]}, format: "text"});
    const tt = await targets(text);
    await api.start({identity, data: {eventId, draft: text, operationId: "broadcast-extended-0002", confirmation: tt.confirmation, recipientsConfirmed: true}});
    await sweep();
    assert.equal(captured.length, 2);
    assert.ok(captured.every((m) => !("html" in m) && !("attachments" in m)));
    assert.equal(await codeOf(targets(draft({format: "text", includeQr: true, includeDetails: true}))), "text-format-without-qr");
  });

  test("認証済みでないFromは使えない。mail-apiが未対応なら送信元の指定は使えない", async () => {
    const bad = draft({sender: {fromEmail: "attacker@example.invalid"}});
    const t = await targets(bad);
    assert.equal(await codeOf(api.start({identity, data: {eventId, draft: bad, operationId: "broadcast-extended-0003", confirmation: t.confirmation, recipientsConfirmed: true}})), "sender-not-allowed");
    transport.senders = async () => ({supported: false, defaultFrom: null, allowedFrom: []});
    const good = draft({sender: {fromEmail: "event@jmcom.co.jp"}});
    assert.equal(await codeOf(api.start({identity, data: {eventId, draft: good, operationId: "broadcast-extended-0004", confirmation: (await targets(good)).confirmation, recipientsConfirmed: true}})), "sender-not-supported");
    assert.equal((await db.collection("sendJobs").get()).size, 0, "ジョブは作られない");
  });

  test("送信直前に実来場者でなくなった人には送らない(受付取消)", async () => {
    await checkIn(0, "alpha");
    await checkIn(1, "alpha");
    const d = draft({audience: {kind: "attended"}});
    const t = await targets(d);
    await api.start({identity, data: {eventId, draft: d, operationId: "broadcast-extended-0005", confirmation: t.confirmation, recipientsConfirmed: true}});
    await pass.cancel({identity, data: {eventId, participantId: pid(1), publicId: people[1].publicId, programId: "alpha"}});
    await sweep();
    assert.deepEqual(captured.map((m) => m.to), [people[0].email]);
  });

  describe("予約送信", () => {
    const at = (minutes) => new Date(clock + minutes * 60000).toISOString();
    async function book(d, minutes, mode = "fixed", operationId = "schedule-operation-0001", extra = {}) {
      const t = await targets(d);
      return schedules.create({identity, data: {eventId, draft: d, sendAt: at(minutes), targetMode: mode, confirmation: t.confirmation,
        recipientsConfirmed: true, operationId, ...extra}});
    }

    test("予定時刻前は送らず、時刻が来たら1回だけ送る。同じ予約を何度処理しても、ジョブ・メールは増えない", async () => {
      const s = await book(draft({audience: {kind: "all"}}), 10);
      assert.equal(s.status, "scheduled");
      assert.equal((await schedules.runDue()).length, 0);
      clock += 10 * 60000;
      const [a, b] = await Promise.all([schedules.runDue(), schedules.runDue()]);
      assert.equal([...a, ...b].filter((x) => x.status === "started").length, 1, "同時に動いても開始は1回");
      await schedules.runDue();
      await sweep(); await sweep();
      assert.equal(captured.length, 4);
      assert.equal((await db.collection("sendJobs").get()).size, 1);
      const [listed] = (await schedules.list({data: {eventId}})).schedules;
      assert.equal(listed.status, "started");
      assert.equal(listed.jobId, schedules.jobIdOf(eventId, s.scheduleId));
    });

    test("予約後に保存した下書きを変えても、予約の内容は変わらない。変更は改めて確定したときだけ", async () => {
      const s = await book(draft({subject: "予約した件名"}), 10);
      await api.saveDraft({identity, data: {eventId, draft: draft({subject: "下書きの件名"}), expectedRevision: 0}});
      const changed = draft({subject: "変更した件名"});
      const u = await schedules.update({identity, data: {eventId, scheduleId: s.scheduleId, expectedRevision: 1, draft: changed, sendAt: at(20),
        targetMode: "fixed", confirmation: (await targets(changed)).confirmation, recipientsConfirmed: true}});
      assert.equal(u.revision, 2);
      assert.equal(await codeOf(schedules.update({identity, data: {eventId, scheduleId: s.scheduleId, expectedRevision: 1, draft: changed, sendAt: at(20),
        targetMode: "fixed", confirmation: (await targets(changed)).confirmation, recipientsConfirmed: true}})), "schedule-conflict");
      clock += 20 * 60000;
      await schedules.runDue(); await sweep();
      assert.ok(captured.every((m) => m.subject === "変更した件名"));
    });

    test("取消した予約は送らない。開始した後の取消は拒否する(競合は1か所で判定)", async () => {
      const s = await book(draft(), 10);
      await schedules.cancel({identity, data: {eventId, scheduleId: s.scheduleId, expectedRevision: 1}});
      clock += 10 * 60000;
      await schedules.runDue(); await sweep();
      assert.equal(captured.length, 0);
      const s2 = await book(draft(), 10, "fixed", "schedule-operation-0002");
      clock += 10 * 60000;
      await schedules.runDue();
      assert.equal(await codeOf(schedules.cancel({identity, data: {eventId, scheduleId: s2.scheduleId}})), "schedule-already-started");
    });

    test("取消と開始が同時に起きても、どちらか一方だけが成立する", async () => {
      for (let i = 0; i < 6; i++) {
        captured.length = 0;
        await db.collection("sendJobs").get().then((q) => Promise.all(q.docs.map((d) => d.ref.delete())));
        const s = await book(draft(), 10, "fixed", `schedule-race-${String(i).padStart(14, "0")}`);
        clock += 10 * 60000;
        const [ran, cancelled] = await Promise.all([schedules.runDue(), codeOf(schedules.cancel({identity, data: {eventId, scheduleId: s.scheduleId}}))]);
        await sweep();
        const final = (await db.collection("broadcastSchedules").doc(s.scheduleId).get()).data().status;
        if (cancelled === "ok") {
          assert.equal(final, "cancelled");
          assert.equal(captured.length, 0, "取消が勝ったら送らない");
        } else {
          assert.equal(cancelled, "schedule-already-started");
          assert.equal(final, "started");
          assert.equal(captured.length, 4);
        }
        assert.ok(Array.isArray(ran));
        clock -= 10 * 60000;
      }
    });

    test("予定時刻を大きく過ぎた予約(毎分の処理が止まっていた等)は送らずに見送り、担当者の「今すぐ送信」でだけ送る", async () => {
      const s = await book(draft(), 10, "fixed", "schedule-operation-0003", {maxDelayMinutes: 30});
      clock += 41 * 60000; // 予定から31分後
      const [r] = await schedules.runDue();
      assert.equal(r.status, "missed");
      await sweep();
      assert.equal(captured.length, 0);
      const [listed] = (await schedules.list({data: {eventId}})).schedules;
      assert.deepEqual([listed.status, listed.failureCode], ["missed", "too-late"]);
      await schedules.sendNow({identity, data: {eventId, scheduleId: s.scheduleId, expectedRevision: 1}});
      await sweep();
      assert.equal(captured.length, 4);
    });

    test("対象者を固定した予約は、送信時に対象者が変わっていたら送らない。送信時に決める予約は、その時点の対象者へ送る", async () => {
      await checkIn(0, "alpha");
      const fixed = await book(draft({audience: {kind: "attended"}}), 10, "fixed", "schedule-operation-0004");
      const atSend = await book(draft({audience: {kind: "attended"}, subject: "送信時に決める"}), 10, "atSend", "schedule-operation-0005");
      await checkIn(2, "beta"); // 予約の後に来場者が増えた
      clock += 10 * 60000;
      const results = await schedules.runDue();
      assert.deepEqual(results.find((x) => x.scheduleId === fixed.scheduleId), {scheduleId: fixed.scheduleId, status: "failed", failureCode: "targets-changed"});
      assert.equal(results.find((x) => x.scheduleId === atSend.scheduleId).status, "started");
      await sweep();
      assert.deepEqual(captured.map((m) => m.to).sort(), [people[0].email, people[2].email].sort());
    });

    test("開始の途中で止まっても(通信障害・再起動)、期限後に同じジョブで再開し、二重に送らない", async () => {
      const s = await book(draft(), 10, "fixed", "schedule-operation-0006");
      clock += 10 * 60000;
      const realStart = api.start;
      api.start = async () => { throw Object.assign(new Error("network"), {code: "ECONNRESET"}); };
      assert.equal((await schedules.runDue())[0].status, "starting");
      assert.equal((await schedules.runDue()).length, 0, "lease中は誰も再開しない");
      api.start = realStart;
      clock += 6 * 60000;
      assert.equal((await schedules.runDue())[0].status, "started");
      await sweep(); await sweep();
      assert.equal(captured.length, 4);
      assert.equal((await db.collection("sendJobs").get()).size, 1);
      void s;
    });

    test("予約日時は1分以上先・1年以内。対象者を確認していない予約はできない", async () => {
      assert.equal(await codeOf(book(draft(), 0)), "send-at-too-soon");
      assert.equal(await codeOf(book(draft(), 367 * 24 * 60)), "send-at-too-far");
      const t = await targets(draft());
      assert.equal(await codeOf(schedules.create({identity, data: {eventId, draft: draft(), sendAt: at(10), targetMode: "fixed", confirmation: t.confirmation,
        recipientsConfirmed: false, operationId: "schedule-operation-0007"}})), "confirmation-required");
      assert.equal(await codeOf(schedules.create({identity, data: {eventId, draft: draft(), sendAt: at(10), targetMode: "fixed", confirmation: "stale",
        recipientsConfirmed: true, operationId: "schedule-operation-0008"}})), "targets-changed");
    });
  });
});
