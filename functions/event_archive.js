// イベントのアーカイブ(過去のイベントを閲覧専用にする)の判定と、サーバー側の変更禁止。
//
// ■ 正本は events/{eventId}.archive.archived === true。項目が無い既存イベントは「アーカイブしていない」。
//   テストイベントの区分は events/{eventId}.isTestEvent === true だけで決める(イベント名からは判定しない。項目が無ければ通常イベント)。
// ■ アーカイブ済みイベントへの操作は、既定ですべて拒否する(auth.jsのdefineCallable)。閲覧・出力のcallableだけが、index.jsで
//   READABLE_WHEN_ARCHIVED を明示して許可される。あとから追加したcallableも、指定しなければ拒否される。
// ■ 入口の確認の直後にアーカイブされた場合に備え、変更系のcallableの処理中は、そのcallableが行うすべてのtransactionの中でも
//   イベントを読み直す(guardedFirestore)。アーカイブの実行(event_archive_api.js)はイベントを更新するtransactionなので、
//   「変更が先に確定してからアーカイブ」か「アーカイブが先に確定して変更は拒否」のどちらかになる。
//   イベントは読むだけなので、同時刻の入場受付どうしは待たせない。

const {AsyncLocalStorage} = require("node:async_hooks");
const {ApiError} = require("./confirmed/api_error");

const READABLE_WHEN_ARCHIVED = Object.freeze({whenArchived: "read"});
const ARCHIVED_CODE = "event-archived";
const ARCHIVED_MESSAGE = "このイベントはアーカイブ済みのため、閲覧と出力だけができます。変更が必要な場合は、システム管理者がイベントを復元してください。";

const isArchived = (event) => Boolean(event && event.archive && event.archive.archived === true);
const isTestEvent = (event) => Boolean(event) && event.isTestEvent === true;
const archivedError = () => new ApiError("failed-precondition", ARCHIVED_MESSAGE, {code: ARCHIVED_CODE});
const isArchivedError = (error) => Boolean(error && error.details && error.details.code === ARCHIVED_CODE);

/// 一覧のDTOに加える項目。該当するときだけ付ける(既存イベントの応答は変わらない)
const listFlags = (event) => ({...(isArchived(event) ? {archived: true} : {}), ...(isTestEvent(event) ? {isTestEvent: true} : {})});

const guarded = new AsyncLocalStorage();

/// fnの処理中(非同期の続きも含む)に行うtransactionを、対象イベントがアーカイブされていないときだけ確定させる。
const runWithArchiveGuard = (eventId, fn) => guarded.run({eventId}, fn);

function guardTransactions(db, eventId) {
  const ref = db.collection("events").doc(eventId);
  const runTransaction = (fn, options) => db.runTransaction(async (tx) => {
    // 確認の読み取りを先に始め、本来の処理と並行させる(往復を増やさない)。確認が終わるまで確定しない。
    // 先に始めるのは、読み取りをせずに書き込むだけの処理でも「読み取りは書き込みより前」の決まりを満たすため。
    const check = tx.get(ref);
    const [event, result] = await Promise.allSettled([check, (async () => fn(tx))()]);
    if (event.status === "fulfilled" && isArchived(event.value.data())) throw archivedError();
    if (result.status === "rejected") throw result.reason;
    if (event.status === "rejected") throw event.reason;
    return result.value;
  }, options);
  return new Proxy(db, {
    get(target, key) {
      if (key === "runTransaction") return runTransaction;
      const value = target[key];
      return typeof value === "function" ? value.bind(target) : value;
    },
  });
}

/// getFirestoreの代わりに使う。変更系callableの処理中だけ、上の確認つきのdbを返す。
const guardedFirestore = (getDb) => () => {
  const scope = guarded.getStore();
  const db = getDb();
  return scope ? guardTransactions(db, scope.eventId) : db;
};

module.exports = {
  READABLE_WHEN_ARCHIVED, ARCHIVED_CODE, ARCHIVED_MESSAGE, isArchived, isTestEvent, archivedError, isArchivedError, listFlags,
  runWithArchiveGuard, guardedFirestore,
};
