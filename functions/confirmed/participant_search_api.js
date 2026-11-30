// 参加者検索・正式QR表示(改修B)と、QRなし直接受付の入口(改修C)。
//
//   search  氏名・ふりがな・申込番号・メールアドレスの部分一致で参加者を探す(読み取り専用)。
//   card    選んだ参加者の、最新の参加資格・受付状態と、発行済みの正式QR(当選メールと同じ文字列・同じ画像)を返す(読み取り専用)。
//
// ■ QRは新しく発行しない・無効化しない。QRの文字列は pass_urls.receptionQrPayload(当選メール・Web参加証・受付と同じ正本)、
//   画像は当選メールと同じ generateQrPng で作る。participant・publicId・programAttendances には一切書き込まない。
// ■ 受付・訂正・取消は、このAPIでは行わない。画面は card の participantId・publicId を使って、既存の受付API
//   (pass_api.js の checkIn・correct・cancel。二重受付防止・履歴・参加資格の確認を含む)をそのまま呼ぶ。
// ■ 検索の候補一覧は、同じイベントへの連続した検索のために短時間(SEARCH_CACHE_MS)だけインスタンス内で使い回す
//   (同時に来た検索は1回の読み取りを共有する)。選んだ後の card は毎回最新の正本を読む(受付状態・資格の変更を必ず反映する)。
// ■ 認可は index.js の confirmedEventCallable("eventStaff", ...)(対象イベントの受付スタッフ以上)。受付キー端末(アカウントなし)からは使えない。
// ■ ログに氏名・メール・検索語を出さない。

const {ApiError} = require("./api_error");
const {isConfirmedFlow} = require("../flow");
const {buildAttendanceReport, MAX_REPORT_PARTICIPANTS, MAX_REPORT_ATTENDANCES} = require("./attendance_report_api");
const {receptionQrPayload} = require("./pass_urls");
const {isValidParticipantId} = require("../programs");
const {loadTestParticipantIds} = require("./test_participants_api");

const EVENT_ID_PATTERN = /^[A-Za-z0-9_-]{1,128}$/;
const MAX_QUERY_LENGTH = 100;
const MAX_RESULTS = 50;
const SEARCH_CACHE_MS = 15 * 1000;

const invalid = (code) => new ApiError("invalid-argument", "リクエストが不正です。", {code});

/// 検索用の正規化: 全角/半角(NFKC)・大文字/小文字・カタカナ/ひらがな・空白の違いを吸収する。
function normalizeForSearch(value) {
  return String(value ?? "")
    .normalize("NFKC")
    .toLowerCase()
    .replace(/[ァ-ヶ]/g, (c) => String.fromCharCode(c.charCodeAt(0) - 0x60))
    .replace(/\s+/g, "");
}

function parseInput(data, keys) {
  if (data === null || typeof data !== "object" || Array.isArray(data)) throw invalid("not-object");
  if (Object.keys(data).some((key) => !keys.includes(key))) throw invalid("unknown-key");
  if (typeof data.eventId !== "string" || !EVENT_ID_PATTERN.test(data.eventId)) throw invalid("invalid-event-id");
  return data;
}

