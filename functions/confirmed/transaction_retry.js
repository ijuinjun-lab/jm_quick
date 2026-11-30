// Firestoreトランザクションの「競合による中断」だけを、最初からやり直す共通処理。
//
// Admin SDKは ABORTED を自動で再試行するが、競合で閉じられたトランザクションへの読み取りが
// 「Transaction is invalid or closed」(INVALID_ARGUMENT)で返った場合は再試行しない(SDKが再試行するINVALID_ARGUMENTは
// 本番の文言「transaction has expired」だけ)。トランザクション内で複数の読み取りを並行して行うと、どちらのエラーが先に
// 届くかが負荷によって変わるため、混雑時だけ失敗することがある(2026-11-30 全体テスト実行時の qualification_cancel で確認)。
// やり直しは安全: トランザクションは確定していないので書込みは残らず、やり直しでは条件を最新の状態で判定し直す。
// 業務上の拒否(ApiError)はやり直さない。
// 元は confirmed/import_commit.js の取込専用の処理(同じ判定)。

const TRANSIENT_ATTEMPTS = 5;

const isTransientTransactionError = (error) => Boolean(error) && error.isApiError !== true &&
  (error.code === 10 || (error.code === 3 && /Transaction is invalid or closed/i.test(String(error.message))));

async function attemptWithRetry(db, fn, transactionOptions, alreadyApplied) {
  for (let attempt = 1; ; attempt += 1) {
    if (alreadyApplied && await alreadyApplied()) return;
    try {
      return await db.runTransaction(fn, transactionOptions);
    } catch (error) {
      if (attempt >= TRANSIENT_ATTEMPTS || !isTransientTransactionError(error)) throw error;
      await new Promise((resolve) => setTimeout(resolve, 20 * attempt + Math.random() * 40 * attempt));
    }
  }
}

/// 取込用(従来の呼び方): alreadyApplied() がtrueなら、やり直さずに終える(確定済みの判定はtransactionの外で行う)。
function runTransactionWithRetry(db, fn, alreadyApplied) {
  if (alreadyApplied !== undefined && typeof alreadyApplied !== "function") throw new TypeError("alreadyApplied must be a function");
  return attemptWithRetry(db, fn, undefined, alreadyApplied);
}

/// db.runTransaction(fn, options) と同じ呼び方で、競合による中断だけをやり直す。
function retryTransaction(db, fn, transactionOptions) {
  if (transactionOptions !== undefined && (transactionOptions === null || typeof transactionOptions !== "object")) {
    throw new TypeError("transaction options must be an object");
  }
  return attemptWithRetry(db, fn, transactionOptions);
}

module.exports = {TRANSIENT_ATTEMPTS, isTransientTransactionError, runTransactionWithRetry, retryTransaction};
