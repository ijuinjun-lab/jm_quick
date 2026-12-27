const {HttpsError} = require("firebase-functions/v2/https");
const {onSchedule} = require("firebase-functions/v2/scheduler");
const {defineSecret, defineString} = require("firebase-functions/params");
const {initializeApp} = require("firebase-admin/app");
const {getFirestore: getRawFirestore, FieldValue} = require("firebase-admin/firestore");
const {createHash, randomBytes} = require("crypto");
const {isLegacyFlow, legacyConfirmationDue} = require("./flow");
const {confirmedCallable, confirmedEventCallable, confirmedPublicPassCallable, publicCapabilityCallable, confirmedReceptionKeyCallable} = require("./auth");
const {EVENT_SCOPES} = require("./event_scope");
const {READABLE_WHEN_ARCHIVED, guardedFirestore, isArchivedError, runWithArchiveGuard} = require("./event_archive");
const {createLegacyApi} = require("./legacy/legacy_api");
const {createRateLimiter, clientIpOf} = require("./rate_limit");
const {RATE_LIMIT_POLICIES, RATE_LIMIT_RETENTION_MS, WALK_IN_EVENT_LIMIT} = require("./public_limits");
const {createGetMyAccessRoleHandler} = require("./confirmed/access_role");
const {createImportApi} = require("./confirmed/import_api");
const {createEventCreateApi} = require("./confirmed/event_create_api");
const {createWinnerMailApi} = require("./confirmed/winner_mail_api");
const {createWinnerSendApi} = require("./confirmed/winner_send_api");
const {createPassApi} = require("./confirmed/pass_api");
const {createReminderApi} = require("./confirmed/reminder_api");
const {createAssignmentApi} = require("./confirmed/assignment_api");
const {createInvitationApi} = require("./confirmed/invitation_api");
const {createReceptionKeyApi} = require("./confirmed/reception_key_api");
const {createAttendanceReportApi} = require("./confirmed/attendance_report_api");
const {createEventSettingsApi} = require("./confirmed/event_settings_api");
const {generateQrPng} = require("./qr_png");
const {createMailApiTransport} = require("./mail_transport");

initializeApp();
// 変更系callableの処理中は、transactionの中でも「アーカイブ済みでないこと」を確認するdbを返す(event_archive.js)。
const getFirestore = guardedFirestore(getRawFirestore);

const mailApiKey = defineSecret("MAIL_API_KEY");
// 公開callableのrate limit用のHMAC鍵(接続元IP・対象の識別子をHMAC化するため。生値は保存しない)。MAIL_API_KEYとは別のSecret。
// 本番deploy前に、Secret Managerで作成(ランダムな32バイト以上)してから deploy すること(未作成だとdeployが失敗する=fail-closed)。
const rateLimitKey = defineSecret("RATE_LIMIT_HMAC_KEY");
const mailApiUrl = defineString("MAIL_API_URL");
const appBaseUrl = defineString("APP_BASE_URL", {default: "https://jm-quick.web.app"});

function formatJapaneseDateTime(value) {
  const date = value?.toDate instanceof Function ? value.toDate() : new Date(value);
  if (Number.isNaN(date.getTime())) return "主催者からのご案内をご確認ください";
  return new Intl.DateTimeFormat("ja-JP", {
    timeZone: "Asia/Tokyo",
    year: "numeric",
    month: "long",
    day: "numeric",
    weekday: "short",
    hour: "2-digit",
    minute: "2-digit",
  }).format(date);
}

function formatJapaneseDate(value) {
  const date = value?.toDate instanceof Function ? value.toDate() : new Date(value);
  if (Number.isNaN(date.getTime())) return "主催者からのご案内をご確認ください";
  return new Intl.DateTimeFormat("ja-JP", {
    timeZone: "Asia/Tokyo",
    year: "numeric",
    month: "long",
    day: "numeric",
  }).format(date);
}

function eventSenderName(event) {
  const senderName = typeof event?.senderName === "string" ? event.senderName.trim() : "";
  const eventName = typeof event?.eventName === "string" ? event.eventName.trim() : "";
  return (senderName || eventName || "イベント事務局").slice(0, 100);
}

// 旧機能(案内メール・一括メール・当日参加登録など)は従来方式(legacy)のイベント専用。
// flow=confirmed(新方式)や未知のflowでは、副作用を起こす前に必ず拒否する。
function assertLegacyEvent(event, operation) {
  if (!isLegacyFlow(event)) {
    throw new HttpsError("failed-precondition",
      `この操作(${operation})は従来方式のイベント専用です。新方式のイベントでは使用できません。`);
  }
}

// 新方式(flow=confirmed)のイベント・参加者は、programAttendances・importBatches等と結びついている。
// 従来のこの削除処理(認証なし)はそれらを掃除できず、孤児データを残すため、専用の削除機能(admin認証・
// カスケード削除)が提供されるまで拒否する。黙って孤児データを残さない。
function assertDeletableFlow(event) {
  if (!isLegacyFlow(event)) {
    throw new HttpsError("failed-precondition",
      "新方式のイベント・参加者は、この削除機能では削除できません(専用の削除機能の提供までお待ちください)。");
  }
}

async function assertDeletableEvent(db, eventId) {
  const snapshot = await db.collection("events").doc(eventId).get();
  if (snapshot.exists) assertDeletableFlow(snapshot.data());
}

