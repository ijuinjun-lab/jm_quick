// 主催者向けモニターの集計(改修E)。架空のreportだけで検証する(Firestoreに接続しない)。
const assert = require("node:assert/strict");
const {test} = require("node:test");
const {aggregateMonitor, assertNoPersonalData} = require("../confirmed/monitor_aggregate");

const q = (programId, timeText, plannedCount, checkedIn = false, attendedCount = null, extra = {}) =>
  ({programId, timeText, plannedCount, checkedIn, attendedCount: checkedIn ? attendedCount : null, ...extra});
const person = (id, programs, extra = {}) => ({participantId: id, name: `架空${id}`, kana: "かくう", email: `${id}@example.invalid`, status: "active", batchCommitted: true, programs, ...extra});
const report = (participants) => ({eventId: "ev", programs: [{programId: "cat", name: "ねこ"}, {programId: "dog", name: "いぬ"}, {programId: "talk", name: "トーク"}], participants});

test("申込件数・予定/実来場(延べ)・受付済み/未受付・受付率。取消資格・無効・テスト参加者は除く", () => {
  const r = report([
    person("p1", [q("cat", "10:30-11:10", 2, true, 3), q("talk", "13:00", 2, true, 2)], {hebelResidence: {category: "hebelHaus", label: "x"}}),
    person("p2", [q("dog", "14:10-14:50", 3), q("talk", "13:00", 1, true, null)], {hebelResidence: {category: "none", label: "x"}}),
    person("p3", [q("dog", "14:10-14:50", 2, true, 2, {entitlementStatus: "revoked"})]),
    person("p4", [q("cat", "10:30-11:10", 1)], {status: "cancelled"}),
    person("t1", [q("cat", "10:30-11:10", 5, true, 5)]),
  ]);
  const s = aggregateMonitor(r, {testParticipantIds: ["t1"]});
  assert.deepEqual(s.excluded, {tests: 1, inactive: 1, noQualification: 1});
  assert.equal(s.total.applications, 2);
  assert.equal(s.total.checked, 2, "いずれかの資格が受付済みなら受付済み");
  assert.equal(s.total.unchecked, 0);
  assert.equal(s.total.planned, 2 + 2 + 3 + 1);
  assert.equal(s.total.actual, 3 + 2, "人数未記録は0とせず別に数える");
  assert.equal(s.total.unknownActual, 1);
  assert.equal(s.total.rate, 100);
  assert.deepEqual(s.programs.map((p) => [p.label, p.applications, p.planned, p.actual]), [["ねこ", 1, 2, 3], ["いぬ", 1, 3, 0], ["トーク", 2, 3, 2]]);
  assert.deepEqual(s.slots.map((b) => b.label), ["ねこ ／ 10:30-11:10", "いぬ ／ 14:10-14:50", "トーク ／ 13:00"]);
  const hebel = s.attributes.find((a) => a.key === "hebelResidence");
  assert.deepEqual(hebel.categories.filter((c) => c.applications).map((c) => [c.key, c.planned, c.actual]), [["hebelHaus", 4, 5], ["none", 4, 0]]);
  assert.equal(hebel.categories.length, 6, "件数0の分類も表示する");
  const talk = s.slotAttributes.find((x) => x.slotLabel === "トーク ／ 13:00");
  assert.deepEqual(talk.categories.filter((c) => c.applications).map((c) => [c.key, c.planned]), [["hebelHaus", 2], ["none", 1]]);
  assertNoPersonalData(s, r);
});

test("属性を持つ参加者がいないイベントでは、属性の集計を出さない。母数0の受付率はnull", () => {
  const s = aggregateMonitor(report([person("p1", [q("cat", "", 1)])]));
  assert.deepEqual(s.attributes, []);
  assert.equal(s.slots[0].label, "ねこ ／ 時間指定なし");
  assert.equal(aggregateMonitor(report([])).total.rate, null);
});

test("不正なデータ(重複・人数)は集計を止める。個人情報が出力に混ざれば検出する", () => {
  assert.throws(() => aggregateMonitor(report([person("p1", []), person("p1", [])])), /duplicate-participant/);
  assert.throws(() => aggregateMonitor(report([person("p1", [q("cat", "", -1)])])), /invalid-planned-count/);
  const r = report([person("p1", [q("cat", "", 1)])]);
  assert.throws(() => assertNoPersonalData({leak: "架空p1"}, r), /personal-data/);
});
