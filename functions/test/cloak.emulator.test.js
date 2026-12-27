// クローク管理(cloak_api.js)の統合テスト。ローカルのFirestore Emulator(demo-jm-quick)に実際のFirebase Admin SDKを接続して検証する。データはすべて架空。
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const {after, before, beforeEach, describe, test} = require("node:test");
const {skipReason, startAdminEmulator} = require("../test_support/emulator_admin");
const {createCloakApi, normalizeTag, itemDocId} = require("../confirmed/cloak_api");
const {tagCode, tagUrl, verifyTagCode, addRange, isIssued} = require("../confirmed/cloak_tags");
const {createPassApi} = require("../confirmed/pass_api");
const {createAttendanceReportApi} = require("../confirmed/attendance_report_api");
const {aggregateMonitor} = require("../confirmed/monitor_aggregate");
const {confirmedEventCallable} = require("../auth");
const {EVENT_SCOPES} = require("../event_scope");
const {assignmentDocId} = require("../event_access");

const silent = {warn: () => {}, info: () => {}, error: () => {}};
const codeOf = (promise) => promise.then(() => "ok", (e) => (e.details && e.details.code) || e.code);
const pub = (n) => `pub_${String(n).padStart(24, "0")}`;
let opCounter = 0;
const op = () => `operation-${String(++opCounter).padStart(12, "0")}`;
const LEVELS = {getSettings: "eventStaff", updateSettings: "eventManager", lookup: "eventStaff", board: "eventStaff", deposit: "eventStaff",
  returnItem: "eventStaff", manage: "eventManager", history: "eventManager", issueTags: "eventManager", getTags: "eventManager"};
const APP = "https://app.invalid";

test("管理番号の正規化: 全角・小文字・空白・横棒・先頭の0の違いを吸収し、文書IDがイベントと番号に1対1で対応する", () => {
  assert.deepEqual(normalizeTag(" ａ－００１ "), {tagNumber: "A-001", key: "A-1"});
  assert.equal(normalizeTag("001").key, normalizeTag("1").key);
  assert.equal(normalizeTag("0").key, "0");
  assert.notEqual(normalizeTag("A-12").key, normalizeTag("A1-2").key);
  for (const bad of ["", "-1", "1-", "a_b", "a/b", "..", "番号1", "1".repeat(21), 12, null, undefined]) assert.equal(normalizeTag(bad), null, String(bad));
  assert.notEqual(itemDocId("ev_1", "2"), itemDocId("ev", "1-2"));
});

test("番号札のQR: 同じ番号なら常に同じ文字列で、参加者の情報を含まない。取付用と控えは違うQR。番号・用途・イベント・秘密値・コードのどれが違っても検証に失敗する", () => {
  const secret = Buffer.alloc(32, 7).toString("base64");
  const url = tagUrl({appBaseUrl: "https://app.invalid/", secret, eventId: "ev_1", use: "item", number: 1});
  assert.match(url, /^https:\/\/app\.invalid\/cloak-tag\?e=ev_1&n=001&u=item&k=[A-Za-z0-9_-]{22}$/);
  assert.equal(url, tagUrl({appBaseUrl: "https://app.invalid", secret, eventId: "ev_1", use: "item", number: "1"}));
  const stubUrl = tagUrl({appBaseUrl: "https://app.invalid", secret, eventId: "ev_1", use: "stub", number: 1});
  assert.match(stubUrl, /&n=001&u=stub&k=/);
  assert.notEqual(new URL(url).searchParams.get("k"), new URL(stubUrl).searchParams.get("k"));
  const code = tagCode(secret, "ev_1", "item", 1);
  assert.throws(() => tagCode(secret, "ev_1", "other", 1), /invalid use/);
  assert.equal(verifyTagCode(secret, "ev_1", "item", "1", code), true);
  for (const args of [[secret, "ev_1", "item", 2, code], [secret, "ev_1", "stub", 1, code], [secret, "ev_2", "item", 1, code], [Buffer.alloc(32, 8).toString("base64"), "ev_1", "item", 1, code], [undefined, "ev_1", "item", 1, code],
    [secret, "ev_1", "item", 1, `${code.slice(0, 21)}${code[21] === "A" ? "Q" : "A"}`], [secret, "ev_1", "item", 1, ""], [secret, "ev_1", "item", 1, `${code}A`]]) assert.equal(verifyTagCode(...args), false);
  assert.equal(new Set(["item", "stub"].flatMap((use) => Array.from({length: 9999}, (_, i) => tagCode(secret, "ev_1", use, i + 1)))).size, 19998);
  assert.deepEqual(addRange(addRange(addRange([], 1, 60), 101, 120), 50, 70), [{from: 1, to: 70}, {from: 101, to: 120}]);
  assert.deepEqual(addRange([{from: 1, to: 60}], 61, 61), [{from: 1, to: 61}]);
  const ranges = [{from: 1, to: 60}];
  assert.deepEqual(["1", "60", "0", "61", "A-1", ""].map((k) => isIssued(ranges, k)), [true, true, false, false, false, false]);
});

