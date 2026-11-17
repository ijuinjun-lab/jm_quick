// 一斉メールの原稿形式(前半本文 → ＜お申込内容＞ → 後半本文)と、送信ごとの宛先除外・下書き保存。
// SIPPO 2026 1週間前リマインドの原稿(docs/mail)を、そのまま正式APIと配送workerに通す。架空データのみ。
const assert = require('node:assert/strict');
const {test} = require('node:test');
const path = require('node:path');
const {startAdminEmulator, skipReason} = require('../test_support/emulator_admin');
const {createWinnerSendApi} = require('../confirmed/winner_send_api');
const {createBroadcastApi} = require('../confirmed/broadcast_api');
const {createQualificationChangeApi} = require('../confirmed/qualification_change_api');
const {broadcastSnapshot} = require('../confirmed/broadcast_message');
const {renderConfirmation, evidenceFor} = require('../confirmed/delivery_confirmation_render');
const {generateQrPng} = require('../qr_png');
const {makeEvent} = require('../confirmed/test_support/mail_fixtures');
const {draft: reminderDraft} = require(path.join(__dirname, '../../docs/mail/sippo2026_1week_reminder_draft.json'));

const identity = {uid: 'synthetic-manager'};
const CONTACT = 'sippo-support@info-event-jimukyoku.jp';
const NAMES = {'program-1': '譲渡会（ねこ）', 'program-2': '譲渡会（いぬ）', 'program-3': 'トークセッション'};
const TALK = '13:00～14:00（開場12:00）';

