// 主催者向けモニターの集計(改修E)。個人情報を含まない集計値だけを作る純粋関数(Firestoreに依存しない)。
//
// 入力は受付状況一覧・最終実績Excelと同じ buildAttendanceReport の結果(参加資格・時間・受付状態の解釈を共通にする)。
// 2026-11-29 に臨時で公開したモニター(.build/reception-public/src/aggregate.js)の集計定義を、イベントに依存しない形にしたもの:
//   - 対象: status=active・取込確定済み・社内テスト参加者以外で、取り消されていない参加資格を1つ以上持つ申込者
//   - 申込件数: 申込者単位。受付済み件数: いずれかの有効資格が受付済みの申込者。未受付件数 = 申込件数 − 受付済み件数
//   - 予定人数・実来場人数: 有効資格ごとの人数の合計(同伴者を含む、プログラム別の延べ人数)。人数が未記録の受付は件数を別に数える
//   - 受付率: 受付済み件数 ÷ 申込件数(母数0はnull)
//   - 属性: 申込者本人の属性(HEBEL属性など)。同伴者本人の属性ではない
// 出力には氏名・メール・参加者ID・申込番号・自由記述を含めない(ラベルはプログラム名・時間・属性の表示名だけ)。

const {hebelResidenceView} = require("./hebel_residence");

// イベント固有の属性。今は参加者の hebelResidence(取込時に分類済み)に対応する。
// 新しい属性は、ここに {key, label, categoryOf(participantRow)} を追加すれば、全体・プログラム・時間枠の各集計に加わる。
const ATTRIBUTE_DEFINITIONS = Object.freeze([
  Object.freeze({
    key: "hebelResidence",
    label: "HEBEL属性",
    // 分類の並び(件数0の分類も表示する)。missing=属性の欄が無い申込者。
    categories: Object.freeze([
      ["hebelHaus", "ヘーベルハウスにお住まい（メゾンオーナー含む）"],
      ["hebelMaison", "ヘーベルメゾンにお住まい"],
      ["none", "いいえ（居住に該当なし）"],
      ["unset", "未回答（空欄）"],
      ["unknown", "未知の分類"],
      ["missing", "属性未登録"],
    ]),
    categoryOf(row) {
      const view = row.hebelResidence ? row.hebelResidence : null;
      if (!view) return "missing";
      const category = typeof view.category === "string" ? view.category : "unknown";
      return ["hebelHaus", "hebelMaison", "none", "unset"].includes(category) ? category : "unknown";
    },
    // このイベントで使われているか(参加者の誰かが属性を持っていれば集計に出す)
    usedBy: (rows) => rows.some((row) => Boolean(row.hebelResidence)),
  }),
]);

function bucket(label) {
  return {label, applications: 0, checked: 0, unchecked: 0, qualifications: 0, planned: 0, actual: 0, unknownActual: 0, rate: null};
}

function add(b, qualifications) {
  b.applications += 1;
  if (qualifications.some((q) => q.checkedIn)) b.checked += 1; else b.unchecked += 1;
  for (const q of qualifications) {
    if (!Number.isInteger(q.plannedCount) || q.plannedCount < 0) throw new Error("invalid-planned-count");
    b.qualifications += 1;
    b.planned += q.plannedCount;
    if (q.checkedIn) {
      if (q.attendedCount === null || q.attendedCount === undefined) b.unknownActual += 1;
      else if (!Number.isInteger(q.attendedCount) || q.attendedCount < 0) throw new Error("invalid-attended-count");
      else b.actual += q.attendedCount;
    }
  }
  b.rate = b.applications === 0 ? null : Math.round((b.checked / b.applications) * 1000) / 10;
}

