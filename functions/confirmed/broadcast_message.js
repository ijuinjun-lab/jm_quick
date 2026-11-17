// Broadcasts use application identity and valid qualifications, not past mail status.
const crypto = require('node:crypto');
const {ApiError} = require('./api_error');
const {collectReminderTargets} = require('./reminder_targets');
const {loadAttendances} = require('./winner_mail_message');
const {buildMailSnapshot, buildProgramItems, mailPrograms} = require('./mail_view_model');
const {renderBroadcastMail} = require('./mail_render');
const {qualification} = require('./application_identity');
const {isValidParticipantId} = require('../programs');
const digest = (v) => crypto.createHash('sha256').update(JSON.stringify(v)).digest('hex');
const fail = (code) => { throw new ApiError('failed-precondition', '内容・宛先一覧を確認し直してください。', {code}); };
const DRAFT_KEYS = ['subject', 'body', 'includeDetails', 'includeQr', 'closingBody', 'excludedParticipantIds'];
const MAX_EXCLUDED = 500;
// Optional keys keep old drafts byte-identical: absent closingBody/exclusions produce the previous snapshot shape.
//   closingBody: 原稿形式(前半本文 → ＜お申込内容＞ → 後半本文)。includeDetails=true が必須。
//   excludedParticipantIds: この送信に限り宛先から外す参加者(社内テスト等)。参加者・資格のデータは変更しない。
function broadcastSnapshot(eventId, event, draft) {
  if (!draft || typeof draft !== 'object' || Array.isArray(draft) || Object.keys(draft).some((k) => !DRAFT_KEYS.includes(k)) ||
      typeof draft.subject !== 'string' || !draft.subject.trim() || draft.subject.length > 150 || /[\r\n\x00-\x1f]/.test(draft.subject) ||
      typeof draft.body !== 'string' || !draft.body.trim() || draft.body.length > 10000 || /[\x00-\x08\x0b\x0c\x0e-\x1f]/.test(draft.body) ||
      typeof draft.includeDetails !== 'boolean' || typeof draft.includeQr !== 'boolean') fail('invalid-broadcast-draft');
  const layout = draft.closingBody !== undefined;
  if (layout && (typeof draft.closingBody !== 'string' || !draft.closingBody.trim() || draft.closingBody.length > 10000 ||
      /[\x00-\x08\x0b\x0c\x0e-\x1f]/.test(draft.closingBody) || draft.includeDetails !== true)) fail('invalid-broadcast-draft');
  const excluded = draft.excludedParticipantIds;
  if (excluded !== undefined && (!Array.isArray(excluded) || excluded.length > MAX_EXCLUDED ||
      excluded.some((id) => !isValidParticipantId(id)) || new Set(excluded).size !== excluded.length)) fail('invalid-broadcast-draft');
  // Closing text is unused in legacy broadcasts; keep legacy template validation unchanged.
  const built = buildMailSnapshot(eventId, {...event, broadcastTemplate: {subject: draft.subject.trim(), introBody: draft.body.trim(), closingBody: layout ? draft.closingBody.trim() : 'unused', version: 1}}, {templateField: 'broadcastTemplate'});
  if (!built.ok) fail('mail-not-ready');
  const broadcastOptions = {includeDetails: draft.includeDetails, includeQr: draft.includeQr,
    ...(layout ? {applicationBlock: true} : {}), ...(excluded && excluded.length ? {excludedParticipantIds: [...excluded].sort()} : {})};
  return {...built.snapshot, template: {...built.snapshot.template, closingBody: layout ? built.snapshot.template.closingBody.trim() : ''}, broadcastOptions};
}
const excludedOf = (snapshot) => snapshot?.broadcastOptions?.excludedParticipantIds || [];
async function collectBroadcastRecipients(db, eventId, event, participantId = null, excluded = []) {
  const eligible = await collectReminderTargets(db, eventId, participantId);
  const recipients = [];
  const skip = new Set(excluded);
  for (const id of eligible.targets.filter((id) => (!participantId || id === participantId) && !skip.has(id))) {
    const p = (await db.collection('participants').doc(id).get()).data();
    const attendances = await loadAttendances(db, id, eventId);
    if (!attendances.length) continue;
    const items = buildProgramItems({programs: mailPrograms(eventId, event), attendances, eventId, participantId: id});
    const safetyFingerprint = digest([id, p.status, p.name, p.email?.trim().toLowerCase(), p.publicId,
      attendances.map(qualification).sort((a, b) => JSON.stringify(a).localeCompare(JSON.stringify(b)))]);
    recipients.push({participantId: id, name: p.name || '', email: p.email || '',
      programs: items.items.map(({programId, name, timeText, plannedCount}) => ({programId, name, timeText, plannedCount})),
      safetyFingerprint, target: true, valid: items.problems.length === 0 && /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(p.email || '')});
  }
  // adminExcludedCount is metadata only; it is not part of the delivery fingerprint (legacy fingerprints stay identical).
  return {recipients, targets: recipients.map((r) => r.participantId), fingerprint: digest(recipients),
    excludedCount: eligible.totalParticipants - recipients.length,
    ...(skip.size ? {adminExcludedCount: eligible.targets.filter((id) => (!participantId || id === participantId) && skip.has(id)).length} : {})};
}
// 社内テストの可能性がある申込(表示のみ。自動では除外しない。判断と除外指定は管理者)。
function testCandidateReasons(participant, batch) {
  const reasons = [];
  const text = `${participant.name || ''} ${participant.kana || ''}`;
  if (/テスト|ﾃｽﾄ|架空|ダミー|社内|test/i.test(text)) reasons.push('氏名にテスト等の語を含む');
  const ref = participant.sourceReference;
  if (typeof ref === 'string' && /test/i.test(ref)) reasons.push('申込番号にTESTを含む');
  if (typeof ref === 'string' && /^(\d)\1{3,}$/.test(ref)) reasons.push('申込番号が同じ数字の連続');
  if (ref === undefined || ref === null || ref === '') reasons.push('申込番号なし');
  if (/テスト|ダミー|架空|test|dummy/i.test(batch?.sourceFileName || '')) reasons.push('取込ファイル名にテスト・ダミー等を含む');
  return reasons;
}
async function composeBroadcastMailFor(args) {
  if (args.snapshot.broadcastJobId && args.db.runTransaction) {
    const {transactionalReader} = require('./reminder_recovery');
    return args.db.runTransaction((tx) => composeBroadcastMailFor({...args, db: transactionalReader(args.db, tx)}));
  }
  const {db, snapshot, participantId, participant, appBaseUrl, generateQrPng} = args;
  if (snapshot.broadcastJobId) {
    const event = (await db.collection('events').doc(snapshot.event.eventId).get()).data();
    const current = await collectBroadcastRecipients(db, snapshot.event.eventId, event, participantId);
    const item = await db.collection('sendJobs').doc(snapshot.broadcastJobId).collection('items').doc(participantId).get();
    const expected = item.data()?.approvedSafetyFingerprint || snapshot.recipientSafetyFingerprints[participantId];
    if (current.recipients[0]?.safetyFingerprint !== expected || !current.recipients[0]?.valid) return {ok: false, problems: ['broadcast-state-changed']};
    // The engine read the address before composing: reject a concurrent change to that copy too.
    if (current.recipients[0].email !== participant.email || current.recipients[0].name !== participant.name) return {ok: false, problems: ['broadcast-state-changed']};
  }
  return renderBroadcastMail({snapshot, participant: {...participant, participantId},
    attendances: await loadAttendances(db, participantId, snapshot.event.eventId), appBaseUrl, generateQrPng});
}
module.exports = {broadcastSnapshot, collectBroadcastRecipients, composeBroadcastMailFor, digest, fail, excludedOf, testCandidateReasons};
