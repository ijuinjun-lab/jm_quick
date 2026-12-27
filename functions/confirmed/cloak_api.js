// クローク管理(預かり品の預かり・返却)。入場受付とは完全に分離した独立機能。
//
//   getSettings / updateSettings … 有効・無効、預かり品の種別、保管上限(更新はイベント管理者以上)
//   issueTags / getTags … 番号札の一括発行と、発行済みの番号札のQR(再印刷用)。イベント管理者以上
//   lookup   … 参加者のQR(participantId+publicId)・検索で選んだ参加者・番号札(QRまたは管理番号)から、参加者と預かり品を調べる(読み取り専用)
//   board    … 保管状況・未返却一覧(読み取り専用)
//   deposit  … 預かり(1組複数品を1回で登録)
//   returnItem … 返却(お客様控えと、預かり品に付けた番号札の一致 + 参加者の確認が必須)
//   manage   … イベント管理者専用: 半券紛失の返却・取消・番号の再使用・訂正・返却の取消・紙台帳からの入力(すべて理由と履歴が必須)
//   history  … 操作履歴(イベント管理者専用)
//
// ■ 書き込むのは cloakSettings / cloakItems / cloakItems/{id}/history だけ。participants・programAttendances・events は読むだけで、
//   項目を追加しない。それらは transaction の外で読む(transactionで読むとロックになり、同時刻の入場受付を待たせるため)。
// ■ 文書ID: cloakSettings/{eventId}、cloakItems/{eventId}_{管理番号}。管理番号には「_」を許さないので、イベントと番号の組と1対1になる。
//   同じ番号は同じ文書になるため、公演間でも・返却後や取消後でも、同じイベントで二度と使われない。
//   例外は、イベント管理者が「実際には使用していない」と確認して理由を記録した、取消済みの番号だけ(返却の記録がある番号は不可)。
// ■ 使える番号は、このイベントで発行した番号札だけ(cloak_tags.js)。QRは照合コードで検証する。
//   照合コードは用途(預かり品取付用・お客様控え)ごとに違う。どちらの札が必要かは操作ごとにサーバーが決めるので、
//   同じ札を2回読んでも、2枚を逆に読んでも、預かり・返却は成立しない。
//   番号の手入力はQRの破損などの例外で、履歴のverificationに manual と残る。
// ■ 番号の先頭の0は区別しない(「001」と「1」は同じ番号札として扱う)。表示は登録した表記のまま。
// ■ 保管上限: cloakSettings.storedCount(現在の保管数)を同じtransactionで増減する。全端末の操作がこの文書で直列になり、同時登録でも超えない。
// ■ 再送: クライアントが作る operationId を履歴の文書ID(op-{operationId})に使う。同じ操作の再送は、書き込まずに現在の状態を返す。
// ■ 正式な日時はサーバー時刻。紙台帳からの入力だけ、実際の日時(入力値)と入力日時(サーバー時刻)を分けて記録する。
// ■ 氏名・メールは複製しない(participantIdで参照する)。ログにも出さない。メールは送信しない。
// ■ 認可は index.js の confirmedEventCallable(eventStaff / eventManager)。受付キー端末(アカウントなし)からは使えない。

const {createHash, randomBytes, timingSafeEqual} = require("node:crypto");
const {ApiError} = require("./api_error");
const {isConfirmedFlow} = require("../flow");
const {isValidParticipantId, isValidProgramId} = require("../programs");
const {passProblem} = require("./pass_api");
const {displayPrograms, buildProgramItems} = require("./mail_view_model");
const {retryTransaction} = require("./transaction_retry");
const {MAX_TAG, USE, USE_NAMES, tagLabel, verifyTagCode, tagUrl, addRange, isIssued} = require("./cloak_tags");

const SETTINGS = "cloakSettings";
const ITEMS = "cloakItems";
const EVENT_ID_PATTERN = /^[A-Za-z0-9_-]{1,128}$/;
const PUBLIC_ID_PATTERN = /^pub_[A-Za-z0-9_-]{20,128}$/;
const OPERATION_ID_PATTERN = /^[A-Za-z0-9-]{16,64}$/;
const ITEM_TYPE_ID_PATTERN = /^type-[a-z0-9]{1,32}$/;
const TAG_PATTERN = /^[A-Z0-9]+(-[A-Z0-9]+)*$/;
const MAX_TAG_LENGTH = 20;
const MAX_ITEMS_PER_DEPOSIT = 10;
const MAX_ITEM_TYPES = 20;
const MAX_TYPE_NAME = 30;
const MAX_CAPACITY = 9999;
const MAX_REASON = 200;
const MAX_BOARD_ITEMS = 5000;
const CLOCK_SKEW_MS = 60 * 1000;
const STATUS = Object.freeze({stored: "stored", returned: "returned", cancelled: "cancelled", released: "released"});
// 件数の集計では、再使用を許可した番号(released)も取消として数える
const bucketOf = (status) => (status === STATUS.released ? STATUS.cancelled : status);
const SOURCE = Object.freeze({normal: "normal", ledger: "ledger"});

const invalid = (code) => new ApiError("invalid-argument", "入力内容を確認してください。", {code});
const refuse = (code, message, extra = {}) => new ApiError("failed-precondition", message, {code, ...extra});
const digest = (value) => createHash("sha256").update(JSON.stringify(value)).digest("hex");
const canManage = (identity) => Boolean(identity) && (identity.systemAdmin === true || identity.role === "event_manager");
const has = (object, key) => Object.prototype.hasOwnProperty.call(object, key);

const iso = (value) => {
  const date = value && typeof value.toDate === "function" ? value.toDate() : value instanceof Date ? value : null;
  return date && !Number.isNaN(date.getTime()) ? date.toISOString() : null;
};

function parseKeys(data, allowed) {
  if (data === null || typeof data !== "object" || Array.isArray(data)) throw invalid("not-object");
  if (Object.keys(data).some((key) => !allowed.includes(key))) throw invalid("unknown-key");
  if (typeof data.eventId !== "string" || !EVENT_ID_PATTERN.test(data.eventId)) throw invalid("invalid-event-id");
  return data;
}

/// 管理番号の正規化。全角→半角、小文字→大文字、空白と横棒の表記ゆれを吸収する。keyは先頭の0を除いた照合用。不正ならnull。
function normalizeTag(value) {
  if (typeof value !== "string" || value.length > 100) return null;
  const tagNumber = value.normalize("NFKC").replace(/[‐‑‒–—―−ー]/g, "-").replace(/\s+/g, "").toUpperCase();
  if (tagNumber.length > MAX_TAG_LENGTH || !TAG_PATTERN.test(tagNumber)) return null;
  return {tagNumber, key: tagNumber.replace(/\d+/g, (digits) => digits.replace(/^0+(?=\d)/, ""))};
}

