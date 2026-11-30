// 参加者検索・正式QR表示(改修B)と、QRなし直接受付(改修C)の統合テスト。
// ローカルのFirestore Emulator(demo-jm-quick)に実際のFirebase Admin SDKを接続して検証する。データはすべて架空。
const assert = require("node:assert/strict");
const path = require("node:path");
const {after, before, beforeEach, describe, test} = require("node:test");
const {skipReason, startAdminEmulator} = require("../test_support/emulator_admin");
const {buildImportRequest} = require("../test_support/import_request_builder");
const {makeRecord, HEADERS} = require("../confirmed/test_support/synthetic");
const {createImportApi} = require("../confirmed/import_api");
const {withValidatedCommit} = require("../test_support/validated_commit");
const {createPassApi} = require("../confirmed/pass_api");
const {createParticipantSearchApi, normalizeForSearch, SEARCH_CACHE_MS} = require("../confirmed/participant_search_api");
const {receptionQrPayload} = require("../confirmed/pass_urls");
const {generateQrPng} = require("../qr_png");
const {confirmedEventCallable} = require("../auth");
const {EVENT_SCOPES} = require("../event_scope");
const {assignmentDocId} = require("../event_access");
const {PNG} = require("pngjs");
const jsQR = require(path.join(__dirname, "..", "..", "web", "vendor", "jsqr.min.js"));

const silent = {warn: () => {}, info: () => {}};
const APP_BASE_URL = "https://app.invalid";
const codeOf = (promise) => promise.then(() => "ok", (e) => (e.details && e.details.code) || e.code);