test("クロークの実装は、参加者・受付・イベントの記録へ書き込まず、transactionの中でも読まない(入場受付を待たせない)。メールの処理を持たない", () => {
  const source = fs.readFileSync(path.join(__dirname, "..", "confirmed", "cloak_api.js"), "utf8").split("\n").filter((l) => !l.trim().startsWith("//")).join("\n");
  assert.deepEqual([...source.matchAll(/tx\.(?:update|create|set|delete)\((\w+)/g)].map((m) => m[1]).sort(), ["historyRef", "ref", "ref", "ref", "ref", "ref", "sRef"]);
  assert.deepEqual([...source.matchAll(/tx\.get(?:All)?\((\w+)/g)].map((m) => m[1]).sort(), ["ref", "ref", "sRef"]);
  assert.doesNotMatch(source, /\.batch\(|bulkWriter|\.add\(|sendJobs|mailer|nodemailer|mail_transport/);
});

describe("クローク管理(Emulator + 実Admin SDK)", {skip: skipReason()}, () => {
  let env; let db; let api; let clock; let codes;
  let type;
  const call = (name, uid, data) => confirmedEventCallable(LEVELS[name], EVENT_SCOPES.dataEventId, api[name], {db, logger: silent})
    .run({auth: uid ? {uid} : undefined, data});
  const settings = async (uid = "u-manager", eventId = "ev_1") => call("getSettings", uid, {eventId});
  async function enable({eventId = "ev_1", uid = "u-manager", capacity = 60, enabled = true, names = ["ベビーカー", "コート"]} = {}) {
    const s = await settings(uid, eventId);
    const itemTypes = names.map((name) => s.itemTypes.find((t) => t.name === name) || {name});
    return call("updateSettings", uid, {eventId, enabled, capacity, itemTypes, expectedRevision: s.revision});
  }
  async function issue(from = 1, to = 100, {uid = "u-manager", eventId = "ev_1"} = {}) {
    const result = await call("issueTags", uid, {eventId, from, to});
    for (const t of result.tags) for (const use of ["item", "stub"]) codes.set(`${eventId} ${use} ${Number(t.tagNumber)}`, new URL(t[`${use}Url`]).searchParams.get("k"));
    return result;
  }
  // 番号札のQRを読み取った場合の値。use: item(取付用) / stub(控え)(発行していない番号は、手入力と同じくコードなし)
  const scanned = (tagNumber, use = "item", eventId = "ev_1") => { const tagCode = codes.get(`${eventId} ${use} ${Number(tagNumber)}`); return {tagNumber, ...(tagCode ? {tagCode} : {})}; };
  const deposit = (tags, {uid = "u-staff", eventId = "ev_1", person = "p1", ...extra} = {}) => call("deposit", uid, {
    eventId, operationId: op(), participantId: person, publicId: pub(person.slice(1)), items: tags.map((t) => ({...scanned(t, "item", eventId), itemTypeId: type})), ...extra});
  const giveBack = (tagNumber, {uid = "u-staff", eventId = "ev_1", person = "p1", ...extra} = {}) => call("returnItem", uid, {
    eventId, operationId: op(), stubTag: scanned(tagNumber, "stub", eventId), itemTag: scanned(tagNumber, "item", eventId), participantId: person, publicId: pub(person.slice(1)), expectedSequence: 1, ...extra});
  const manage = (action, data, uid = "u-manager") => call("manage", uid, {eventId: "ev_1", operationId: op(), action, reason: "テストの理由", ...data});
  const item = async (key, eventId = "ev_1") => (await db.collection("cloakItems").doc(`${eventId}_${key}`).get()).data();
  const stored = async (eventId = "ev_1") => (await db.collection("cloakSettings").doc(eventId).get()).data().storedCount;
  const actualStored = async () => (await db.collection("cloakItems").where("eventId", "==", "ev_1").get()).docs.filter((d) => d.data().status === "stored").length;
  const others = async () => JSON.stringify(await Promise.all(["participants", "programAttendances", "events", "importBatches", "eventAssignments", "accessRoles", "sendJobs", "mailLogs", "mailDeliveries", "mailJobs"]
    .map(async (c) => (await db.collection(c).get()).docs.map((d) => [d.id, d.updateTime.toMillis(), d.data()]))));

  before(async () => { env = await startAdminEmulator(); db = env.db; });
  after(() => env?.stop());
  beforeEach(async () => {
    await env.clear();
    clock = Date.now();
    codes = new Map();
    api = createCloakApi({getDb: () => db, serverTimestamp: () => env.FieldValue.serverTimestamp(), logger: silent, now: () => clock, getAppBaseUrl: () => APP});
    await db.collection("accessRoles").doc("u-admin").set({role: "admin", active: true});
    await db.collection("accessRoles").doc("u-legacy-staff").set({role: "staff", active: true});
    for (const [eventId, uid, role] of [["ev_1", "u-staff", "staff"], ["ev_1", "u-staff2", "staff"], ["ev_1", "u-manager", "event_manager"], ["ev_2", "u-other", "event_manager"]]) {
      await db.collection("eventAssignments").doc(assignmentDocId(eventId, uid)).set({eventId, uid, role, active: true, email: `${uid}@example.invalid`});
    }
    for (const eventId of ["ev_1", "ev_2"]) {
      await db.collection("events").doc(eventId).set({eventId, eventName: "架空イベント", flow: "confirmed", startAt: env.Timestamp.fromDate(new Date("2027-02-14T01:00:00Z")),
        programs: [{programId: "part-1", name: "第1部", order: 0}, {programId: "part-2", name: "第2部", order: 1}]});
    }
    const person = async (id, eventId, programs, extra = {}) => {
      await db.collection("participants").doc(id).set({eventId, schemaVersion: 2, status: "active", name: `架空 ${id}`, kana: `かくう ${id}`, email: `${id}@example.invalid`,
        publicId: pub(id.slice(1)), sourceReference: `R${id}`, ...extra});
      for (const programId of programs) {
        await db.collection("programAttendances").doc(`${id}_${programId}`).set({eventId, participantId: id, programId, plannedCount: 2, checkedIn: false, attendedCount: null, historySequence: 0});
      }
    };
    await person("p1", "ev_1", ["part-1"]);
    await person("p2", "ev_1", ["part-2"]);
    await person("p3", "ev_1", ["part-1", "part-2"]);
    await person("p9", "ev_2", ["part-1"]);
    type = (await enable()).itemTypes[0].itemTypeId;
    await issue();
  });

  test("設定: 既存イベントは初期無効。無効なイベントでは設定の確認以外すべて拒否し、何も書かない", async () => {
    const s = await settings("u-other", "ev_2");
    assert.deepEqual([s.enabled, s.capacity, s.itemTypes, s.revision, s.storedCount, s.canManage], [false, null, [], 0, 0, true]);
    assert.equal((await db.collection("cloakSettings").doc("ev_2").get()).exists, false, "確認しただけでは文書を作らない");
    const e = {uid: "u-other", eventId: "ev_2", person: "p9"};
    assert.equal(await codeOf(deposit(["1"], e)), "cloak-disabled");
    assert.equal(await codeOf(giveBack("1", e)), "cloak-disabled");
    for (const [name, data] of [["lookup", {participantId: "p9"}], ["board", {}], ["history", {}]]) assert.equal(await codeOf(call(name, "u-other", {eventId: "ev_2", ...data})), "cloak-disabled", name);
    assert.equal(await codeOf(call("manage", "u-other", {eventId: "ev_2", operationId: op(), action: "cancel", reason: "x", tagNumber: "1", expectedSequence: 1})), "cloak-disabled");
    assert.equal((await db.collection("cloakItems").get()).size, 0);
  });

  test("設定: 上限・種別を変更でき、同時編集・不正値・種別なしの有効化は拒否する。預かり中は無効にできず、返却後は無効・再有効にできる", async () => {
    let s = await enable({capacity: 5, names: ["ベビーカー", "手荷物"]});
    assert.deepEqual([s.capacity, s.itemTypes.map((t) => t.name), s.itemTypes[0].itemTypeId], [5, ["ベビーカー", "手荷物"], type]);
    const base = {eventId: "ev_1", enabled: true, capacity: 5, itemTypes: s.itemTypes, expectedRevision: s.revision};
    const update = (extra) => codeOf(call("updateSettings", "u-manager", {...base, ...extra}));
    assert.equal(await update({expectedRevision: s.revision - 1}), "settings-changed");
    for (const capacity of [0, -1, 1.5, "5", null, 10000]) assert.equal(await update({capacity}), "invalid-capacity", String(capacity));
    assert.equal(await update({itemTypes: []}), "item-type-required");
    assert.equal(await update({itemTypes: [{name: "コート"}, {name: "ｺｰﾄ"}]}), "duplicate-item-type");
    assert.equal(await update({itemTypes: [{name: " "}]}), "invalid-item-type-name");
    assert.equal(await update({itemTypes: [{itemTypeId: "type-unknown", name: "x"}]}), "invalid-item-type");
    assert.equal(await update({storedCount: 0}), "unknown-key");
    await deposit(["1"]);
    assert.equal(await update({enabled: false}), "items-still-stored");
    await giveBack("1");
    s = await call("updateSettings", "u-manager", {...base, enabled: false});
    assert.equal(s.enabled, false);
    assert.equal(await codeOf(deposit(["2"])), "cloak-disabled");
    await enable({capacity: 5, names: ["ベビーカー", "手荷物"]});
    assert.equal(await codeOf(deposit(["1"])), "tag-in-use", "無効・有効を切り替えても、使用済みの番号は使えない");
  });

  test("権限: 未ログイン・他イベント・従来の全体staffは全API拒否。受付スタッフは設定変更・例外操作・履歴を使えない", async () => {
    await deposit(["1"]);
    const inputs = {
      getSettings: {}, updateSettings: {enabled: true, capacity: 1, itemTypes: [], expectedRevision: 1}, lookup: {participantId: "p1"}, board: {}, history: {},
      deposit: {operationId: op(), participantId: "p1", items: [{tagNumber: "2", itemTypeId: type}]},
      returnItem: {operationId: op(), stubTag: scanned("1", "stub"), itemTag: scanned("1"), participantId: "p1", expectedSequence: 1, identityConfirmed: true},
      issueTags: {from: 1, to: 5}, getTags: {from: 1, to: 5},
      manage: {operationId: op(), action: "cancel", reason: "x", tagNumber: "1", expectedSequence: 1},
    };
    for (const [name, data] of Object.entries(inputs)) {
      assert.equal(await codeOf(call(name, null, {eventId: "ev_1", ...data})), "unauthenticated", name);
      for (const uid of ["u-other", "u-legacy-staff", "u-nobody"]) assert.equal(await codeOf(call(name, uid, {eventId: "ev_1", ...data})), "permission-denied", `${name} ${uid}`);
      if (LEVELS[name] === "eventManager") assert.equal(await codeOf(call(name, "u-staff", {eventId: "ev_1", ...data})), "permission-denied", name);
    }
    // ハンドラ自身も、イベント管理者以上であることを確認する(入口の設定ミスへの備え)
    assert.equal(await codeOf(api.manage({identity: {uid: "u-staff", role: "staff", systemAdmin: false}, data: {eventId: "ev_1", ...inputs.manage}})), "manager-only");
    assert.equal((await item("1")).historySequence, 1);
    assert.equal(await codeOf(call("board", "u-admin", {eventId: "ev_1"})), "ok", "システム管理者は使える");
  });

  test("他イベント: 別イベントの参加者・QR・預かり品は使えない。同じ番号でもイベントが違えば別の品", async () => {
    await enable({eventId: "ev_2", uid: "u-other"});
    const type2 = (await settings("u-other", "ev_2")).itemTypes[0].itemTypeId;
    await issue(1, 100, {uid: "u-other", eventId: "ev_2"});
    await call("deposit", "u-other", {eventId: "ev_2", operationId: op(), participantId: "p9", publicId: pub(9), items: [{tagNumber: "7", itemTypeId: type2}]});
    assert.equal(await codeOf(deposit(["1"], {person: "p9"})), "participant-unavailable");
    assert.equal(await codeOf(call("lookup", "u-staff", {eventId: "ev_1", participantId: "p9", publicId: pub(9)})), "participant-unavailable");
    assert.equal(await codeOf(call("lookup", "u-staff", {eventId: "ev_1", tagNumber: "7"})), "item-not-found");
    assert.equal(await codeOf(giveBack("7", {person: "p9"})), "participant-unavailable");
    assert.equal(await codeOf(manage("cancel", {tagNumber: "7", expectedSequence: 1})), "item-not-found");
    assert.equal(await codeOf(manage("ledger-deposit", {participantId: "p9", items: [{tagNumber: "8", itemTypeId: type}], depositedAt: new Date(clock - 1000).toISOString()})), "participant-unavailable");
    assert.equal(await codeOf(deposit(["7"])), "ok");
    assert.deepEqual((await call("board", "u-staff", {eventId: "ev_1"})).items.map((i) => i.participantName), ["架空 p1"]);
    assert.equal((await item("7", "ev_2")).status, "stored");
  });

  test("預かり: QRで参加者を特定し、複数品を1回で登録する。無効・改ざんQRは拒否。氏名・メールは複製しない。日時・担当・履歴が残る", async () => {
    const seen = await call("lookup", "u-staff", {eventId: "ev_1", participantId: "p1", publicId: pub(1)});
    assert.deepEqual([seen.participant.name, seen.canDeposit, seen.items, seen.participant.programs], ["架空 p1", true, [], [{programId: "part-1", name: "第1部", checkedIn: false}]]);
    assert.equal(JSON.stringify(seen).includes("example.invalid"), false, "メールアドレスは返さない");
    const start = Date.now();
    const result = await deposit(["１", "２"]);
    assert.deepEqual([result.replay, result.storedCount, result.capacity, result.items.map((i) => i.tagNumber)], [false, 2, 60, ["001", "002"]]);
    const data = await item("2");
    assert.deepEqual([data.participantId, data.programId, data.status, data.itemTypeName, data.depositSource, data.createdBy], ["p1", "part-1", "stored", "ベビーカー", "normal", "u-staff"]);
    assert.ok(Math.abs(data.depositedAt.toMillis() - start) < 60000, "日時はサーバー時刻");
    assert.equal(JSON.stringify(data).includes("架空"), false);
    const log = (await db.collection("cloakItems").doc("ev_1_2").collection("history").get()).docs.map((d) => d.data());
    assert.deepEqual(log.map((h) => [h.action, h.sequence, h.changedBy, h.verification, h.before, h.after.status, h.after.participantId]), [["deposit", 1, "u-staff", "qr+tag-manual", null, "stored", "p1"]]);
    for (const publicId of [pub(2), "pub_short", ""]) assert.notEqual(await codeOf(deposit(["9"], {publicId})), "ok", publicId);
    assert.equal(await codeOf(deposit(["9"], {person: "p404"})), "participant-unavailable");
    assert.equal(await codeOf(deposit(["9", "09"])), "duplicate-tag-in-request");
    for (const tags of [[], ["a_b"], Array.from({length: 11}, (_, i) => String(i))]) assert.equal((await deposit(tags).catch((e) => e)).code, "invalid-argument");
    assert.equal(await codeOf(deposit(["9"], {items: [{tagNumber: "9", itemTypeId: "type-unknown"}]})), "item-type-unavailable");
    assert.equal(await stored(), 2);
  });

  test("公演: 両方に参加する人は公演の選択が必須。片方だけの人は自動で決まる", async () => {
    assert.equal(await codeOf(deposit(["1"], {person: "p3"})), "program-required");
    await deposit(["1"], {person: "p3", programId: "part-2"});
    assert.equal((await item("1")).programId, "part-2");
    assert.equal(await codeOf(deposit(["2"], {programId: "part-2"})), "program-unavailable");
  });

  test("管理番号: 預かり中・返却後・取消後・公演をまたいでも同じイベントで再使用できない。複数品の1つでも重複すれば全部登録しない", async () => {
    await deposit(["001"]);
    assert.equal(await codeOf(deposit(["1"], {person: "p2"})), "tag-in-use");
    await giveBack("1");
    const error = await deposit(["2", "1"], {person: "p2"}).catch((e) => e);
    assert.deepEqual([error.details.code, error.details.tagNumbers], ["tag-in-use", ["001"]]);
    assert.equal(await item("2"), undefined);
    await deposit(["3"]);
    await manage("cancel", {tagNumber: "3", expectedSequence: 1});
    assert.equal(await codeOf(deposit(["3"])), "tag-in-use");
    assert.equal(await stored(), 0);
  });

  test("返却: 半券と預かり品の番号札の一致、QRの一致または本人確認が必須。番号札の不一致・別人・別QR・古い画面・二重返却は拒否する", async () => {
    await deposit(["1", "2"]);
    const base = {eventId: "ev_1", participantId: "p1", expectedSequence: 1};
    const attempt = (extra) => codeOf(call("returnItem", "u-staff", {...base, operationId: op(), ...extra}));
    const both = {stubTag: scanned("1", "stub"), itemTag: scanned("1")};
    assert.equal(await attempt({publicId: pub(1), itemTag: scanned("1")}), "stub-tag-required", "半券がなければ返却できない");
    assert.equal(await attempt({publicId: pub(1), stubTag: scanned("1", "stub")}), "item-tag-required");
    assert.equal(await attempt({publicId: pub(1), stubTag: scanned("1", "stub"), itemTag: scanned("2")}), "tag-mismatch");
    assert.equal(await attempt({publicId: pub(1), stubTag: {tagNumber: "1"}, itemTag: {tagNumber: "2"}}), "tag-mismatch", "手入力でも一致しなければ返却できない");
    assert.equal(await attempt({publicId: pub(1), stubTag: {...scanned("2", "stub"), tagNumber: "1"}, itemTag: scanned("1")}), "tag-invalid", "番号だけ書き換えたQR");
    assert.equal(await attempt({publicId: pub(1), ...both, stubConfirmed: true}), "unknown-key");
    assert.equal(await attempt(both), "identity-confirmation-required");
    assert.equal(await attempt({...both, publicId: pub(2)}), "participant-unavailable");
    assert.equal(await codeOf(giveBack("1", {person: "p2"})), "participant-mismatch");
    assert.equal(await codeOf(giveBack("1", {expectedSequence: 2})), "item-changed");
    assert.deepEqual([await stored(), (await item("1")).historySequence], [2, 1], "拒否した操作では何も変わらない");
    assert.equal(await attempt({...both, identityConfirmed: true}), "ok", "参加者QRなしでも、半券・番号札と本人確認で返却できる");
    assert.equal(await codeOf(giveBack("1")), "already-returned");
    const result = await giveBack("2", {itemTag: {tagNumber: "2"}});
    assert.deepEqual([result.items[0].status, result.storedCount], ["returned", 0]);
    const data = await item("2");
    assert.deepEqual([data.returnSource, data.stubLost, data.updatedBy], ["normal", false, "u-staff"]);
    const verifications = await Promise.all(["1", "2"].map(async (k) => (await db.collection("cloakItems").doc(`ev_1_${k}`).collection("history").get()).docs.map((d) => d.data()).find((h) => h.action === "return").verification));
    assert.deepEqual(verifications, ["identity+stub-qr+item-qr", "qr+stub-qr+item-manual"]);
    assert.equal(await codeOf(giveBack("99")), "item-not-found");
  });

  test("番号札の発行: 範囲で一括発行でき、追加・再印刷でも既存の番号とQRは変わらない。保管上限とは別。秘密値は返さない", async () => {
    const first = await call("getTags", "u-manager", {eventId: "ev_1", from: 1, to: 9999});
    assert.deepEqual([first.eventName, first.tagRanges, first.tags.length, first.tags[0].tagNumber, first.tags[99].tagNumber], ["架空イベント", [{from: 1, to: 100}], 100, "001", "100"]);
    assert.equal(new Set(first.tags.flatMap((t) => [t.itemUrl, t.stubUrl])).size, 200, "取付用と控えを合わせて、すべて違うQR");
    assert.equal(/架空|invalid@|@/.test(first.tags.flatMap((t) => [t.itemUrl, t.stubUrl]).join()), false);
    await deposit(["1"]);
    const more = await issue(90, 1200);
    assert.deepEqual([more.tagRanges, more.tags.length, more.tags.at(-1).tagNumber], [[{from: 1, to: 1200}], 1111, "1200"]);
    const again = await call("getTags", "u-manager", {eventId: "ev_1", from: 1, to: 100});
    assert.deepEqual(again.tags, first.tags, "使用済みの番号を含めて、再印刷しても同じ");
    await enable({capacity: 5});
    assert.deepEqual((await settings()).tagRanges, [{from: 1, to: 1200}], "設定を保存しても、発行済みの範囲は変わらない");
    assert.deepEqual((await call("getTags", "u-manager", {eventId: "ev_1", from: 1, to: 1})).tags, first.tags.slice(0, 1));
    for (const [from, to] of [[0, 1], [2, 1], [1, 10000], ["1", 2], [1.5, 2], [1, undefined]]) assert.equal(await codeOf(call("issueTags", "u-manager", {eventId: "ev_1", from, to})), "invalid-tag-range", `${from}-${to}`);
    assert.equal(await codeOf(call("issueTags", "u-other", {eventId: "ev_2", from: 1, to: 2})), "settings-required");
    const {tagSecret} = (await db.collection("cloakSettings").doc("ev_1").get()).data();
    assert.equal(Buffer.from(tagSecret, "base64").length, 32);
    for (const result of [again, await settings(), await call("board", "u-manager", {eventId: "ev_1"}), await call("history", "u-manager", {eventId: "ev_1"}), await call("lookup", "u-staff", {eventId: "ev_1", tagNumber: "1"})]) {
      assert.equal(JSON.stringify(result).includes(tagSecret), false);
    }
    // 同時に発行しても、どちらの範囲も残り、QRは1種類に決まる
    await db.collection("cloakSettings").doc("ev_1").update({tagRanges: env.FieldValue.delete(), tagSecret: env.FieldValue.delete()});
    const [a, b] = await Promise.all([issue(1, 10), issue(5, 20)]);
    assert.deepEqual(a.tags[4], b.tags[0]);
    assert.deepEqual((await settings()).tagRanges, [{from: 1, to: 20}]);
  });

  test("番号札の検証: 別イベント・改ざん・未発行の番号札は、預かり前の確認・預かり・返却のすべてで拒否する", async () => {
    await enable({eventId: "ev_2", uid: "u-other"});
    await issue(1, 100, {uid: "u-other", eventId: "ev_2"});
    const foreign = scanned("5", "item", "ev_2");
    assert.notEqual(foreign.tagCode, scanned("5").tagCode, "同じ番号でもイベントごとに違うQR");
    const bad = [[foreign, "tag-invalid"], [{...scanned("5"), tagNumber: "6"}, "tag-invalid"], [{tagNumber: "5", tagCode: "x"}, "tag-invalid"], [{tagNumber: "5", tagCode: ""}, "tag-invalid"],
      [{tagNumber: "101"}, "tag-not-issued"], [{tagNumber: "A-1"}, "tag-not-issued"], [{...scanned("5"), tagNumber: "101"}, "tag-invalid"]];
    for (const [tag, code] of bad) {
      assert.equal(await codeOf(call("lookup", "u-staff", {eventId: "ev_1", ...tag, forDeposit: true})), code);
      assert.equal(await codeOf(call("lookup", "u-staff", {eventId: "ev_1", ...tag})), code);
      assert.equal(await codeOf(deposit([], {items: [{...tag, itemTypeId: type}]})), code);
    }
    assert.equal((await db.collection("cloakItems").get()).size, 0);
    const check = (tag) => call("lookup", "u-staff", {eventId: "ev_1", ...scanned(tag), forDeposit: true});
    assert.deepEqual(await check("5"), {tagNumber: "005", items: [], canDeposit: true, storedCount: 0, capacity: 60});
    await deposit(["5"]);
    assert.equal(await codeOf(check("5")), "tag-in-use", "使用中の番号札は、預かる前に分かる");
    assert.equal(await codeOf(giveBack("5", {stubTag: scanned("5", "stub", "ev_2")})), "tag-invalid");
    assert.equal(await codeOf(giveBack("5", {itemTag: foreign})), "tag-invalid");
    assert.equal((await call("lookup", "u-staff", {eventId: "ev_1", ...scanned("5", "stub")})).items[0].status, "stored");
    assert.equal((await item("5")).status, "stored");
    const log = (await db.collection("cloakItems").doc("ev_1_5").collection("history").get()).docs[0].data();
    assert.equal(log.verification, "qr+tag-qr");
  });

  test("用途の検証: 同じ札の2回読み・取付用と控えの逆読み・違う番号の組では、預かりも返却も成立しない", async () => {
    const [item1, stub1, item2, stub2] = [scanned("1"), scanned("1", "stub"), scanned("2"), scanned("2", "stub")];
    const lookup = (tag, extra = {}) => codeOf(call("lookup", "u-staff", {eventId: "ev_1", ...tag, ...extra}));
    assert.equal(await lookup(stub1, {forDeposit: true}), "tag-wrong-use", "控えでは預かれない");
    assert.equal(await codeOf(deposit([], {items: [{...stub1, itemTypeId: type}]})), "tag-wrong-use");
    assert.equal((await db.collection("cloakItems").get()).size, 0);
    await deposit(["1", "2"]);
    assert.equal(await lookup(item1), "tag-wrong-use", "返却の最初は控えだけ");
    assert.equal(await lookup(stub1), "ok");
    const attempt = (stubTag, itemTag) => codeOf(giveBack("1", {stubTag, itemTag}));
    assert.equal(await attempt(stub1, stub1), "tag-wrong-use", "控えの2回読み");
    assert.equal(await attempt(item1, item1), "tag-wrong-use", "取付用の2回読み");
    assert.equal(await attempt(item1, stub1), "tag-wrong-use", "逆に読んだ場合");
    assert.equal(await attempt({tagNumber: "1"}, stub1), "tag-wrong-use", "片方を手入力しても、控えを取付用としては使えない");
    assert.equal(await attempt(stub1, item2), "tag-mismatch");
    assert.equal(await attempt(stub2, item1), "tag-mismatch");
    assert.deepEqual([await stored(), (await item("1")).historySequence], [2, 1], "拒否した操作では何も変わらない");
    assert.equal(await attempt(stub1, item1), "ok", "同じ番号の控えと取付用がそろったときだけ返却できる");
    assert.equal((await item("1")).status, "returned");
    assert.equal(await attempt(stub1, item1), "already-returned");
  });

  test("番号の再使用: 取消済みで返却の記録がない番号だけを、イベント管理者が未使用の確認と理由つきで再使用可能にできる", async () => {
    await deposit(["1"]);
    const release = (tagNumber, expectedSequence, extra = {}, uid) => manage("release", {tagNumber, expectedSequence, unusedConfirmed: true, ...extra}, uid);
    assert.equal(await codeOf(release("1", 1)), "not-cancelled");
    await manage("cancel", {tagNumber: "1", expectedSequence: 1});
    assert.equal(await codeOf(release("1", 2, {}, "u-staff")), "permission-denied");
    assert.equal(await codeOf(release("1", 2, {unusedConfirmed: false})), "unused-confirmation-required");
    assert.equal(await codeOf(release("1", 2, {reason: ""})), "reason-required");
    assert.equal(await codeOf(release("1", 1)), "item-changed");
    assert.equal(await codeOf(deposit(["1"], {person: "p2"})), "tag-in-use");
    const id = op();
    await release("1", 2, {operationId: id});
    assert.equal((await release("1", 2, {operationId: id})).replay, true);
    assert.equal(await codeOf(release("1", 3)), "already-released");
    assert.equal(await codeOf(giveBack("1", {expectedSequence: 3})), "already-cancelled");
    assert.deepEqual((await call("board", "u-staff", {eventId: "ev_1"})).counts, {stored: 0, returned: 0, cancelled: 1, total: 0});
    // 同時に使っても1件だけ
    const reuse = await Promise.all(["p2", "p3"].map((person) => codeOf(deposit(["1"], {person, ...(person === "p3" ? {programId: "part-1"} : {})}))));
    assert.deepEqual(reuse.sort(), ["ok", "tag-in-use"]);
    let s = await settings();
    assert.deepEqual([s.storedCount, s.cancelledCount, await actualStored()], [1, 0, 1]);
    const reused = await item("1");
    await giveBack("1", {person: reused.participantId, expectedSequence: reused.historySequence});
    await manage("undo-return", {tagNumber: "1", expectedSequence: reused.historySequence + 1});
    await manage("cancel", {tagNumber: "1", expectedSequence: reused.historySequence + 2});
    assert.equal(await codeOf(release("1", reused.historySequence + 3)), "tag-was-used", "一度でも返却した番号は、取消しても再使用できない");
    // 番号の訂正で取り消した元の番号も、確認のうえ再使用でき、訂正先にもできる
    await deposit(["2"]);
    await manage("correct", {tagNumber: "2", expectedSequence: 1, changes: {tagNumber: "3"}});
    await release("2", 2);
    await manage("correct", {tagNumber: "3", expectedSequence: 1, changes: {tagNumber: "2"}});
    const back = await item("2");
    assert.deepEqual([back.status, back.replacedBy, back.replaces, back.historySequence], ["stored", null, "003", 4]);
    s = await settings();
    assert.deepEqual([s.storedCount, s.returnedCount, s.cancelledCount], [1, 0, 2]);
    await manage("ledger-deposit", {participantId: "p1", items: [{tagNumber: "9", itemTypeId: type}], depositedAt: new Date(clock - 2000).toISOString(), returnedAt: new Date(clock - 1000).toISOString()});
    await manage("cancel", {tagNumber: "9", expectedSequence: 1});
    assert.equal(await codeOf(release("9", 2)), "tag-was-used", "紙台帳で返却まで登録した番号も再使用できない");
    const {entries} = await call("history", "u-manager", {eventId: "ev_1", tagNumber: "1"});
    assert.deepEqual(entries.slice(0, 4).map((e) => [e.action, e.after.status]), [["deposit", "stored"], ["cancel", "cancelled"], ["release", "released"], ["deposit", "stored"]]);
  });

  test("再送: 同じ操作IDの再送は書き込まずに同じ結果を返す(預かり・返却・管理者操作)。同じIDで内容が違えば拒否", async () => {
    const operationId = op();
    await deposit(["1"], {operationId});
    const again = await deposit(["1"], {operationId});
    assert.deepEqual([again.replay, again.storedCount, again.items[0].status], [true, 1, "stored"]);
    assert.equal(await codeOf(deposit(["1"], {operationId, person: "p2"})), "operation-conflict");
    const back = op();
    await giveBack("1", {operationId: back});
    assert.equal((await giveBack("1", {operationId: back})).replay, true);
    assert.equal((await deposit(["1"], {operationId})).items[0].status, "returned", "遅れて届いた預かりの再送で、返却済みは戻らない");
    const undo = op();
    await manage("undo-return", {operationId: undo, tagNumber: "1", expectedSequence: 2});
    assert.equal((await manage("undo-return", {operationId: undo, tagNumber: "1", expectedSequence: 2})).replay, true);
    assert.equal(await stored(), 1);
    assert.equal((await item("1")).historySequence, 3);
    // 登録の直後に参加資格が取り消されていても、結果の確認(再送)はできる
    await db.collection("programAttendances").doc("p1_part-1").update({entitlementStatus: "revoked"});
    assert.equal((await deposit(["1"], {operationId})).replay, true);
    // 同じ操作が同時に2回届いても1回だけ
    const twin = op();
    const both = await Promise.all([1, 2].map(() => deposit(["5"], {operationId: twin, person: "p2"})));
    assert.deepEqual(both.map((r) => r.replay).sort(), [false, true]);
    assert.equal(await stored(), 2);
  });

  test("保管上限: 到達で停止し、返却・取消・上限の変更で再開する。公演をまたぐ未返却品も数える。複数品が入りきらなければ全部止める", async () => {
    await enable({capacity: 2});
    await deposit(["1"]);
    await deposit(["2"], {person: "p2"});
    const full = await deposit(["3"], {person: "p2"}).catch((e) => e);
    assert.deepEqual([full.details.code, full.details.capacity, full.details.storedCount], ["capacity-reached", 2, 2]);
    await giveBack("1");
    assert.equal(await codeOf(deposit(["3", "4"], {person: "p2"})), "capacity-reached");
    await deposit(["3"], {person: "p2"});
    await manage("cancel", {tagNumber: "3", expectedSequence: 1});
    await deposit(["4"], {person: "p2"});
    await enable({capacity: 1});
    assert.equal(await codeOf(deposit(["5"])), "capacity-reached", "保管数より小さい上限にもでき、減るまで止まる");
    await enable({capacity: 3});
    assert.equal(await codeOf(deposit(["5"])), "ok");
    assert.deepEqual([await stored(), await actualStored()], [3, 3]);
  });

  for (const serializeLocally of [true, false]) test(`同時操作(${serializeLocally ? "1台のサーバー" : "別々のサーバーに分かれた場合"}): 多数の端末が同時に登録しても上限を超えない。同じ番号は1件だけ。同じ品の同時返却も1回だけ`, async () => {
    api = createCloakApi({getDb: () => db, serverTimestamp: () => env.FieldValue.serverTimestamp(), logger: silent, serializeLocally, getAppBaseUrl: () => APP});
    await enable({capacity: 5});
    const outcomes = await Promise.all(Array.from({length: 12}, (_, i) => codeOf(deposit([String(i + 1)], {person: i % 2 ? "p2" : "p1", uid: i % 3 ? "u-staff" : "u-staff2"}))));
    assert.deepEqual([outcomes.filter((c) => c === "ok").length, outcomes.filter((c) => c === "capacity-reached").length], [5, 7]);
    assert.deepEqual([await stored(), await actualStored()], [5, 5]);
    await enable({capacity: 60});
    const same = await Promise.all(Array.from({length: 6}, (_, i) => codeOf(deposit(["77"], {person: i % 2 ? "p2" : "p1"}))));
    assert.deepEqual(same.sort(), ["ok", ...Array(5).fill("tag-in-use")]);
    const owner = (await item("77")).participantId;
    const backs = await Promise.all(Array.from({length: 6}, () => codeOf(giveBack("77", {person: owner}))));
    assert.deepEqual(backs.sort(), [...Array(5).fill("already-returned"), "ok"]);
    assert.deepEqual([await stored(), await actualStored()], [5, 5]);
  });

  test("参加資格の取消後: 新しい預かりはできないが、預かり済みの品はQRでも番号でも表示・返却できる。参加者の記録が無くなっても返却できる", async () => {
    await deposit(["1", "2", "3"]);
    await db.collection("programAttendances").doc("p1_part-1").update({entitlementStatus: "revoked"});
    const seen = await call("lookup", "u-staff", {eventId: "ev_1", participantId: "p1", publicId: pub(1)});
    assert.deepEqual([seen.canDeposit, seen.items.length, seen.participant.programs], [false, 3, []]);
    assert.equal(await codeOf(deposit(["4"])), "no-active-qualification");
    await giveBack("1");
    await db.collection("participants").doc("p1").update({status: "cancelled"});
    assert.equal((await call("lookup", "u-staff", {eventId: "ev_1", participantId: "p1", publicId: pub(1)})).items.length, 3);
    await giveBack("2");
    await db.collection("participants").doc("p1").delete();
    const byTag = await call("lookup", "u-staff", {eventId: "ev_1", tagNumber: "3"});
    assert.deepEqual([byTag.participant, byTag.canDeposit, byTag.tagNumber], [undefined, false, "003"]);
    assert.equal((await call("board", "u-staff", {eventId: "ev_1"})).items.length, 3);
    await giveBack("3", {publicId: undefined, identityConfirmed: true});
    assert.equal(await stored(), 0);
  });

  test("半券紛失: イベント管理者だけが、本人確認と理由つきで返却でき、紛失として記録される", async () => {
    await deposit(["1"]);
    const lost = {tagNumber: "1", expectedSequence: 1, identityConfirmed: true};
    assert.equal(await codeOf(manage("return-stub-lost", lost, "u-staff")), "permission-denied");
    assert.equal(await codeOf(manage("return-stub-lost", {...lost, identityConfirmed: false})), "identity-confirmation-required");
    assert.equal(await codeOf(manage("return-stub-lost", {...lost, reason: " "})), "reason-required");
    await manage("return-stub-lost", {...lost, reason: "半券紛失。本人確認済み"});
    assert.deepEqual([(await item("1")).status, (await item("1")).stubLost, await stored()], ["returned", true, 0]);
    const {entries} = await call("history", "u-manager", {eventId: "ev_1", tagNumber: "1"});
    assert.deepEqual(entries.map((e) => [e.action, e.reason, e.actor]), [["deposit", null, "u-staff@example.invalid"], ["return-stub-lost", "半券紛失。本人確認済み", "u-manager@example.invalid"]]);
    assert.equal(JSON.stringify(entries).includes('"u-manager"'), false, "uidは返さない");
  });

  test("取消・訂正: 理由が必須で、変更前後が履歴に残る。番号の訂正は元の番号も再使用させない。返却の取消で保管中に戻る", async () => {
    await deposit(["1"]);
    const coat = (await settings()).itemTypes[1].itemTypeId;
    const correct = (tagNumber, expectedSequence, changes, extra = {}) => manage("correct", {tagNumber, expectedSequence, changes, ...extra});
    assert.equal(await codeOf(correct("1", 1, {participantId: "p2"}, {reason: ""})), "reason-required");
    assert.equal(await codeOf(correct("1", 1, {itemTypeId: type})), "no-change");
    assert.equal(await codeOf(correct("1", 1, {status: "returned"})), "invalid-changes");
    assert.equal(await codeOf(correct("1", 1, {participantId: "p9"})), "participant-unavailable");
    assert.equal(await codeOf(correct("1", 1, {depositedAt: new Date(clock - 1000).toISOString()})), "official-time");
    await correct("1", 1, {participantId: "p2", itemTypeId: coat});
    assert.deepEqual([(await item("1")).participantId, (await item("1")).programId, (await item("1")).itemTypeName], ["p2", "part-2", "コート"]);
    assert.equal(await codeOf(correct("1", 1, {participantId: "p1"})), "item-changed", "古い画面からの訂正は拒否");
    await deposit(["2"]);
    assert.equal(await codeOf(correct("1", 2, {tagNumber: "2"})), "tag-in-use");
    await correct("1", 2, {tagNumber: "12"});
    assert.deepEqual([(await item("1")).status, (await item("1")).replacedBy, (await item("12")).status, (await item("12")).participantId, (await item("12")).historySequence], ["cancelled", "012", "stored", "p2", 1]);
    assert.equal(await stored(), 2);
    assert.equal(await codeOf(deposit(["1"])), "tag-in-use");
    await giveBack("12", {person: "p2"});
    assert.equal(await codeOf(correct("12", 2, {tagNumber: "13"})), "already-returned");
    await manage("undo-return", {tagNumber: "12", expectedSequence: 2});
    assert.deepEqual([(await item("12")).status, (await item("12")).returnedAt, await stored()], ["stored", null, 2]);
    await giveBack("12", {person: "p2", expectedSequence: 3});
    await manage("cancel", {tagNumber: "12", expectedSequence: 4});
    assert.equal(await codeOf(manage("cancel", {tagNumber: "12", expectedSequence: 5})), "already-cancelled");
    assert.deepEqual([await stored(), await actualStored()], [1, 1]);
    const {entries} = await call("history", "u-manager", {eventId: "ev_1", tagNumber: "1"});
    assert.deepEqual(entries.map((e) => [e.action, e.before && e.before.participantId, e.after.participantId]), [["deposit", null, "p1"], ["correct", "p1", "p2"], ["correct", "p2", "p2"]]);
  });

  test("紙台帳: 実際の日時・入力日時・入力者・理由を記録する。上限超過は警告の確認後だけ登録でき、番号の重複は拒否する", async () => {
    await enable({capacity: 1});
    await deposit(["1"]);
    const depositedAt = new Date(clock - 3 * 3600 * 1000).toISOString();
    const returnedAt = new Date(clock - 3600 * 1000).toISOString();
    const ledger = (tag, extra = {}, uid) => manage("ledger-deposit", {participantId: "p1", items: [{tagNumber: tag, itemTypeId: type}], depositedAt, ...extra}, uid);
    assert.equal(await codeOf(ledger("2", {}, "u-staff")), "permission-denied");
    const warn = await ledger("2").catch((e) => e);
    assert.deepEqual([warn.details.code, warn.details.storedCount, warn.details.capacity], ["over-capacity-confirmation", 1, 1]);
    assert.equal(await item("2"), undefined);
    await ledger("2", {overCapacityConfirmed: true});
    const data = await item("2");
    assert.deepEqual([data.depositSource, data.depositedAt.toDate().toISOString(), data.createdBy], ["ledger", depositedAt, "u-manager"]);
    assert.ok(data.depositRecordedAt.toMillis() > data.depositedAt.toMillis());
    assert.equal(await stored(), 2);
    assert.equal(await codeOf(deposit(["3"])), "capacity-reached", "通常の預かりは止まったまま");
    assert.equal(await codeOf(ledger("1", {overCapacityConfirmed: true})), "tag-in-use");
    assert.equal(await codeOf(ledger("4", {depositedAt: new Date(clock + 3600 * 1000).toISOString()})), "future-time");
    assert.equal(await codeOf(ledger("4", {depositedAt: "2027-02-14 10:00"})), "invalid-deposited-at");
    assert.equal(await codeOf(ledger("4", {depositedAt: returnedAt, returnedAt: depositedAt})), "invalid-time-order");
    // 紙で返却まで終わっている品は、上限に関係なく返却済みとして登録する
    await ledger("4", {returnedAt});
    assert.deepEqual([(await item("4")).status, await stored()], ["returned", 2]);
    assert.equal(await codeOf(manage("ledger-return", {tagNumber: "2", expectedSequence: 1, returnedAt: new Date(clock - 5 * 3600 * 1000).toISOString()})), "invalid-time-order");
    await manage("ledger-return", {tagNumber: "2", expectedSequence: 1, returnedAt});
    assert.deepEqual([(await item("2")).returnSource, (await item("2")).returnedAt.toDate().toISOString(), await stored()], ["ledger", returnedAt, 1]);
    const fixed = new Date(clock - 2 * 3600 * 1000).toISOString();
    await manage("correct", {tagNumber: "2", expectedSequence: 2, changes: {depositedAt: fixed}});
    assert.equal((await item("2")).depositedAt.toDate().toISOString(), fixed);
    // 後から参加資格を取り消された参加者の分も、実際に預かった記録として登録できる
    await db.collection("programAttendances").doc("p1_part-1").update({entitlementStatus: "revoked"});
    await ledger("5", {overCapacityConfirmed: true});
    const {entries} = await call("history", "u-manager", {eventId: "ev_1", tagNumber: "2"});
    assert.deepEqual(entries.map((e) => [e.action, e.source, e.overCapacity, e.occurredAt]).slice(0, 2), [["ledger-deposit", "ledger", true, depositedAt], ["ledger-return", "ledger", false, returnedAt]]);
    assert.ok(entries.every((e) => e.reason === "テストの理由" && e.changedAt));
  });

  test("一覧: 保管数・返却済み・総数が実際の件数と一致する。メールアドレスは、イベント管理者に保管中の品だけ見せる", async () => {
    await deposit(["1"]); await deposit(["2"], {person: "p2"}); await deposit(["3"], {person: "p3", programId: "part-1"});
    await giveBack("2", {person: "p2"});
    await manage("cancel", {tagNumber: "3", expectedSequence: 1});
    const staff = await call("board", "u-staff", {eventId: "ev_1"});
    assert.deepEqual(staff.counts, {stored: 1, returned: 1, cancelled: 1, total: 2});
    const s = await settings();
    assert.deepEqual([s.storedCount, s.returnedCount, s.cancelledCount], [1, 1, 1], "設定文書の件数も実際と一致する");
    assert.equal(JSON.stringify(staff).includes("example.invalid"), false);
    const manager = await call("board", "u-manager", {eventId: "ev_1"});
    assert.deepEqual(manager.items.map((i) => [i.tagNumber, i.participantName, i.sourceReference, i.email]), [["001", "架空 p1", "Rp1", "p1@example.invalid"], ["002", "架空 p2", "Rp2", undefined], ["003", "架空 p3", "Rp3", undefined]]);
    const before = (await settings()).activity;
    await deposit(["9"]);
    assert.equal((await settings()).activity, before + 1, "更新の検知に使う番号が増える");
    assert.equal((await call("history", "u-manager", {eventId: "ev_1"})).entries.length, 6);
  });

  test("既存データ: クロークの全操作の前後で、参加者・受付・イベント・メールの記録が1件も変わらない。集計にも影響しない", async () => {
    const report = createAttendanceReportApi({getDb: () => db, logger: silent});
    const totals = async () => { const r = await report.getReport({identity: {uid: "u-manager"}, data: {eventId: "ev_1"}}); return JSON.stringify([r.participants, aggregateMonitor(r, {testParticipantIds: r.testParticipantIds}).total]); };
    const [snapshot, summary] = [await others(), await totals()];
    await enable({capacity: 1});
    await issue(1, 200);
    await deposit(["1"]);
    await call("lookup", "u-staff", {eventId: "ev_1", participantId: "p1", publicId: pub(1)});
    await call("board", "u-manager", {eventId: "ev_1"});
    await manage("correct", {tagNumber: "1", expectedSequence: 1, changes: {participantId: "p2"}});
    await giveBack("1", {person: "p2", expectedSequence: 2});
    await manage("undo-return", {tagNumber: "1", expectedSequence: 3});
    await manage("return-stub-lost", {tagNumber: "1", expectedSequence: 4, identityConfirmed: true});
    await manage("cancel", {tagNumber: "1", expectedSequence: 5});
    await deposit(["3"]);
    await manage("cancel", {tagNumber: "3", expectedSequence: 1});
    await manage("release", {tagNumber: "3", expectedSequence: 2, unusedConfirmed: true});
    await manage("ledger-deposit", {participantId: "p1", items: [{tagNumber: "2", itemTypeId: type}], depositedAt: new Date(clock - 1000).toISOString()});
    await manage("ledger-return", {tagNumber: "2", expectedSequence: 1, returnedAt: new Date(clock).toISOString()});
    await call("history", "u-manager", {eventId: "ev_1"});
    assert.equal(await others(), snapshot);
    assert.equal(await totals(), summary);
    assert.deepEqual((await db.listCollections()).map((c) => c.id).sort(), ["accessRoles", "cloakItems", "cloakSettings", "eventAssignments", "events", "participants", "programAttendances"]);
  });

  test("入場受付との独立: 同じ参加者の入場受付とクローク操作が同時でも、どちらも成功し互いの記録を変えない", async () => {
    const pass = createPassApi({getDb: () => db, serverTimestamp: () => env.FieldValue.serverTimestamp(), getAppBaseUrl: () => "https://app.invalid", logger: silent});
    const [checkedIn, kept] = await Promise.all([
      pass.checkIn({identity: {uid: "u-staff"}, data: {eventId: "ev_1", participantId: "p1", publicId: pub(1), programId: "part-1", attendedCount: 2}}),
      deposit(["1"]),
    ]);
    assert.deepEqual([checkedIn.alreadyCheckedIn, kept.items[0].status], [false, "stored"]);
    const a = (await db.collection("programAttendances").doc("p1_part-1").get()).data();
    assert.deepEqual([a.checkedIn, a.attendedCount], [true, 2]);
    await giveBack("1");
    assert.deepEqual((await db.collection("programAttendances").doc("p1_part-1").get()).data(), a, "返却しても入場受付は変わらない");
    assert.equal((await call("lookup", "u-staff", {eventId: "ev_1", participantId: "p1", publicId: pub(1)})).participant.programs[0].checkedIn, true);
  });
});
