const assert = require('node:assert/strict');
const {before,after,beforeEach,describe,test} = require('node:test');
const {skipReason,startAdminEmulator} = require('../test_support/emulator_admin');
const {createWalkInApi} = require('../confirmed/walk_in_api');
const {createPassApi} = require('../confirmed/pass_api');
const {createParticipantSearchApi} = require('../confirmed/participant_search_api');
const {buildAttendanceReport} = require('../confirmed/attendance_report_api');
const {aggregateMonitor} = require('../confirmed/monitor_aggregate');
const {collectBroadcastRecipients} = require('../confirmed/broadcast_message');
const {createQualificationChangeApi} = require('../confirmed/qualification_change_api');
const {confirmedEventCallable} = require('../auth');
const {assignmentDocId} = require('../event_access');
const {EVENT_SCOPES} = require('../event_scope');
const {generateQrPng} = require('../qr_png');
const {PNG} = require('pngjs');
const jsQR = require('../../web/vendor/jsqr.min.js');
const silent = {warn(){},info(){}};
describe('当日登録・即時受付（架空データ／local emulatorのみ）',{skip:skipReason()},()=>{
  let env,db,api,pass;
  const identity={uid:'staff'};
  const input=()=>({eventId:'event',requestId:'request-000000000001',name:'架空 花子',kana:'かくう はなこ',email:'',qualifications:[
    {programId:'alpha',plannedCount:2,slotLabel:'10:00-11:00',checkIn:true},
    {programId:'beta',plannedCount:1,slotLabel:'13:00-14:00',checkIn:false}],hebelResidence:'none'});
  async function register(d=input()) {
    const review=await api.register({identity,data:d});
    assert.equal(review.needsConfirmation,true);
    return {result:await api.register({identity,data:{...d,confirmation:review.confirmation}}),request:{...d,confirmation:review.confirmation}};
  }
  const get=async path=>(await db.doc(path).get()).data();
  before(async()=>{env=await startAdminEmulator();db=env.db;});
  after(()=>env?.stop());
  beforeEach(async()=>{
    await env.clear();
    await db.doc('events/event').set({flow:'confirmed',eventName:'架空イベント',endAt:new Date('2099-01-01'),programs:[
      {programId:'alpha',name:'午前',qualificationSlots:['10:00-11:00'],capacity:1},
      {programId:'beta',name:'午後',qualificationSlots:['13:00-14:00']}]});
    api=createWalkInApi({getDb:()=>db,serverTimestamp:()=>env.FieldValue.serverTimestamp()});
    pass=createPassApi({getDb:()=>db,serverTimestamp:()=>env.FieldValue.serverTimestamp(),getAppBaseUrl:()=> 'https://app.invalid',logger:silent});
  });
  test('メールなし登録、選択分だけ受付、検索・正式QR・訂正取消再受付・資格変更・メール除外',async()=>{
    const review=await api.register({identity,data:input()});
    assert.match(review.warnings[0],/定員1名/);
    assert.equal((await db.collection('participants').get()).size,0);
    const {result}=await register();const id=result.participantId;
    const p=await get(`participants/${id}`);
    assert.equal(p.email,''); assert.equal(p.registrationType,'walkIn');assert.ok(p.registeredAt.toMillis());
    const a=await get(`programAttendances/${id}_alpha`),b=await get(`programAttendances/${id}_beta`);
    assert.equal(a.checkedIn,true);assert.equal(a.attendedCount,2);assert.equal(b.checkedIn,false);assert.equal(b.attendedCount,null);
    const search=createParticipantSearchApi({getDb:()=>db,getAppBaseUrl:()=> 'https://app.invalid',generateQrPng,passApi:pass});
    assert.equal((await search.search({data:{eventId:'event',query:p.sourceReference}})).total,1);
    const card=await search.card({identity,data:{eventId:'event',participantId:id}});
    const png = PNG.sync.read(Buffer.from(card.qrPngBase64,'base64'));
    assert.equal(jsQR(new Uint8ClampedArray(png.data),png.width,png.height).data,card.qrPayload);
    assert.ok(card.qrPayload.includes(p.publicId));
    await pass.getPass({data:{participantId:id,publicId:p.publicId}});
    const target={eventId:'event',participantId:id,publicId:p.publicId,programId:'alpha'};
    await pass.correct({identity,data:{...target,attendedCount:1}});
    await pass.cancel({identity,data:target});
    await pass.checkIn({identity,data:{...target,attendedCount:2}});
    assert.equal((await db.collection(`programAttendances/${id}_alpha/history`).get()).size,4);
    const qa=createQualificationChangeApi({getDb:()=>db,serverTimestamp:()=>env.FieldValue.serverTimestamp()});
    const state=await qa.get({data:{eventId:'event',participantId:id}});
    await qa.change({identity,data:{eventId:'event',participantId:id,programId:'beta',operationId:'qualification-000000001',fingerprint:state.fingerprint,action:'edit',plannedCount:3,slotLabel:'13:00-14:00',reason:'架空検証'}});
    assert.equal((await get(`programAttendances/${id}_beta`)).plannedCount,3);
    const targets=await collectBroadcastRecipients(db,'event',await get('events/event'),null,[],{kind:'attended'});
    assert.equal(targets.targets.length,0);assert.equal(targets.missingEmailCount,1);
    for(const c of ['mailDeliveries','sendJobs','qualificationNotices']) assert.equal((await db.collection(c).get()).size,0);
  });
  test('並行連打・応答消失後の再試行でも1件、同じキーで異なる内容は拒否',async()=>{
    const d=input(),review=await api.register({identity,data:d});d.confirmation=review.confirmation;
    const results=await Promise.all([1,2,3].map(()=>api.register({identity,data:d})));
    assert.equal(new Set(results.map(r=>r.participantId)).size,1);
    assert.equal((await db.collection('participants').get()).size,1);
    assert.equal((await db.collection('programAttendances').get()).size,2);
    assert.equal((await api.register({identity,data:d})).replay,true);
    await assert.rejects(api.register({identity,data:{...d,name:'別名'}}),e=>e.details.code==='request-conflict');
  });
  test('同姓同名は候補確認後に別申込で登録可能、確認後の候補変化は再確認',async()=>{
    await register();const d={...input(),requestId:'request-000000000002'};
    const review=await api.register({identity,data:d});assert.equal(review.candidates.length,1);
    await register({...input(),requestId:'request-000000000003'});
    const stale=await api.register({identity,data:{...d,confirmation:review.confirmation}});
    assert.equal(stale.needsConfirmation,true);assert.equal(stale.candidates.length,2);
    const result=await api.register({identity,data:{...d,confirmation:stale.confirmation}});assert.ok(result.participantId);
    assert.equal((await db.collection('participants').get()).size,3);
    assert.equal(new Set((await db.collection('participants').get()).docs.map(p=>p.data().sourceReference)).size,3);
  });
  test('終了イベント・不正資格は書込みなし、transaction内の障害は全体取消',async()=>{
    await assert.rejects(api.register({identity,data:{...input(),qualifications:[{...input().qualifications[0],programId:'missing'}]}}));
    const d=input(),review=await api.register({identity,data:d});
    const broken=new Proxy(db,{get(t,k){if(k==='runTransaction')return fn=>t.runTransaction(async tx=>{await fn(tx);throw new Error('injected abort');});return typeof t[k]==='function'?t[k].bind(t):t[k];}});
    const faulty=createWalkInApi({getDb:()=>broken,serverTimestamp:()=>env.FieldValue.serverTimestamp()});
    await assert.rejects(faulty.register({identity,data:{...d,confirmation:review.confirmation}}),/injected abort/);
    assert.equal((await db.collection('participants').get()).size,0);assert.equal((await db.collection('programAttendances').get()).size,0);
    await db.doc('events/event').update({endAt:new Date('2000-01-01')});
    await assert.rejects(api.register({identity,data:d}),e=>e.details.code==='event-ended');
  });
  test('事前登録者来場率の分母を維持、メールのある事前参加者は送信対象のまま',async()=>{
    await db.doc('participants/advance').set({eventId:'event',schemaVersion:2,status:'active',name:'事前 架空',email:'advance@example.invalid',publicId:'pub_abcdefghijklmnopqrstuv'});
    await db.doc('programAttendances/advance_alpha').set({eventId:'event',participantId:'advance',programId:'alpha',plannedCount:4,checkedIn:true,attendedCount:3});
    const report=async()=>buildAttendanceReport({eventId:'event',event:await get('events/event'),batches:new Map(),participants:(await db.collection('participants').get()).docs.map(p=>({id:p.id,data:p.data()})),attendances:(await db.collection('programAttendances').get()).docs.map(a=>a.data())});
    const before=aggregateMonitor(await report());assert.equal(before.walkIn,undefined);
    await register();const r=await report(),summary=aggregateMonitor(r);
    assert.equal(summary.advance.applications,1);assert.equal(summary.advance.planned,4);assert.equal(summary.advance.rate,100);
    assert.equal(summary.walkIn.applications,1);assert.equal(summary.walkIn.actual,2);assert.equal(summary.total.actual,5);assert.equal(summary.total.checked,2);
    const targets=await collectBroadcastRecipients(db,'event',await get('events/event'),null,[],{kind:'attended'});
    assert.deepEqual(targets.targets,['advance']);assert.equal(targets.missingEmailCount,1);
    const withMail=await register({...input(),requestId:'request-000000000004',name:'当日メール 架空',email:'walkin@example.invalid'});
    const next=await collectBroadcastRecipients(db,'event',await get('events/event'),null,[],{kind:'attended'});
    assert.deepEqual(new Set(next.targets),new Set(['advance',withMail.result.participantId]));
    assert.equal(next.missingEmailCount,1);assert.equal((await db.collection('sendJobs').get()).size,0);
  });
  test('イベント単位権限：他イベント・未ログインを拒否',async()=>{
    await db.collection('eventAssignments').doc(assignmentDocId('event','staff')).set({eventId:'event',uid:'staff',role:'staff',active:true});
    const wrapped=confirmedEventCallable('eventStaff',EVENT_SCOPES.dataEventId,api.options,{db,logger:silent});
    assert.ok((await wrapped.run({auth:{uid:'staff'},data:{eventId:'event'}})).programs);
    await assert.rejects(wrapped.run({auth:{uid:'other'},data:{eventId:'event'}}));
    await assert.rejects(wrapped.run({data:{eventId:'event'}}));
    const mutation=confirmedEventCallable('eventStaff',EVENT_SCOPES.dataEventId,api.register,{db,logger:silent});
    for(const uid of ['other',null]) await assert.rejects(mutation.run({...(uid ? {auth:{uid}} : {}),data:input()}));
    const review=await mutation.run({auth:{uid:'staff'},data:input()});
    assert.ok((await mutation.run({auth:{uid:'staff'},data:{...input(),confirmation:review.confirmation}})).participantId);
  });
});
