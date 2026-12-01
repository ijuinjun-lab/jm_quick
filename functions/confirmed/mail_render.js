// 当選メールのレンダラー。プレビューと実送信は、必ずこの renderWinnerMail を使う(プレビュー専用の別レンダラーは作らない)。
// 同じ snapshot・participant・attendances・アプリURL を与えれば、件名・text・html・QRペイロード・Web参加証URL・QR画像が
// 必ず同一になる(時刻・乱数を使わない)。
//
// ■ text/plain と HTML を必ず両方生成する。どちらも同じview modelから作るため、参加内容が食い違わない。
// ■ 外部入力・管理者入力(氏名・イベント名・program名・時間・会場・住所・アクセス・本文など)は、HTMLでは必ずescapeする。
//   管理者入力はプレーンテキストとして保存されており、ここで安全なHTMLへ変換する(HTMLとして解釈しない)。
// ■ リマインド等でも、view model(buildMailViewModel)を再利用できる。文章(winner専用)はこのファイルの外から渡す。

const {buildMailViewModel} = require("./mail_view_model");
const {QR_CONTENT_ID} = require("./pass_urls");

const QR_FILENAME = "reception-qr.png";

function escapeHtml(value) {
  return String(value).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;").replace(/'/g, "&#39;");
}

// プレーンテキスト → 段落(<p>)。空行で段落、単一の改行は<br>。すべてescape済み。
function paragraphsHtml(text, style) {
  return String(text).replace(/\r\n?/g, "\n").split(/\n{2,}/)
    .map((paragraph) => `<p style="${style}">${escapeHtml(paragraph).replace(/\n/g, "<br>")}</p>`).join("\n");
}
const linesHtml = (text) => escapeHtml(text).replace(/\r\n?|\n/g, "<br>");

