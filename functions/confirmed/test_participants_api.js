// 社内テスト参加者の指定(改修E・F・G共通)。名簿・実績報告書・主催者モニター・一斉メールの対象から除くための目印。
//
// ■ 保存先: eventTestParticipants/{eventId} の participantIds(配列)。参加者・参加資格・受付記録には書き込まない
//   (既存の参加者データを変えずに、除外の指定だけを持つ)。クライアントからは読めない(Rulesで全拒否)。
// ■ 指定・解除はイベント管理者以上。対象イベントの参加者だけを指定できる。変更の履歴(誰が・いつ・どちらへ)を追記する。

const {ApiError} = require("./api_error");
const {isValidParticipantId} = require("../programs");

const EVENT_ID_PATTERN = /^[A-Za-z0-9_-]{1,128}$/;
const COLLECTION = "eventTestParticipants";
const MAX_TEST_PARTICIPANTS = 200;
const invalid = (code) => new ApiError("invalid-argument", "リクエストが不正です。", {code});

function parse(data, keys) {
  if (data === null || typeof data !== "object" || Array.isArray(data)) throw invalid("not-object");
  if (Object.keys(data).some((key) => !keys.includes(key))) throw invalid("unknown-key");
  if (typeof data.eventId !== "string" || !EVENT_ID_PATTERN.test(data.eventId)) throw invalid("invalid-event-id");
  return data;
}

async function loadTestParticipantIds(db, eventId) {
  const snap = await db.collection(COLLECTION).doc(eventId).get();
  const ids = snap.exists ? snap.data().participantIds : null;
  return Array.isArray(ids) ? ids.filter((id) => typeof id === "string") : [];
}

function createTestParticipantsApi({getDb, serverTimestamp}) {
  async function list({data}) {
    const input = parse(data, ["eventId"]);
    return {participantIds: await loadTestParticipantIds(getDb(), input.eventId)};
  }

  async function set({identity, data}) {
    const input = parse(data, ["eventId", "participantId", "isTest"]);
    if (!isValidParticipantId(input.participantId)) throw invalid("invalid-participant-id");
    if (typeof input.isTest !== "boolean") throw invalid("invalid-is-test");
    const db = getDb();
    const ref = db.collection(COLLECTION).doc(input.eventId);
    const participantRef = db.collection("participants").doc(input.participantId);
    const result = await db.runTransaction(async (tx) => {
      const [snap, participant] = await tx.getAll(ref, participantRef);
      if (!participant.exists || participant.data().eventId !== input.eventId) {
        throw new ApiError("failed-precondition", "このイベントの参加者ではありません。", {code: "participant-not-in-event"});
      }
      const current = snap.exists && Array.isArray(snap.data().participantIds) ? snap.data().participantIds : [];
      const has = current.includes(input.participantId);
      if (has === input.isTest) return {changed: false, participantIds: current};
      const next = input.isTest ? [...current, input.participantId] : current.filter((id) => id !== input.participantId);
      if (next.length > MAX_TEST_PARTICIPANTS) throw invalid("too-many-test-participants");
      const sequence = (snap.exists && Number.isInteger(snap.data().historySequence) ? snap.data().historySequence : 0) + 1;
      tx.set(ref, {eventId: input.eventId, participantIds: next, historySequence: sequence, updatedAt: serverTimestamp(), updatedBy: identity.uid});
      tx.create(ref.collection("history").doc(String(sequence)), {
        participantId: input.participantId, isTest: input.isTest, changedBy: identity.uid, changedAt: serverTimestamp(),
      });
      return {changed: true, participantIds: next};
    });
    return result;
  }

  return {list, set};
}

module.exports = {createTestParticipantsApi, loadTestParticipantIds, COLLECTION, MAX_TEST_PARTICIPANTS};