function createParticipantSearchApi({getDb, getAppBaseUrl, generateQrPng, passApi, now = () => Date.now()}) {
  const cache = new Map(); // eventId → {at, promise}

  async function loadEventRows(db, eventId) {
    const eventSnap = await db.collection("events").doc(eventId).get();
    const event = eventSnap.exists ? eventSnap.data() : null;
    if (!event || !isConfirmedFlow(event)) throw new ApiError("failed-precondition", "新方式のイベントを確認できませんでした。");
    const [participantSnap, attendanceSnap] = await Promise.all([
      db.collection("participants").where("eventId", "==", eventId).limit(MAX_REPORT_PARTICIPANTS + 1).get(),
      db.collection("programAttendances").where("eventId", "==", eventId).limit(MAX_REPORT_ATTENDANCES + 1).get(),
    ]);
    if (participantSnap.size > MAX_REPORT_PARTICIPANTS || attendanceSnap.size > MAX_REPORT_ATTENDANCES) {
      throw new ApiError("failed-precondition", "参加者が多すぎるため検索できません。", {code: "too-large"});
    }
    const participants = participantSnap.docs.map((doc) => ({id: doc.id, data: doc.data()}));
    const batchIds = [...new Set([...participants.map((p) => p.data.importBatchId), ...attendanceSnap.docs.map((d) => d.data().importBatchId)]
      .filter((id) => typeof id === "string" && id !== ""))];
    const batches = new Map();
    if (batchIds.length > 0) {
      const snaps = await db.getAll(...batchIds.map((id) => db.collection("importBatches").doc(id)));
      snaps.forEach((snap, index) => batches.set(batchIds[index], snap.exists ? snap.data() : null));
    }
    // 受付状況一覧・最終実績Excelと同じ組み立て(資格・時間・受付状態の解釈を一致させる)。
    const report = buildAttendanceReport({eventId, event, participants, batches, attendances: attendanceSnap.docs.map((d) => d.data())});
    const programNames = new Map(report.programs.map((p) => [p.programId, p.name]));
    const testIds = new Set(await loadTestParticipantIds(db, eventId)); // 社内テスト参加者の目印(表示だけ。検索対象からは除かない)
    const sourceRefs = new Map(participants.map(({id, data}) => [id, data.sourceReference == null ? "" : String(data.sourceReference)]));
    // 受付の対象になり得る参加者だけ(有効・取込が確定済み)。有効な資格が無い人(全取消)も、案内のため候補に残す。
    return report.participants
      .filter((row) => row.status === "active" && row.batchCommitted !== false)
      .map((row) => {
        const ref = sourceRefs.get(row.participantId) || "";
        return {
          row: {
            participantId: row.participantId,
            name: row.name,
            kana: row.kana,
            sourceReference: ref,
            email: row.email,
            importSequence: row.importSequence,
            importRow: row.importRow,
            ...(testIds.has(row.participantId) ? {isTestParticipant: true} : {}),
            ...(row.hebelResidence ? {hebelResidence: row.hebelResidence} : {}),
            programs: row.programs
              .filter((p) => p.entitlementStatus !== "revoked")
              .map((p) => ({
                programId: p.programId,
                name: programNames.get(p.programId) || p.programId,
                ...(p.timeText ? {timeText: p.timeText} : {}),
                plannedCount: p.plannedCount,
                checkedIn: p.checkedIn,
                ...(p.checkedIn && Number.isInteger(p.attendedCount) ? {attendedCount: p.attendedCount} : {}),
              })),
          },
          keys: [row.name, row.kana, ref, row.email].map(normalizeForSearch),
        };
      });
  }

  function rowsOf(eventId) {
    const cached = cache.get(eventId);
    if (cached && now() - cached.at < SEARCH_CACHE_MS) return cached.promise;
    const promise = loadEventRows(getDb(), eventId);
    const entry = {at: now(), promise};
    cache.set(eventId, entry);
    promise.catch(() => { if (cache.get(eventId) === entry) cache.delete(eventId); });
    return promise;
  }

  async function search({data}) {
    const input = parseInput(data, ["eventId", "query"]);
    if (typeof input.query !== "string" || input.query.length > MAX_QUERY_LENGTH) throw invalid("invalid-query");
    const query = normalizeForSearch(input.query);
    if (query === "") return {total: 0, results: [], truncated: false};
    const rows = await rowsOf(input.eventId);
    const found = rows.filter((r) => r.keys.some((k) => k.includes(query))).map((r) => r.row);
    const collator = new Intl.Collator("ja");
    found.sort((a, b) => collator.compare(a.kana || a.name, b.kana || b.name) || collator.compare(a.name, b.name) ||
      (a.participantId < b.participantId ? -1 : 1));
    return {total: found.length, results: found.slice(0, MAX_RESULTS), truncated: found.length > MAX_RESULTS};
  }

  async function card({identity, data, request}) {
    const input = parseInput(data, ["eventId", "participantId"]);
    if (!isValidParticipantId(input.participantId)) throw invalid("invalid-participant-id");
    const db = getDb();
    const snap = await db.collection("participants").doc(input.participantId).get();
    const participant = snap.exists ? snap.data() : null;
    if (!participant || participant.eventId !== input.eventId || typeof participant.publicId !== "string") {
      throw new ApiError("failed-precondition", "この参加者は受付できません。", {code: "participant-unavailable"});
    }
    // 受付画面と同じ判定・同じ表示内容(参加資格・時間・予定人数・受付状態・HEBEL属性)。受付できない参加者はここで拒否される。
    const view = await passApi.getReceptionView({identity, request,
      data: {eventId: input.eventId, participantId: input.participantId, publicId: participant.publicId}});
    const ids = {appBaseUrl: getAppBaseUrl(), eventId: input.eventId, participantId: input.participantId, publicId: participant.publicId};
    const qrPayload = receptionQrPayload(ids); // 発行済みのQRと同じ文字列(新しく発行しない)
    const [png, testIds] = await Promise.all([
      generateQrPng(qrPayload), // 当選メールと同じ画像
      loadTestParticipantIds(db, input.eventId),
    ]);
    return {
      ...view,
      participantId: input.participantId,
      publicId: participant.publicId,
      kana: typeof participant.kana === "string" ? participant.kana : "",
      sourceReference: participant.sourceReference == null ? "" : String(participant.sourceReference),
      email: typeof participant.email === "string" ? participant.email : "",
      qrPayload,
      qrPngBase64: Buffer.from(png).toString("base64"),
      isTestParticipant: testIds.includes(input.participantId),
    };
  }

  return {search, card, normalizeForSearch};
}

module.exports = {createParticipantSearchApi, normalizeForSearch, SEARCH_CACHE_MS, MAX_RESULTS};
