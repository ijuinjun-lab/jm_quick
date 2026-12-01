// 2026-12 追加: 任意の fromEmail(許可リストだけ)・replyTo と、送信元一覧。指定しない既存の呼出元の動作は変わらない。
const assert = require("node:assert/strict");
const {after, before, test} = require("node:test");
const {createApp, createMailer, FEATURES} = require("../index");

let server;
let baseUrl;
let sent;
const env = {MAIL_API_KEY: "test-key", MAIL_FROM: "noreply@jmcom.co.jp", MAIL_ALLOWED_FROM: "event@jmcom.co.jp, Info@JMCOM.co.jp, not-an-email"};

before(async () => {
  const app = createApp({env, mailer: {async send(message) { sent = message; return "sg-message-id"; }}});
  server = app.listen(0);
  await new Promise((resolve) => server.once("listening", resolve));
  baseUrl = `http://127.0.0.1:${server.address().port}`;
});
after(() => server.close());

const post = (body, key = "test-key") => fetch(`${baseUrl}/v1/mail/send`, {method: "POST",
  headers: {Authorization: `Bearer ${key}`, "Content-Type": "application/json"}, body: JSON.stringify(body)});

test("healthは sender 機能を示す(既存の html・attachments も維持)", async () => {
  const body = await (await fetch(`${baseUrl}/health`)).json();
  assert.deepEqual(body.features, ["html", "attachments", "sender"]);
  assert.deepEqual(FEATURES, ["html", "attachments", "sender"]);
});

test("送信元一覧は認証が必要で、既定のFromと許可リスト(正しい形式だけ・小文字)を返す", async () => {
  assert.equal((await fetch(`${baseUrl}/v1/senders`)).status, 401);
  const body = await (await fetch(`${baseUrl}/v1/senders`, {headers: {Authorization: "Bearer test-key"}})).json();
  assert.deepEqual(body, {ok: true, defaultFrom: "noreply@jmcom.co.jp", allowedFrom: ["noreply@jmcom.co.jp", "event@jmcom.co.jp", "info@jmcom.co.jp"]});
});

test("fromEmail を指定しなければ、mailerへ送信元の指定を渡さない(従来どおり)", async () => {
  sent = null;
  assert.equal((await post({to: "user@example.com", subject: "件名", text: "本文"})).status, 200);
  assert.equal("overrideFrom" in sent, false);
  assert.equal("overrideReplyTo" in sent, false);
});

test("許可リストにあるFromだけを使える。未許可・不正な形式は400で拒否し、送らない", async () => {
  sent = null;
  assert.equal((await post({to: "user@example.com", subject: "s", text: "t", fromEmail: "Event@jmcom.co.jp", replyTo: "reply@example.com"})).status, 200);
  assert.equal(sent.overrideFrom, "event@jmcom.co.jp");
  assert.equal(sent.overrideReplyTo, "reply@example.com");
  for (const fromEmail of ["attacker@example.com", "not-an-email", ""]) {
    sent = null;
    const response = await post({to: "user@example.com", subject: "s", text: "t", fromEmail});
    assert.equal(response.status, 400, fromEmail);
    assert.equal((await response.json()).error, "sender_not_allowed");
    assert.equal(sent, null);
  }
  sent = null;
  assert.equal((await post({to: "user@example.com", subject: "s", text: "t", replyTo: "bad\nheader@example.com"})).status, 400);
  assert.equal(sent, null);
});

test("許可リストが無い環境では、既定のFromだけを使える", async () => {
  const app = createApp({env: {MAIL_API_KEY: "k", MAIL_FROM: "noreply@jmcom.co.jp"}, mailer: {async send() { return "id"; }}});
  const s = app.listen(0);
  await new Promise((resolve) => s.once("listening", resolve));
  const url = `http://127.0.0.1:${s.address().port}/v1/mail/send`;
  const send = (fromEmail) => fetch(url, {method: "POST", headers: {Authorization: "Bearer k", "Content-Type": "application/json"},
    body: JSON.stringify({to: "u@example.com", subject: "s", text: "t", fromEmail})});
  assert.equal((await send("noreply@jmcom.co.jp")).status, 200);
  assert.equal((await send("event@jmcom.co.jp")).status, 400);
  s.close();
});

test("SendGridへ渡す内容: 指定があればFrom・Reply-Toを置き換え、無ければ従来どおり", async () => {
  const capture = async (message) => {
    let payload;
    await createMailer({SENDGRID_API_KEY: "k", MAIL_FROM: "noreply@jmcom.co.jp", MAIL_REPLY_TO: "office@jmcom.co.jp"},
      {setApiKey() {}, async send(p) { payload = p; return [{headers: {"x-message-id": "m"}}]; }})
      .send({to: "u@example.com", subject: "s", text: "t", ...message});
    return payload;
  };
  const plain = await capture({});
  assert.deepEqual([plain.from.email, plain.replyTo], ["noreply@jmcom.co.jp", "office@jmcom.co.jp"]);
  const custom = await capture({overrideFrom: "event@jmcom.co.jp", overrideReplyTo: "r@example.com", senderName: "表示名"});
  assert.deepEqual([custom.from.email, custom.from.name, custom.replyTo], ["event@jmcom.co.jp", "表示名", "r@example.com"]);
});