// Phase 10C: 従来方式の個別メール送信はadmin専用(以前は認証なしで、participantId+publicIdを知っていれば誰でも送信できた)。
// 件名・本文・宛先・送信者名はすべてサーバーがイベント・参加者の保存値から作る(クライアントは対象の指定だけ)。
exports.sendParticipantMail = confirmedCallable("admin",
  async ({data}) => {
    const {participantId, publicId, eventId, type} = data || {};
    if (typeof participantId !== "string" || typeof publicId !== "string" ||
        typeof eventId !== "string" || !eventId ||
        !["invitation", "reconfirmation", "walkIn"].includes(type)) {
      throw new HttpsError("invalid-argument", "メール送信情報が不正です。");
    }

    const db = getFirestore();
    const participantRef = db.collection("participants").doc(participantId);
    const [participantSnapshot, eventSnapshot] = await Promise.all([
      participantRef.get(),
      db.collection("events").doc(eventId).get(),
    ]);
    if (!participantSnapshot.exists) throw new HttpsError("not-found", "参加者が見つかりません。");
    const participant = participantSnapshot.data();
    if (!eventSnapshot.exists || participant.publicId !== publicId ||
        participant.eventId !== eventId) {
      throw new HttpsError("permission-denied", "イベントまたは公開IDが一致しません。");
    }
    assertLegacyEvent(eventSnapshot.data(), "案内メール送信");
    if (type === "invitation") {
      await db.runTransaction(async (transaction) => {
        const current = await transaction.get(participantRef);
        const data = current.data() || {};
        if (data.invitationSent === true || data.invitationMailStatus === "sending") {
          throw new HttpsError("already-exists", "案内メールは送信済みです。");
        }
        transaction.update(participantRef, {
          invitationMailStatus: "sending",
          updatedAt: FieldValue.serverTimestamp(),
        });
      });
    }
    const event = eventSnapshot.data() || {eventName: "イベント参加受付"};
    const pageUrl = `${appBaseUrl.value().replace(/\/$/, "")}/p/${encodeURIComponent(participantId)}?publicId=${encodeURIComponent(publicId)}`;
    const isReconfirmation = type === "reconfirmation";
    const subject = type === "invitation"
      ? `【${event.eventName}】正式登録のお願い`
      : isReconfirmation
      ? `【${event.eventName}】参加予定の確認`
      : `【${event.eventName}】ご登録ありがとうございます`;
    const instruction = isReconfirmation ? "以下のマイページから参加予定をご回答ください。" : type === "walkIn" ? "当日参加登録が完了しました。以下があなたのマイページです。" : "";
    const eventDate = formatJapaneseDateTime(event.startAt);
    const registrationDeadline = formatJapaneseDate(event.registrationDeadline);
    const venue = String(event.venue || "主催者からのご案内をご確認ください");
    const contact = String(event.contact || "イベント事務局");
    const text = type === "invitation"
      ? `${participant.name}様\n\n` +
        `このたびは「${event.eventName}」へお申し込みいただき、ありがとうございます。\n\n` +
        "現在、お客様の参加枠を確保しております。\n\n" +
        "イベントへご参加いただくため、まずは以下の専用ページから正式登録をお願いいたします。\n\n" +
        "正式登録いただいた方には、開催前日にあらためて参加予定の確認をご案内いたします。\n\n" +
        "━━━━━━━━━━━━━━\n" +
        `正式登録はこちら\n${pageUrl}\n` +
        "━━━━━━━━━━━━━━\n\n" +
        `登録期限\n${registrationDeadline}\n\n` +
        `開催日時\n${eventDate}\n\n` +
        `会場\n${venue}\n\n` +
        `お問い合わせ先\n${contact}\n`
      : `${participant.name}様\n\n${event.eventName}\n${instruction}\n\n${pageUrl}\n`;

    const endpoint = mailApiUrl.value().replace(/\/$/, "");
    if (!endpoint.startsWith("https://")) {
      console.error("MAIL_API_URL must be an HTTPS URL");
      throw new HttpsError("failed-precondition", "メールサービスが設定されていません。");
    }
    let response;
    try {
      console.log("Mail API dispatch", {
        participantId,
        eventId,
        type,
        senderName: eventSenderName(event),
        endpoint,
      });
      response = await fetch(`${endpoint}/v1/mail/send`, {
        method: "POST",
        headers: {
          "Authorization": `Bearer ${mailApiKey.value()}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          to: participant.email,
          senderName: eventSenderName(event),
          subject,
          text,
          metadata: {app: "jm-quick", participantId, type},
        }),
      });
    } catch (error) {
      console.error("Mail API request failed", {participantId, type, error});
      if (type === "invitation") {
        await participantRef.update({
          invitationMailStatus: "failed",
          updatedAt: FieldValue.serverTimestamp(),
        });
      }
      throw new HttpsError("unavailable", "メールサービスへ接続できませんでした。");
    }
    const result = await response.json().catch(() => ({}));
    if (!response.ok) {
      console.error("Mail API error", {participantId, type, status: response.status, result});
      if (type === "invitation") {
        await participantRef.update({
          invitationMailStatus: "failed",
          updatedAt: FieldValue.serverTimestamp(),
        });
      }
      throw new HttpsError("internal", `メールサービスエラー: ${result.error || response.status}`);
    }

    const now = FieldValue.serverTimestamp();
    const update = isReconfirmation
      ? {reconfirmationMailSent: true, reconfirmationMailSentAt: now, updatedAt: now}
      : {
          invitationSent: true,
          invitationSentAt: now,
          invitationMailStatus: "sent",
          invitationMessageId: result.messageId || "",
          updatedAt: now,
        };
    await Promise.all([
      participantRef.update(update),
      db.collection("mailLogs").add({participantId, eventId, type, providerMessageId: result.messageId || "", sentAt: now}),
    ]);
    return {success: true, messageId: result.messageId || ""};
  },
  {secrets: [mailApiKey], timeoutSeconds: 30},
);

// ---- 公開callableのrate limit(Phase 10D) ----------------------------------------------------------------
// 上限値は public_limits.js に集約。App Checkはauth.jsの公開入口(publicCallable)が、ハンドラより前に要求する。
// 呼び出し順: App Check → rate limit(接続元IP → 対象) → ハンドラ(入力検証・capability照合)。
const rateLimiter = createRateLimiter({getDb: getFirestore, getKey: () => rateLimitKey.value(), retentionMs: RATE_LIMIT_RETENTION_MS});
const VIEW_LIMITS = {ip: RATE_LIMIT_POLICIES.viewIp, target: RATE_LIMIT_POLICIES.viewTarget};
const UPDATE_LIMITS = {ip: RATE_LIMIT_POLICIES.updateIp, target: RATE_LIMIT_POLICIES.updateTarget};
function limitedByParticipant(limits, handler) {
  return async (context) => {
    await rateLimiter.check(limits.ip, clientIpOf(context.request));
    const data = context.data;
    const participantId = data && typeof data === "object" && typeof data.participantId === "string" && data.participantId !== "" ?
      data.participantId.slice(0, 128) : null;
    if (participantId) await rateLimiter.check(limits.target, participantId);
    return handler(context);
  };
}
const PUBLIC_SECRETS = {secrets: [rateLimitKey]};

// 従来方式(legacy)の管理・受付・参加者本人向けAPI(Phase 10C)。認可の定義は functions/legacy/legacy_api.js の冒頭を参照。
const serverTimestampForLegacy = () => FieldValue.serverTimestamp();
const legacyApi = createLegacyApi({getDb: getFirestore, serverTimestamp: serverTimestampForLegacy});

// 当日参加登録(公開)。Phase 10C: 公開のままだが、入力を厳格に検証し(想定外のキー・過大な人数・URL等を含む氏名は拒否)、
// legacyかつ受付可能なイベントだけを対象にする。件名・本文・送信者・participantId・publicIdはサーバーが決める。
// 同じイベント+メールの二重登録はwalkInRegistrations(hash id)の作成が原子的に拒否する(連打・再送でも1件)。
// Phase 10D: enforceAppCheck・rate limit・(必要なら)アプリ側の重複メール送信抑止を、この入口に追加する。
exports.registerWalkIn = publicCapabilityCallable(
  async ({data, request}) => {
    // 入力の検証より前に接続元で数える(不正な入力の連打も同じ枠に入る)。宛先(メール)単位は正規化したあとで数える。
    await rateLimiter.check(RATE_LIMIT_POLICIES.walkInIp, clientIpOf(request));
    const {eventId, name, email: normalizedEmail, registeredCount} = legacyApi.parseWalkIn(data);
    await rateLimiter.check(RATE_LIMIT_POLICIES.walkInTarget, normalizedEmail);
    const db = getFirestore();
    const eventRef = db.collection("events").doc(eventId);
    const participantRef = db.collection("participants").doc();
    const publicId = `pub_${randomBytes(24).toString("base64url")}`;
    const uniqueId = createHash("sha256")
      .update(`${eventId}\n${normalizedEmail}`).digest("hex");
    const uniqueRef = db.collection("walkInRegistrations").doc(uniqueId);
    let event;
    await db.runTransaction(async (transaction) => {
      const [eventSnapshot, existing] = await Promise.all([
        transaction.get(eventRef), transaction.get(uniqueRef),
      ]);
      if (!eventSnapshot.exists || eventSnapshot.data().eventId !== eventId) {
        throw new HttpsError("not-found", "イベントが見つかりません。");
      }
      assertLegacyEvent(eventSnapshot.data(), "当日参加登録");
      if (!legacyApi.walkInOpen(eventSnapshot.data())) {
        throw new HttpsError("failed-precondition", "このイベントは現在、当日参加登録を受け付けていません。");
      }
      if (existing.exists) {
        throw new HttpsError("already-exists",
          "すでにこのイベントへ登録されています。受付スタッフへお声がけください。");
      }
      // イベント単位の上限(walk-inとして作られた件数だけを数える。事前登録の参加者は数えない)。
      // 件数はeventsの walkInCount で管理し(未設定の既存イベントは、walk-inの参加者を数えて初期化)、同じtransactionで+1するため、
      // 同時登録でも上限を超えない(競合はFirestoreが再試行して直列化する)。上限に達したら、何も作らず・メールも送らない。
      let walkInUsed = eventSnapshot.data().walkInCount;
      if (!Number.isInteger(walkInUsed) || walkInUsed < 0) {
        walkInUsed = (await transaction.get(db.collection("participants")
          .where("eventId", "==", eventId).where("registrationType", "==", "walkIn"))).size;
      }
      if (walkInUsed >= WALK_IN_EVENT_LIMIT) {
        throw new HttpsError("resource-exhausted", "このイベントの当日参加登録の受付上限に達しました。受付スタッフへお声がけください。");
      }
      event = eventSnapshot.data();
      const now = FieldValue.serverTimestamp();
      transaction.update(eventRef, {walkInCount: walkInUsed + 1});
      transaction.create(uniqueRef, {
        eventId, participantId: participantRef.id, email: normalizedEmail,
        createdAt: now,
      });
      transaction.create(participantRef, {
        participantId: participantRef.id,
        eventId,
        publicId,
        name: name.trim(),
        email: normalizedEmail,
        registeredCount,
        registrationType: "walkIn",
        invitationSent: false,
        invitationSentAt: null,
        participationConfirmed: true,
        participationConfirmedAt: now,
        reconfirmed: false,
        reconfirmedAt: null,
        attendanceResponse: null,
        reconfirmationMailSent: false,
        walkInMailStatus: "sending",
        createdAt: now,
        updatedAt: now,
      });
      transaction.create(db.collection("checkIns").doc(participantRef.id), {
        participantId: participantRef.id,
        eventId,
        checkedIn: false,
        attendedCount: null,
        checkedInAt: null,
        updatedAt: now,
      });
    });

    const pageUrl = `${appBaseUrl.value().replace(/\/$/, "")}/p/${encodeURIComponent(participantRef.id)}?publicId=${encodeURIComponent(publicId)}`;
    const endpoint = mailApiUrl.value().replace(/\/$/, "");
    try {
      const response = await fetch(`${endpoint}/v1/mail/send`, {
        method: "POST",
        headers: {
          "Authorization": `Bearer ${mailApiKey.value()}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          to: normalizedEmail,
          senderName: eventSenderName(event),
          subject: `【${event.eventName}】ご登録ありがとうございます`,
          text: `${name.trim()}様\n\n${event.eventName}の当日参加登録が完了しました。\n\n` +
            "以下はご本人様専用のマイページです。必要に応じて登録内容や受付情報をご確認いただけます。\n\n" +
            `${pageUrl}\n`,
          metadata: {app: "jm-quick", participantId: participantRef.id,
            type: "walkIn"},
        }),
      });
      const result = await response.json().catch(() => ({}));
      if (!response.ok) throw new Error(result.error || `HTTP ${response.status}`);
      const now = FieldValue.serverTimestamp();
      await Promise.all([
        participantRef.update({walkInMailStatus: "sent",
          walkInMailSentAt: now, walkInMessageId: result.messageId || "",
          updatedAt: now}),
        db.collection("mailLogs").add({participantId: participantRef.id,
          eventId, type: "walkIn", providerMessageId: result.messageId || "",
          sentAt: now}),
      ]);
      return {success: true, participantId: participantRef.id, publicId,
        mailSent: true, messageId: result.messageId || ""};
    } catch (error) {
      // Phase 10D: エラーオブジェクト全体は出さない(宛先などの個人情報を含み得るため)。理由コードだけを残す
      console.error("Walk-in mail failed", {eventId,
        participantId: participantRef.id, reason: "mail-send-failed"});
      await participantRef.update({walkInMailStatus: "failed",
        updatedAt: FieldValue.serverTimestamp()});
      return {success: true, participantId: participantRef.id, publicId,
        mailSent: false, mailError: "確認メールを送信できませんでした。"};
    }
  },
  {secrets: [mailApiKey, rateLimitKey], timeoutSeconds: 30},
);

