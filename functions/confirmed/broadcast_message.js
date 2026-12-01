// Broadcasts use application identity and valid qualifications, not past mail status.
const crypto = require('node:crypto');
const {ApiError} = require('./api_error');
const {collectReminderTargets} = require('./reminder_targets');
const {loadAttendances} = require('./winner_mail_message');
const {buildMailSnapshot, buildProgramItems, mailPrograms} = require('./mail_view_model');
const {renderBroadcastMail} = require('./mail_render');
const {qualification} = require('./application_identity');
const {isValidParticipantId} = require('../programs');
const {loadTestParticipantIds} = require('./test_participants_api');
const digest = (v) => crypto.createHash('sha256').update(JSON.stringify(v)).digest('hex');
const fail = (code) => { throw new ApiError('failed-precondition', '内容・宛先一覧を確認し直してください。', {code}); };
const DRAFT_KEYS = ['subject', 'body', 'includeDetails', 'includeQr', 'closingBody', 'excludedParticipantIds',
  // 改修G(任意。指定した原稿だけが新しい形になる。指定しない原稿は従来と同じsnapshot・同じ宛先・同じ本文):
  //   audience: 送信対象の絞り込み {kind:'all'|'attended'|'absent', programIds?, slots?:[{programId,timeText}], attributes?:{hebelResidence:[分類]}}
  //   format:   'html'(HTMLとテキストの両方)|'text'(テキストだけ)。新しい原稿では、本文の [文字](URL) がリンクになる
  //   sender:   {senderName?, fromEmail?, replyTo?}(送信元の表示名・認証済みFromアドレス・返信先)
  'audience', 'format', 'sender'];
