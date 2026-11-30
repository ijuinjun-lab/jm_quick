// 競合で中断されたトランザクションだけをやり直す共通処理(transaction_retry.js)。Firestoreに接続しない。
const assert = require("node:assert/strict");
const {test} = require("node:test");
const {isTransientTransactionError, runTransactionWithRetry, retryTransaction, TRANSIENT_ATTEMPTS} = require("../confirmed/transaction_retry");
const {ApiError} = require("../confirmed/api_error");

const closed = () => Object.assign(new Error("3 INVALID_ARGUMENT: Transaction is invalid or closed."), {code: 3});
const aborted = () => Object.assign(new Error("10 ABORTED: Too much contention"), {code: 10});
function fakeDb(failures) {
  const calls = [];
  return {calls, runTransaction: async (fn, options) => {
    calls.push(options);
    if (calls.length <= failures.length) throw failures[calls.length - 1]();
    return fn("tx");
  }};
}

test("やり直すのは競合(ABORTED)と、閉じられたトランザクションへの読み取りだけ", () => {
  assert.equal(isTransientTransactionError(closed()), true);
  assert.equal(isTransientTransactionError(aborted()), true);
  assert.equal(isTransientTransactionError(Object.assign(new Error("3 INVALID_ARGUMENT: bad"), {code: 3})), false);
  assert.equal(isTransientTransactionError(new ApiError("failed-precondition", "x", {code: "y"})), false);
  assert.equal(isTransientTransactionError(null), false);
});

test("retryTransaction: db.runTransaction と同じ呼び方で、オプション(readOnly等)をそのまま渡し、中断だけをやり直す", async () => {
  const db = fakeDb([closed, aborted]);
  assert.equal(await retryTransaction(db, async (tx) => `ok:${tx}`, {readOnly: true}), "ok:tx");
  assert.deepEqual(db.calls, [{readOnly: true}, {readOnly: true}, {readOnly: true}]);
  const plain = fakeDb([]);
  await retryTransaction(plain, async () => 1);
  assert.deepEqual(plain.calls, [undefined]);
  assert.throws(() => retryTransaction(plain, async () => 1, () => true), TypeError, "関数を渡す誤用は即座に拒否");
});

test("業務上の拒否はやり直さない。中断が続く場合は上限回数で諦める", async () => {
  const rejected = fakeDb([() => new ApiError("failed-precondition", "x", {code: "y"})]);
  await assert.rejects(retryTransaction(rejected, async () => 1), (e) => e.isApiError === true);
  assert.equal(rejected.calls.length, 1);
  const always = fakeDb(Array.from({length: 20}, () => closed));
  await assert.rejects(retryTransaction(always, async () => 1), (e) => e.code === 3);
  assert.equal(always.calls.length, TRANSIENT_ATTEMPTS);
});

test("runTransactionWithRetry(取込用): 確定済みならやり直さない。関数以外を渡す誤用は拒否", async () => {
  const db = fakeDb([closed]);
  let applied = false;
  const result = await runTransactionWithRetry(db, async () => { applied = true; return 1; }, async () => applied);
  assert.equal(result, 1);
  assert.throws(() => runTransactionWithRetry(db, async () => 1, {readOnly: true}), TypeError);
});