exports.sendScheduledConfirmationMail = onSchedule(
  {
    schedule: "every 1 minutes",
    timeZone: "Asia/Tokyo",
    region: "asia-northeast1",
    secrets: [mailApiKey],
    timeoutSeconds: 300,
  },
  async () => {
    const db = getFirestore();
    const now = new Date();
    const endpoint = mailApiUrl.value().replace(/\/$/, "");
    const events = await db.collection("events").get();
    for (const eventSnapshot of events.docs) {
      const eventId = eventSnapshot.id;
      const event = eventSnapshot.data();
      // flow=confirmed(新方式)は、confirmationSendAtが設定されていても対象外(flow.js)。
      if (!legacyConfirmationDue(event, now)) continue;
      await eventSnapshot.ref.update({
        reconfirmEnabled: true,
        updatedAt: FieldValue.serverTimestamp(),
      });
      const participants = await db.collection("participants")
        .where("eventId", "==", eventId)
        .where("participationConfirmed", "==", true)
        .get();
      for (const snapshot of participants.docs) {
      const participantRef = snapshot.ref;
      let participant;
      try {
        participant = await db.runTransaction(async (transaction) => {
          const current = await transaction.get(participantRef);
          const data = current.data() || {};
          if (data.reconfirmationMailSent === true ||
              data.reconfirmationMailStatus === "sending") return null;
          transaction.update(participantRef, {
            reconfirmationMailStatus: "sending",
            updatedAt: FieldValue.serverTimestamp(),
          });
          return data;
        });
        if (!participant) continue;
        const pageUrl = `${appBaseUrl.value().replace(/\/$/, "")}/p/` +
          `${encodeURIComponent(snapshot.id)}?publicId=` +
          `${encodeURIComponent(participant.publicId)}`;
        const response = await fetch(`${endpoint}/v1/mail/send`, {
          method: "POST",
          headers: {
            "Authorization": `Bearer ${mailApiKey.value()}`,
            "Content-Type": "application/json",
          },
          body: JSON.stringify({
            to: participant.email,
            senderName: eventSenderName(event),
            subject: `【${event.eventName}】参加予定の確認`,
            text: `${participant.name}様\n\n${event.eventName}の開催前日の参加予定確認です。\n` +
              `以下のマイページからご回答ください。\n\n${pageUrl}\n`,
            metadata: {app: "jm-quick", participantId: snapshot.id,
              type: "reconfirmation"},
          }),
        });
        const result = await response.json().catch(() => ({}));
        if (!response.ok) throw new Error(result.error || `HTTP ${response.status}`);
        const sentAt = FieldValue.serverTimestamp();
        await Promise.all([
          participantRef.update({
            reconfirmationMailSent: true,
            reconfirmationMailSentAt: sentAt,
            reconfirmationMailStatus: "sent",
            reconfirmationMessageId: result.messageId || "",
            updatedAt: sentAt,
          }),
          db.collection("mailLogs").add({
            participantId: snapshot.id,
            eventId,
            type: "reconfirmation",
            providerMessageId: result.messageId || "",
            sentAt,
            trigger: "scheduler",
          }),
        ]);
      } catch (error) {
        console.error("Scheduled confirmation mail failed", {
          eventId,
          participantId: snapshot.id,
          error: String(error),
        });
        await participantRef.update({
          reconfirmationMailStatus: "failed",
          updatedAt: FieldValue.serverTimestamp(),
        });
      }
      }
    }
  },
);

function bulkJobId(eventId, type) {
  return `${eventId}_${type}`;
}

function invitationText(participantId, participant, event) {
  const pageUrl = `${appBaseUrl.value().replace(/\/$/, "")}/p/` +
    `${encodeURIComponent(participantId)}?publicId=` +
    `${encodeURIComponent(participant.publicId)}`;
  return `${participant.name}様\n\n` +
    `このたびは「${event.eventName}」へお申し込みいただき、ありがとうございます。\n\n` +
    "現在、お客様の参加枠を確保しております。\n\n" +
    "イベントへご参加いただくため、まずは以下の専用ページから正式登録をお願いいたします。\n\n" +
    "正式登録いただいた方には、開催前日にあらためて参加予定の確認をご案内いたします。\n\n" +
    "━━━━━━━━━━━━━━\n" +
    `正式登録はこちら\n${pageUrl}\n` +
    "━━━━━━━━━━━━━━\n\n" +
    `登録期限\n${formatJapaneseDate(event.registrationDeadline)}\n\n` +
    `開催日時\n${formatJapaneseDateTime(event.startAt)}\n\n` +
    `会場\n${String(event.venue || "主催者からのご案内をご確認ください")}\n\n` +
    `お問い合わせ先\n${String(event.contact || "イベント事務局")}\n`;
}

function reconfirmationText(participantId, participant, event) {
  const pageUrl = `${appBaseUrl.value().replace(/\/$/, "")}/p/` +
    `${encodeURIComponent(participantId)}?publicId=` +
    `${encodeURIComponent(participant.publicId)}`;
  return `${participant.name}様\n\n${event.eventName}の開催前日の参加予定確認です。\n` +
    `以下のマイページからご回答ください。\n\n${pageUrl}\n`;
}