test('broadcast application layout: SIPPO 1-week reminder, current qualifications, exclusions, one mail each', {skip: skipReason(), timeout: 240000}, async () => {
  const emu = await startAdminEmulator(); const {db, FieldValue} = emu;
  const deps = {getDb: () => db, serverTimestamp: () => FieldValue.serverTimestamp(), generateQrPng, getAppBaseUrl: () => 'https://example.invalid'};
  const send = createWinnerSendApi(deps), api = createBroadcastApi({...deps, winnerSendApi: send});
  const qualification = createQualificationChangeApi({...deps, getTransport: () => { throw new Error('no notice mail in this test'); }});
  const captured = [];
  const transport = {capabilities: async () => ({ok: true}), send: async (m) => { captured.push(m); return {outcome: 'sent', messageId: `fake-${captured.length}`}; }};
  const eventId = 'sippoReminderTest', batchId = 'reminderBatch1';
  try {
    assert.equal(db.projectId, 'demo-jm-quick');
    await db.doc(`events/${eventId}`).set(makeEvent({eventId, eventName: 'HEBEL HAUS × sippo 保護犬猫譲渡会・トークセッション',
      programs: Object.entries(NAMES).map(([programId, name], order) => ({programId, name, order})),
      participationMapping: {catProgramId: 'program-1', dogProgramId: 'program-2', talkProgramId: 'program-3'},
      confirmedMailSettings: {talkTimeText: TALK}, contact: `sippo保護犬猫譲渡会事務局\nMail：${CONTACT}`,
      winnerMailTemplate: {subject: '当選', introBody: '当選本文', closingBody: '当選締め', notesBody: '当選メールの注意事項', version: 2}}));
    await db.doc(`importBatches/${batchId}`).set({eventId, status: 'committed', sequence: 1, sourceFileName: '申込リスト.csv'});
    const slot = {'program-1': '10:30-11:10', 'program-2': '14:10-14:50', 'program-3': ''};
    // case: [programIds, name, sourceReference]
    const cases = {
      dog: [['program-2'], '参加者いぬ', '1001'], cat: [['program-1'], '参加者ねこ', '1002'], talk: [['program-3'], '参加者トーク', '1003'],
      dogCat: [['program-2', 'program-1'], '参加者いぬねこ', '1004'], dogTalk: [['program-2', 'program-3'], '参加者いぬトーク', '1005'],
      catTalk: [['program-1', 'program-3'], '参加者ねこトーク', '1006'], all: [['program-1', 'program-2', 'program-3'], '参加者全部', '1007'],
      changed: [['program-1', 'program-3'], '参加者変更', '1008'], partial: [['program-1', 'program-2', 'program-3'], '参加者一部取消', '1009'],
      cancelled: [['program-2', 'program-3'], '参加者全取消', '1010'],
      internal: [['program-1'], '事務局テスト', '8888'], repeated: [['program-3'], '参加者連番', '7777'],
    };
    const pid = {};
    for (const [key, [programs, name, ref], ] of Object.entries(cases).map(([k, v]) => [k, v])) {
      const participantId = `${batchId}-${ref}`; pid[key] = participantId;
      await db.doc(`participants/${participantId}`).set({eventId, participantId, schemaVersion: 2, status: 'active', name, email: `${key}@example.invalid`,
        publicId: `pub_${ref.padStart(24, '0')}`, importBatchId: batchId, sourceReference: ref, sourceRegisteredAt: '2026-10-22T00:04:15.000Z'});
      for (const [i, programId] of programs.entries()) {
        await db.doc(`programAttendances/${participantId}_${programId}`).set({eventId, participantId, programId, plannedCount: i + 1,
          slotLabel: slot[programId], checkedIn: false, importBatchId: batchId});
      }
    }
    // A second cat slot exists in the event so that ⑧ can move to it through the formal API.
    await db.doc(`participants/${batchId}-1011`).set({eventId, participantId: `${batchId}-1011`, schemaVersion: 2, status: 'active', name: '参加者別枠', email: 'other@example.invalid', publicId: 'pub_000000000000000000001011', importBatchId: batchId, sourceReference: '1011'});
    await db.doc(`programAttendances/${batchId}-1011_program-1`).set({eventId, participantId: `${batchId}-1011`, programId: 'program-1', plannedCount: 1, slotLabel: '11:50-12:30', checkedIn: false, importBatchId: batchId});
    pid.other = `${batchId}-1011`;
    const changeOp = (n) => `reminderQualificationOp${String(n).padStart(6, '0')}`;
    const change = async (participantId, n, body) => qualification.change({identity, data: {eventId, participantId, operationId: changeOp(n),
      fingerprint: (await qualification.get({data: {eventId, participantId}})).fingerprint, reason: '架空の本人連絡', ...body}});
    await change(pid.changed, 1, {action: 'edit', programId: 'program-1', slotLabel: '11:50-12:30', plannedCount: 3}); // ⑧
    await change(pid.partial, 2, {action: 'cancel', programId: 'program-2'}); // ⑨
    await change(pid.cancelled, 3, {action: 'cancelAll'}); // ⑩
    const protectedData = async () => Object.fromEntries(await Promise.all(['events', 'participants', 'programAttendances', 'importBatches'].map(async (c) => [c, (await db.collection(c).get()).docs.map((d) => [d.id, d.data()])])));
    const before = await protectedData();

    // Recipients: every application with at least one current qualification; ⑩ is not a recipient.
    const settings = await api.settings({data: {eventId}});
    assert.equal(settings.recipients.length, 12);
    assert.ok(!settings.targets.includes(pid.cancelled));
    assert.deepEqual(settings.testCandidates.map((c) => c.participantId).sort(), [pid.internal, pid.repeated].sort(), '⑫ test candidates are only flagged');
    assert.equal(settings.savedDraft, null);
    const excludedParticipantIds = [pid.internal, pid.repeated];
    const draft = {...reminderDraft, excludedParticipantIds};

    // Draft save: admin text only, revision-guarded, no job and no participant change.
    await assert.rejects(api.saveDraft({identity, data: {eventId, draft: {...draft, closingBody: ' '}, expectedRevision: 0}}));
    assert.equal((await api.saveDraft({identity, data: {eventId, draft, expectedRevision: 0}})).revision, 1);
    await assert.rejects(api.saveDraft({identity, data: {eventId, draft, expectedRevision: 0}}), (e) => e.details.code === 'draft-conflict');
    const saved = (await api.settings({data: {eventId}})).savedDraft;
    for (const key of Object.keys(draft)) assert.deepEqual(saved[key], draft[key]);
    assert.equal((await db.collection('sendJobs').get()).size, 0);

    const expectedPrograms = {
      dog: [['program-2', '14:10-14:50', 1]], cat: [['program-1', '10:30-11:10', 1]], talk: [['program-3', TALK, 1]],
      dogCat: [['program-1', '10:30-11:10', 2], ['program-2', '14:10-14:50', 1]], dogTalk: [['program-2', '14:10-14:50', 1], ['program-3', TALK, 2]],
      catTalk: [['program-1', '10:30-11:10', 1], ['program-3', TALK, 2]], all: [['program-1', '10:30-11:10', 1], ['program-2', '14:10-14:50', 2], ['program-3', TALK, 3]],
      changed: [['program-1', '11:50-12:30', 3], ['program-3', TALK, 2]], partial: [['program-1', '10:30-11:10', 1], ['program-3', TALK, 3]],
      other: [['program-1', '11:50-12:30', 1]],
    };
    const expectedBlock = (key) => ['====================', '＜お申込内容＞',
      ...expectedPrograms[key].flatMap(([id, time, count]) => ['', `■${NAMES[id]}`, `　参加時間：${time}`, `　参加人数（名）：${count}`]),
      ...(key === 'other' ? [] : ['', 'お申込み日時（2026年10月22日 09:04）']), '===================='].join('\n'); // missing source date: line omitted
    const previews = {};
    for (const key of Object.keys(expectedPrograms)) {
      const v = await api.preview({data: {eventId, participantId: pid[key], draft}});
      previews[key] = v;
      assert.equal(v.targetCount, 10, 'two excluded and one fully cancelled application');
      assert.equal(v.adminExcludedCount, 2);
      assert.equal(v.subject, '開催まで１週間！11月29日に開催！「HEBEL HAUS × sippo 保護犬猫譲渡会」');
      assert.equal(v.text, `${cases[key] ? cases[key][1] : '参加者別枠'} 様\n\n${draft.body}\n\n${expectedBlock(key)}\n\n${draft.closingBody}\n`);
      assert.ok(v.html.includes('＜お申込内容＞'));
      for (const [id, time, count] of expectedPrograms[key]) {
        assert.ok(v.html.includes(`■${NAMES[id]}<br>　参加時間：${time}<br>　参加人数（名）：${count}`));
      }
      // ⑨ revoked programs never appear; ⑬ exact contact; ⑭ no capability/change URL; no QR.
      const block = v.text.split('＜お申込内容＞')[1].split('====================')[0];
      for (const name of Object.values(NAMES)) assert.equal(block.includes(`■${name}`), expectedPrograms[key].some(([id]) => NAMES[id] === name));
      assert.ok(v.text.includes(`Mail：${CONTACT}`)); assert.ok(!/sippo-support\s+@/.test(v.text + v.html));
      assert.ok(!/https?:\/\//.test(v.text)); assert.ok(!/https?:\/\//.test(v.html.replace(/<!DOCTYPE[^>]*>/, '')));
      assert.ok(!v.text.includes('/p/') && !v.html.includes('cid:') && v.attachments.length === 0 && v.qrPngBase64 === '');
      assert.ok(!v.text.includes('専用URL'));
      assert.ok(v.text.includes('お申込内容の変更・キャンセルをご希望の場合は、11月26日までに下記お問い合わせ先の事務局メールアドレスへご連絡ください。'));
      assert.ok(!v.text.includes('当選メールの注意事項'), 'winner template notes are not auto-inserted');
      assert.deepEqual(v.recipients.find((r) => r.participantId === pid[key]).programs.map((p) => [p.programId, p.timeText, p.plannedCount]), expectedPrograms[key]);
    }
    await assert.rejects(api.preview({data: {eventId, participantId: pid.internal, draft}}), (e) => e.details.code === 'participant-not-target');
    await assert.rejects(api.preview({data: {eventId, participantId: pid.cancelled, draft}}), (e) => e.details.code === 'participant-not-target');
    assert.deepEqual(await protectedData(), before, 'settings, drafts and previews do not change participants or qualifications');

    // ⑪ one mail per application, concurrent starts collapse to one job, a second sweep sends nothing.
    const confirmation = previews.dog.confirmation;
    const starts = await Promise.all(Array.from({length: 4}, () => api.start({identity, data: {eventId, draft, operationId: 'sippoOneWeekReminder20261120', confirmation, recipientsConfirmed: true}})));
    assert.equal(new Set(starts.map((s) => s.jobId)).size, 1);
    await Promise.all([send.worker.sweep({db, getTransport: () => transport}), send.worker.sweep({db, getTransport: () => transport})]);
    await send.worker.sweep({db, getTransport: () => transport});
    assert.equal(captured.length, 10);
    assert.equal(new Set(captured.map((m) => m.to)).size, 10);
    assert.ok(!captured.some((m) => ['internal@example.invalid', 'repeated@example.invalid', 'cancelled@example.invalid'].includes(m.to)));
    assert.deepEqual(captured.map((m) => m.metadata.participantId).sort(), Object.keys(expectedPrograms).map((k) => pid[k]).sort(), '⑫ excluded and ⑩ cancelled receive nothing');
    for (const [key, v] of Object.entries(previews)) {
      const m = captured.find((x) => x.metadata.participantId === pid[key]);
      assert.ok(m, `mail for ${key}: ${JSON.stringify(captured.map((x) => x.to))}`);
      assert.equal(m.text, v.text); assert.equal(m.html, v.html); assert.equal(m.subject, v.subject);
      assert.ok(!('attachments' in m) || m.attachments === undefined || m.attachments.length === 0);
    }
    const job = (await db.doc(`sendJobs/${starts[0].jobId}`).get()).data();
    assert.equal(job.targetCount, 10); assert.equal(job.excludedByAdminCount, 2); assert.equal(job.status, 'completed');
    assert.equal(job.snapshot.broadcastOptions.applicationBlock, true);
    assert.deepEqual(job.snapshot.broadcastOptions.excludedParticipantIds, [...excludedParticipantIds].sort());
    const history = (await api.settings({data: {eventId}})).history;
    assert.equal(history[0].closingBody, draft.closingBody); assert.equal(history[0].excludedByAdminCount, 2);
    assert.deepEqual(await protectedData(), before, 'sending does not change participants, qualifications, QR or pass data');

    // Office confirmation copy (existing delivery-confirmation renderer) uses the same layout, without real participant data.
    const item = (await db.doc(`sendJobs/${starts[0].jobId}/items/${pid.all}`).get()).data();
    const evidence = item.confirmationEvidence || evidenceFor({viewModel: {programs: expectedPrograms.all.map(([programId]) => ({programId}))}, ...{}});
    const copy = await renderConfirmation({job, kind: 'broadcast', evidence, generateQrPng});
    assert.ok(copy.text.includes('＜お申込内容＞')); assert.ok(copy.text.includes(draft.closingBody));
    assert.ok(!copy.text.includes('参加者全部')); assert.ok(!('attachments' in copy));

    // Legacy drafts keep the exact previous snapshot shape and output (old jobs re-render unchanged).
    const legacyDraft = {subject: '旧形式', body: '旧本文', includeDetails: true, includeQr: true};
    const legacy = broadcastSnapshot(eventId, (await db.doc(`events/${eventId}`).get()).data(), legacyDraft);
    assert.deepEqual(legacy.broadcastOptions, {includeDetails: true, includeQr: true});
    assert.equal(legacy.template.closingBody, '');
    const legacyPreview = await api.preview({data: {eventId, participantId: pid.dog, draft: legacyDraft}});
    assert.ok(legacyPreview.text.startsWith('【HEBEL HAUS × sippo 保護犬猫譲渡会・トークセッション】'));
    assert.ok(legacyPreview.text.includes('【受付用QRコード】')); assert.equal(legacyPreview.targetCount, 12);
    for (const bad of [{...reminderDraft, includeDetails: false}, {...reminderDraft, excludedParticipantIds: ['bad id']},
      {...reminderDraft, excludedParticipantIds: [pid.dog, pid.dog]}, {...reminderDraft, unknown: true}]) {
      assert.throws(() => broadcastSnapshot(eventId, {}, bad), (e) => e.details.code === 'invalid-broadcast-draft');
    }
  } finally { await emu.stop(); }
});