/// 集計する。testParticipantIds は社内テスト参加者(集計から除く)。
function aggregateMonitor(report, {testParticipantIds = []} = {}) {
  if (!report || !Array.isArray(report.participants) || !Array.isArray(report.programs)) throw new Error("invalid-report");
  const tests = new Set(testParticipantIds);
  const names = new Map(report.programs.map((p) => [p.programId, p.name]));
  const order = new Map(report.programs.map((p, index) => [p.programId, index]));
  const seen = new Set();
  const targets = [];
  const excluded = {tests: 0, inactive: 0, noQualification: 0};
  for (const row of report.participants) {
    if (!row.participantId || seen.has(row.participantId)) throw new Error("duplicate-participant");
    seen.add(row.participantId);
    if (tests.has(row.participantId)) { excluded.tests += 1; continue; }
    if (row.status !== "active" || row.batchCommitted === false) { excluded.inactive += 1; continue; }
    const qualifications = (row.programs || []).filter((q) => q.entitlementStatus !== "revoked");
    if (qualifications.length === 0) { excluded.noQualification += 1; continue; }
    if (new Set(qualifications.map((q) => q.programId)).size !== qualifications.length) throw new Error("duplicate-qualification");
    targets.push({row, qualifications});
  }

  const attributes = ATTRIBUTE_DEFINITIONS.filter((d) => d.usedBy(targets.map((t) => t.row)));
  const total = bucket("全体");
  const advance = bucket("事前登録者"), walkIn = bucket("当日参加者");
  const programs = new Map();
  const slots = new Map();
  const attributeBuckets = attributes.map((d) => ({key: d.key, label: d.label,
    categories: d.categories.map(([key, label]) => ({key, ...bucket(label)}))}));
  // 時間枠×属性(属性ごとに、各時間枠の分類別の人数)
  const slotAttributes = new Map();

  const programBucket = (id) => {
    if (!programs.has(id)) programs.set(id, {programId: id, ...bucket(names.get(id) || id)});
    return programs.get(id);
  };
  const slotKey = (id, time) => JSON.stringify([order.has(id) ? order.get(id) : 9999, id, time]);
  const slotBucket = (id, time) => {
    const key = slotKey(id, time);
    if (!slots.has(key)) slots.set(key, {programId: id, timeText: time, ...bucket(`${names.get(id) || id} ／ ${time}`)});
    return slots.get(key);
  };

  for (const {row, qualifications} of targets) {
    add(total, qualifications);
    add(row.registrationType === "walkIn" ? walkIn : advance, qualifications);
    attributes.forEach((definition, index) => {
      const category = definition.categoryOf(row);
      add(attributeBuckets[index].categories.find((c) => c.key === category), qualifications);
    });
    for (const q of qualifications) {
      const time = typeof q.timeText === "string" && q.timeText.trim() ? q.timeText.trim() : "時間指定なし";
      add(programBucket(q.programId), [q]);
      const slot = slotBucket(q.programId, time);
      add(slot, [q]);
      attributes.forEach((definition) => {
        const key = `${slotKey(q.programId, time)}|${definition.key}`;
        if (!slotAttributes.has(key)) {
          slotAttributes.set(key, {slotLabel: slot.label, attribute: definition.key,
            categories: definition.categories.map(([k, label]) => ({key: k, ...bucket(label)}))});
        }
        add(slotAttributes.get(key).categories.find((c) => c.key === definition.categoryOf(row)), [q]);
      });
    }
  }
  const byOrder = (a, b) => (order.get(a.programId) ?? 9999) - (order.get(b.programId) ?? 9999) || a.label.localeCompare(b.label, "ja", {numeric: true});
  return {
    total,
    ...(walkIn.applications ? {advance, walkIn} : {}),
    programs: [...programs.values()].sort(byOrder),
    slots: [...slots.entries()].sort(([a], [b]) => a.localeCompare(b, "ja", {numeric: true})).map(([, v]) => v),
    attributes: attributeBuckets,
    slotAttributes: [...slotAttributes.entries()].sort(([a], [b]) => a.localeCompare(b, "ja", {numeric: true})).map(([, v]) => v),
    excluded,
  };
}

// 個人を特定できる値が出力に含まれていないかを確かめる(出力の直前に使う)。
function assertNoPersonalData(summary, report) {
  const text = JSON.stringify(summary);
  for (const row of report.participants || []) {
    for (const value of [row.participantId, row.name, row.kana, row.email]) {
      if (typeof value === "string" && value.length >= 2 && text.includes(value)) throw new Error("personal-data-in-summary");
    }
  }
}

module.exports = {aggregateMonitor, assertNoPersonalData, ATTRIBUTE_DEFINITIONS, hebelResidenceView};
