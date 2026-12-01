// 一斉メールの予約送信(改修H)。既存の毎分の送信処理(sweepConfirmedMailDelivery)が、期限の来た予約から送信ジョブを作る。
// 新しいインフラ(Cloud Tasks・Scheduler)は使わない。Macや担当者のブラウザが止まっていても送られる。
//
// ■ 予約の内容は、確定した時点の原稿(draft)を予約の文書に保存して固定する。保存済みの下書きを後で編集しても、予約は変わらない。
//   変更するには「予約の変更」で改めて確定する(revisionが上がる)。
// ■ 対象者の決め方:
//   fixed  : 予約を確定した時点の対象者で固定する(お礼メール等)。送信時に対象者が変わっていたら送らずに failed(targets-changed)。
//   atSend : 送信時点の有効な参加資格・絞り込み条件で対象者を決める(リマインド等)。
// ■ 二重送信の防止:
//   - 予約ごとに送信ジョブのIDを決まった値にする(operationId = 予約ID由来)。同じ予約を何度開始しても、ジョブは1つだけ。
//   - 開始は transaction で status を scheduled → starting に変えたものだけが行う(同時に動いた処理は1つだけが取れる)。
//   - starting のまま止まった(処理中断・再起動)場合は、期限(lease)が切れてから同じoperationIdで再開する(ジョブは増えない)。
//   - 取消は transaction で scheduled/missed のときだけ受け付ける。starting/started なら「開始済み」で拒否する(競合の判定は1か所)。
// ■ 遅れた予約: 予定時刻から許容時間(maxDelayMinutes。既定30分)を過ぎた予約は送らずに missed にする(無条件に送らない)。
//   担当者が画面で「今すぐ送信」か「取消」を選ぶ。毎分の処理が止まっていた場合も同じ扱い。
// ■ 「送信要求の受付(sent)」と「配達」は別。結果の表示は送信ジョブ(既存)の sent/failed/unknown をそのまま使う。

const {ApiError} = require('./api_error');
const {broadcastSnapshot, digest} = require('./broadcast_message');
const {loadConfirmedEvent} = require('./winner_mail_api');

const COLLECTION = 'broadcastSchedules';
const STATUS = Object.freeze({SCHEDULED: 'scheduled', STARTING: 'starting', STARTED: 'started', CANCELLED: 'cancelled', MISSED: 'missed', FAILED: 'failed'});
const MODES = ['fixed', 'atSend'];
const LEASE_MS = 5 * 60 * 1000;
const MIN_LEAD_MS = 60 * 1000;
const MAX_AHEAD_MS = 366 * 24 * 60 * 60 * 1000;
const DEFAULT_MAX_DELAY_MINUTES = 30;
const fail = (code, message = '予約の内容・状態を確認し直してください。') => { throw new ApiError('failed-precondition', message, {code}); };
const invalid = (code) => { throw new ApiError('invalid-argument', 'リクエストが不正です。', {code}); };
const ms = (v) => (v && typeof v.toMillis === 'function' ? v.toMillis() : v instanceof Date ? v.getTime() : typeof v === 'number' ? v : null);