async function sendBulkMail(participantId, participant, event, type, jobId) {
  const endpoint = mailApiUrl.value().replace(/\/$/, "");
  if (!endpoint.startsWith("https://")) throw new Error("MAIL_API_URL is invalid");
  const isInvitation = type === "invitation";
  const response = await fetch(`${endpoint}/v1/mail/send`, {
    method: "POST",
    headers: {
      "Authorization": `Bearer ${mailApiKey.value()}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({
      to: participant.email,
      senderName: eventSenderName(event),
      subject: isInvitation
        ? `【${event.eventName}】正式登録のお願い`
        : `【${event.eventName}】参加予定の確認`,
      text: isInvitation
        ? invitationText(participantId, participant, event)
        : reconfirmationText(participantId, participant, event),
      metadata: {app: "jm-quick", participantId, type, jobId},
    }),
  });
  const result = await response.json().catch(() => ({}));
  if (!response.ok) throw new Error(result.error || `HTTP ${response.status}`);
  return result;
}

async function startBulkJob(request, type) {
  const {eventId, mode = "unsent"} = request.data || {};
  if (typeof eventId !== "string" || !eventId ||
      !["invitation", "reconfirmation"].includes(type) ||
      !["unsent", "failed", "unanswered"].includes(mode)) {
    throw new HttpsError("invalid-argument", "一括送信条件が不正です。");
  }
  const db = getFirestore();
  const eventRef = db.collection("events").doc(eventId);
  const jobRef = db.collection("mailJobs").doc(bulkJobId(eventId, type));
  const eventSnapshot = await eventRef.get();
  if (!eventSnapshot.exists || eventSnapshot.data().eventId !== eventId) {
    throw new HttpsError("not-found", "イベントが見つかりません。");
  }
  assertLegacyEvent(eventSnapshot.data(), "旧一括メール");
  const active = await db.runTransaction(async (transaction) => {
    const current = await transaction.get(jobRef);
    if (current.exists && ["preparing", "queued", "running"].includes(current.data().status)) {
      return true;
    }
    transaction.set(jobRef, {
      eventId,
      type,
      mode,
      status: "preparing",
      totalCount: 0,
      sentCount: 0,
      failedCount: 0,
      skippedCount: 0,
      createdAt: FieldValue.serverTimestamp(),
      updatedAt: FieldValue.serverTimestamp(),
    });
    return false;
  });
  if (active) return {success: true, alreadyRunning: true, jobId: jobRef.id};

  const oldItems = await jobRef.collection("items").get();
  let writer = db.bulkWriter();
  for (const item of oldItems.docs) writer.delete(item.ref);
  await writer.close();
  const participants = await db.collection("participants")
    .where("eventId", "==", eventId).get();
  const eligible = participants.docs.filter((snapshot) => {
    const data = snapshot.data();
    if (type === "invitation") {
      if (data.registrationType !== "preRegistered" || data.invitationSent === true) return false;
      return mode === "failed"
        ? data.invitationMailStatus === "failed"
        : data.invitationMailStatus !== "failed" &&
          data.invitationMailStatus !== "sending";
    }
    return data.participationConfirmed === true &&
      data.attendanceResponse == null && data.reconfirmationMailSent === true;
  });
  writer = db.bulkWriter();
  for (const participant of eligible) {
    writer.set(jobRef.collection("items").doc(participant.id), {
      participantId: participant.id,
      eventId,
      type,
      status: "pending",
      createdAt: FieldValue.serverTimestamp(),
    });
  }
  await writer.close();
  await jobRef.update({
    status: eligible.length === 0 ? "completed" : "queued",
    totalCount: eligible.length,
    updatedAt: FieldValue.serverTimestamp(),
    completedAt: eligible.length === 0 ? FieldValue.serverTimestamp() : null,
  });
  return {success: true, alreadyRunning: false, jobId: jobRef.id,
    totalCount: eligible.length};
}

// Phase 10C: 一括メールの開始はadmin専用(以前は認証なし)。対象はlegacyのイベントの参加者だけ(startBulkJobのassertLegacyEvent)。
exports.startBulkInvitationMail = confirmedCallable("admin",
  ({data}) => startBulkJob({data}, "invitation"), {timeoutSeconds: 60});

exports.startBulkReconfirmationMail = confirmedCallable("admin",
  ({data}) => startBulkJob({data}, "reconfirmation"), {timeoutSeconds: 60});

async function processBulkItem(db, jobSnapshot, itemSnapshot, event) {
  const job = jobSnapshot.data();
  // 多重防御(3層目): 旧一括メールはlegacyイベントの参加者にしか送らない。
  if (!isLegacyFlow(event)) {
    await itemSnapshot.ref.update({status: "skipped", error: "non-legacy-flow",
      updatedAt: FieldValue.serverTimestamp()});
    return "skipped";
  }
  const participantRef = db.collection("participants").doc(itemSnapshot.id);
  let participant;
  const claimed = await db.runTransaction(async (transaction) => {
    const [itemCurrent, participantCurrent] = await Promise.all([
      transaction.get(itemSnapshot.ref), transaction.get(participantRef),
    ]);
    if (!itemCurrent.exists || itemCurrent.data().status !== "pending") {
      return false;
    }
    if (!participantCurrent.exists) {
      transaction.update(itemSnapshot.ref, {
        status: "skipped",
        error: "participant-not-found",
        updatedAt: FieldValue.serverTimestamp(),
      });
      return false;
    }
    const data = participantCurrent.data();
    if (data.eventId !== job.eventId ||
        (job.type === "invitation" && (data.invitationSent === true ||
          data.invitationMailStatus === "sending")) ||
        (job.type === "reconfirmation" && (data.attendanceResponse != null ||
          data.reconfirmationMailStatus === "sending"))) {
      transaction.update(itemSnapshot.ref, {status: "skipped",
        updatedAt: FieldValue.serverTimestamp()});
      return false;
    }
    transaction.update(itemSnapshot.ref, {status: "sending",
      updatedAt: FieldValue.serverTimestamp()});
    transaction.update(participantRef, {
      [job.type === "invitation" ? "invitationMailStatus" :
        "reconfirmationMailStatus"]: "sending",
      updatedAt: FieldValue.serverTimestamp(),
    });
    participant = data;
    return true;
  });
  if (!claimed) return "skipped";
  try {
    const result = await sendBulkMail(itemSnapshot.id, participant, event,
      job.type, jobSnapshot.id);
    const now = FieldValue.serverTimestamp();
    const participantUpdate = job.type === "invitation" ? {
      invitationSent: true,
      invitationSentAt: now,
      invitationMailStatus: "sent",
      invitationMessageId: result.messageId || "",
      updatedAt: now,
    } : {
      reconfirmationMailSent: true,
      reconfirmationMailSentAt: now,
      reconfirmationMailStatus: "sent",
      reconfirmationMessageId: result.messageId || "",
      updatedAt: now,
    };
    await Promise.all([
      participantRef.update(participantUpdate),
      itemSnapshot.ref.update({status: "sent", providerMessageId:
        result.messageId || "", sentAt: now, updatedAt: now}),
      db.collection("mailLogs").add({participantId: itemSnapshot.id,
        eventId: job.eventId, type: job.type,
        providerMessageId: result.messageId || "", sentAt: now,
        trigger: "bulk", jobId: jobSnapshot.id}),
    ]);
    return "sent";
  } catch (error) {
    console.error("Bulk mail failed", {jobId: jobSnapshot.id,
      participantId: itemSnapshot.id, error: String(error)});
    const now = FieldValue.serverTimestamp();
    await Promise.all([
      participantRef.update({
        [job.type === "invitation" ? "invitationMailStatus" :
          "reconfirmationMailStatus"]: "failed", updatedAt: now,
      }),
      itemSnapshot.ref.update({status: "failed", error: String(error),
        updatedAt: now}),
    ]);
    return "failed";
  }
}

exports.processBulkMailJobs = onSchedule(
  {schedule: "every 1 minutes", timeZone: "Asia/Tokyo",
    region: "asia-northeast1", secrets: [mailApiKey], timeoutSeconds: 300,
    maxInstances: 1},
  async () => {
    const db = getFirestore();
    const jobs = await db.collection("mailJobs").get();
    for (const jobSnapshot of jobs.docs.filter((doc) =>
      ["queued", "running"].includes(doc.data().status))) {
      const job = jobSnapshot.data();
      const eventSnapshot = await db.collection("events").doc(job.eventId).get();
      if (!eventSnapshot.exists) continue;
      // 多重防御(2層目): legacy以外のイベントのジョブは実行せず、再処理されないよう停止する。
      if (!isLegacyFlow(eventSnapshot.data())) {
        await jobSnapshot.ref.update({status: "blocked", blockedReason: "non-legacy-flow",
          updatedAt: FieldValue.serverTimestamp()});
        continue;
      }
      await jobSnapshot.ref.update({status: "running",
        updatedAt: FieldValue.serverTimestamp()});
      const pending = await jobSnapshot.ref.collection("items")
        .where("status", "==", "pending").limit(25).get();
      const totals = {sent: 0, failed: 0, skipped: 0};
      for (let index = 0; index < pending.docs.length; index += 5) {
        const results = await Promise.all(pending.docs.slice(index, index + 5)
          .map((item) => processBulkItem(db, jobSnapshot, item,
            eventSnapshot.data())));
        for (const result of results) totals[result]++;
      }
      const remaining = await jobSnapshot.ref.collection("items")
        .where("status", "==", "pending").limit(1).get();
      await jobSnapshot.ref.update({
        status: remaining.empty ? "completed" : "running",
        sentCount: FieldValue.increment(totals.sent),
        failedCount: FieldValue.increment(totals.failed),
        skippedCount: FieldValue.increment(totals.skipped),
        updatedAt: FieldValue.serverTimestamp(),
        ...(remaining.empty ? {completedAt: FieldValue.serverTimestamp()} : {}),
      });
    }
  },
);

// Phase 10C: 参加者・イベントの削除はadmin専用(以前は認証なし)。
exports.deleteParticipant = confirmedCallable("admin",
  async ({data}) => {
    const {eventId, participantId} = data || {};
    if (typeof eventId !== "string" || !eventId ||
        typeof participantId !== "string" || !participantId) {
      throw new HttpsError("invalid-argument", "削除対象が不正です。");
    }
    // 新方式(confirmed)の参加者は上のassertDeletableEventで拒否している(programAttendances等の孤児データを残さないため)。
    // TODO(PHASE-8-REQUIRED): 新方式の参加者削除は、admin認証つきの専用callableで、programAttendances(participantId一致)・
    // 取込監査(importBatches/*/rows)との整合を保って実装すること。それまでこの旧削除では新方式を拒否し続ける。
    const db = getFirestore();
    const participantRef = db.collection("participants").doc(participantId);
    const participant = await participantRef.get();
    if (!participant.exists) throw new HttpsError("not-found", "参加者が見つかりません。");
    if (participant.data().eventId !== eventId) {
      throw new HttpsError("permission-denied", "イベントが一致しません。");
    }
    await assertDeletableEvent(db, eventId);
    const [logs, jobs, walkInRegistrations] = await Promise.all([
      db.collection("mailLogs").where("participantId", "==", participantId).get(),
      db.collection("mailJobs").where("eventId", "==", eventId).get(),
      db.collection("walkInRegistrations")
        .where("participantId", "==", participantId).get(),
    ]);
    const writer = db.bulkWriter();
    writer.delete(participantRef);
    writer.delete(db.collection("checkIns").doc(participantId));
    for (const job of jobs.docs) writer.delete(job.ref.collection("items").doc(participantId));
    for (const registration of walkInRegistrations.docs) writer.delete(registration.ref);
    for (const log of logs.docs) writer.update(log.ref, {
      participantDeleted: true,
      participantDeletedAt: FieldValue.serverTimestamp(),
    });
    await writer.close();
    return {success: true};
  },
  {timeoutSeconds: 60},
);

exports.deleteEvent = confirmedCallable("admin",
  async ({data}) => {
    const {eventId} = data || {};
    if (typeof eventId !== "string" || !eventId) {
      throw new HttpsError("invalid-argument", "削除対象イベントが不正です。");
    }
    // 新方式(confirmed)のイベントは下のassertDeletableFlowで拒否している(participants・programAttendances・importBatches等の
    // 孤児データを残さないため)。
    // TODO(PHASE-8-REQUIRED): 新方式のイベント削除は、admin認証つきの専用callableで、programAttendances・importBatches(rows含む)を
    // 含めてカスケード削除すること。それまでこの旧削除では新方式を拒否し続ける。
    const db = getFirestore();
    const eventRef = db.collection("events").doc(eventId);
    const event = await eventRef.get();
    if (!event.exists) throw new HttpsError("not-found", "イベントが見つかりません。");
    if (event.data().eventId !== eventId) {
      throw new HttpsError("permission-denied", "イベントIDが一致しません。");
    }
    assertDeletableFlow(event.data());
    const [participants, checkIns, jobs, logs, walkInRegistrations] = await Promise.all([
      db.collection("participants").where("eventId", "==", eventId).get(),
      db.collection("checkIns").where("eventId", "==", eventId).get(),
      db.collection("mailJobs").where("eventId", "==", eventId).get(),
      db.collection("mailLogs").where("eventId", "==", eventId).get(),
      db.collection("walkInRegistrations").where("eventId", "==", eventId).get(),
    ]);
    let writer = db.bulkWriter();
    for (const job of jobs.docs) {
      const items = await job.ref.collection("items").get();
      for (const item of items.docs) writer.delete(item.ref);
    }
    for (const participant of participants.docs) writer.delete(participant.ref);
    for (const checkIn of checkIns.docs) writer.delete(checkIn.ref);
    for (const job of jobs.docs) writer.delete(job.ref);
    for (const registration of walkInRegistrations.docs) {
      writer.delete(registration.ref);
    }
    const deletedAt = FieldValue.serverTimestamp();
    for (const log of logs.docs) writer.update(log.ref, {
      eventDeleted: true,
      eventDeletedAt: deletedAt,
    });
    writer.delete(eventRef);
    await writer.close();
    return {
      success: true,
      participantCount: participants.size,
      checkInCount: checkIns.size,
      mailJobCount: jobs.size,
      retainedMailLogCount: logs.size,
    };
  },
  {timeoutSeconds: 120},
);

// --- 新方式(flow=confirmed)の認証callable ---------------------------------------------
// 新方式の管理系callableは必ず confirmedCallable(アクセスレベル, ハンドラ) で定義する(認可を通らないと実行されない)。
// 従来方式のcallableもPhase 10Cで、admin/staffOrAdmin(認証+accessRoles)または参加者capability(publicId)に統一した(認証なしの管理系callableは残していない)。
// Phase 1A: 自分の権限(全体role・systemAdmin・イベント単位の権限)を返す。イベント単位の権限だけのユーザーも呼べるよう、
// 入口はログイン済みの確認だけ(authenticated)で、権限の有無はハンドラがFirestoreの正本(accessRoles・eventAssignments)で判定する。
// 権限が何も無ければ従来どおりpermission-denied。読み取りのみ。
const getMyAccessRoleHandler = createGetMyAccessRoleHandler({getDb: getFirestore});
exports.getMyAccessRole = confirmedCallable("authenticated", getMyAccessRoleHandler);

// Phase 2: イベント単位の任命(event_manager / staff)と、担当イベントの取得。
// - assign / remove / list: 対象イベント(data.eventId)のevent_manager以上(adminは全イベント)。「managerはstaffだけ」「自分自身は不可」
//   「対象がadminなら作らない」「confirmedイベントだけ」はハンドラが正本で確認する。
// - listMyEvents: ログイン済みなら呼べる(イベント単位の権限だけのユーザーも)。返すのは本人が管理・受付できるconfirmedイベントだけ。
// 対象ユーザーはメールアドレスからFirebase Auth(Admin SDK)の既存ユーザーへ解決する(ユーザーは作らない)。
async function findAuthUserByEmail(email) {
  const {getAuth} = require("firebase-admin/auth");
  try {
    const user = await getAuth().getUserByEmail(email);
    return {uid: user.uid, email: user.email || null, disabled: user.disabled === true};
  } catch (error) {
    if (error && error.code === "auth/user-not-found") return null;
    throw error;
  }
}
const assignmentApi = createAssignmentApi({getDb: getFirestore, serverTimestamp: () => FieldValue.serverTimestamp(), findUserByEmail: findAuthUserByEmail});

// 招待ではAuthの本人情報を読むだけ。登録とパスワードは本人のFirebase AuthクライアントSDKで扱う。
const invitationAuthAdmin = {
  findUserByEmail: findAuthUserByEmail,
  async getUser(uid) {
    const {getAuth} = require("firebase-admin/auth");
    try {
      const user = await getAuth().getUser(uid);
      return {uid: user.uid, email: user.email || null, disabled: user.disabled === true};
    } catch (error) {
      if (error && error.code === "auth/user-not-found") return null;
      throw error;
    }
  },

};
const invitationApi = createInvitationApi({
  getDb: getFirestore, serverTimestamp: () => FieldValue.serverTimestamp(), authAdmin: invitationAuthAdmin, assignmentApi,
  getTransport: () => createMailApiTransport({endpoint: mailApiUrl.value(), apiKey: mailApiKey.value()}),
  getAppBaseUrl: () => appBaseUrl.value(),
});
// 招待リンク(ログイン不要)の入口は、接続元IPと招待token単位でrate limitする(公開入口のApp Checkはauth.jsが強制)。
function limitedByInvitationToken(limits, handler) {
  return async (context) => {
    await rateLimiter.check(limits.ip, clientIpOf(context.request));
    const data = context.data;
    const token = data && typeof data === "object" && typeof data.token === "string" && data.token !== "" ? data.token.slice(0, 128) : null;
    if (token) await rateLimiter.check(limits.target, token);
    return handler(context);
  };
}
exports.assignEventRole = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, assignmentApi.assign, {timeoutSeconds: 30});
exports.removeEventRole = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, assignmentApi.remove, {timeoutSeconds: 30});
// 有効な任命に加えて、招待中(未登録の人への招待)の一覧も返す。
exports.listEventAssignments = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, invitationApi.listAssignmentsWithInvitations, {...READABLE_WHEN_ARCHIVED, timeoutSeconds: 30});
exports.listMyEvents = confirmedCallable("authenticated", assignmentApi.listMyEvents, {timeoutSeconds: 30});
// 招待: 未登録なら招待メール、登録済みなら即任命(assignEventRoleと同じ確認)。取消は招待中のものだけ。
exports.inviteEventRole = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, invitationApi.invite, {secrets: [mailApiKey], timeoutSeconds: 60});
exports.revokeEventInvitation = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, invitationApi.revoke, {timeoutSeconds: 30});
// 招待リンクを開いた本人向け(ログイン不要。App Check・rate limit)。tokenを確認できた場合だけ登録に必要な情報を返す。
exports.getEventInvitation = publicCapabilityCallable(limitedByInvitationToken(VIEW_LIMITS, invitationApi.getInvitation), PUBLIC_SECRETS);
// 招待を受ける(ログイン必須)。ログインしたAuthユーザーのメールアドレスが招待と一致したときだけ任命を有効にする。
exports.acceptEventInvitation = confirmedCallable("authenticated", invitationApi.accept, {timeoutSeconds: 30});

// 当選者CSVの取込(Phase 1B: 対象イベントのevent_manager以上。adminは全イベント)。preview=dry-run(書込みなし) / commit=サーバー側で再検証して登録。メールは送らない。
const importApi = createImportApi({getDb: getFirestore, serverTimestamp: () => FieldValue.serverTimestamp()});
const {createImportRecoveryApi} = require("./confirmed/import_recovery");
const importRecoveryApi = createImportRecoveryApi({getDb: getFirestore, serverTimestamp: () => FieldValue.serverTimestamp()});
exports.getConfirmedImportRecovery = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, importRecoveryApi.list, READABLE_WHEN_ARCHIVED);
exports.abandonConfirmedImport = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, importRecoveryApi.abandon);
exports.validateConfirmedImport = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, importApi.validate);
exports.previewConfirmedImport = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, importApi.preview);
exports.commitConfirmedImport = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, importApi.commit, {timeoutSeconds: 300});

// 当選メール(confirmed): テンプレート設定・プレビュー・batch単位の送信ジョブ。Phase 1B: すべて対象イベントのevent_manager以上(adminは全イベント)。
// jobIdで指定するAPIは、sendJobs/{jobId}.eventId(正本)を対象イベントとして認可する(クライアントが名乗るeventIdは使わない)。
// - テンプレートの更新は必ずこのcallable経由(Rulesでクライアントからの直接書込みは拒否)
// - プレビューと実送信は同じレンダラー(renderWinnerMail)を使う
// - ジョブの作成では1通も送らない。送信は管理者が processConfirmedWinnerMailJob を明示的に実行したときだけ
//   (前日リマインド等のSchedulerによる自動送信は、このPhaseでは作らない)
const serverTimestamp = () => FieldValue.serverTimestamp();
// 新方式イベントの作成(Phase 1B: systemAdminのみ=accessRolesの有効なadmin)。Phase 11A。flowはサーバーが"confirmed"に固定し、メールは一切動かさない(reminderEnabled=false、テンプレート・ジョブなし)。
// 作成後の取込・当選メール設定・リマインド設定は、イベント単位の認可つきcallableを使う。legacyのcreateLegacyEventとは別(意味を拡張しない)。
const eventCreateApi = createEventCreateApi({getDb: getFirestore, serverTimestamp});
// イベントのアーカイブ・復元・テストイベントの区分(システム管理者のみ)。データの移動・削除はしない。
const {createEventArchiveApi} = require("./confirmed/event_archive_api");
const eventArchiveApi = createEventArchiveApi({getDb: getFirestore, serverTimestamp});
exports.getConfirmedEventArchiveStatus = confirmedCallable("systemAdmin", eventArchiveApi.getStatus, {timeoutSeconds: 30});
exports.archiveConfirmedEvent = confirmedCallable("systemAdmin", eventArchiveApi.archive, {timeoutSeconds: 60});
exports.restoreConfirmedEvent = confirmedCallable("systemAdmin", eventArchiveApi.restore, {timeoutSeconds: 30});
exports.setConfirmedEventCategory = confirmedCallable("systemAdmin", eventArchiveApi.setCategory, {timeoutSeconds: 30});
exports.createConfirmedEvent = confirmedCallable("systemAdmin", eventCreateApi.createEvent, {timeoutSeconds: 30});
// 新方式イベントの基本情報とprogramの読み取り(Phase 1B: 対象イベントのevent_manager以上。CSV取込画面の「どのイベントへ取り込むか」の表示用。Phase 11B)
exports.getConfirmedEventSummary = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, eventCreateApi.getSummary, {...READABLE_WHEN_ARCHIVED, timeoutSeconds: 30});
// イベント設定(基本情報の確認・修正)。対象イベントのevent_manager以上(システム管理者・そのイベントのイベント管理者)。
// 編集できるのはイベント名・開始/終了日時・会場名・住所・アクセスだけ。読み込んだ時点の値と照合して同時更新の上書きを防ぎ、変更履歴を追記する。
// 受付スタッフ・受付キー(アカウント不要)・参加者からは呼べない。メールの再送・変更通知はしない。
const eventSettingsApi = createEventSettingsApi({getDb: getFirestore, serverTimestamp});
exports.getConfirmedEventSettings = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, eventSettingsApi.getSettings, {...READABLE_WHEN_ARCHIVED, timeoutSeconds: 30});
exports.updateConfirmedEventSettings = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, eventSettingsApi.updateSettings, {timeoutSeconds: 30});
// イベント終了後の最終実績(参加者全員の申込内容・HEBEL属性・programごとの予定と受付結果)の読み取り。対象イベントのevent_manager以上。
// 読み取りのみ(書込み・ファイル保存・公開URLなし)。Excelはブラウザ上で作る。受付スタッフ・受付キー(アカウント不要)からは呼べない。
const attendanceReportApi = createAttendanceReportApi({getDb: getFirestore});
exports.getConfirmedAttendanceReport = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, attendanceReportApi.getReport, {...READABLE_WHEN_ARCHIVED, timeoutSeconds: 120});
const winnerMailApi = createWinnerMailApi({
  getDb: getFirestore, serverTimestamp, generateQrPng, getAppBaseUrl: () => appBaseUrl.value(),
});
const {createTestMailApi} = require("./confirmed/test_mail_api");
const testMailApi = createTestMailApi({
  getDb: getFirestore, serverTimestamp, generateQrPng, getAppBaseUrl: () => appBaseUrl.value(),
  getTransport: () => createMailApiTransport({endpoint: mailApiUrl.value(), apiKey: mailApiKey.value()}),
});
exports.getConfirmedTestMailSettings = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, testMailApi.settings, {...READABLE_WHEN_ARCHIVED, enforceAppCheck: true, timeoutSeconds: 60});
exports.updateConfirmedTestMailPolicy = confirmedCallable("systemAdmin", testMailApi.setPolicy, {enforceAppCheck: true, archiveScope: EVENT_SCOPES.dataEventId});
exports.previewConfirmedTestMail = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, testMailApi.preview, {enforceAppCheck: true, timeoutSeconds: 60});
exports.sendConfirmedTestMail = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, testMailApi.send, {enforceAppCheck: true, secrets: [mailApiKey], timeoutSeconds: 120});
// Independent completion notices. No participant worker awaits this trigger.
const {onDocumentUpdated} = require("firebase-functions/v2/firestore");
const {createDeliveryConfirmationApi} = require("./confirmed/delivery_confirmation");
const deliveryConfirmationApi = createDeliveryConfirmationApi({
  getDb: getFirestore, serverTimestamp, generateQrPng,
  getTransport: () => createMailApiTransport({endpoint: mailApiUrl.value(), apiKey: mailApiKey.value()}),
});
exports.getDeliveryConfirmationSettings = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, deliveryConfirmationApi.settings, {...READABLE_WHEN_ARCHIVED, enforceAppCheck: true});
exports.updateDeliveryConfirmationPolicy = confirmedCallable("systemAdmin", deliveryConfirmationApi.setPolicy, {enforceAppCheck: true, archiveScope: EVENT_SCOPES.dataEventId});
exports.getDeliveryConfirmationReport = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, deliveryConfirmationApi.getReport, {...READABLE_WHEN_ARCHIVED, enforceAppCheck: true});
exports.previewManualDeliveryConfirmation = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, deliveryConfirmationApi.previewManual, {enforceAppCheck: true, timeoutSeconds: 120});
exports.sendManualDeliveryConfirmation = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, deliveryConfirmationApi.sendManual, {enforceAppCheck: true, secrets: [mailApiKey], timeoutSeconds: 540});
exports.retryDeliveryConfirmation = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, deliveryConfirmationApi.retry, {enforceAppCheck: true, secrets: [mailApiKey], timeoutSeconds: 120});
exports.resumeDeliveryConfirmation = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, deliveryConfirmationApi.resume, {enforceAppCheck: true, secrets: [mailApiKey], timeoutSeconds: 540});
exports.notifyDeliveryConfirmationCompleted = onDocumentUpdated({document: "sendJobs/{jobId}", region: "asia-northeast1", secrets: [mailApiKey], timeoutSeconds: 540, maxInstances: 2, retry: true}, async event => {
  if (!event.data) return;
  const after = event.data.after.data();
  const run = () => deliveryConfirmationApi.onCompleted({jobId: event.params.jobId, before: event.data.before.data(), after});
  if (!after || typeof after.eventId !== "string" || !after.eventId) return void await run();
  try {
    await runWithArchiveGuard(after.eventId, run);
  } catch (error) {
    if (!isArchivedError(error)) throw error; // アーカイブ済みイベントの配信確認メールは送らない(再試行もしない)
  }
});
const winnerSendApi = createWinnerSendApi({
  getDb: getFirestore, serverTimestamp, generateQrPng, getAppBaseUrl: () => appBaseUrl.value(),
  getTransport: () => createMailApiTransport({endpoint: mailApiUrl.value(), apiKey: mailApiKey.value()}),
});
exports.getConfirmedWinnerMailSettings = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, winnerMailApi.getSettings, READABLE_WHEN_ARCHIVED);
exports.updateConfirmedWinnerMailTemplate = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, winnerMailApi.updateTemplate);
exports.previewConfirmedWinnerMail = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, winnerMailApi.preview, {timeoutSeconds: 60});
exports.createConfirmedWinnerMailJob = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, winnerSendApi.createJob, {timeoutSeconds: 300});
exports.processConfirmedWinnerMailJob = confirmedEventCallable("eventManager", EVENT_SCOPES.sendJobEventId, winnerSendApi.processJob, {secrets: [mailApiKey], timeoutSeconds: 300});
exports.retryFailedConfirmedWinnerMails = confirmedEventCallable("eventManager", EVENT_SCOPES.sendJobEventId, winnerSendApi.retryFailed, {timeoutSeconds: 120});
// サーバー側の継続処理(Phase 9A)。管理者の「送信開始」は、希望(dispatchActive)をsendJobsに記録するだけ。
// 実際の配送は、下の定期実行が、ブラウザとは無関係に最後まで進める。配送の状態・claim・leaseは従来のsendJobs/mailDeliveriesが正本。
exports.startConfirmedWinnerMailDelivery = confirmedEventCallable("eventManager", EVENT_SCOPES.sendJobEventId, winnerSendApi.startDelivery, {timeoutSeconds: 60});
// 前日リマインド(Phase 9B)。イベント全体の全active participantが対象(取込回は問わない)。当選メールとは別のtype・別のjob・別の配送記録・別のテンプレート。
// 配送エンジンとサーバー側の継続処理(下のsweep)は当選メールと共通。設定・プレビュー・手動開始・状態・失敗分の再送はすべて対象イベントのevent_manager以上(Phase 1B)。
const {createBroadcastApi} = require("./confirmed/broadcast_api");
// 改修G: 送信元(認証済みFromの一覧・指定の検証)のため、設定・プレビュー・開始・対象者確認はmail-apiへ問い合わせる(secretsが必要)。
const broadcastApi = createBroadcastApi({getDb: getFirestore, serverTimestamp, generateQrPng, getAppBaseUrl: () => appBaseUrl.value(), winnerSendApi,
  getTransport: () => createMailApiTransport({endpoint: mailApiUrl.value(), apiKey: mailApiKey.value()})});
exports.getConfirmedBroadcastSettings = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, broadcastApi.settings, {...READABLE_WHEN_ARCHIVED, enforceAppCheck: true, secrets: [mailApiKey], timeoutSeconds: 300});
exports.saveConfirmedBroadcastDraft = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, broadcastApi.saveDraft, {enforceAppCheck: true, timeoutSeconds: 60});
exports.previewConfirmedBroadcastMail =confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, broadcastApi.preview, {enforceAppCheck: true, secrets: [mailApiKey], timeoutSeconds: 300});
exports.startConfirmedBroadcastDelivery = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, broadcastApi.start, {enforceAppCheck: true, secrets: [mailApiKey], timeoutSeconds: 300});
// 改修G: 正式送信前の対象者確認(絞り込み・除外を反映した一覧と件数。送信・書込みなし)
exports.listConfirmedBroadcastTargets = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, broadcastApi.targets, {enforceAppCheck: true, secrets: [mailApiKey], timeoutSeconds: 300});
// 改修H: 予約送信。期限の来た予約は、下の毎分の送信処理(sweepConfirmedMailDelivery)が開始する(新しいインフラは使わない)。
const {createBroadcastScheduleApi} = require("./confirmed/broadcast_schedule_api");
const broadcastScheduleApi = createBroadcastScheduleApi({getDb: getFirestore, serverTimestamp, broadcastApi});
exports.listConfirmedBroadcastSchedules = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, broadcastScheduleApi.list, {...READABLE_WHEN_ARCHIVED, enforceAppCheck: true, timeoutSeconds: 60});
exports.createConfirmedBroadcastSchedule = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, broadcastScheduleApi.create, {enforceAppCheck: true, secrets: [mailApiKey], timeoutSeconds: 300});
exports.updateConfirmedBroadcastSchedule = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, broadcastScheduleApi.update, {enforceAppCheck: true, secrets: [mailApiKey], timeoutSeconds: 300});
exports.cancelConfirmedBroadcastSchedule = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, broadcastScheduleApi.cancel, {enforceAppCheck: true, timeoutSeconds: 60});
exports.sendConfirmedBroadcastScheduleNow = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, broadcastScheduleApi.sendNow, {enforceAppCheck: true, secrets: [mailApiKey], timeoutSeconds: 300});
exports.getConfirmedBroadcastJob = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, broadcastApi.getJob, {...READABLE_WHEN_ARCHIVED, enforceAppCheck: true, timeoutSeconds: 300});
exports.resumeConfirmedBroadcastDelivery = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, broadcastApi.resume, {enforceAppCheck: true, timeoutSeconds: 300});
exports.retryFailedConfirmedBroadcastMails = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, broadcastApi.retry, {enforceAppCheck: true, timeoutSeconds: 300});
exports.getConfirmedBroadcastRecovery = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, broadcastApi.recovery, {enforceAppCheck: true, timeoutSeconds: 300});
exports.confirmConfirmedBroadcastRecovery = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, broadcastApi.confirmRecovery, {enforceAppCheck: true, timeoutSeconds: 300});
const reminderApi = createReminderApi({
  getDb: getFirestore, serverTimestamp, generateQrPng, getAppBaseUrl: () => appBaseUrl.value(), winnerSendApi,
});
const {createReminderRecoveryApi} = require("./confirmed/reminder_recovery");
const reminderRecoveryApi = createReminderRecoveryApi({getDb: getFirestore, serverTimestamp: () => FieldValue.serverTimestamp(), generateQrPng, getAppBaseUrl: () => appBaseUrl.value()});
exports.getConfirmedReminderRecovery = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, reminderRecoveryApi.preview, {timeoutSeconds: 120});
exports.confirmConfirmedReminderRecovery = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, reminderRecoveryApi.confirm, {timeoutSeconds: 120});
exports.getConfirmedReminderSettings = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, reminderApi.getSettings, {...READABLE_WHEN_ARCHIVED, timeoutSeconds: 120});
exports.updateConfirmedReminderSettings = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, reminderApi.updateSettings, {timeoutSeconds: 60});
exports.previewConfirmedReminderMail = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, reminderApi.preview, {timeoutSeconds: 60});
exports.startConfirmedReminderDelivery = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, reminderApi.startDelivery, {timeoutSeconds: 300});
exports.getConfirmedReminderJob = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, reminderApi.getJob, {...READABLE_WHEN_ARCHIVED, timeoutSeconds: 60});
exports.retryFailedConfirmedReminderMails = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, reminderApi.retryFailed, {timeoutSeconds: 120});
// 内部の定期実行(ブラウザ・callableからは起動できない)。旧mailJobsのSchedulerとは別のconfirmed専用。mail-apiのSecretは従来の注入方式のまま。
// 1) 前日リマインドの送信時刻に達したイベントのジョブを作成して引き渡す(同じイベントのジョブは1つ) 2) 引き渡されたジョブの配送を進める。
// maxInstances: 1 で同時実行を1つに抑える(at-least-onceでも二重に動かさない。最終防御はitem単位のclaim)。
exports.sweepConfirmedMailDelivery = onSchedule(
  {schedule: "every 1 minutes", timeZone: "Asia/Tokyo", region: "asia-northeast1", secrets: [mailApiKey], timeoutSeconds: 300, maxInstances: 1},
  async () => {
    let reminders = 0;
    try {
      reminders = (await reminderApi.reconcileDue({limit: winnerSendApi.worker.limits.maxJobsPerSweep})).created.length;
    } catch (error) {
      console.error("reminder reconcile failed", {code: (error && error.code) || "error"}); // 配送のsweepは止めない
    }
    let schedules = [];
    try {
      schedules = await broadcastScheduleApi.runDue(); // 改修H: 期限の来た予約送信を開始する(二重開始はtransactionで防ぐ)
    } catch (error) {
      console.error("broadcast schedule run failed", {code: (error && error.code) || "error"}); // 配送のsweepは止めない
    }
    const results = await winnerSendApi.runSweep();
    console.log("confirmed mail delivery sweep", {jobs: results.length, remindersCreated: reminders, schedulesStarted: schedules.filter((x) => x.status === "started").length,
      schedulesMissed: schedules.filter((x) => x.status === "missed").length, processed: results.reduce((n, r) => n + (r.processed || 0), 0)});
  },
);
// 送信管理画面用の読み取り専用API(Phase 1B: 対象イベントのevent_manager以上。getConfirmedWinnerMailJobはsendJobsのeventIdで認可)。Flutterはsendjobs/items/mailDeliveriesをFirestoreから直接読まず、必ずこれ経由で状態を取得する。
exports.listConfirmedWinnerMailBatches = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, winnerSendApi.listBatches, {...READABLE_WHEN_ARCHIVED, timeoutSeconds: 120});
exports.getConfirmedWinnerMailJob = confirmedEventCallable("eventManager", EVENT_SCOPES.sendJobEventId, winnerSendApi.getJob, {...READABLE_WHEN_ARCHIVED, timeoutSeconds: 60});

// Web参加証とprogram別受付(confirmed)。
// - getConfirmedParticipantPass: 参加者本人がログインなしで自分の参加証を閲覧(読み取り専用)。participantId+publicIdの組だけで閲覧でき、
//   受付・変更はできない。Phase 10でApp Check強制とrate limitを有効にする(auth.jsのPUBLIC_PASS_CALLABLE_OPTIONS / createPassApiのcheckRateLimit)
// - getConfirmedReceptionView / checkInConfirmedProgram: 受付は対象イベントのstaff以上(Phase 1B。Firebase Auth + eventAssignments/accessRoles)。
//   participant・attendanceが対象イベントに属することはハンドラが正本で照合する(event-mismatchは拒否)。programAttendancesが受付の正本
const passApi = createPassApi({getDb: getFirestore, serverTimestamp, getAppBaseUrl: () => appBaseUrl.value()});
exports.getConfirmedParticipantPass = confirmedPublicPassCallable(limitedByParticipant(VIEW_LIMITS, passApi.getPass), PUBLIC_SECRETS);
exports.getConfirmedReceptionView = confirmedEventCallable("eventStaff", EVENT_SCOPES.dataEventId, passApi.getReceptionView);
exports.checkInConfirmedProgram = confirmedEventCallable("eventStaff", EVENT_SCOPES.dataEventId, passApi.checkIn);
// 受付後の訂正・取消(Phase 1B: 対象イベントのstaff以上に開放。他イベントは不可)。受付状態の正本はprogramAttendancesのまま。実変更ごとにhistoryを1件追記する。
exports.correctConfirmedProgramAttendance = confirmedEventCallable("eventStaff", EVENT_SCOPES.dataEventId, passApi.correct);
exports.cancelConfirmedProgramCheckIn = confirmedEventCallable("eventStaff", EVENT_SCOPES.dataEventId, passApi.cancel);
// 参加者検索・正式QR表示(改修B)。対象イベントの受付スタッフ以上(受付・訂正・取消と同じ範囲)。読み取り専用。
// 受付キー端末(アカウントなし)からは使えない。QRは新しく発行せず、当選メールと同じ文字列・画像を返す。
// QRなしの直接受付(改修C)は、cardのparticipantId・publicIdで既存の受付API(上の4本)を呼ぶ(二重受付防止・履歴は共通)。
const {createParticipantSearchApi} = require("./confirmed/participant_search_api");
const participantSearchApi = createParticipantSearchApi({getDb: getFirestore, getAppBaseUrl: () => appBaseUrl.value(), generateQrPng, passApi});
exports.searchConfirmedParticipants = confirmedEventCallable("eventStaff", EVENT_SCOPES.dataEventId, participantSearchApi.search, {...READABLE_WHEN_ARCHIVED, timeoutSeconds: 30});
exports.getConfirmedParticipantCard = confirmedEventCallable("eventStaff", EVENT_SCOPES.dataEventId, participantSearchApi.card, {...READABLE_WHEN_ARCHIVED, timeoutSeconds: 30});
// 社内テスト参加者の指定(改修E・F・G。名簿・実績報告書・モニター・一斉メールの対象から除く目印)。イベント管理者以上。
const {createTestParticipantsApi} = require("./confirmed/test_participants_api");
const testParticipantsApi = createTestParticipantsApi({getDb: getFirestore, serverTimestamp});
exports.getConfirmedTestParticipants = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, testParticipantsApi.list, {...READABLE_WHEN_ARCHIVED, timeoutSeconds: 30});
exports.setConfirmedTestParticipant = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, testParticipantsApi.set, {timeoutSeconds: 30});
// 主催者向けリアルタイムモニター(改修E)。閲覧URLの発行・期限変更・無効化・公開終了と、主催者向け実績(集計のみ)はイベント管理者以上。
// 閲覧(getConfirmedMonitorSummary)はログイン不要の公開入口: App Check必須・閲覧URLのtoken必須・接続元IPとtoken単位のrate limit。
// 返すのは集計値だけ(個人情報なし)。公開終了・無効化・期限切れでは集計のための読み取りをしない。
const {createMonitorApi} = require("./confirmed/monitor_api");
const monitorApi = createMonitorApi({getDb: getFirestore, serverTimestamp});
exports.getConfirmedMonitorLink = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, monitorApi.getStatus, {...READABLE_WHEN_ARCHIVED, timeoutSeconds: 30});
exports.issueConfirmedMonitorLink = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, monitorApi.issue, {timeoutSeconds: 30});
exports.updateConfirmedMonitorLinkExpiry = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, monitorApi.updateExpiry, {timeoutSeconds: 30});
exports.revokeConfirmedMonitorLink = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, monitorApi.revoke, {timeoutSeconds: 30});
exports.endConfirmedMonitorLink = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, monitorApi.end, {timeoutSeconds: 30});
exports.getConfirmedMonitorReport = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, monitorApi.report, {...READABLE_WHEN_ARCHIVED, timeoutSeconds: 60});
const MONITOR_LIMITS = {ip: RATE_LIMIT_POLICIES.monitorIp, target: RATE_LIMIT_POLICIES.monitorTarget};
function limitedByMonitorToken(limits, handler) {
  return async (context) => {
    await rateLimiter.check(limits.ip, clientIpOf(context.request));
    const data = context.data;
    const token = data && typeof data === "object" && typeof data.token === "string" && data.token !== "" ? data.token.slice(0, 128) : null;
    if (token) await rateLimiter.check(limits.target, token);
    return handler(context);
  };
}
exports.getConfirmedMonitorSummary = publicCapabilityCallable(limitedByMonitorToken(MONITOR_LIMITS, monitorApi.summary), PUBLIC_SECRETS);
// Qualification changes use the existing event-manager authorization boundary.
const {createQualificationChangeApi} = require("./confirmed/qualification_change_api");
const qualificationChangeApi = createQualificationChangeApi({getDb: getFirestore, serverTimestamp});
exports.getConfirmedQualificationChange = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, qualificationChangeApi.get, READABLE_WHEN_ARCHIVED);
exports.changeConfirmedQualification = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, qualificationChangeApi.change);
exports.reviewConfirmedQualificationDelivery = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, qualificationChangeApi.reviewDelivery);
const {createQualificationNoticeApi} = require("./confirmed/qualification_notice_api");
const qualificationNoticeApi = createQualificationNoticeApi({
  getDb:getFirestore, serverTimestamp, generateQrPng, getAppBaseUrl:() => appBaseUrl.value(),
  getTransport:() => createMailApiTransport({endpoint:mailApiUrl.value(), apiKey:mailApiKey.value()}),
});
exports.previewConfirmedQualificationNotice = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, qualificationNoticeApi.preview);
exports.sendConfirmedQualificationNotice = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, qualificationNoticeApi.send, {secrets:[mailApiKey], timeoutSeconds:120});

// 受付スタッフ用QR(アカウントを持たない受付スタッフの端末に、対象イベントの受付だけを許可する)。
// - issueReceptionStaffKey: PCの「受付」画面(正式ログインした対象イベントのstaff以上)が、QRに載せる受付キーを取得する(有効期限24時間)
// - *ByStaffKey: QRを読んだ端末(ログインなし・App Check必須)が、受付キーで呼ぶ。許可するのは受付画面の表示と初回受付だけ
//   (訂正・取消・管理機能・他イベントは不可。受付キーはdata.eventIdのイベントのキーとしてサーバーが毎回検証する)
const receptionKeyApi = createReceptionKeyApi({getDb: getFirestore, serverTimestamp});
exports.issueReceptionStaffKey = confirmedEventCallable("eventStaff", EVENT_SCOPES.dataEventId, receptionKeyApi.issue, {timeoutSeconds: 30});
exports.getReceptionStaffSessionByStaffKey = confirmedReceptionKeyCallable(receptionKeyApi.getSession);
exports.getConfirmedReceptionViewByStaffKey = confirmedReceptionKeyCallable(passApi.getReceptionView);
exports.checkInConfirmedProgramByStaffKey = confirmedReceptionKeyCallable(passApi.checkIn);

// 従来方式(legacy)の管理・受付・参加者本人API(Phase 10C)。旧画面がFirestoreを直接読み書きしていた経路の置き換え。
// admin: イベント一覧・詳細(参加者・受付・一括メール進捗)・作成・設定更新・参加者の手動登録
// staffOrAdmin: 受付(表示・受付実行・実参加人数の修正。参加者のメールアドレスは返さない)。書込みはサーバーのtransactionで再検証する
// 参加者本人(participantId+publicId): マイページの取得・正式登録・参加予定の回答。応答は最小限で、無効な理由はすべて同じ応答
exports.listLegacyEvents = confirmedCallable("admin", legacyApi.listEvents, {timeoutSeconds: 60});
exports.getLegacyEventAdminView = confirmedCallable("admin", legacyApi.getEventAdminView, {timeoutSeconds: 60});
exports.createLegacyEvent = confirmedCallable("admin", legacyApi.createEvent, {timeoutSeconds: 30});
exports.updateLegacyEventSettings = confirmedCallable("admin", legacyApi.updateEventSettings, {timeoutSeconds: 30});
exports.createLegacyParticipant = confirmedCallable("admin", legacyApi.createParticipant, {timeoutSeconds: 30});
// 受付QRの入口の振り分け(Phase 1B: 従来のstaff/admin、または対象イベントのstaff以上。legacyの受付入口は従来どおり)。返すのは kind("legacy"/"confirmed")のみ。未認証ではイベントを問い合わせられない。
exports.getEventKind = confirmedEventCallable("eventStaffOrLegacyStaff", EVENT_SCOPES.dataEventId, legacyApi.getEventKind, {...READABLE_WHEN_ARCHIVED, timeoutSeconds: 30});
exports.getLegacyReceptionView = confirmedCallable("staffOrAdmin", legacyApi.getReceptionView, {timeoutSeconds: 30});
exports.checkInLegacyParticipant = confirmedCallable("staffOrAdmin", legacyApi.checkInParticipant, {timeoutSeconds: 30});
exports.updateLegacyAttendedCount = confirmedCallable("staffOrAdmin", legacyApi.updateAttendedCount, {timeoutSeconds: 30});
exports.getLegacyParticipantPage = publicCapabilityCallable(limitedByParticipant(VIEW_LIMITS, legacyApi.getParticipantPage), PUBLIC_SECRETS);
exports.confirmLegacyParticipation = publicCapabilityCallable(limitedByParticipant(UPDATE_LIMITS, legacyApi.confirmParticipation), PUBLIC_SECRETS);
exports.answerLegacyReconfirmation = publicCapabilityCallable(limitedByParticipant(UPDATE_LIMITS, legacyApi.answerReconfirmation), PUBLIC_SECRETS);

// 当日登録は対象イベントのログイン済み受付スタッフ以上。受付キーには公開しない。
const {createWalkInApi} = require('./confirmed/walk_in_api');
const walkInApi = createWalkInApi({getDb: getFirestore, serverTimestamp: () => FieldValue.serverTimestamp()});
exports.getConfirmedWalkInOptions = confirmedEventCallable("eventStaff", EVENT_SCOPES.dataEventId, walkInApi.options);
exports.registerConfirmedWalkIn = confirmedEventCallable("eventStaff", EVENT_SCOPES.dataEventId, walkInApi.register);

// クローク管理(預かり品)。入場受付とは独立(書くのはcloakSettings・cloakItemsだけ)。窓口の操作は対象イベントのログイン済み受付スタッフ以上。
// 設定・番号札の発行・半券紛失の返却・取消・訂正・紙台帳入力・履歴はイベント管理者以上。受付キー(アカウントなし)には公開しない。
const {createCloakApi} = require("./confirmed/cloak_api");
const cloakApi = createCloakApi({getDb: getFirestore, serverTimestamp: () => FieldValue.serverTimestamp(), getAppBaseUrl: () => appBaseUrl.value()});
exports.getConfirmedCloakSettings = confirmedEventCallable("eventStaff", EVENT_SCOPES.dataEventId, cloakApi.getSettings, {...READABLE_WHEN_ARCHIVED, timeoutSeconds: 30});
exports.updateConfirmedCloakSettings = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, cloakApi.updateSettings, {timeoutSeconds: 30});
exports.issueConfirmedCloakTags = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, cloakApi.issueTags, {timeoutSeconds: 30});
exports.getConfirmedCloakTags = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, cloakApi.getTags, {timeoutSeconds: 30});
exports.lookupConfirmedCloak = confirmedEventCallable("eventStaff", EVENT_SCOPES.dataEventId, cloakApi.lookup, {...READABLE_WHEN_ARCHIVED, timeoutSeconds: 30});
exports.getConfirmedCloakBoard = confirmedEventCallable("eventStaff", EVENT_SCOPES.dataEventId, cloakApi.board, {...READABLE_WHEN_ARCHIVED, timeoutSeconds: 30});
exports.depositConfirmedCloakItems = confirmedEventCallable("eventStaff", EVENT_SCOPES.dataEventId, cloakApi.deposit, {timeoutSeconds: 30});
exports.returnConfirmedCloakItem = confirmedEventCallable("eventStaff", EVENT_SCOPES.dataEventId, cloakApi.returnItem, {timeoutSeconds: 30});
exports.manageConfirmedCloakItem = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, cloakApi.manage, {timeoutSeconds: 30});
exports.getConfirmedCloakHistory = confirmedEventCallable("eventManager", EVENT_SCOPES.dataEventId, cloakApi.history, {...READABLE_WHEN_ARCHIVED, timeoutSeconds: 60});
