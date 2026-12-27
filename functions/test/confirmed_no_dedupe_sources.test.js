// 新方式の取込ロジック(functions/confirmed/)が守るべき方針を、ソースコードの走査で固定する。
//  - 人物単位の重複排除・一意制約・行のskipを実装していない(主催者の全レコードを欠落なく処理する)
//  - 旧参加者ドキュメントの人数フィールドを参照しない(人数の正本はplannedCountのみ)
//  - 純粋関数のみ: Firebase・Firestore・ネットワークに触れない
//  - Phase 3ではcallableとして公開していない(index.jsから読み込まれていない)
// 禁止語はこのファイル自身が走査対象に入らないよう、連結して組み立てている(このファイルはconfirmed/の外にある)。
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const {test} = require("node:test");

const FUNCTIONS_DIR = path.join(__dirname, "..");
const CONFIRMED_DIR = path.join(FUNCTIONS_DIR, "confirmed");

function listFiles(dir) {
  return fs.readdirSync(dir, {withFileTypes: true}).flatMap((entry) => {
    const full = path.join(dir, entry.name);
    return entry.isDirectory() ? listFiles(full) : [full];
  });
}
const files = listFiles(CONFIRMED_DIR).filter((f) => /\.(js|json)$/.test(f));
const rel = (file) => path.relative(FUNCTIONS_DIR, file);

test("走査対象のファイルが存在する(走査が空振りしていない)", () => {
  const names = files.map(rel);
  for (const expected of ["confirmed/import_mapping.js", "confirmed/import_rows.js", "confirmed/import_batch_plan.js",
    "confirmed/test/no_loss.test.js", "confirmed/winner_mail_copy_revision.js"]) {
    assert.ok(names.includes(expected), `${expected} が見つかりません`);
  }
});

test("人物単位の重複排除・一意制約・行のskipの概念をコードに持ち込まない", () => {
  const forbidden = ["participant" + "Keys", "identity" + "Key", "skipped" + "Count", "walkIn" + "Registrations"];
  for (const file of files) {
    const text = fs.readFileSync(file, "utf8");
    for (const token of forbidden) assert.ok(!text.includes(token), `${rel(file)} に ${token} があります`);
  }
});

test("旧参加者ドキュメントの人数フィールドを参照しない(人数の正本はplannedCountのみ)", () => {
  const token = "registered" + "Count";
  for (const file of files) {
    assert.ok(!fs.readFileSync(file, "utf8").includes(token), `${rel(file)} が ${token} を参照しています`);
  }
});

test("純粋関数のみ: Firebase・Firestore・ネットワークを使わない", () => {
  const forbidden = ["firebase-admin", "firebase-functions", "getFirestore", "fetch(", "node:http", "node:https", "node:net",
    "node:dns", "require(\"http", "require('http", "XMLHttpRequest", "child_process"];
  for (const file of files.filter((f) => !f.endsWith(".json"))) {
    const text = fs.readFileSync(file, "utf8");
    for (const token of forbidden) assert.ok(!text.includes(token), `${rel(file)} が ${token} を使っています`);
  }
});

test("取込ロジック(import_*)はまだcallableへ接続していない(index.jsがconfirmed/から読み込むのは、認可つきで公開するAPI(access_role・import_api・winner_mail_api・winner_send_api・pass_api・reminder_api・event_create_api(Phase 11A: 新方式イベントの作成。admin専用)・assignment_api(Phase 2: イベント単位の任命)・invitation_api(Phase 4: 招待)・reception_key_api(受付スタッフ用QRの受付キー)・attendance_report_api(最終実績の読み取り)・event_settings_api(イベント設定。event_manager以上)・participant_search_api(改修B: 参加者検索・正式QR表示。受付スタッフ以上・読み取り専用)・test_participants_api・monitor_api(改修E・F)・broadcast_schedule_api(改修H)・cloak_api(クローク管理)・event_archive_api(アーカイブ。システム管理者専用))だけ)", () => {
  const index = fs.readFileSync(path.join(FUNCTIONS_DIR, "index.js"), "utf8");
  const required = [...index.matchAll(/require\("\.\/confirmed\/([^"]+)"\)/g)].map((m) => m[1]);
  assert.deepEqual(required, ["access_role", "import_api", "event_create_api", "winner_mail_api", "winner_send_api", "pass_api", "reminder_api", "assignment_api", "invitation_api", "reception_key_api",
    "attendance_report_api", "event_settings_api", "import_recovery", "event_archive_api", "test_mail_api", "delivery_confirmation", "broadcast_api", "broadcast_schedule_api", "reminder_recovery", "participant_search_api", "test_participants_api", "monitor_api", "qualification_change_api", "qualification_notice_api", "cloak_api"]);
  assert.doesNotMatch(index, /import_(mapping|rows|batch_plan)/);
});

test("テスト・fixtureに実CSV由来のデータが入っていない(実在の氏名・メールの形跡がない)", () => {
  // fixtureは予約TLD(.invalid: RFC 2606)のみ。本番文案の承認済み公開問い合わせ先だけを個別許可する。
  const emailLike = /[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+/g;
  for (const file of files) {
    const matches = fs.readFileSync(file, "utf8").match(emailLike) || [];
    for (const match of matches) {
      // User-approved public contact in the production preset and its exact-wording test; no exception for fixtures.
      // 通常・繰り上げ文案と正式文案改訂モジュールも、同じ公開問い合わせ先の完全一致だけを許可する。
      const approvedContact = ["confirmed/sippo_mail_preset.js", "confirmed/sippo_waitlist_mail_preset.js",
        "confirmed/winner_mail_copy_revision.js", "confirmed/test/participation_types.test.js"].includes(rel(file)) &&
        match === "sippo-support@info-event-jimukyoku.jp";
      assert.ok(approvedContact || /\.invalid$/i.test(match), `${rel(file)} に想定外のメール形式: ${match}`);
    }
  }
  assert.ok(!files.some((f) => /\.csv$/i.test(f)), "confirmed/ にCSVファイルがあります");
});