describe("参加者検索・正式QR表示・直接受付(Emulator + 実Admin SDK)", {skip: skipReason()}, () => {
  let env; let db; let clock; let passApi; let searchApi;
  let search; let card; let checkIn; let correct; let cancel;

  const wrap = (handler) => {
    const callable = confirmedEventCallable("eventStaff", EVENT_SCOPES.dataEventId, handler, {db, logger: silent});
    return (uid, data) => callable.run({auth: uid ? {uid} : undefined, data});
  };
  const snapshot = async () => JSON.stringify(await Promise.all(["participants", "programAttendances", "importBatches"].map(async (c) =>
    (await db.collection(c).get()).docs.map((d) => [d.id, d.data()]))));

  before(async () => { env = await startAdminEmulator(); db = env.db; });
  after(() => env?.stop());
  beforeEach(async () => {
    await env.clear();
    clock = 1_000_000;
    await db.collection("accessRoles").doc("u-admin").set({role: "admin", active: true});
    for (const [eventId, uid, role] of [["event1", "u-staff", "staff"], ["event2", "u-staff2", "staff"]]) {
      await db.collection("eventAssignments").doc(assignmentDocId(eventId, uid)).set({eventId, uid, role, active: true});
    }
    for (const eventId of ["event1", "event2"]) {
      await db.collection("events").doc(eventId).set({
        eventId, eventName: "架空イベント", flow: "confirmed",
        startAt: env.Timestamp.fromDate(new Date("2026-11-30T01:00:00Z")), endAt: env.Timestamp.fromDate(new Date("2026-11-30T07:00:00Z")),
        programs: [{programId: "alpha", name: "プログラムA", order: 0}, {programId: "beta", name: "プログラムB", order: 1}, {programId: "gamma", name: "トーク", order: 2}],
      });
    }
    passApi = createPassApi({getDb: () => db, serverTimestamp: () => env.FieldValue.serverTimestamp(), getAppBaseUrl: () => APP_BASE_URL, logger: silent});
    searchApi = createParticipantSearchApi({getDb: () => db, getAppBaseUrl: () => APP_BASE_URL, generateQrPng, passApi, now: () => clock});
    search = wrap(searchApi.search); card = wrap(searchApi.card);
    checkIn = wrap(passApi.checkIn); correct = wrap(passApi.correct); cancel = wrap(passApi.cancel);
    const records = [
      makeRecord(1, {"氏名": "山田 花子", "かな": "やまだ はなこ", "rd": "R1001", "メールアドレス": "hanako@example.invalid"}),
      makeRecord(2, {"氏名": "山田 花子", "かな": "やまだ はなこ", "rd": "R1002", "メールアドレス": "hanako2@example.invalid", "午後参加時間": "13:00-14:00", "午後参加人数": "3"}),
      makeRecord(3, {"氏名": "佐藤 一郎", "かな": "さとう いちろう", "rd": "R2001", "メールアドレス": "ichiro@example.invalid"}),
    ];
    await withValidatedCommit(createImportApi({getDb: () => db, serverTimestamp: () => env.FieldValue.serverTimestamp()}))
      .commit({identity: {uid: "u-admin"}, data: buildImportRequest({table: {headers: HEADERS, records}, clientRequestId: "batchA"})});
  });

  test("正規化: 全角/半角・カタカナ/ひらがな・大文字/小文字・空白の違いを吸収する", () => {
    assert.equal(normalizeForSearch("ヤマダ　ハナコ"), normalizeForSearch("やまだはなこ"));
    assert.equal(normalizeForSearch("ＨＡＮＡＫＯ@Example"), "hanako@example");
    assert.equal(normalizeForSearch("Ｒ１００１"), "r1001");
  });

  test("氏名・ふりがな(カタカナ入力)・申込番号・メールアドレスの部分一致で検索でき、同姓同名は申込番号・メールで区別できる", async () => {
    const byName = await search("u-staff", {eventId: "event1", query: "山田"});
    assert.equal(byName.total, 2);
    assert.deepEqual(byName.results.map((r) => r.sourceReference).sort(), ["R1001", "R1002"]);
    assert.deepEqual(byName.results.map((r) => r.email).sort(), ["hanako2@example.invalid", "hanako@example.invalid"]);
    assert.equal((await search("u-staff", {eventId: "event1", query: "サトウ"})).results[0].name, "佐藤 一郎");
    assert.equal((await search("u-staff", {eventId: "event1", query: "ｒ２００"})).results[0].name, "佐藤 一郎");
    assert.equal((await search("u-staff", {eventId: "event1", query: "ichiro@"})).total, 1);
    assert.equal((await search("u-staff", {eventId: "event1", query: "  "})).total, 0);
    assert.equal((await search("u-staff", {eventId: "event1", query: "該当なし"})).total, 0);
    const second = byName.results.find((r) => r.sourceReference === "R1002");
    assert.deepEqual(second.programs.map((p) => [p.programId, p.timeText, p.plannedCount, p.checkedIn]),
      [["alpha", "10:00-11:00", 2, false], ["beta", "13:00-14:00", 3, false], ["gamma", undefined, 1, false]]);
    // 検索結果にはpublicIdを含めない(QRの秘密はcardでだけ返す)
    assert.equal(JSON.stringify(byName).includes("pub_"), false);
  });

  test("選んだ参加者のQRは発行済みの正式QRと同じ(文字列一致・画像を読むと同じ)。何も書き込まれない", async () => {
    const [hit] = (await search("u-staff", {eventId: "event1", query: "佐藤"})).results;
    const before = await snapshot();
    const result = await card("u-staff", {eventId: "event1", participantId: hit.participantId});
    const participant = (await db.collection("participants").doc(hit.participantId).get()).data();
    const expected = receptionQrPayload({appBaseUrl: APP_BASE_URL, eventId: "event1", participantId: hit.participantId, publicId: participant.publicId});
    assert.equal(result.qrPayload, expected);
    const pass = await passApi.getPass({data: {participantId: hit.participantId, publicId: participant.publicId}});
    assert.equal(result.qrPayload, pass.qrPayload, "Web参加証のQRと同じ");
    const image = PNG.sync.read(Buffer.from(result.qrPngBase64, "base64"));
    assert.equal(jsQR(new Uint8ClampedArray(image.data), image.width, image.height).data, expected);
    assert.equal(result.publicId, participant.publicId);
    assert.deepEqual([result.participantName, result.sourceReference, result.email], ["佐藤 一郎", "R2001", "ichiro@example.invalid"]);
    await card("u-staff", {eventId: "event1", participantId: hit.participantId});
    assert.equal(await snapshot(), before, "QRを表示しても、参加者・資格・publicIdは変わらない");
  });

  test("QRなし直接受付: cardのIDで既存の受付APIを呼ぶ。二重受付は防がれ、訂正・取消も同じ記録・履歴に残る", async () => {
    const [hit] = (await search("u-staff", {eventId: "event1", query: "佐藤"})).results;
    const c = await card("u-staff", {eventId: "event1", participantId: hit.participantId});
    const ids = {eventId: "event1", participantId: c.participantId, publicId: c.publicId};
    const first = await checkIn("u-staff", {...ids, programId: "alpha", attendedCount: 3});
    assert.equal(first.alreadyCheckedIn, false);
    const again = await checkIn("u-staff", {...ids, programId: "alpha", attendedCount: 1});
    assert.equal(again.alreadyCheckedIn, true);
    assert.equal(again.program.attendedCount, 3, "先の受付内容を上書きしない");
    // 最新の状態はcardにすぐ反映される(cardはキャッシュしない)
    const fresh = await card("u-staff", {eventId: "event1", participantId: hit.participantId});
    assert.deepEqual(fresh.programs.find((p) => p.programId === "alpha").attendedCount, 3);
    assert.equal((await correct("u-staff", {...ids, programId: "alpha", attendedCount: 2})).changed, true);
    assert.equal((await cancel("u-staff", {...ids, programId: "alpha"})).changed, true);
    const history = (await db.collection(`programAttendances/${c.participantId}_alpha/history`).get()).docs.map((d) => d.id).sort();
    assert.deepEqual(history, ["cancellation-3", "check-in-1", "correction-2"]);
  });

  test("検索の候補は短時間だけ使い回し、期限後は最新の受付状態・資格の取消を反映する", async () => {
    const [hit] = (await search("u-staff", {eventId: "event1", query: "佐藤"})).results;
    const c = await card("u-staff", {eventId: "event1", participantId: hit.participantId});
    await checkIn("u-staff", {eventId: "event1", participantId: c.participantId, publicId: c.publicId, programId: "alpha", attendedCount: 2});
    await db.collection("programAttendances").doc(`${c.participantId}_gamma`).update({entitlementStatus: "revoked"});
    clock += SEARCH_CACHE_MS + 1;
    const [after] = (await search("u-staff", {eventId: "event1", query: "佐藤"})).results;
    assert.deepEqual(after.programs.map((p) => [p.programId, p.checkedIn, p.attendedCount]), [["alpha", true, 2]], "取消した資格は出ない");
    // 取消した資格は直接受付できない
    assert.equal(await codeOf(checkIn("u-staff", {eventId: "event1", participantId: c.participantId, publicId: c.publicId, programId: "gamma", attendedCount: 1})), "qualification-revoked");
  });

  test("権限: 対象イベントの受付スタッフ以上だけ。他イベントのスタッフ・未ログインは検索もQR表示もできない", async () => {
    const [hit] = (await search("u-admin", {eventId: "event1", query: "佐藤"})).results;
    assert.equal(await codeOf(search("u-staff2", {eventId: "event1", query: "佐藤"})), "permission-denied");
    assert.equal(await codeOf(card("u-staff2", {eventId: "event1", participantId: hit.participantId})), "permission-denied");
    assert.equal(await codeOf(search(null, {eventId: "event1", query: "佐藤"})), "unauthenticated");
    // 自分のイベントを指定して、他イベントの参加者のQRを取ろうとしても拒否される
    assert.equal(await codeOf(card("u-staff2", {eventId: "event2", participantId: hit.participantId})), "participant-unavailable");
    // 自分のイベント(event2)を検索しても、別イベント(event1)の参加者は出てこない
    assert.equal((await search("u-staff2", {eventId: "event2", query: "佐藤"})).total, 0);
    assert.equal((await search("u-staff2", {eventId: "event2", query: "example.invalid"})).total, 0);
    // 受付API側も、別イベントのIDの組み合わせでは受付できない(既存の境界)
    const c = await card("u-admin", {eventId: "event1", participantId: hit.participantId});
    assert.equal(await codeOf(checkIn("u-staff2", {eventId: "event1", participantId: c.participantId, publicId: c.publicId, programId: "alpha", attendedCount: 1})), "permission-denied");
    assert.equal(await codeOf(checkIn("u-staff2", {eventId: "event2", participantId: c.participantId, publicId: c.publicId, programId: "alpha", attendedCount: 1})), "event-mismatch");
    for (const extra of [{role: "admin"}, {publicId: "pub_x"}]) {
      assert.equal(await codeOf(search("u-staff", {eventId: "event1", query: "佐藤", ...extra})), "unknown-key");
    }
  });
});
