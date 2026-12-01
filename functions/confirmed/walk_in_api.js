// 当日参加も participants / programAttendances の正本を使用。配送ジョブは作らない。
const {createHash, randomBytes} = require('node:crypto');
const {ApiError} = require('./api_error');
const {isConfirmedFlow} = require('../flow');
const {programAttendanceId, isValidPlannedCount} = require('../programs');
const {normalizeForSearch} = require('./participant_search_api');
const {programTimeText} = require('./mail_view_model');
const {buildAttendanceReport} = require('./attendance_report_api');
const digest = x => createHash('sha256').update(JSON.stringify(x)).digest('hex');
const fail = (code, message = '入力内容を確認してください。') => { throw new ApiError('failed-precondition', message, {code}); };
function parse(d, full = false) {
  if (!d || typeof d !== 'object' || Array.isArray(d) || typeof d.eventId !== 'string' || !/^[A-Za-z0-9_-]{1,128}$/.test(d.eventId || '')) fail('invalid-event');
  if (Object.keys(d).some(k => !(full ? ['eventId','requestId','name','kana','email','qualifications','hebelResidence','confirmation'] : ['eventId']).includes(k))) fail('unknown-key');
  if (!full) return;
  if (!/^[A-Za-z0-9-]{16,64}$/.test(d.requestId || '')) fail('invalid-request');
  for (const k of ['name', 'kana']) if (typeof d[k] !== 'string' || !d[k].trim() || d[k].length > 100) fail('invalid-name');
  if (typeof d.email !== 'string' || d.email.length > 254 || (d.email && !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(d.email))) fail('invalid-email');
  if (!Array.isArray(d.qualifications) || !d.qualifications.length || d.qualifications.length > 50) fail('invalid-qualifications');
  if (new Set(d.qualifications.map(q => q?.programId)).size !== d.qualifications.length) fail('duplicate-program');
  for (const q of d.qualifications) if (!q || typeof q !== 'object' || !isValidPlannedCount(q.plannedCount) || typeof q.checkIn !== 'boolean' || typeof q.slotLabel !== 'string' || q.slotLabel.length > 60) fail('invalid-qualification');
  if (d.hebelResidence && !['hebelHaus','hebelMaison','none','unset'].includes(d.hebelResidence)) fail('invalid-attribute');
}
function createWalkInApi({getDb, serverTimestamp, now = () => Date.now()}) {
  function available(e) {
    if (!e || !isConfirmedFlow(e)) fail('invalid-event');
    const end = e.endAt?.toMillis ? e.endAt.toMillis() : new Date(e.endAt).getTime();
    if (e.status === 'ended' || e.status === 'closed' || (e.endAt && end <= now())) fail('event-ended', '終了済みイベントには登録できません。');
  }
  async function inventory(reader, db, eventId) {
    const event = (await reader.get(db.collection('events').doc(eventId))).data();
    available(event);
    const people = await reader.get(db.collection('participants').where('eventId','==',eventId));
    const attendance = await reader.get(db.collection('programAttendances').where('eventId','==',eventId));
    const batches = await reader.get(db.collection('importBatches').where('eventId','==',eventId));
    const report = buildAttendanceReport({eventId,event,participants:people.docs.map(p => ({id:p.id,data:p.data()})),
      attendances:attendance.docs.map(a => a.data()),batches:new Map(batches.docs.map(b => [b.id,b.data()]))});
    const eligiblePeople = report.participants.filter(p => p.status === 'active' && p.batchCommitted !== false);
    const qualifications = eligiblePeople.flatMap(p => p.programs.filter(q => q.entitlementStatus !== 'revoked'));
    const programs = (event.programs || []).map(p => ({programId:p.programId, name:p.name,
      slots:[...new Set([...(p.qualificationSlots || []), programTimeText({},p), ...qualifications.filter(q => q.programId === p.programId).map(q => q.timeText)].filter(Boolean))],
      capacity:Number.isInteger(p.capacity) && p.capacity > 0 ? p.capacity : null}));
    return {event, people, qualifications, eligiblePeople, programs};
  }
  async function options({data:d}) {
    parse(d); const db = getDb(); const s = await inventory({get:ref => ref.get()}, db, d.eventId);
    return {programs:s.programs, hebelResidence:s.people.docs.some(p => p.data().hebelResidence) || Boolean(s.event.participantAttributes?.hebelResidence)};
  }
  async function register({data:d, identity}) {
    parse(d,true); const db = getDb();
    const participantId = `walkin-${digest([d.eventId,d.requestId]).slice(0,48)}`;
    const ref = db.collection('participants').doc(participantId);
    const requestHash = digest([d.name,d.kana,d.email,d.qualifications,d.hebelResidence || null]);
    return db.runTransaction(async tx => {
      const previous = await tx.get(ref);
      if (previous.exists) {
        if (previous.data().registrationRequestHash !== requestHash) fail('request-conflict', 'この操作は既に登録済みです。登録結果を確認してください。');
        return {participantId, sourceReference:previous.data().sourceReference, replay:true};
      }
      const s = await inventory(tx,db,d.eventId);
      const warnings = [];
      const candidates = s.eligiblePeople.filter(p =>
        normalizeForSearch(p.name) === normalizeForSearch(d.name) || (d.email && normalizeForSearch(p.email) === normalizeForSearch(d.email)))
        .map(p => ({participantId:p.participantId,name:p.name,sourceReference:p.sourceReference || ''}));
      for (const q of d.qualifications) {
        const p = s.programs.find(p => p.programId === q.programId);
        if (!p || (p.slots.length && !p.slots.includes(q.slotLabel)) || (!p.slots.length && q.slotLabel)) fail('invalid-program-slot');
        const planned = s.qualifications.filter(a => a.programId === q.programId).reduce((n,a) => n+(a.plannedCount || 0),0);
        if (p.capacity && planned + q.plannedCount > p.capacity) warnings.push(`${p.name}：定員${p.capacity}名を超えます（登録後${planned+q.plannedCount}名）。`);
        if (!p.capacity) warnings.push(`${p.name}：定員未設定のため、現場で空きを確認してください。`);
      }
      const confirmation = digest([requestHash,candidates,warnings]);
      if (d.confirmation !== confirmation) return {needsConfirmation:true,confirmation,candidates,warnings};
      // 既存取込番号とも照合。同一リクエストは同一participantになり、競合はtransactionで再読込。
      const sourceReference = `DAY-${digest([d.eventId,d.requestId]).slice(0,24).toUpperCase()}`;
      if (s.people.docs.some(p => p.data().sourceReference === sourceReference)) fail('reference-conflict');
      tx.create(ref,{eventId:d.eventId,schemaVersion:2,status:'active',name:d.name.trim(),kana:d.kana.trim(),email:d.email,
        publicId:`pub_${randomBytes(24).toString('hex')}`,sourceReference,registrationType:'walkIn',registeredAt:serverTimestamp(),createdAt:serverTimestamp(),
        registeredBy:identity.uid,registrationRequestHash:requestHash,
        ...(d.hebelResidence ? {hebelResidence:{category:d.hebelResidence,rawValue:null}} : {})});
      for (const q of d.qualifications) {
        const a = db.collection('programAttendances').doc(programAttendanceId(participantId,q.programId));
        tx.create(a,{eventId:d.eventId,participantId,programId:q.programId,plannedCount:q.plannedCount,
          ...(q.slotLabel ? {slotLabel:q.slotLabel} : {}),entitlementStatus:'active',qualificationSource:'walkIn',
          checkedIn:q.checkIn,attendedCount:q.checkIn ? q.plannedCount : null,checkedInAt:q.checkIn ? serverTimestamp() : null,
          checkedInBy:q.checkIn ? identity.uid : null,historySequence:q.checkIn ? 1 : 0,createdAt:serverTimestamp(),updatedAt:serverTimestamp()});
        if (q.checkIn) tx.create(a.collection('history').doc('check-in-1'),{action:'check-in',sequence:1,eventId:d.eventId,participantId,programId:q.programId,
          before:{checkedIn:false,attendedCount:null},after:{checkedIn:true,attendedCount:q.plannedCount},changedBy:identity.uid,changedAt:serverTimestamp()});
      }
      return {participantId,sourceReference,replay:false};
    });
  }
  return {options,register};
}
module.exports = {createWalkInApi};