const AUDIENCE_KINDS = ['all', 'attended', 'absent'];
const HEBEL_CATEGORIES = ['hebelHaus', 'hebelMaison', 'none', 'unset', 'unknown', 'missing'];
const EMAIL = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const isExtended = (draft) => draft.audience !== undefined || draft.format !== undefined || draft.sender !== undefined;
function normalizeAudience(raw) {
  if (raw === undefined) return {kind: 'all'};
  if (!raw || typeof raw !== 'object' || Array.isArray(raw) ||
      Object.keys(raw).some((k) => !['kind', 'programIds', 'slots', 'attributes'].includes(k)) || !AUDIENCE_KINDS.includes(raw.kind)) fail('invalid-broadcast-draft');
  const out = {kind: raw.kind};
  if (raw.programIds !== undefined) {
    if (!Array.isArray(raw.programIds) || !raw.programIds.length || raw.programIds.length > 50 ||
        raw.programIds.some((id) => typeof id !== 'string' || !/^[A-Za-z0-9_-]{1,64}$/.test(id))) fail('invalid-broadcast-draft');
    out.programIds = [...new Set(raw.programIds)].sort();
  }
  if (raw.slots !== undefined) {
    if (!Array.isArray(raw.slots) || !raw.slots.length || raw.slots.length > 200 || raw.slots.some((x) => !x || typeof x !== 'object' ||
        Object.keys(x).some((k) => !['programId', 'timeText'].includes(k)) || typeof x.programId !== 'string' || typeof x.timeText !== 'string' || x.timeText.length > 200)) fail('invalid-broadcast-draft');
    out.slots = raw.slots.map((x) => ({programId: x.programId, timeText: x.timeText})).sort((a, b) => JSON.stringify(a).localeCompare(JSON.stringify(b)));
  }
  if (raw.attributes !== undefined) {
    const a = raw.attributes;
    if (!a || typeof a !== 'object' || Array.isArray(a) || Object.keys(a).some((k) => k !== 'hebelResidence') || !Array.isArray(a.hebelResidence) ||
        !a.hebelResidence.length || a.hebelResidence.some((c) => !HEBEL_CATEGORIES.includes(c))) fail('invalid-broadcast-draft');
    out.attributes = {hebelResidence: [...new Set(a.hebelResidence)].sort()};
  }
  return out;
}
function normalizeSender(raw) {
  if (raw === undefined) return undefined;
  if (!raw || typeof raw !== 'object' || Array.isArray(raw) || Object.keys(raw).some((k) => !['senderName', 'fromEmail', 'replyTo'].includes(k))) fail('invalid-broadcast-draft');
  const out = {};
  if (raw.senderName !== undefined) {
    if (typeof raw.senderName !== 'string' || !raw.senderName.trim() || raw.senderName.length > 100 || /[\r\n\x00-\x1f"<>]/.test(raw.senderName)) fail('invalid-broadcast-sender');
    out.senderName = raw.senderName.trim();
  }
  for (const key of ['fromEmail', 'replyTo']) {
    if (raw[key] === undefined) continue;
    if (typeof raw[key] !== 'string' || raw[key].length > 254 || !EMAIL.test(raw[key].trim())) fail('invalid-broadcast-sender');
    out[key] = raw[key].trim().toLowerCase();
  }
  return Object.keys(out).length ? out : undefined;
}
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
  const extended = isExtended(draft);
  if (extended && draft.format !== undefined && !['html', 'text'].includes(draft.format)) fail('invalid-broadcast-draft');
  // テキストだけのメールにはQR画像を入れられない(Web参加証のURLは本文に入る)
  if (extended && draft.format === 'text' && draft.includeQr) fail('text-format-without-qr');
  const audience = extended ? normalizeAudience(draft.audience) : null;
  const sender = extended ? normalizeSender(draft.sender) : undefined;
  const broadcastOptions = {includeDetails: draft.includeDetails, includeQr: draft.includeQr,
    ...(layout ? {applicationBlock: true} : {}), ...(excluded && excluded.length ? {excludedParticipantIds: [...excluded].sort()} : {}),
    ...(extended ? {audience, format: draft.format || 'html', links: true} : {})};
  return {...built.snapshot, template: {...built.snapshot.template, closingBody: layout ? built.snapshot.template.closingBody.trim() : ''}, broadcastOptions,
    ...(sender ? {sender} : {})};
}
const excludedOf = (snapshot) => snapshot?.broadcastOptions?.excludedParticipantIds || [];
const audienceOf = (snapshot) => snapshot?.broadcastOptions?.audience || null;
// 送信対象の絞り込み(改修G)。attendances は有効な(取り消されていない)参加資格。
//   プログラム・時間枠を指定した場合は、その資格だけを見る(「プログラムAの実来場者」= プログラムAを受付済みの人)。
//   実来場者 = 見る資格のいずれかが受付済み / 未来場者 = 見る資格がどれも未受付。属性は申込者本人の分類。
function matchesAudience(audience, participant, attendances, eventId, event) {
  if (!audience) return true;
  let relevant = attendances;
  if (audience.programIds) relevant = relevant.filter((a) => audience.programIds.includes(a.programId));
  if (audience.slots) {
    const items = buildProgramItems({programs: mailPrograms(eventId, event), attendances: relevant, eventId, participantId: participant.participantId || ''}).items;
    const keep = new Set(items.filter((i) => audience.slots.some((x) => x.programId === i.programId && x.timeText === (i.timeText || ''))).map((i) => i.programId));
    relevant = relevant.filter((a) => keep.has(a.programId));
  }
  if (!relevant.length) return false;
  const checked = relevant.some((a) => a.checkedIn === true);
  if (audience.kind === 'attended' && !checked) return false;
  if (audience.kind === 'absent' && checked) return false;
  if (audience.attributes && audience.attributes.hebelResidence) {
    const raw = participant.hebelResidence;
    const category = !raw ? 'missing' : ['hebelHaus', 'hebelMaison', 'none', 'unset'].includes(raw.category) ? raw.category : 'unknown';
    if (!audience.attributes.hebelResidence.includes(category)) return false;
  }
  return true;
}
async function collectBroadcastRecipients(db, eventId, event, participantId = null, excluded = [], audience = null) {
  const eligible = await collectReminderTargets(db, eventId, participantId);
  const recipients = [];
  const skip = new Set(excluded);
  // 社内テスト参加者(eventTestParticipants)は、宛先に入れない。登録が無いイベントでは何も変わらない(従来の宛先・指紋のまま)。
  const tests = new Set(await loadTestParticipantIds(db, eventId));
  let testExcludedCount = 0;
  let audienceExcludedCount = 0;
  let missingEmailCount = 0;
  for (const id of eligible.targets.filter((id) => (!participantId || id === participantId) && !skip.has(id))) {
    if (tests.has(id)) { testExcludedCount += 1; continue; }
    const p = (await db.collection('participants').doc(id).get()).data();
    const attendances = await loadAttendances(db, id, eventId);
    if (!attendances.length) continue;
    if (!matchesAudience(audience, {...p, participantId: id}, attendances, eventId, event)) { audienceExcludedCount += 1; continue; }
    if (!String(p.email || '').trim()) { missingEmailCount += 1; continue; }
    const items = buildProgramItems({programs: mailPrograms(eventId, event), attendances, eventId, participantId: id});
    const safetyFingerprint = digest([id, p.status, p.name, p.email?.trim().toLowerCase(), p.publicId,
      attendances.map(qualification).sort((a, b) => JSON.stringify(a).localeCompare(JSON.stringify(b)))]);
    recipients.push({participantId: id, name: p.name || '', email: p.email || '',
      programs: items.items.map(({programId, name, timeText, plannedCount}) => ({programId, name, timeText, plannedCount})),
      safetyFingerprint, target: true, valid: items.problems.length === 0 && /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(p.email || '')});
  }
  // adminExcludedCount is metadata only; it is not part of the delivery fingerprint (legacy fingerprints stay identical).
  return {missingEmailCount, recipients, targets: recipients.map((r) => r.participantId), fingerprint: digest(recipients),
    excludedCount: eligible.totalParticipants - recipients.length,
    ...(skip.size ? {adminExcludedCount: eligible.targets.filter((id) => (!participantId || id === participantId) && skip.has(id)).length} : {}),
    ...(testExcludedCount ? {testExcludedCount} : {}), ...(audience ? {audienceExcludedCount} : {})};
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
    // 送信の直前に、絞り込み条件(実来場者だけ等)と社内テスト参加者の指定も確認し直す(合わなくなった人には送らない)
    const current = await collectBroadcastRecipients(db, snapshot.event.eventId, event, participantId, [], audienceOf(snapshot));
    const item = await db.collection('sendJobs').doc(snapshot.broadcastJobId).collection('items').doc(participantId).get();
    const expected = item.data()?.approvedSafetyFingerprint || snapshot.recipientSafetyFingerprints[participantId];
    if (current.recipients[0]?.safetyFingerprint !== expected || !current.recipients[0]?.valid) return {ok: false, problems: ['broadcast-state-changed']};
    // The engine read the address before composing: reject a concurrent change to that copy too.
    if (current.recipients[0].email !== participant.email || current.recipients[0].name !== participant.name) return {ok: false, problems: ['broadcast-state-changed']};
  }
  return renderBroadcastMail({snapshot, participant: {...participant, participantId},
    attendances: await loadAttendances(db, participantId, snapshot.event.eventId), appBaseUrl, generateQrPng});
}
// mail-apiへ渡すメッセージに、一斉メール独自の指定(送信元・形式)を反映する。指定の無い原稿は何も変えない。
function applyBroadcastDelivery(message, snapshot) {
  const out = {...message};
  const sender = snapshot && snapshot.sender;
  if (sender && sender.senderName) out.senderName = sender.senderName;
  if (sender && sender.fromEmail) out.fromEmail = sender.fromEmail;
  if (sender && sender.replyTo) out.replyTo = sender.replyTo;
  if (snapshot && snapshot.broadcastOptions && snapshot.broadcastOptions.format === 'text') {
    delete out.html;
    delete out.attachments;
  }
  return out;
}
module.exports = {broadcastSnapshot, collectBroadcastRecipients, composeBroadcastMailFor, digest, fail, excludedOf, audienceOf, matchesAudience, testCandidateReasons, applyBroadcastDelivery};