const itemDocId = (eventId, tagKey) => `${eventId}_${tagKey}`;

function requireTag(value) {
  const tag = normalizeTag(value);
  if (!tag) throw invalid("invalid-tag-number");
  return /^\d+$/.test(tag.key) ? {...tag, tagNumber: tagLabel(tag.key)} : tag; // 表示は番号札の表記(3桁以上)にそろえる
}

function requireCode(value) {
  if (value !== undefined && (typeof value !== "string" || value.length > 100)) throw invalid("invalid-tag-code");
  return value;
}

/// 番号札1枚の指定 {tagNumber, tagCode(QRで読んだ場合)}
function requireScannedTag(value, code) {
  if (!value || typeof value !== "object" || Object.keys(value).some((k) => !["tagNumber", "tagCode"].includes(k))) throw invalid(code);
  return {...requireTag(value.tagNumber), code: requireCode(value.tagCode)};
}

/// このイベントで発行した、必要な用途(use)の番号札であることを確認する。raw: 設定文書そのもの(秘密値を含む)
function checkTag(raw, eventId, tag, use) {
  const settings = raw || {};
  const genuine = (as) => /^\d+$/.test(tag.key) && verifyTagCode(settings.tagSecret, eventId, as, tag.key, tag.code);
  if (tag.code !== undefined && !genuine(use)) {
    const other = use === USE.item ? USE.stub : USE.item;
    if (genuine(other)) throw refuse("tag-wrong-use", `これは「${USE_NAMES[other]}」の番号札です。「${USE_NAMES[use]}」の番号札を読み取ってください。`);
    throw refuse("tag-invalid", "このイベントで発行した番号札ではありません。使用しないでください。");
  }
  if (!isIssued(settingsOf(settings).tagRanges, tag.key)) throw refuse("tag-not-issued", `管理番号 ${tag.tagNumber} の番号札は、このイベントで発行していません。`);
}

const entryOf = (tags) => (tags.every((t) => t.code !== undefined) ? "qr" : "manual");

function requireOperationId(value) {
  if (typeof value !== "string" || !OPERATION_ID_PATTERN.test(value)) throw invalid("invalid-operation-id");
  return value;
}

function requireReason(value) {
  const reason = typeof value === "string" ? value.trim() : "";
  if (reason === "" || reason.length > MAX_REASON) throw invalid("reason-required");
  return reason;
}

function requireSequence(value) {
  if (!Number.isInteger(value) || value < 1) throw invalid("invalid-expected-sequence");
  return value;
}

function parseItems(value) {
  if (!Array.isArray(value) || value.length < 1 || value.length > MAX_ITEMS_PER_DEPOSIT) throw invalid("invalid-items");
  const items = value.map((item) => {
    if (!item || typeof item !== "object" || Object.keys(item).some((k) => !["tagNumber", "tagCode", "itemTypeId"].includes(k))) throw invalid("invalid-items");
    if (typeof item.itemTypeId !== "string" || !ITEM_TYPE_ID_PATTERN.test(item.itemTypeId)) throw invalid("invalid-item-type");
    return {...requireTag(item.tagNumber), code: requireCode(item.tagCode), itemTypeId: item.itemTypeId};
  });
  if (new Set(items.map((i) => i.key)).size !== items.length) throw invalid("duplicate-tag-in-request");
  return items;
}

function parseIds(data) {
  if (!isValidParticipantId(data.participantId)) throw invalid("invalid-participant-id");
  if (data.publicId !== undefined && (typeof data.publicId !== "string" || !PUBLIC_ID_PATTERN.test(data.publicId))) throw invalid("invalid-public-id");
  if (data.programId !== undefined && !isValidProgramId(data.programId)) throw invalid("invalid-program-id");
}

function samePublicId(left, right) {
  const a = Buffer.from(String(left));
  const b = Buffer.from(String(right));
  return a.length === b.length && timingSafeEqual(a, b);
}

function settingsOf(data) {
  const s = data || {};
  return {
    enabled: s.enabled === true,
    capacity: Number.isInteger(s.capacity) ? s.capacity : null,
    itemTypes: Array.isArray(s.itemTypes) ? s.itemTypes.map(({itemTypeId, name}) => ({itemTypeId, name})) : [],
    revision: Number.isInteger(s.revision) ? s.revision : 0,
    storedCount: Number.isInteger(s.storedCount) ? s.storedCount : 0,
    returnedCount: Number.isInteger(s.returnedCount) ? s.returnedCount : 0,
    cancelledCount: Number.isInteger(s.cancelledCount) ? s.cancelledCount : 0,
    activity: Number.isInteger(s.activity) ? s.activity : 0,
    tagRanges: Array.isArray(s.tagRanges) ? s.tagRanges.map(({from, to}) => ({from, to})) : [],
  };
}

const DISABLED = () => refuse("cloak-disabled", "このイベントではクローク管理を使用していません。");
const NOT_FOUND = () => new ApiError("not-found", "この管理番号の預かり品は見つかりません。", {code: "item-not-found"});
const UNAVAILABLE = () => refuse("participant-unavailable", "この参加者を確認できませんでした。QRと対象イベントを確認してください。");
const CHANGED = () => new ApiError("aborted", "ほかの端末でこの預かり品が更新されました。最新の状態を確認してください。", {code: "item-changed"});

// 同じイベントの操作は、同じFunctionsインスタンス内では順番に実行する(互いのロックを待つ競合を減らし、混雑時の応答を速くする)。
// 正しさの根拠ではない。別インスタンスからの同時操作も含め、上限・重複の防止はFirestoreのtransactionが保証する。
const queues = new Map();
async function inTurn(key, run) {
  const previous = queues.get(key) || Promise.resolve();
  const current = previous.then(run);
  const tail = current.catch(() => {});
  queues.set(key, tail);
  try {
    return await current;
  } finally {
    if (queues.get(key) === tail) queues.delete(key);
  }
}