function createBroadcastScheduleApi({getDb, serverTimestamp, broadcastApi, now = () => Date.now(), logger = console}) {
  const ref = (db, id) => db.collection(COLLECTION).doc(id);

  function parse(data, keys) {
    if (!data || typeof data !== 'object' || Array.isArray(data) || !/^[A-Za-z0-9_-]{1,128}$/.test(data.eventId || '') ||
        Object.keys(data).some((k) => !['eventId', ...keys].includes(k))) invalid('invalid-request');
  }
  function parseSendAt(value) {
    const at = typeof value === 'string' ? Date.parse(value) : NaN;
    if (!Number.isFinite(at)) invalid('invalid-send-at');
    if (at < now() + MIN_LEAD_MS) fail('send-at-too-soon', '送信日時は、今から1分以上先にしてください。');
    if (at > now() + MAX_AHEAD_MS) fail('send-at-too-far', '送信日時は1年以内にしてください。');
    return at;
  }
  function parseOptions(data) {
    if (!MODES.includes(data.targetMode)) invalid('invalid-target-mode');
    const maxDelay = data.maxDelayMinutes === undefined ? DEFAULT_MAX_DELAY_MINUTES : data.maxDelayMinutes;
    if (!Number.isInteger(maxDelay) || maxDelay < 5 || maxDelay > 180) invalid('invalid-max-delay');
    if (data.recipientsConfirmed !== true) fail('confirmation-required', '対象者を確認してから予約してください。');
    return {targetMode: data.targetMode, maxDelayMinutes: maxDelay};
  }
  // 予約の内容を確かめる: 原稿の形式・送信元、fixedなら確認した対象者(confirmation)が今と同じこと。
  async function approve(db, data, targetMode) {
    const {event} = await loadConfirmedEvent(db, data.eventId);
    const snapshot = broadcastSnapshot(data.eventId, event, data.draft);
    await broadcastApi.assertSender(snapshot);
    const p = await broadcastApi.prepare(db, {eventId: data.eventId, draft: data.draft});
    if (typeof data.confirmation !== 'string' || p.confirmation !== data.confirmation) fail('targets-changed', '対象者または内容が変わりました。対象者を確認し直してください。');
    if (!p.targets.length) fail('no-targets', '送信対象者がいません。');
    if (p.recipients.some((r) => !r.valid)) fail('invalid-recipient', '送信できない宛先が含まれています。');
    return {contentDigest: digest(snapshot), targetCount: p.targets.length, confirmation: targetMode === 'fixed' ? p.confirmation : null};
  }
  const view = (id, d) => ({
    scheduleId: id, status: d.status, sendAt: new Date(ms(d.sendAt)).toISOString(), targetMode: d.targetMode, maxDelayMinutes: d.maxDelayMinutes,
    subject: d.draft?.subject || '', targetCountAtApproval: d.targetCount, revision: d.revision, jobId: d.jobId || null,
    failureCode: d.failureCode || null, createdBy: d.createdBy, updatedBy: d.updatedBy || d.createdBy,
    createdAt: ms(d.createdAt) ? new Date(ms(d.createdAt)).toISOString() : null, draft: d.draft,
  });

  async function list({data}) {
    parse(data, []);
    const snap = await getDb().collection(COLLECTION).where('eventId', '==', data.eventId).get();
    return {schedules: snap.docs.map((d) => view(d.id, d.data())).sort((a, b) => a.sendAt.localeCompare(b.sendAt))};
  }

  async function create({identity, data}) {
    parse(data, ['draft', 'sendAt', 'targetMode', 'maxDelayMinutes', 'confirmation', 'recipientsConfirmed', 'operationId']);
    if (!/^[A-Za-z0-9_-]{20,100}$/.test(data.operationId || '')) invalid('invalid-operation-id');
    const sendAt = parseSendAt(data.sendAt);
    const options = parseOptions(data);
    const db = getDb();
    const approved = await approve(db, data, options.targetMode);
    const id = `sch-${digest([data.eventId, data.operationId]).slice(0, 40)}`;
    return db.runTransaction(async (tx) => {
      const old = await tx.get(ref(db, id));
      if (old.exists) {
        if (old.data().eventId !== data.eventId || old.data().contentDigest !== approved.contentDigest) fail('operation-conflict');
        return view(id, old.data()); // 同じ操作の再送(通信の途切れ等)は、同じ予約を返す
      }
      const doc = {eventId: data.eventId, status: STATUS.SCHEDULED, sendAt: new Date(sendAt), draft: data.draft, ...options, ...approved,
        revision: 1, attempts: 0, createdBy: identity.uid, createdAt: serverTimestamp(), updatedAt: serverTimestamp()};
      tx.create(ref(db, id), doc);
      tx.create(ref(db, id).collection('history').doc('1'), {action: 'created', revision: 1, sendAt: new Date(sendAt), by: identity.uid, at: serverTimestamp()});
      return view(id, {...doc, createdAt: new Date(now())});
    });
  }

  // 変更: 予約中(scheduled)・見送り(missed)・開始できなかった(failed)ときだけ。原稿・日時・対象者の決め方を、改めて確認した内容で置き換える。
  async function update({identity, data}) {
    parse(data, ['scheduleId', 'expectedRevision', 'draft', 'sendAt', 'targetMode', 'maxDelayMinutes', 'confirmation', 'recipientsConfirmed']);
    const sendAt = parseSendAt(data.sendAt);
    const options = parseOptions(data);
    const db = getDb();
    const approved = await approve(db, data, options.targetMode);
    return db.runTransaction(async (tx) => {
      const snap = await tx.get(ref(db, data.scheduleId || '-'));
      if (!snap.exists || snap.data().eventId !== data.eventId) fail('schedule-not-found');
      const d = snap.data();
      if (![STATUS.SCHEDULED, STATUS.MISSED, STATUS.FAILED].includes(d.status)) fail('schedule-not-editable', '送信を開始した予約・取消した予約は変更できません。');
      if (d.revision !== data.expectedRevision) fail('schedule-conflict', '他の操作で予約が変わりました。画面を更新してください。');
      const revision = d.revision + 1;
      const next = {status: STATUS.SCHEDULED, sendAt: new Date(sendAt), draft: data.draft, ...options, ...approved, revision,
        failureCode: null, updatedBy: identity.uid, updatedAt: serverTimestamp()};
      tx.update(snap.ref, next);
      tx.create(snap.ref.collection('history').doc(String(revision)), {action: 'updated', revision, sendAt: new Date(sendAt), by: identity.uid, at: serverTimestamp()});
      return view(snap.id, {...d, ...next});
    });
  }

  async function cancel({identity, data}) {
    parse(data, ['scheduleId', 'expectedRevision']);
    const db = getDb();
    return db.runTransaction(async (tx) => {
      const snap = await tx.get(ref(db, data.scheduleId || '-'));
      if (!snap.exists || snap.data().eventId !== data.eventId) fail('schedule-not-found');
      const d = snap.data();
      if (d.status === STATUS.CANCELLED) return view(snap.id, d);
      if (![STATUS.SCHEDULED, STATUS.MISSED, STATUS.FAILED].includes(d.status)) fail('schedule-already-started', '送信を開始したため取り消せません。送信状況を確認してください。');
      if (data.expectedRevision !== undefined && d.revision !== data.expectedRevision) fail('schedule-conflict', '他の操作で予約が変わりました。画面を更新してください。');
      const revision = d.revision + 1;
      tx.update(snap.ref, {status: STATUS.CANCELLED, revision, updatedBy: identity.uid, updatedAt: serverTimestamp()});
      tx.create(snap.ref.collection('history').doc(String(revision)), {action: 'cancelled', revision, by: identity.uid, at: serverTimestamp()});
      return view(snap.id, {...d, status: STATUS.CANCELLED, revision});
    });
  }

  // 開始の権利を取る(transaction)。取れたものだけが送信ジョブを作る。
  async function claim(db, id, {manual, identity}) {
    return db.runTransaction(async (tx) => {
      const snap = await tx.get(ref(db, id));
      if (!snap.exists) return null;
      const d = snap.data();
      const t = now();
      const leaseFree = d.status === STATUS.STARTING && (ms(d.leaseUntil) || 0) <= t;
      if (manual) {
        if (![STATUS.SCHEDULED, STATUS.MISSED].includes(d.status)) fail('schedule-not-sendable', 'この予約は送信できない状態です。');
      } else if (d.status === STATUS.SCHEDULED) {
        if (ms(d.sendAt) > t) return null;
        if (t - ms(d.sendAt) > d.maxDelayMinutes * 60000) {
          // 予定時刻を大きく過ぎた: 送らずに見送る(担当者が「今すぐ送信」か「取消」を選ぶ)
          tx.update(snap.ref, {status: STATUS.MISSED, failureCode: 'too-late', updatedAt: serverTimestamp()});
          return {missed: true};
        }
      } else if (!leaseFree) {
        return null;
      } else if (t - (ms(d.firstClaimedAt) || t) > d.maxDelayMinutes * 60000 + LEASE_MS) {
        // 開始処理が長く止まっていた: 新たに送り始めない(既にジョブがあれば、それは下の確認で started にする)
        const job = await tx.get(db.collection('sendJobs').doc(jobIdOf(d.eventId, id)));
        tx.update(snap.ref, job.exists ? {status: STATUS.STARTED, jobId: job.id, updatedAt: serverTimestamp()} :
          {status: STATUS.MISSED, failureCode: 'start-interrupted', updatedAt: serverTimestamp()});
        return job.exists ? null : {missed: true};
      }
      tx.update(snap.ref, {status: STATUS.STARTING, leaseUntil: new Date(t + LEASE_MS), attempts: (d.attempts || 0) + 1,
        ...(d.firstClaimedAt ? {} : {firstClaimedAt: new Date(t)}), ...(manual ? {manualStartBy: identity.uid} : {}), updatedAt: serverTimestamp()});
      return {doc: d};
    });
  }
  const operationIdOf = (id) => `schedule-${id}`.padEnd(20, '0');
  const jobIdOf = (eventId, id) => `broadcast-${digest([eventId, operationIdOf(id)])}`;

  // 送信ジョブを作る(冪等)。失敗(ApiError)は failed。通信等の一時的な失敗は starting のまま残し、leaseが切れたら再開する。
  async function launch(db, id, d) {
    const identity = {uid: d.createdBy};
    try {
      let confirmation = d.confirmation;
      if (d.targetMode === 'atSend') {
        const p = await broadcastApi.prepare(db, {eventId: d.eventId, draft: d.draft});
        if (!p.targets.length) fail('no-targets', '送信時点の対象者がいません。');
        confirmation = p.confirmation;
      }
      await broadcastApi.start({identity, data: {eventId: d.eventId, draft: d.draft, operationId: operationIdOf(id), confirmation, recipientsConfirmed: true}});
      await ref(db, id).update({status: STATUS.STARTED, jobId: jobIdOf(d.eventId, id), leaseUntil: null, startedAt: serverTimestamp(), updatedAt: serverTimestamp()});
      return {scheduleId: id, status: STATUS.STARTED};
    } catch (error) {
      if (error && error.isApiError) {
        const code = (error.details && error.details.code) || 'start-failed';
        // ジョブが既に作られていれば(再開の途中など)、それを開始済みとして記録する(二重に作らない)
        const job = await db.collection('sendJobs').doc(jobIdOf(d.eventId, id)).get();
        await ref(db, id).update(job.exists ? {status: STATUS.STARTED, jobId: job.id, leaseUntil: null, updatedAt: serverTimestamp()} :
          {status: STATUS.FAILED, failureCode: code, leaseUntil: null, updatedAt: serverTimestamp()});
        return {scheduleId: id, status: job.exists ? STATUS.STARTED : STATUS.FAILED, failureCode: code};
      }
      (logger || console).warn('schedule launch interrupted', {scheduleId: id, code: error && error.code});
      return {scheduleId: id, status: STATUS.STARTING};
    }
  }

  // 毎分の送信処理から呼ぶ: 期限の来た予約と、止まった開始処理を進める。
  async function runDue() {
    const db = getDb();
    const [scheduled, starting] = await Promise.all([
      db.collection(COLLECTION).where('status', '==', STATUS.SCHEDULED).get(),
      db.collection(COLLECTION).where('status', '==', STATUS.STARTING).get(),
    ]);
    const due = [...scheduled.docs.filter((d) => ms(d.data().sendAt) <= now()), ...starting.docs.filter((d) => (ms(d.data().leaseUntil) || 0) <= now())];
    const results = [];
    for (const doc of due) {
      const claimed = await claim(db, doc.id, {manual: false});
      if (!claimed) continue;
      if (claimed.missed) { results.push({scheduleId: doc.id, status: STATUS.MISSED}); continue; }
      results.push(await launch(db, doc.id, claimed.doc));
    }
    return results;
  }

  // 今すぐ送信(担当者の操作)。予約中・見送りの予約を、その場で開始する。
  async function sendNow({identity, data}) {
    parse(data, ['scheduleId', 'expectedRevision']);
    const db = getDb();
    const snap = await ref(db, data.scheduleId || '-').get();
    if (!snap.exists || snap.data().eventId !== data.eventId) fail('schedule-not-found');
    if (snap.data().revision !== data.expectedRevision) fail('schedule-conflict', '他の操作で予約が変わりました。画面を更新してください。');
    const claimed = await claim(db, data.scheduleId, {manual: true, identity});
    return launch(db, data.scheduleId, claimed.doc);
  }

  return {list, create, update, cancel, sendNow, runDue, jobIdOf, operationIdOf};
}

module.exports = {createBroadcastScheduleApi, COLLECTION, STATUS, DEFAULT_MAX_DELAY_MINUTES, LEASE_MS};
