// 競合で中断されたトランザクションのやり直し(transaction_retry.js)の安全性。実際のFirestore Emulator(demo-jm-quick)で確かめる。
//   やり直しの前の試行は確定しない(書込みが残らない)・最終的な書込みは1回だけ・業務上の拒否はやり直さない・
//   同時に多数のやり直しが起きても、件数が増えすぎない(各試行は最新の状態で判定し直す)。
const assert = require("node:assert/strict");
const {after, before, beforeEach, describe, test} = require("node:test");
const {skipReason, startAdminEmulator} = require("../test_support/emulator_admin");
const {retryTransaction} = require("../confirmed/transaction_retry");
const {ApiError} = require("../confirmed/api_error");

const closed = () => Object.assign(new Error("3 INVALID_ARGUMENT: Transaction is invalid or closed."), {code: 3});

describe("トランザクションのやり直し(Emulator)", {skip: skipReason()}, () => {
  let env; let db;
  before(async () => { env = await startAdminEmulator(); db = env.db; });
  after(() => env?.stop());
  beforeEach(async () => { await env.clear(); });

  test("書込みの後で中断した試行は確定せず、やり直しで1回だけ書かれる(履歴も1件)", async () => {
    const counter = db.collection("retryProbe").doc("counter");
    await counter.set({n: 0});
    let attempts = 0;
    await retryTransaction(db, async (tx) => {
      attempts += 1;
      const n = (await tx.get(counter)).data().n;
      tx.update(counter, {n: n + 1});
      tx.create(counter.collection("history").doc(String(n + 1)), {at: n + 1});
      if (attempts < 3) throw closed(); // 書込みを積んだ後で中断(確定前)
    });
    assert.equal(attempts, 3);
    assert.equal((await counter.get()).data().n, 1);
    assert.equal((await counter.collection("history").get()).size, 1);
  });

  test("業務上の拒否(ApiError)はやり直さず、何も書かれない", async () => {
    const doc = db.collection("retryProbe").doc("x");
    let attempts = 0;
    await assert.rejects(retryTransaction(db, async (tx) => {
      attempts += 1;
      tx.set(doc, {written: true});
      throw new ApiError("failed-precondition", "拒否", {code: "rejected"});
    }), (e) => e.isApiError === true);
    assert.equal(attempts, 1);
    assert.equal((await doc.get()).exists, false);
  });

  test("同時に20件が同じ文書を増やし、そのうち半分が1回中断しても、合計はちょうど20(二重の書込みなし)", async () => {
    const counter = db.collection("retryProbe").doc("shared");
    await counter.set({n: 0});
    const interrupted = new Set();
    await Promise.all(Array.from({length: 20}, (_, i) => retryTransaction(db, async (tx) => {
      const n = (await tx.get(counter)).data().n;
      tx.update(counter, {n: n + 1});
      if (i % 2 === 0 && !interrupted.has(i)) { interrupted.add(i); throw closed(); }
    })));
    assert.equal((await counter.get()).data().n, 20);
  });
});