function createCloakApi({getDb, serverTimestamp, getAppBaseUrl, logger, now = () => Date.now(), serializeLocally = true}) {
  const log = logger || console;
  const queued = serializeLocally ? inTurn : (key, run) => run();
  const settingsRef = (db, eventId) => db.collection(SETTINGS).doc(eventId);
  const itemRef = (db, eventId, key) => db.collection(ITEMS).doc(itemDocId(eventId, key));
  const historyRef = (ref, operationId) => ref.collection("history").doc(`op-${operationId}`);

  async function loadEvent(db, eventId) {
    const snapshot = await db.collection("events").doc(eventId).get();
    const event = snapshot.exists ? snapshot.data() : null;
    if (!event || !isConfirmedFlow(event)) throw refuse("invalid-event", "新方式のイベントを確認できませんでした。");
    return event;
  }

  async function requireEnabled(db, eventId) {
    const [event, snapshot] = await Promise.all([loadEvent(db, eventId), settingsRef(db, eventId).get()]);
    const settings = settingsOf(snapshot.data());
    if (!settings.enabled) throw DISABLED();
    return {event, settings, raw: snapshot.data()};
  }

  // ---- 参加者(読むだけ) -------------------------------------------------------------------------------
  // 戻り値: null(このイベントの参加者ではない・QRが違う) または {participantId, name, …, problem, programs}
  //   problem: 新しく預かれない理由(取消済み・取込未確定など)。預かり済みの品の返却は、これに関係なくできる。
  async function loadPerson(db, event, {eventId, participantId, publicId}) {
    const snapshot = await db.collection("participants").doc(participantId).get();
    const participant = snapshot.exists ? snapshot.data() : null;
    if (!participant || participant.eventId !== eventId) return null;
    if (publicId !== undefined && !samePublicId(participant.publicId, publicId)) return null;
    const attendances = (await db.collection("programAttendances").where("participantId", "==", participantId).get()).docs
      .map((d) => d.data()).filter((a) => a.eventId === eventId && a.entitlementStatus !== "revoked");
    const batchIds = [...new Set([participant.importBatchId, ...attendances.filter((a) => a.identityVersion).map((a) => a.importBatchId)]
      .filter((id) => typeof id === "string" && id !== ""))];
    const batches = new Map();
    if (batchIds.length > 0) {
      const snaps = await db.getAll(...batchIds.map((id) => db.collection("importBatches").doc(id)));
      snaps.forEach((s, i) => batches.set(batchIds[i], s.exists ? s.data() : null));
    }
    const committed = (id) => { const b = batches.get(id); return Boolean(b) && b.eventId === eventId && b.status === "committed"; };
    const valid = attendances.filter((a) => !a.identityVersion || !a.importBatchId || committed(a.importBatchId));
    // 受付と同じ判定(pass_api.passProblem)。QRの照合は上で済ませている。
    const base = passProblem({participant, event, batch: batches.get(participant.importBatchId) || null, publicId: participant.publicId, eventId});
    const programs = buildProgramItems({programs: displayPrograms(eventId, event), attendances: valid, eventId, participantId}).items
      .map((p) => ({programId: p.programId, name: p.name, ...(p.timeText ? {timeText: p.timeText} : {}), checkedIn: p.attendance.checkedIn === true}));
    return {
      participantId, name: typeof participant.name === "string" ? participant.name : "",
      kana: typeof participant.kana === "string" ? participant.kana : "",
      sourceReference: participant.sourceReference == null ? "" : String(participant.sourceReference),
      baseProblem: base, problem: base || (programs.length === 0 ? "no-active-qualification" : null), programs,
    };
  }

  function chooseProgram(person, programId) {
    if (programId !== undefined) {
      if (!person.programs.some((p) => p.programId === programId)) throw refuse("program-unavailable", "この参加者は、選んだ公演の参加資格がありません。");
      return programId;
    }
    if (person.programs.length > 1) throw refuse("program-required", "どの公演で預かるかを選んでください。");
    return person.programs.length === 1 ? person.programs[0].programId : null;
  }

  // 番号を再使用できるようにしてよいか: 取消済みで、返却の記録が一度もないものだけ
  const canRelease = (item) => item.status === STATUS.cancelled && item.everReturned !== true;

  // ---- 表示用 ------------------------------------------------------------------------------------------
  function itemView(data) {
    return {
      tagNumber: data.tagNumber, status: data.status, sequence: data.historySequence,
      itemTypeId: data.itemTypeId, itemTypeName: data.itemTypeName, participantId: data.participantId, programId: data.programId || null,
      depositedAt: iso(data.depositedAt), depositSource: data.depositSource,
      returnedAt: iso(data.returnedAt), returnSource: data.returnSource || null, stubLost: data.stubLost === true,
      releasable: canRelease(data),
      ...(data.replacedBy ? {replacedBy: data.replacedBy} : {}),
    };
  }

  // 操作後の状態(サーバー時刻が確定した値)を読み直して返す
  async function resultOf(db, eventId, keys, replay) {
    const [settings, ...items] = await db.getAll(settingsRef(db, eventId), ...keys.map((k) => itemRef(db, eventId, k)));
    const s = settingsOf(settings.data());
    return {replay, items: items.filter((i) => i.exists).map((i) => itemView(i.data())), storedCount: s.storedCount, capacity: s.capacity};
  }

  // ---- 設定 --------------------------------------------------------------------------------------------
  async function getSettings({identity, data}) {
    const {eventId} = parseKeys(data, ["eventId"]);
    const db = getDb();
    const [event, snapshot] = await Promise.all([loadEvent(db, eventId), settingsRef(db, eventId).get()]);
    return {
      eventId, eventName: typeof event.eventName === "string" ? event.eventName : "", ...settingsOf(snapshot.data()), canManage: canManage(identity),
      programs: displayPrograms(eventId, event).sort((a, b) => a.order - b.order).map(({programId, name}) => ({programId, name})),
    };
  }

  function parseItemTypes(value) {
    if (!Array.isArray(value) || value.length > MAX_ITEM_TYPES) throw invalid("invalid-item-types");
    const types = value.map((t) => {
      if (!t || typeof t !== "object" || Object.keys(t).some((k) => !["itemTypeId", "name"].includes(k))) throw invalid("invalid-item-types");
      const name = typeof t.name === "string" ? t.name.trim() : "";
      if (name === "" || name.length > MAX_TYPE_NAME) throw invalid("invalid-item-type-name");
      if (t.itemTypeId !== undefined && (typeof t.itemTypeId !== "string" || !ITEM_TYPE_ID_PATTERN.test(t.itemTypeId))) throw invalid("invalid-item-type");
      return {itemTypeId: t.itemTypeId || null, name};
    });
    if (new Set(types.map((t) => t.name.normalize("NFKC").toLowerCase())).size !== types.length) throw invalid("duplicate-item-type");
    const ids = types.map((t) => t.itemTypeId).filter(Boolean);
    if (new Set(ids).size !== ids.length) throw invalid("duplicate-item-type");
    return types;
  }

  async function updateSettings({identity, data}) {
    const input = parseKeys(data, ["eventId", "enabled", "capacity", "itemTypes", "expectedRevision"]);
    if (typeof input.enabled !== "boolean") throw invalid("invalid-enabled");
    if (!Number.isInteger(input.expectedRevision) || input.expectedRevision < 0) throw invalid("invalid-revision");
    if (!Number.isInteger(input.capacity) || input.capacity < 1 || input.capacity > MAX_CAPACITY) throw invalid("invalid-capacity");
    const types = parseItemTypes(input.itemTypes);
    if (input.enabled && types.length === 0) throw invalid("item-type-required");
    const db = getDb();
    await loadEvent(db, input.eventId);
    const ref = settingsRef(db, input.eventId);
    // 新しい種別のIDは再実行しても同じになるよう、transactionの外で決める
    const itemTypes = types.map((t) => ({itemTypeId: t.itemTypeId || `type-${randomBytes(6).toString("hex")}`, name: t.name}));
    await retryTransaction(db, async (tx) => {
      const snapshot = await tx.get(ref);
      const current = settingsOf(snapshot.data());
      if (current.revision !== input.expectedRevision) {
        throw new ApiError("aborted", "ほかの操作で設定が変更されています。最新の内容を読み込み直してください。", {code: "settings-changed"});
      }
      const known = new Set(current.itemTypes.map((t) => t.itemTypeId));
      if (types.some((t) => t.itemTypeId && !known.has(t.itemTypeId))) throw invalid("invalid-item-type");
      // 無効にすると返却もできなくなるため、預かり中の品がある間は無効にしない
      if (!input.enabled && current.storedCount > 0) {
        throw refuse("items-still-stored", "返却していない預かり品があるため、無効にできません。", {storedCount: current.storedCount});
      }
      const next = {eventId: input.eventId, enabled: input.enabled, capacity: input.capacity, itemTypes, revision: current.revision + 1,
        updatedAt: serverTimestamp(), updatedBy: identity.uid};
      if (snapshot.exists) tx.update(ref, next);
      else tx.create(ref, {...next, storedCount: 0, returnedCount: 0, cancelledCount: 0, activity: 0, createdAt: serverTimestamp(), createdBy: identity.uid});
    });
    log.info("cloak settings updated", {eventId: input.eventId, enabled: input.enabled, capacity: input.capacity, uid: identity.uid});
    return getSettings({identity, data: {eventId: input.eventId}});
  }

  // ---- 番号札 ------------------------------------------------------------------------------------------
  function tagRange(input) {
    const {from, to} = input;
    if (![from, to].every((n) => Number.isInteger(n) && n >= 1 && n <= MAX_TAG) || from > to) throw invalid("invalid-tag-range");
    return {from, to};
  }

  // 発行済みの番号札のうち、指定した範囲のもの(QRの文字列つき)
  async function getTags({data}) {
    const input = parseKeys(data, ["eventId", "from", "to"]);
    const {from, to} = tagRange(input);
    const db = getDb();
    const [event, snapshot] = await Promise.all([loadEvent(db, input.eventId), settingsRef(db, input.eventId).get()]);
    const raw = snapshot.data() || {};
    const {tagRanges} = settingsOf(raw);
    const tags = [];
    for (const r of tagRanges) {
      for (let number = Math.max(r.from, from); number <= Math.min(r.to, to); number += 1) {
        const url = (use) => tagUrl({appBaseUrl: getAppBaseUrl(), secret: raw.tagSecret, eventId: input.eventId, use, number});
        tags.push({tagNumber: tagLabel(number), itemUrl: url(USE.item), stubUrl: url(USE.stub)});
      }
    }
    return {eventName: typeof event.eventName === "string" ? event.eventName : "", tagRanges, tags};
  }

  // 範囲を発行する。発行済みの番号を含んでいてもよい(番号もQRも変わらない)。保管上限とは無関係。
  async function issueTags({identity, data}) {
    const input = parseKeys(data, ["eventId", "from", "to"]);
    const {from, to} = tagRange(input);
    const db = getDb();
    await loadEvent(db, input.eventId);
    const ref = settingsRef(db, input.eventId);
    const freshSecret = randomBytes(32).toString("base64");
    await retryTransaction(db, async (tx) => {
      const snapshot = await tx.get(ref);
      if (!snapshot.exists) throw refuse("settings-required", "先にクローク設定を保存してください。");
      const raw = snapshot.data();
      tx.update(ref, {tagRanges: addRange(settingsOf(raw).tagRanges, from, to), tagSecret: raw.tagSecret || freshSecret,
        tagsIssuedAt: serverTimestamp(), tagsIssuedBy: identity.uid});
    });
    log.info("cloak tags issued", {eventId: input.eventId, from, to, uid: identity.uid});
    return getTags({data: input});
  }

  // ---- 参照 --------------------------------------------------------------------------------------------
  // 参加者(QR・検索)または管理番号から調べる。資格を取り消された参加者も、預かり品があれば返却のため表示する。
  async function lookup({data}) {
    const input = parseKeys(data, ["eventId", "participantId", "publicId", "tagNumber", "tagCode", "forDeposit"]);
    if ((input.participantId === undefined) === (input.tagNumber === undefined)) throw invalid("invalid-lookup");
    if (input.tagNumber !== undefined && input.publicId !== undefined) throw invalid("invalid-lookup");
    if (input.tagNumber === undefined && (input.tagCode !== undefined || input.forDeposit !== undefined)) throw invalid("invalid-lookup");
    const tag = input.tagNumber === undefined ? null : {...requireTag(input.tagNumber), code: requireCode(input.tagCode)};
    if (!tag) parseIds(input);
    const db = getDb();
    const {event, settings, raw} = await requireEnabled(db, input.eventId);
    if (tag) checkTag(raw, input.eventId, tag, input.forDeposit === true ? USE.item : USE.stub); // 預かりは取付用、返却の最初は控え
    let participantId = input.participantId;
    if (tag) {
      const snapshot = await itemRef(db, input.eventId, tag.key).get();
      // これから預かる番号札の確認(確定時にも、同じ条件をtransactionで確認する)
      if (input.forDeposit === true) {
        if (snapshot.exists && snapshot.data().status !== STATUS.released) throw tagInUse([tag.tagNumber]);
        return {tagNumber: tag.tagNumber, items: [], canDeposit: true, storedCount: settings.storedCount, capacity: settings.capacity};
      }
      if (!snapshot.exists || snapshot.data().eventId !== input.eventId) throw NOT_FOUND();
      participantId = snapshot.data().participantId;
    }
    const [person, owned] = await Promise.all([
      loadPerson(db, event, {eventId: input.eventId, participantId, publicId: input.publicId}),
      db.collection(ITEMS).where("participantId", "==", participantId).get(),
    ]);
    const items = owned.docs.map((d) => d.data()).filter((i) => i.eventId === input.eventId).map(itemView)
      .sort((a, b) => (a.tagNumber < b.tagNumber ? -1 : 1));
    if (!tag && (!person || (person.baseProblem && items.length === 0))) throw UNAVAILABLE();
    return {
      ...(person ? {participant: {participantId, name: person.name, kana: person.kana, sourceReference: person.sourceReference, programs: person.programs}} : {}),
      canDeposit: Boolean(person) && person.problem === null, items,
      ...(tag ? {tagNumber: items.find((i) => normalizeTag(i.tagNumber).key === tag.key).tagNumber} : {}),
      storedCount: settings.storedCount, capacity: settings.capacity,
    };
  }

  async function loadItems(db, eventId) {
    const snapshot = await db.collection(ITEMS).where("eventId", "==", eventId).limit(MAX_BOARD_ITEMS + 1).get();
    if (snapshot.size > MAX_BOARD_ITEMS) throw refuse("too-large", "預かり品が多すぎるため表示できません。");
    return snapshot.docs;
  }

  async function board({identity, data}) {
    const {eventId} = parseKeys(data, ["eventId"]);
    const db = getDb();
    const manager = canManage(identity);
    const [{settings}, docs] = await Promise.all([requireEnabled(db, eventId), loadItems(db, eventId)]);
    const items = docs.map((d) => d.data());
    const ids = [...new Set(items.map((i) => i.participantId))];
    const people = new Map();
    for (let i = 0; i < ids.length; i += 300) {
      const refs = ids.slice(i, i + 300).map((id) => db.collection("participants").doc(id));
      const snaps = await db.getAll(...refs, {fieldMask: ["eventId", "name", "kana", "sourceReference", ...(manager ? ["email"] : [])]});
      for (const s of snaps) if (s.exists && s.data().eventId === eventId) people.set(s.id, s.data());
    }
    const count = (status) => items.filter((i) => bucketOf(i.status) === status).length;
    const stored = count(STATUS.stored);
    if (stored !== settings.storedCount) log.warn("cloak count mismatch", {eventId, stored, counter: settings.storedCount});
    return {
      eventId, activity: settings.activity, capacity: settings.capacity,
      counts: {stored, returned: count(STATUS.returned), cancelled: count(STATUS.cancelled), total: stored + count(STATUS.returned)},
      items: items.map((i) => {
        const p = people.get(i.participantId);
        return {...itemView(i), participantName: p && p.name ? p.name : "", kana: p && p.kana ? p.kana : "",
          sourceReference: p && p.sourceReference != null ? String(p.sourceReference) : "",
          // 連絡先は、未返却者へ連絡するイベント管理者だけに、保管中の品についてだけ返す
          ...(manager && i.status === STATUS.stored && p && p.email ? {email: p.email} : {})};
      }).sort((a, b) => (a.depositedAt < b.depositedAt ? -1 : a.depositedAt > b.depositedAt ? 1 : a.tagNumber < b.tagNumber ? -1 : 1)),
    };
  }

  async function history({data}) {
    const input = parseKeys(data, ["eventId", "tagNumber"]);
    const tag = input.tagNumber === undefined ? null : requireTag(input.tagNumber);
    const db = getDb();
    await requireEnabled(db, input.eventId);
    let refs;
    if (tag) {
      const snapshot = await itemRef(db, input.eventId, tag.key).get();
      if (!snapshot.exists) throw NOT_FOUND();
      refs = [snapshot.ref];
    } else refs = (await loadItems(db, input.eventId)).map((d) => d.ref);
    const rows = [];
    for (let i = 0; i < refs.length; i += 50) {
      const snaps = await Promise.all(refs.slice(i, i + 50).map((r) => r.collection("history").get()));
      for (const s of snaps) rows.push(...s.docs.map((d) => d.data()));
    }
    // 担当者はメールアドレスで示す(任命の記録から引く。uidは返さない)
    const labels = new Map((await db.collection("eventAssignments").where("eventId", "==", input.eventId).get()).docs
      .map((d) => d.data()).filter((a) => typeof a.email === "string").map((a) => [a.uid, a.email]));
    const unknown = [...new Set(rows.map((r) => r.changedBy))].filter((uid) => typeof uid === "string" && uid !== "" && !uid.includes("/") && !labels.has(uid));
    if (unknown.length > 0) {
      const roles = await db.getAll(...unknown.map((uid) => db.collection("accessRoles").doc(uid)));
      roles.forEach((r, i) => labels.set(unknown[i], r.exists && r.data().role === "admin" ? "システム管理者" : "(不明)"));
    }
    return {entries: rows.map((r) => ({
      tagNumber: r.tagNumber, sequence: r.sequence, action: r.action, source: r.source, reason: r.reason || null, verification: r.verification || null,
      occurredAt: iso(r.occurredAt), changedAt: iso(r.changedAt), actor: labels.get(r.changedBy) || "(不明)", before: r.before || null, after: r.after,
      overCapacity: r.overCapacity === true,
    })).sort((a, b) => (a.changedAt < b.changedAt ? -1 : a.changedAt > b.changedAt ? 1 : a.tagNumber < b.tagNumber ? -1 : a.tagNumber > b.tagNumber ? 1 : a.sequence - b.sequence))};
  }

  // ---- 書込み(共通) -----------------------------------------------------------------------------------
  const auditOf = (item) => ({
    status: item.status, participantId: item.participantId, itemTypeId: item.itemTypeId, itemTypeName: item.itemTypeName, programId: item.programId || null,
    depositedAt: item.depositedAt || null, returnedAt: item.returnedAt || null,
  });

  // 1つの操作を実行する。keys: 対象の管理番号(照合用)。apply({settings, items}) は {changes:[{key, before, next}]} を返す。
  // 保管数・返却済み・取消の件数は、変更前後の状態から計算して同じtransactionで更新する。
  // 再送(同じoperationId)なら何も書かずに現在の状態を返す。違う内容で同じoperationIdが来たら拒否する。
  async function execute({identity, eventId, operationId, requestHash, keys, action, source = SOURCE.normal, reason = null, verification = null, apply}) {
    const db = getDb();
    const sRef = settingsRef(db, eventId);
    const refs = keys.map((k) => itemRef(db, eventId, k));
    const replay = await queued(eventId, () => retryTransaction(db, async (tx) => {
      const snaps = await tx.getAll(sRef, ...refs, ...refs.map((r) => historyRef(r, operationId)));
      const previous = snaps.slice(1 + refs.length).filter((s) => s.exists);
      if (previous.length > 0) {
        if (previous.length !== refs.length || previous.some((s) => s.data().requestHash !== requestHash)) {
          throw refuse("operation-conflict", "この操作は別の内容で登録済みです。最新の状態を確認してください。");
        }
        return true;
      }
      const settings = settingsOf(snaps[0].data());
      if (!settings.enabled) throw DISABLED();
      const items = snaps.slice(1, 1 + refs.length).map((s) => (s.exists ? s.data() : null));
      const {changes, overCapacity = false} = apply({settings, items, raw: snaps[0].data()});
      const counts = {stored: settings.storedCount, returned: settings.returnedCount, cancelled: settings.cancelledCount};
      const stamp = serverTimestamp();
      for (const {key, before, next} of changes) {
        const ref = itemRef(db, eventId, key);
        const sequence = (before ? before.historySequence : 0) + 1;
        const values = {...next, historySequence: sequence, updatedAt: stamp, updatedBy: identity.uid};
        if (before) tx.update(ref, values);
        else tx.create(ref, {eventId, ...values, createdAt: stamp, createdBy: identity.uid});
        const after = {...(before || {}), ...next};
        if (before) counts[bucketOf(before.status)] -= 1;
        counts[bucketOf(after.status)] += 1;
        const occurredAt = action === "return" || action === "return-stub-lost" || action === "ledger-return" ? after.returnedAt :
          action === "deposit" || action === "ledger-deposit" ? after.depositedAt : stamp;
        tx.create(historyRef(ref, operationId), {
          eventId, tagNumber: after.tagNumber, action, sequence, operationId, requestHash, source, reason, verification, occurredAt,
          before: before ? auditOf(before) : null, after: auditOf(after), ...(overCapacity ? {overCapacity: true} : {}),
          changedBy: identity.uid, changedAt: stamp,
        });
      }
      if (Object.values(counts).some((n) => n < 0)) throw refuse("count-invalid", "保管数を確認できませんでした。イベント管理者へ連絡してください。");
      tx.update(sRef, {storedCount: counts.stored, returnedCount: counts.returned, cancelledCount: counts.cancelled, activity: settings.activity + 1});
      return false;
    }));
    log.info("cloak operation", {eventId, action, count: keys.length, replay, uid: identity.uid});
    return resultOf(db, eventId, keys, replay);
  }

  // 上限の確認。通常の預かりは止める。イベント管理者の紙台帳入力・返却の取消は、警告を確認したうえで通す(実物が既に保管場所にあるため)。
  function checkCapacity(settings, add, {confirmed, allowOver}) {
    if (settings.storedCount + add <= settings.capacity) return false;
    const detail = {capacity: settings.capacity, storedCount: settings.storedCount};
    if (!allowOver) throw refuse("capacity-reached", `保管上限(${settings.capacity}点)に達しているため、預かれません。`, detail);
    if (confirmed !== true) throw refuse("over-capacity-confirmation", `保管上限(${settings.capacity}点)を超えます。内容を確認してください。`, detail);
    return true;
  }

  const typeOf = (settings, id) => {
    const type = settings.itemTypes.find((t) => t.itemTypeId === id);
    if (!type) throw refuse("item-type-unavailable", "預かり品の種別が変更されました。画面を開き直してください。");
    return {itemTypeId: type.itemTypeId, itemTypeName: type.name};
  };

  const tagInUse = (numbers) => new ApiError("already-exists", `管理番号 ${numbers.join("、")} は使用済みです。別の番号札を使ってください。`, {code: "tag-in-use", tagNumbers: numbers});

  function newItems({raw, eventId, settings, items, tags, person, programId, source, depositedAt, returnedAt = null}) {
    for (const t of tags) checkTag(raw, eventId, t, USE.item);
    const used = tags.filter((_, i) => items[i] && items[i].status !== STATUS.released).map((t) => t.tagNumber);
    if (used.length > 0) throw tagInUse(used);
    return tags.map((t, i) => ({key: t.key, before: items[i], next: {
      tagNumber: t.tagNumber, ...typeOf(settings, t.itemTypeId), participantId: person.participantId, programId,
      status: returnedAt ? STATUS.returned : STATUS.stored, depositedAt, depositSource: source, depositRecordedAt: serverTimestamp(),
      returnedAt, returnSource: returnedAt ? source : null, returnRecordedAt: returnedAt ? serverTimestamp() : null, stubLost: false,
      everReturned: Boolean(returnedAt), replacedBy: null, replaces: null,
    }}));
  }

  function requireNotCancelled(item) {
    if (bucketOf(item.status) === STATUS.cancelled) throw refuse("already-cancelled", "この預かりは取り消されています。");
  }

  function requireStored(item, expectedSequence) {
    if (!item) throw NOT_FOUND();
    if (item.status === STATUS.returned) throw refuse("already-returned", "この預かり品は返却済みです。", {returnedAt: iso(item.returnedAt)});
    requireNotCancelled(item);
    if (expectedSequence !== undefined && item.historySequence !== expectedSequence) throw CHANGED();
    return item;
  }

  // ---- 預かり ------------------------------------------------------------------------------------------
  async function deposit({identity, data}) {
    const input = parseKeys(data, ["eventId", "operationId", "participantId", "publicId", "programId", "items"]);
    const operationId = requireOperationId(input.operationId);
    parseIds(input);
    const tags = parseItems(input.items);
    const db = getDb();
    const event = await loadEvent(db, input.eventId);
    const person = await loadPerson(db, event, input);
    return execute({
      identity, eventId: input.eventId, operationId, action: "deposit", keys: tags.map((t) => t.key),
      verification: `${input.publicId === undefined ? "search" : "qr"}+tag-${entryOf(tags)}`,
      requestHash: digest(["deposit", input.participantId, input.publicId || null, input.programId || null, tags.map((t) => [t.key, t.code || null, t.itemTypeId])]),
      apply: ({settings, items, raw}) => {
        if (!person || person.baseProblem) throw UNAVAILABLE();
        if (person.problem) throw refuse("no-active-qualification", "有効な参加資格がないため、新しく預かれません。");
        const programId = chooseProgram(person, input.programId);
        const changes = newItems({raw, eventId: input.eventId, settings, items, tags, person, programId, source: SOURCE.normal, depositedAt: serverTimestamp()});
        checkCapacity(settings, tags.length, {allowOver: false});
        return {changes};
      },
    });
  }

  // ---- 返却 --------------------------------------------------------------------------------------------
  // お客様控え(stubTag)と預かり品に付けた番号札(itemTag)の一致、参加者の確認(QRの一致、または本人確認)がすべて必須。
  // 番号札はどちらもQRの照合コードで、用途も含めて検証する。QRが破損した側だけ、番号の手入力(tagCodeなし)を認めて履歴に残す。
  async function returnItem({identity, data}) {
    const input = parseKeys(data, ["eventId", "operationId", "stubTag", "itemTag", "participantId", "publicId", "expectedSequence", "identityConfirmed"]);
    const operationId = requireOperationId(input.operationId);
    const stub = requireScannedTag(input.stubTag, "stub-tag-required");
    const tag = requireScannedTag(input.itemTag, "item-tag-required");
    parseIds(input);
    const expectedSequence = requireSequence(input.expectedSequence);
    if (stub.key !== tag.key) throw refuse("tag-mismatch", `お客様控え（${stub.tagNumber}）と預かり品の番号札（${tag.tagNumber}）が一致しません。返却しないでください。`);
    const byQr = input.publicId !== undefined;
    if (!byQr && input.identityConfirmed !== true) throw invalid("identity-confirmation-required");
    const db = getDb();
    if (byQr) {
      const snapshot = await db.collection("participants").doc(input.participantId).get();
      const p = snapshot.exists ? snapshot.data() : null;
      if (!p || p.eventId !== input.eventId || !samePublicId(p.publicId, input.publicId)) throw UNAVAILABLE();
    }
    return execute({
      identity, eventId: input.eventId, operationId, action: "return", keys: [tag.key],
      verification: `${byQr ? "qr" : "identity"}+stub-${entryOf([stub])}+item-${entryOf([tag])}`,
      requestHash: digest(["return", tag.key, stub.code || null, tag.code || null, input.participantId, byQr, expectedSequence]),
      apply: ({raw, items: [item]}) => {
        checkTag(raw, input.eventId, stub, USE.stub);
        checkTag(raw, input.eventId, tag, USE.item);
        if (item && item.participantId !== input.participantId) throw refuse("participant-mismatch", "この番号札は、別の参加者の預かり品です。返却しないでください。");
        const before = requireStored(item, expectedSequence);
        return {changes: [{key: tag.key, before, next: returned(serverTimestamp(), SOURCE.normal)}]};
      },
    });
  }
  const returned = (at, source, stubLost = false) => ({status: STATUS.returned, returnedAt: at, returnSource: source, returnRecordedAt: serverTimestamp(), stubLost, everReturned: true});

  // ---- イベント管理者専用 ------------------------------------------------------------------------------
  function pastDate(value, code) {
    const date = typeof value === "string" && /(Z|[+-]\d{2}:\d{2})$/.test(value) ? new Date(value) : null;
    if (!date || Number.isNaN(date.getTime())) throw invalid(code);
    if (date.getTime() > now() + CLOCK_SKEW_MS) throw invalid("future-time");
    return date;
  }

  const BASE = ["eventId", "operationId", "action", "reason"];
  const ACTIONS = {
    "return-stub-lost": [...BASE, "tagNumber", "expectedSequence", "identityConfirmed"],
    "cancel": [...BASE, "tagNumber", "expectedSequence"],
    "release": [...BASE, "tagNumber", "expectedSequence", "unusedConfirmed"],
    "undo-return": [...BASE, "tagNumber", "expectedSequence", "overCapacityConfirmed"],
    "correct": [...BASE, "tagNumber", "expectedSequence", "changes"],
    "ledger-deposit": [...BASE, "participantId", "programId", "items", "depositedAt", "returnedAt", "overCapacityConfirmed"],
    "ledger-return": [...BASE, "tagNumber", "expectedSequence", "returnedAt"],
  };

  async function manage({identity, data}) {
    if (!canManage(identity)) throw new ApiError("permission-denied", "この操作を行う権限がありません。", {code: "manager-only"});
    if (data === null || typeof data !== "object" || !has(ACTIONS, data.action)) throw invalid("invalid-action");
    const input = parseKeys(data, ACTIONS[data.action]);
    const {action, eventId} = input;
    const operationId = requireOperationId(input.operationId);
    const reason = requireReason(input.reason);
    const common = {identity, eventId, operationId, action, reason};
    const db = getDb();

    if (action === "ledger-deposit") {
      parseIds(input);
      const tags = parseItems(input.items);
      const depositedAt = pastDate(input.depositedAt, "invalid-deposited-at");
      const returnedAt = input.returnedAt === undefined ? null : pastDate(input.returnedAt, "invalid-returned-at");
      if (returnedAt && returnedAt < depositedAt) throw invalid("invalid-time-order");
      const person = await loadPerson(db, await loadEvent(db, eventId), input);
      return execute({
        ...common, source: SOURCE.ledger, keys: tags.map((t) => t.key),
        requestHash: digest([action, input.participantId, input.programId || null, tags.map((t) => [t.key, t.itemTypeId]), depositedAt, returnedAt, reason]),
        apply: ({settings, items, raw}) => {
          // 紙台帳は実際に預かった記録なので、その後に参加資格を取り消された参加者でも登録できる
          if (!person || person.baseProblem) throw UNAVAILABLE();
          const programId = chooseProgram(person, input.programId);
          const changes = newItems({raw, eventId, settings, items, tags, person, programId, source: SOURCE.ledger, depositedAt, returnedAt});
          const overCapacity = !returnedAt && checkCapacity(settings, tags.length, {allowOver: true, confirmed: input.overCapacityConfirmed});
          return {changes, overCapacity};
        },
      });
    }

    const tag = requireTag(input.tagNumber);
    const expectedSequence = requireSequence(input.expectedSequence);
    const one = (extra, apply) => execute({...common, keys: [tag.key], requestHash: digest([action, tag.key, expectedSequence, reason, extra || null]), ...apply});

    if (action === "return-stub-lost") {
      if (input.identityConfirmed !== true) throw invalid("identity-confirmation-required");
      return one(null, {verification: "identity+manager", apply: ({items: [item]}) => {
        const before = requireStored(item, expectedSequence);
        return {changes: [{key: tag.key, before, next: returned(serverTimestamp(), SOURCE.normal, true)}]};
      }});
    }
    if (action === "ledger-return") {
      const returnedAt = pastDate(input.returnedAt, "invalid-returned-at");
      return one(returnedAt, {source: SOURCE.ledger, apply: ({items: [item]}) => {
        const before = requireStored(item, expectedSequence);
        if (returnedAt.getTime() < before.depositedAt.toDate().getTime()) throw invalid("invalid-time-order");
        return {changes: [{key: tag.key, before, next: returned(returnedAt, SOURCE.ledger)}]};
      }});
    }
    if (action === "cancel") {
      return one(null, {apply: ({items: [item]}) => {
        if (!item) throw NOT_FOUND();
        requireNotCancelled(item);
        if (item.historySequence !== expectedSequence) throw CHANGED();
        return {changes: [{key: tag.key, before: item, next: {status: STATUS.cancelled}}]};
      }});
    }
    if (action === "release") {
      // 番号の再使用: 入力の間違いなどで、番号札を実際には使っていないことを確認した場合だけ
      if (input.unusedConfirmed !== true) throw invalid("unused-confirmation-required");
      return one(null, {apply: ({items: [item]}) => {
        if (!item) throw NOT_FOUND();
        if (item.status === STATUS.released) throw refuse("already-released", "この番号は、すでに再使用できます。");
        if (item.status !== STATUS.cancelled) throw refuse("not-cancelled", "先に預かりを取り消してください。");
        if (!canRelease(item)) throw refuse("tag-was-used", "返却の記録がある番号は、再使用できません。");
        if (item.historySequence !== expectedSequence) throw CHANGED();
        return {changes: [{key: tag.key, before: item, next: {status: STATUS.released}}]};
      }});
    }
    if (action === "undo-return") {
      return one(null, {apply: ({settings, items: [item]}) => {
        if (!item) throw NOT_FOUND();
        if (item.status !== STATUS.returned) throw refuse("not-returned", "この預かり品は返却済みではありません。");
        if (item.historySequence !== expectedSequence) throw CHANGED();
        const overCapacity = checkCapacity(settings, 1, {allowOver: true, confirmed: input.overCapacityConfirmed});
        return {overCapacity, changes: [{key: tag.key, before: item,
          next: {status: STATUS.stored, returnedAt: null, returnSource: null, returnRecordedAt: null, stubLost: false}}]};
      }});
    }
    return correct({common, input, tag, expectedSequence});
  }

  // 訂正: 参加者・公演・種別・管理番号と、紙台帳から入力した日時。窓口で記録した正式な日時(サーバー時刻)は変更できない。
  async function correct({common, input, tag, expectedSequence}) {
    const {eventId, action, reason} = common;
    const changes = input.changes;
    const allowed = ["participantId", "programId", "itemTypeId", "tagNumber", "depositedAt", "returnedAt"];
    if (!changes || typeof changes !== "object" || Array.isArray(changes)) throw invalid("invalid-changes");
    if (Object.keys(changes).length === 0 || Object.keys(changes).some((k) => !allowed.includes(k))) throw invalid("invalid-changes");
    if (changes.itemTypeId !== undefined && (typeof changes.itemTypeId !== "string" || !ITEM_TYPE_ID_PATTERN.test(changes.itemTypeId))) throw invalid("invalid-item-type");
    if (changes.participantId !== undefined && !isValidParticipantId(changes.participantId)) throw invalid("invalid-participant-id");
    if (changes.programId !== undefined && !isValidProgramId(changes.programId)) throw invalid("invalid-program-id");
    const newTag = changes.tagNumber === undefined ? null : requireTag(changes.tagNumber);
    if (newTag && newTag.key === tag.key) throw invalid("same-tag-number");
    const depositedAt = changes.depositedAt === undefined ? null : pastDate(changes.depositedAt, "invalid-deposited-at");
    const returnedAt = changes.returnedAt === undefined ? null : pastDate(changes.returnedAt, "invalid-returned-at");

    const db = getDb();
    const event = await loadEvent(db, eventId);
    const needsPerson = changes.participantId !== undefined || changes.programId !== undefined;
    let person = null;
    if (needsPerson) {
      const current = await itemRef(db, eventId, tag.key).get();
      const participantId = changes.participantId || (current.exists ? current.data().participantId : null);
      person = participantId ? await loadPerson(db, event, {eventId, participantId}) : null;
    }
    return execute({
      ...common, keys: [tag.key, ...(newTag ? [newTag.key] : [])],
      requestHash: digest([action, tag.key, expectedSequence, reason, changes]),
      apply: ({settings, raw, items: [item, target]}) => {
        if (!item) throw NOT_FOUND();
        requireNotCancelled(item);
        if (item.historySequence !== expectedSequence) throw CHANGED();
        const next = {};
        if (needsPerson) {
          if (!person || person.baseProblem || (changes.participantId === undefined && person.participantId !== item.participantId)) throw UNAVAILABLE();
          next.participantId = person.participantId;
          next.programId = chooseProgram(person, changes.programId);
        }
        if (changes.itemTypeId !== undefined) Object.assign(next, typeOf(settings, changes.itemTypeId));
        if (depositedAt) {
          if (item.depositSource !== SOURCE.ledger) throw refuse("official-time", "窓口で記録した日時は変更できません。");
          next.depositedAt = depositedAt;
        }
        if (returnedAt) {
          if (item.status !== STATUS.returned || item.returnSource !== SOURCE.ledger) throw refuse("official-time", "窓口で記録した日時は変更できません。");
          next.returnedAt = returnedAt;
        }
        const from = depositedAt || item.depositedAt.toDate();
        const to = returnedAt || (item.returnedAt ? item.returnedAt.toDate() : null);
        if ((depositedAt || returnedAt) && to && to < from) throw invalid("invalid-time-order");
        const audit = (v) => JSON.stringify([v.participantId, v.programId || null, v.itemTypeId, iso(v.depositedAt), iso(v.returnedAt)]);
        if (!newTag && audit({...item, ...next}) === audit(item)) throw refuse("no-change", "変更がありません。");
        if (!newTag) return {changes: [{key: tag.key, before: item, next}]};
        // 番号の訂正: 新しい番号の記録を作り、元の番号は取消済みとして残す(元の番号は、再使用の許可がない限り使えない)
        if (item.status !== STATUS.stored) throw refuse("already-returned", "返却済みの預かり品の番号は変更できません。");
        checkTag(raw, eventId, newTag, USE.item);
        if (target && target.status !== STATUS.released) throw tagInUse([newTag.tagNumber]);
        const {historySequence, createdAt, createdBy, updatedAt, updatedBy, ...copied} = item;
        return {changes: [
          {key: tag.key, before: item, next: {status: STATUS.cancelled, replacedBy: newTag.tagNumber}},
          {key: newTag.key, before: target, next: {...copied, ...next, tagNumber: newTag.tagNumber, replacedBy: null, replaces: item.tagNumber}},
        ]};
      },
    });
  }

  return {getSettings, updateSettings, issueTags, getTags, lookup, board, history, deposit, returnItem, manage};
}

module.exports = {createCloakApi, normalizeTag, itemDocId};
