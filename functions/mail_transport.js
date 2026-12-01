// Cloud Run mail-api への送信トランスポート。fetchは注入できる(テストでは偽物を使い、実通信は行わない)。
//
// ■ 送信結果は3種類に分類する(二重送信を避けるため、判断できないものは unknown):
//     sent    : mail-apiが成功(200・ok=true)を返した
//     failed  : 「相手(SendGrid/mail-api)へ渡っていない」と確実に言える(mail-apiの4xx拒否、プロバイダの4xx拒否、
//               接続そのものができなかった等)。管理者は「失敗分だけ再送」できる
//     unknown : 渡ったかどうか判断できない(タイムアウト、5xx、接続断、不正な成功応答など)。自動再送しない
// ■ 送信前に capabilities() で、mail-apiが html・attachments 対応か確認する。旧版のmail-apiへQR付きメールを送ると、
//   htmlが無視されてQRのないテキストだけが送られてしまうため、未対応・確認不能なら fail-closed(送信しない)。
// ■ 宛先メールアドレスをログに出さない。

const REQUIRED_FEATURES = ["html", "attachments"];
// 送信元(Fromアドレス・返信先)を指定するメッセージに必要な機能(改修G)。古いmail-apiは未知の項目を無視して既定のFromで送るため、
// この機能を確認できない相手には送らない(fail-closed)。
const SENDER_FEATURE = "sender";
const NEVER_CONNECTED = new Set(["ENOTFOUND", "ECONNREFUSED", "EAI_AGAIN"]);
const DEFINITE_REJECTIONS = new Set([400, 401, 403, 404, 413, 415, 422]);

function validEndpoint(endpoint) {
  if (typeof endpoint !== "string" || !/^https:\/\/[^\s/]+(\/[^\s]*)?$/.test(endpoint.trim())) throw new Error("invalid mail api endpoint");
  return endpoint.trim().replace(/\/+$/, "");
}

function createMailApiTransport({endpoint, apiKey, fetchFn = globalThis.fetch, timeoutMs = 30000}) {
  const base = validEndpoint(endpoint);
  if (typeof apiKey !== "string" || apiKey === "") throw new Error("mail api key required");
  const signal = () => AbortSignal.timeout(timeoutMs);
  let senderSupport = null; // このトランスポートの間だけ覚える(送信ごとにhealthを読まない)

  async function supportsSender() {
    if (senderSupport !== null) return senderSupport;
    try {
      const response = await fetchFn(`${base}/health`, {method: "GET", signal: signal()});
      const body = response.ok ? await response.json() : null;
      senderSupport = Boolean(body && Array.isArray(body.features) && body.features.includes(SENDER_FEATURE));
    } catch (error) {
      return false; // 確認できないときは覚えない(次回もう一度確認する)。今回は送らない
    }
    return senderSupport;
  }

  return {
    // {ok:boolean, missing:[機能名]}。確認できない場合も ok:false(fail-closed)。
    async capabilities() {
      try {
        const response = await fetchFn(`${base}/health`, {method: "GET", signal: signal()});
        if (!response.ok) return {ok: false, missing: [...REQUIRED_FEATURES]};
        const body = await response.json();
        const features = Array.isArray(body && body.features) ? body.features : [];
        const missing = REQUIRED_FEATURES.filter((feature) => !features.includes(feature));
        return {ok: missing.length === 0, missing};
      } catch (error) {
        return {ok: false, missing: [...REQUIRED_FEATURES]};
      }
    },

    // message: {to, senderName, subject, text, html, attachments, metadata}
    // 戻り値: {outcome: 'sent'|'failed'|'unknown', messageId?, errorCode?}(例外は投げない)
    // 認証済みFromアドレスの一覧(改修G)。mail-apiが対応していなければ supported:false(既定のFromだけを使える)。
    async senders() {
      try {
        const response = await fetchFn(`${base}/v1/senders`, {method: "GET", headers: {"Authorization": `Bearer ${apiKey}`}, signal: signal()});
        if (!response.ok) return {supported: false, defaultFrom: null, allowedFrom: []};
        const body = await response.json();
        const list = Array.isArray(body && body.allowedFrom) ? body.allowedFrom.filter((x) => typeof x === "string") : [];
        return {supported: true, defaultFrom: typeof body.defaultFrom === "string" ? body.defaultFrom : null, allowedFrom: list};
      } catch (error) {
        return {supported: false, defaultFrom: null, allowedFrom: []};
      }
    },

    async send(message) {
      if ((message.fromEmail !== undefined || message.replyTo !== undefined) && !(await supportsSender())) {
        // 送信元を指定したメッセージを、指定を無視する古いmail-apiへは渡さない(確実に未送信 = failed)
        return {outcome: "failed", errorCode: "sender-not-supported"};
      }
      let response;
      try {
        response = await fetchFn(`${base}/v1/mail/send`, {
          method: "POST",
          headers: {"Authorization": `Bearer ${apiKey}`, "Content-Type": "application/json"},
          body: JSON.stringify(message),
          signal: signal(),
        });
      } catch (error) {
        if (error && (error.name === "TimeoutError" || error.name === "AbortError")) return {outcome: "unknown", errorCode: "timeout"};
        const code = error && error.cause && error.cause.code;
        if (NEVER_CONNECTED.has(code)) return {outcome: "failed", errorCode: "network-unreachable"};
        return {outcome: "unknown", errorCode: "network-error"};
      }
      let body = null;
      try { body = await response.json(); } catch (error) { body = null; }
      if (response.status === 200) {
        return body && body.ok === true && typeof body.messageId === "string"
          ? {outcome: "sent", messageId: body.messageId}
          : {outcome: "unknown", errorCode: "invalid-success-response"};
      }
      if (DEFINITE_REJECTIONS.has(response.status)) return {outcome: "failed", errorCode: `mail-api-${response.status}`};
      if (response.status === 502 && body && Number.isInteger(body.providerStatus) && body.providerStatus >= 400 && body.providerStatus < 500) {
        return {outcome: "failed", errorCode: `provider-${body.providerStatus}`};
      }
      return {outcome: "unknown", errorCode: `mail-api-${response.status}`};
    },
  };
}

module.exports = {REQUIRED_FEATURES, SENDER_FEATURE, createMailApiTransport};
