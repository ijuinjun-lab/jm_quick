// クローク番号札のQR(純粋関数)。形式: {アプリのURL}/cloak-tag?e={eventId}&n={管理番号}&u={用途}&k={照合コード}
//
// ■ 1つの番号に2枚。用途は item(預かり品取付用) と stub(お客様控え)で、印刷する番号は同じ、QRは違う。
//   どちらも同じ番号なので、同じ預かり記録(cloakItems/{eventId}_{番号})に紐付く。
// ■ 照合コードは、イベントごとの秘密値(cloakSettings.tagSecret。サーバーの外へ出さない)とイベント・用途・番号から計算する。
//   同じ札のコードは常に同じなので、再印刷してもQRは変わらない。番号・イベント・用途を書き換えるとコードが合わず拒否できる。
// ■ 発行済みかどうかは番号の範囲(cloakSettings.tagRanges)で管理する。1枚ごとの文書は作らない。
// ■ 参加者のQRは /reception なので、パスで区別できる。氏名・メールなどの個人情報は含めない。

const {createHmac, timingSafeEqual} = require("node:crypto");

const MAX_TAG = 9999;
const USE = Object.freeze({item: "item", stub: "stub"});
const USE_NAMES = Object.freeze({item: "預かり品取付用", stub: "お客様控え"});
const CODE_PATTERN = /^[A-Za-z0-9_-]{22}$/;

/// 表示用の番号(3桁以上。1 → 001、1000 → 1000)
const tagLabel = (number) => String(number).padStart(3, "0");

function tagCode(secret, eventId, use, number) {
  if (!Object.prototype.hasOwnProperty.call(USE, use)) throw new Error("tagCode: invalid use");
  return createHmac("sha256", Buffer.from(secret, "base64")).update(`cloak-tag:v2:${eventId}:${use}:${Number(number)}`).digest().subarray(0, 16).toString("base64url");
}

function verifyTagCode(secret, eventId, use, number, code) {
  if (typeof secret !== "string" || secret === "" || typeof code !== "string" || !CODE_PATTERN.test(code)) return false;
  return timingSafeEqual(Buffer.from(tagCode(secret, eventId, use, number)), Buffer.from(code));
}

const tagUrl = ({appBaseUrl, secret, eventId, use, number}) =>
  `${appBaseUrl.replace(/\/+$/, "")}/cloak-tag?e=${encodeURIComponent(eventId)}&n=${tagLabel(number)}&u=${use}&k=${tagCode(secret, eventId, use, number)}`;

/// 範囲を追加して、重なり・隣り合いをまとめる
function addRange(ranges, from, to) {
  const merged = [];
  for (const r of [...ranges, {from, to}].sort((a, b) => a.from - b.from)) {
    const last = merged[merged.length - 1];
    if (last && r.from <= last.to + 1) last.to = Math.max(last.to, r.to);
    else merged.push({from: r.from, to: r.to});
  }
  return merged;
}

const isIssued = (ranges, key) => /^\d{1,4}$/.test(key) && ranges.some((r) => Number(key) >= r.from && Number(key) <= r.to);

module.exports = {MAX_TAG, USE, USE_NAMES, tagLabel, tagCode, verifyTagCode, tagUrl, addRange, isIssued};