// ---- 文字列へのリンク(改修G。新しい一斉メールの原稿だけ。broadcastOptions.links=true のときに使う) ---------------------
// 書き方: [表示する文字](https://example.com/…)。http/httpsのURLだけをリンクにする(javascript: 等は文字のまま)。
// 文字だけのURL(https://…)も、そのままリンクにする。テキスト版は「表示する文字（URL）」にする。
const LINK_PATTERN = /\[([^\]\n]{1,200})\]\((https?:\/\/[^\s()<>"]{1,2000})\)|(https?:\/\/[^\s()<>"]{1,2000})/g;
function linkedHtml(text) {
  let out = "";
  let last = 0;
  for (const m of String(text).matchAll(LINK_PATTERN)) {
    out += escapeHtml(text.slice(last, m.index));
    const url = m[2] || m[3];
    const label = m[1] || m[3];
    out += `<a href="${escapeHtml(url)}" style="color:#1d5fa8;">${escapeHtml(label)}</a>`;
    last = m.index + m[0].length;
  }
  return out + escapeHtml(text.slice(last));
}
function linkedParagraphsHtml(text, style) {
  return String(text).replace(/\r\n?/g, "\n").split(/\n{2,}/)
    .map((paragraph) => `<p style="${style}">${linkedHtml(paragraph).replace(/\n/g, "<br>")}</p>`).join("\n");
}
const linkedText = (text) => String(text).replace(/\[([^\]\n]{1,200})\]\((https?:\/\/[^\s()<>"]{1,2000})\)/g, "$1（$2）");
const singleLine = (text) => String(text).replace(/[\r\n]+/g, " ").trim();

const RULE = "────────────────────";
// 保存済みプレーンテキストの独立した区切り行だけをHTMLの点線にする。
const DOTTED_RULE = "--------------------";
const DOTTED_RULE_HTML = '<hr style="border:0;border-top:1px dotted #9ca3af;width:100%;margin:20px 0;">';
function winnerIntroHtml(text) {
  if (!/^--------------------$/m.test(String(text))) return paragraphsHtml(text, P);
  return String(text).replace(/\r\n?/g, "\n").split(/^--------------------$/m)
    .map((part) => paragraphsHtml(part.trim(), P)).join(`\n${DOTTED_RULE_HTML}\n`);
}

// 一斉メールの原稿形式(broadcastOptions.applicationBlock): 「宛名 → 前半本文 → ＜お申込内容＞(参加者ごとの現在有効な資格) → 後半本文」。
// 開催情報・注意事項・問い合わせ先は管理者の本文に書く(当選メール設定の注意事項・問い合わせ先は自動挿入しない)。
// 旧snapshot(applicationBlockなし)の出力は変えない。
const APPLICATION_RULE = "====================";
function applicationLines(vm) {
  const lines = [APPLICATION_RULE, "＜お申込内容＞"];
  for (const program of vm.programs) {
    lines.push("", `■${program.name}`);
    if (program.timeText) lines.push(`　参加時間：${program.timeText}`);
    lines.push(`　参加人数（名）：${program.plannedCount}`);
  }
  if (vm.sourceRegisteredAtText) lines.push("", `お申込み日時（${vm.sourceRegisteredAtText}）`);
  lines.push(APPLICATION_RULE);
  return lines;
}
function qrTextLines(vm) {
  return ["【受付用QRコード】", "当日は、受付用QRコードを受付でご提示ください。", "QRコードは、メールのHTML表示で画像として表示されます。",
    "", "受付用QRコードが表示できない場合はこちら", vm.webPassUrl];
}
function applicationBlockText(vm, template, broadcastOptions) {
  const lines = [`${vm.recipientName} 様`, "", template.introBody, "", ...applicationLines(vm), "", template.closingBody];
  if (broadcastOptions.includeQr) lines.push("", RULE, ...qrTextLines(vm));
  return `${lines.join("\n")}\n`;
}

// テキスト版。QR画像は表示できないため、Web参加証URLを必ず載せる。
function buildText(vm, template, {showEventName = false, broadcastOptions = null} = {}) {
  if (broadcastOptions && broadcastOptions.applicationBlock) return applicationBlockText(vm, template, broadcastOptions);
  const lines = [];
  // 前日リマインドなど: 冒頭にイベント名を明示する(当選メールの出力は変えない)
  if (showEventName) lines.push(`【${vm.eventName}】`, "");
  lines.push(`${vm.recipientName} 様`, "", template.introBody, "", RULE);
  if (!broadcastOptions || broadcastOptions.includeQr) {
  lines.push("【受付用QRコード】");
  lines.push("当日は、受付用QRコードを受付でご提示ください。");
  lines.push("QRコードは、メールのHTML表示で画像として表示されます。");
  lines.push("", "受付用QRコードが表示できない場合はこちら", vm.webPassUrl, "", RULE);
  }
  if (broadcastOptions && !broadcastOptions.includeDetails) return `${lines.join("\n")}\n`;
  const eventLines = ["", RULE, "【開催情報】", `開催日時：${vm.dateTimeText}`, `会場：${vm.venue}`];
  if (vm.address) eventLines.push(`住所：${vm.address}`);
  if (vm.access) eventLines.push(`アクセス：${vm.access}`);
  if (vm.participationLayout) {
    lines.push(...vm.programs.map((p) => `■${p.name}`), ...eventLines, "");
  }
  lines.push(vm.participationLayout ? "＜お申し込み内容＞" : "【ご参加内容】");
  for (const program of vm.programs) {
    lines.push("", `■ ${program.name}`);
    if (program.timeText) lines.push(`${program.role === "talk" ? "開催時間" : "参加時間"}：${program.timeText}`);
    lines.push(`参加人数：${program.plannedCount}名`);
  }
  if (!showEventName && vm.sourceRegisteredAtText) lines.push("", `お申し込み日時：${vm.sourceRegisteredAtText}`);
  if (!vm.participationLayout) lines.push(...eventLines);
  if (!vm.participationLayout) lines.push("", RULE, "", template.closingBody);
  if (vm.notes) lines.push("", "【注意事項】", vm.notes);
  if (vm.participationLayout) lines.push("", RULE, "", template.closingBody);
  if (vm.contact) lines.push("", "【お問い合わせ先】", vm.contact);
  return `${lines.join("\n")}\n`;
}

const P = "margin:0 0 14px 0;";
const H2 = "margin:24px 0 8px 0;padding-top:16px;border-top:1px solid #d9dde3;font-size:16px;color:#17324d;";
const H3 = "margin:14px 0 4px 0;font-size:15px;color:#17324d;";

function qrHtmlParts(vm) {
  return [`<h2 style="${H2}">受付用QRコード</h2>`,
    `<p style="${P}">当日は、下記のQRコードを受付でご提示ください。</p>`,
    `<p style="${P}text-align:center;"><img src="cid:${QR_CONTENT_ID}" alt="受付用QRコード" width="240" height="240" style="width:240px;height:240px;border:0;"></p>`,
    `<p style="${P}">QRコードが表示されない場合は<a href="${escapeHtml(vm.webPassUrl)}">こちら</a></p>`,
    `<p style="${P}font-size:12px;word-break:break-all;">${escapeHtml(vm.webPassUrl)}</p>`];
}
function applicationBlockHtml(vm, template, broadcastOptions) {
  const para = broadcastOptions.links ? linkedParagraphsHtml : paragraphsHtml;
  const parts = [`<p style="${P}font-size:16px;font-weight:bold;">${escapeHtml(vm.recipientName)} 様</p>`, para(template.introBody, P)];
  parts.push(`<p style="margin:20px 0 4px 0;">${APPLICATION_RULE}</p>`, `<p style="margin:0 0 8px 0;font-weight:bold;">＜お申込内容＞</p>`);
  for (const program of vm.programs) {
    const rows = [`■${escapeHtml(program.name)}`];
    if (program.timeText) rows.push(`　参加時間：${escapeHtml(program.timeText)}`);
    rows.push(`　参加人数（名）：${program.plannedCount}`);
    parts.push(`<p style="${P}">${rows.join("<br>")}</p>`);
  }
  if (vm.sourceRegisteredAtText) parts.push(`<p style="${P}">お申込み日時（${escapeHtml(vm.sourceRegisteredAtText)}）</p>`);
  parts.push(`<p style="margin:0 0 20px 0;">${APPLICATION_RULE}</p>`, para(template.closingBody, P));
  if (broadcastOptions.includeQr) parts.push(...qrHtmlParts(vm));
  return parts;
}

function buildHtml(vm, template, subject, {showEventName = false, broadcastOptions = null} = {}) {
  const parts = [];
  const para = broadcastOptions && broadcastOptions.links ? linkedParagraphsHtml : paragraphsHtml;
  if (broadcastOptions && broadcastOptions.applicationBlock) parts.push(...applicationBlockHtml(vm, template, broadcastOptions));
  else {
  if (showEventName) parts.push(`<p style="${P}font-size:18px;font-weight:bold;color:#17324d;">${escapeHtml(vm.eventName)}</p>`);
  parts.push(`<p style="${P}font-size:16px;font-weight:bold;">${escapeHtml(vm.recipientName)} 様</p>`);
  parts.push(showEventName ? para(template.introBody, P) : winnerIntroHtml(template.introBody));
  if (!broadcastOptions || broadcastOptions.includeQr) {
  parts.push(`<h2 style="${H2}">受付用QRコード</h2>`);
  parts.push(`<p style="${P}">当日は、下記のQRコードを受付でご提示ください。</p>`);
  parts.push(`<p style="${P}text-align:center;"><img src="cid:${QR_CONTENT_ID}" alt="受付用QRコード" width="240" height="240" style="width:240px;height:240px;border:0;"></p>`);
  parts.push(`<p style="${P}">QRコードが表示されない場合は<a href="${escapeHtml(vm.webPassUrl)}">こちら</a></p>`);
  parts.push(`<p style="${P}font-size:12px;word-break:break-all;">${escapeHtml(vm.webPassUrl)}</p>`);
  }
  if (!broadcastOptions || broadcastOptions.includeDetails) {
  const info = [`開催日時：${escapeHtml(vm.dateTimeText)}`, `会場：${linesHtml(vm.venue)}`];
  if (vm.address) info.push(`住所：${linesHtml(vm.address)}`);
  if (vm.access) info.push(`アクセス：${linesHtml(vm.access)}`);
  const eventHtml = `<h2 style="${H2}">開催情報</h2><p style="${P}">${info.join("<br>")}</p>`;
  if (vm.participationLayout) {
    parts.push(...vm.programs.map((p) => `<h3 style="${H3}">■${escapeHtml(p.name)}</h3>`), eventHtml);
  }
  parts.push(`<h2 style="${H2}">${vm.participationLayout ? "＜お申し込み内容＞" : "ご参加内容"}</h2>`);
  for (const program of vm.programs) {
    const rows = [];
    if (program.timeText) rows.push(`${program.role === "talk" ? "開催時間" : "参加時間"}：${escapeHtml(program.timeText)}`);
    rows.push(`参加人数：${program.plannedCount}名`);
    parts.push(`<h3 style="${H3}">■ ${escapeHtml(program.name)}</h3>`);
    parts.push(`<p style="${P}">${rows.join("<br>")}</p>`);
  }
  if (!showEventName && vm.sourceRegisteredAtText) parts.push(`<p style="margin:24px 0 14px 0;">お申し込み日時：${escapeHtml(vm.sourceRegisteredAtText)}</p>`);
  if (!vm.participationLayout) parts.push(eventHtml);
  if (!vm.participationLayout) parts.push(`<div style="margin-top:20px;">${para(template.closingBody, P)}</div>`);
  if (vm.notes) {
    parts.push(`<h2 style="${H2}">注意事項</h2>`, paragraphsHtml(vm.notes, P));
  }
  if (vm.participationLayout) parts.push(`<div style="margin-top:20px;">${para(template.closingBody, P)}</div>`);
  if (vm.contact) {
    parts.push(`<h2 style="${H2}">お問い合わせ先</h2>`, paragraphsHtml(vm.contact, P));
  }
  }
  }
  return `<!DOCTYPE html>
<html lang="ja"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>${escapeHtml(subject)}</title></head>
<body style="margin:0;padding:0;background:#f4f5f7;">
<div style="max-width:600px;margin:0 auto;padding:24px 20px;background:#ffffff;color:#222222;font-family:'Hiragino Kaku Gothic ProN','Yu Gothic',Meiryo,sans-serif;font-size:14px;line-height:1.7;">
${parts.join("\n")}
</div>
</body></html>
`;
}

// 当選メールを生成する(プレビューと実送信の共通の入口)。
//   snapshot: buildMailSnapshot の結果 / participant: {participantId, name, publicId} / attendances: programAttendancesの内容
//   generateQrPng(payload) → Promise<Buffer>: QR画像(PNG)の生成(注入)。
// 戻り値: {ok:true, subject, text, html, qrPayload, webPassUrl, attachments, viewModel} | {ok:false, problems}
async function renderMail({snapshot, participant, attendances, appBaseUrl, generateQrPng, showEventName = false, broadcastOptions = null}) {
  const built = buildMailViewModel({snapshot, participant, attendances, appBaseUrl});
  if (!built.ok) return {ok: false, problems: built.problems};
  const vm = built.viewModel;
  const {template} = snapshot;
  const subject = singleLine(template.subject);
  const png = !broadcastOptions || broadcastOptions.includeQr ? await generateQrPng(vm.qrPayload) : null;
  return {
    ok: true,
    subject,
    // リンク記法はテキスト版では「表示する文字（URL）」にする(新しい一斉メールの原稿だけ)
    text: buildText(vm, broadcastOptions && broadcastOptions.links ?
      {...template, introBody: linkedText(template.introBody), closingBody: linkedText(template.closingBody)} : template, {showEventName, broadcastOptions}),
    html: buildHtml(vm, template, subject, {showEventName, broadcastOptions}),
    qrPayload: vm.qrPayload,
    webPassUrl: vm.webPassUrl,
    attachments: png ? [{
      filename: QR_FILENAME, contentType: "image/png", contentBase64: Buffer.from(png).toString("base64"),
      contentId: QR_CONTENT_ID, disposition: "inline",
    }] : [],
    viewModel: vm,
    ...(!showEventName && !vm.sourceRegisteredAtText ? {warnings: ["source-registered-at-missing-or-invalid"]} : {}),
  };
}

// 当選メール。既存の出力は変わらない。
const renderWinnerMail = (args) => renderMail(args);
// 前日リマインド。同じレンダラー・同じview model(program・時間・plannedCount・QR・Web参加証URL・会場)を使い、文章(snapshot.template)と
// 冒頭のイベント名だけが異なる。QR・publicIdは当選メールと同一(再発行しない)。
const renderReminderMail = (args) => renderMail({...args, showEventName: true});
const renderBroadcastMail = (args) => renderMail({...args, showEventName: true, broadcastOptions: args.snapshot.broadcastOptions});

module.exports = {QR_CONTENT_ID, QR_FILENAME, DOTTED_RULE, escapeHtml, renderWinnerMail, renderReminderMail, renderBroadcastMail, linkedHtml, linkedText};
