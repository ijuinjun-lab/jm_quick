# 総合改修 本番公開の準備・実施記録

対象：JM QUICK（Firebase `jm-quick`）と、共用の mail-api（`jm-common-mail-api`、プロジェクト `jm-event-entry`）。
第1〜5節は公開前の計画・履歴。実施済みの内容は第6節と末尾の当日参加者登録の公開完了記録を参照。今回、共用mail-apiは公開対象に含めていない。

## 1. 公開する内容

| 区分 | 内容 | 現在の本番 |
|---|---|---|
| Git | main の 0cd64e3〜（第1〜4段階。下記「コミット」）。origin へは未push | 1618d27 |
| Hosting | 新しいWebアプリ（カメラ・受付・検索・モニター・Excel・一斉メール・予約） | 1618d27 のビルド（main.dart.js SHA256 7f8faacb…） |
| Functions | **全関数**を deploy する。`auth.js`（イベント単位の認可）が、ほぼすべての認可つき関数に関わるため。exportは92本から109本に増える（新規17本） | 11/17 deploy |
| Firestore Rules | `monitorLinks`・`eventTestParticipants`・`broadcastSchedules` の全拒否を追加（既存の規則は変更なし） | 既存 |
| Firestore インデックス | 追加なし（新しいクエリは単一項目の等価条件だけ） | — |
| mail-api | 任意の `fromEmail`（許可リスト）・`replyTo`・`GET /v1/senders`・features に `sender` を追加（後方互換） | revision `jm-common-mail-api-00005-6pk` |
| mail-api の環境変数 | `MAIL_ALLOWED_FROM`（SendGridで認証済みのアドレスだけをカンマ区切りで） | 未設定 |

新規の関数（17本）：
- 参加者検索：`searchConfirmedParticipants`・`getConfirmedParticipantCard`
- テスト参加者：`getConfirmedTestParticipants`・`setConfirmedTestParticipant`
- モニター：`getConfirmedMonitorLink`・`issueConfirmedMonitorLink`・`updateConfirmedMonitorLinkExpiry`・`revokeConfirmedMonitorLink`・`endConfirmedMonitorLink`・`getConfirmedMonitorReport`・`getConfirmedMonitorSummary`（公開）
- 一斉メール：`listConfirmedBroadcastTargets`
- 予約：`listConfirmedBroadcastSchedules`・`createConfirmedBroadcastSchedule`・`updateConfirmedBroadcastSchedule`・`cancelConfirmedBroadcastSchedule`・`sendConfirmedBroadcastScheduleNow`

既存の関数で、secretの付与が増えるもの（mail-apiへの問い合わせのため）：`getConfirmedBroadcastSettings`・`previewConfirmedBroadcastMail`・`startConfirmedBroadcastDelivery`。

## 2. 承認をいただく事項

1. JM QUICK の本番 deploy（Hosting・全Functions・Rules）
2. origin への push
3. mail-api の再deploy（**別プロジェクト `jm-event-entry` の共用サービス**）と `MAIL_ALLOWED_FROM` の設定
   - 再deployしない場合も、JM QUICKは既定のFromで送信できる（送信元の指定つきの送信だけが止まる）
   - jm-event-entry 側の利用元への影響確認（ソースがローカルに無いため）を、担当者にお願いしたい
4. 実機検証のためのテスト運用（下記4）での、本番への書き込み
   - テスト用イベントの作成と、社内テスト参加者の取込
   - 社内アドレスへのテストメール送信

## 3. 手順（承認後に実施）

1. 公開前の確認
   - `git status` が clean であること
   - `git log origin/main..main` が 0cd64e3 以降のコミットだけであること
2. 公開前のデータの基準値：`node .build/overhaul-20261130/baseline.cjs before-release`（217名・延べ552名・全hash）
3. ビルド
   - 現在の `build/web` を `.build/overhaul-20261130/deployed_web_1618d27/` へ退避する（戻すとき用）
   - `python3 scripts/build_web_release.py` を実行する（App Checkのサイトキーを含めたビルドと確認を、スクリプトが行う）
   - `--verify-only` で、`site key not configured` が0件であることを確認する
4. テスト（直前に再実行）：`flutter analyze`・`flutter test`・`cd functions && npm test`・Emulator全件・`cd cloudrun/mail-api && npm test`
5. deploy
   - `firebase deploy --only firestore:rules`
   - `firebase deploy --only functions`
   - `firebase deploy --only hosting`
6. deploy後の確認
   - 公開中の main.dart.js のSHA256が、手順3のビルドと一致すること
   - Functions の一覧が109本であること
   - `getConfirmedMonitorSummary` がApp Checkなしで拒否されること
   - 本番データの基準値が、公開前と一致すること
7. mail-api（承認が別に必要）
   - `jm-event-entry` で `jm-common-mail-api` を `cloudrun/mail-api` から再deployする
   - `MAIL_ALLOWED_FROM` を設定する
   - `/health` の features に `sender` が出ること、`/v1/senders` が認証なしで401になることを確認する
8. 戻し方
   - Hosting：Firebase コンソールのリリース履歴から、1つ前のリリースへ戻す
   - Functions：1618d27 をチェックアウトして deploy し直す
   - mail-api：Cloud Run で revision 00005-6pk へトラフィックを戻す
   - Rules：1618d27 の firestore.rules を deploy する

## 4. 実機検証（正式運用と分離したテスト運用。本番反映後）

- 準備（書き込みは承認後）
  - テスト用イベントを新規作成し、社内テスト参加者（社内アドレスのみ）を取り込む
  - 11/29のイベントには一切触れない
- 端末：iPhone Safari・iPhone Chrome・Android Chrome・タブレット・PC
- 手順：`docs/overhaul_20261130.md` の 1-7 に加えて、次を行う
  1. 参加者検索で社内テスト参加者を探し、QRを表示する → 別の端末でそのQRを読み、同じ参加者の受付画面になる
  2. 検索の詳細画面から「この端末で受付」→ 受付状況一覧・モニター・Excelに反映される
  3. 人数訂正・受付取消 → 一覧・モニター・Excelが変わる
  4. 主催者モニターのURLを発行し、別の端末でログインせずに開く
     - 30秒で更新されること
     - 公開終了で「このイベントは終了しました。」になること
  5. Excel ①〜⑤をPCで保存し、Microsoft Excelで開く（修復警告がないこと）。印刷プレビューで見出しが各ページに出ること
  6. 一斉メール：「実来場者のみ」で対象者を確認 → 社内アドレスへテスト送信 → リンクを押す
  7. 予約送信：5分後に予約 → 変更 → 取消 → 再予約 → 送信されること。送信時刻・件数・二重送信がないこと
- 判定：実機検証がすべて終わるまでは、正式運用可能と判定しない

## 5. 準備の実施記録（2026-12-01）

- 公開候補：main `cb91760`（origin より7コミット先行。push していない）
- 現在の公開物の退避：`.build/overhaul-20261130/deployed_web_1618d27/`（main.dart.js SHA256 7f8faacb…。公開中のものと一致）
- 公開用ビルド：`python3 scripts/build_web_release.py` → PASS
  - main.dart.js の SHA256：`2c4e4353b7cba5f172ed310e83905d5ae26a0a18f876722a3c0a022afb09428b`
  - `site key not configured` は0件
  - `vendor/jmq_qr_worker.js`・`jsqr.min.js` を含む
  - `build/web` はこのビルドに置き換わっている。公開中のものは変わっていない
- テスト（cb91760）
  - Flutter 852件合格（照合用の任意テスト1件はskip）
  - Functions単体 227件合格、mail-api 27件合格
  - Emulator 796件：取込の20並列テスト（高負荷時の既存の不安定さ。作業記録の5章）を除いて合格
- 本番データ：読み取り専用スナップショットで、全10コレクションのhashが改修前と一致（217名・延べ552名）
- deploy の前に、手順3を最初からやり直す（ビルドは同じコミットから作り直してよい）

## 6. 本番公開の実施記録（2026-12-01 09:2x〜09:4x JST、承認済み）

- push：origin/main を 1618d27 から 42c5d2e へ更新した。push前に、追加差分（76ファイル）に実参加者の値・APIキー・受付キー・作業ファイルが含まれないことを確認した
- 公開前の確認
  - 送信ジョブは全28件が completed、送信待ち・送信中の配信は0件
  - 予約・モニターURL・テスト参加者の指定は0件、リマインドが有効なイベントは0件
  - 本番データの基準値が一致（217名・延べ552名）
  - 共用mail-apiの features は `html, attachments`（sender 未対応）、`/v1/senders` は404
- 高負荷時の20並列取込（承認時の指示）：整合性の確認版を6本同時×3回、計18回実行した
  - 途中中断が2回あった（うち1回は20件すべて中断）
  - 中断直後に重複・余分な取込は無く、同じ要求の再実行で完了した（created／replay）
  - 完了後の件数・状態・完了の記録1回の確認は、すべて合格した
- deploy
  1. Firestore Rules：完了
  2. Functions：全109本。追加17本・更新92本・削除0本
     - 途中で「Quota Exceeded」があり、22本がCLIの自動再試行で更新された。最終的に「Deploy complete」
     - 109本すべて、本日の更新でACTIVE
     - 再試行された22本と主要3本の本番ソース（index.js・auth.js・pass_api.js）がHEADと一致した
     - 毎分の送信処理の本番ソースは、JSファイル166個すべてがHEADと一致した
  3. Hosting：公開中の main.dart.js が `2c4e4353b7cba5f1…`（ビルドと一致）
     - `vendor/jmq_qr_worker.js` がGitと一致
     - サイトキーの警告0件
     - `/m` は noindex
- 公開後の確認
  - `getConfirmedMonitorSummary` はApp Checkなしで UNAUTHENTICATED
  - 毎分の送信処理は、ジョブ0・予約の開始0・見送り0でエラーなく動いている
  - 送信ジョブ・予約の状態は公開前と同じ
  - 本番データの基準値は改修前と一致
  - 旧モニター（Cloud Run）の revision は `00006-94c` のまま
- 対象外（指示どおり）：共用mail-api（jm-event-entry）と `MAIL_ALLOWED_FROM` は変更していない
- 次：`docs/device_test_overhaul.md` に沿って、テスト専用イベントでの検証と実機検証を行う（未実施）

## 2026-12-01 当日参加者登録の追加分（未deploy）

この追加作業では共用mail-apiを変更・deployしない。本文の以前の総合改修の公開計画と今回の承認範囲は分けて扱う。

- 新規Functions：`getConfirmedWalkInOptions`、`registerConfirmedWalkIn`（イベントstaff以上）。export合計111本。
- 変更する既存処理：参加者報告、モニター集計、一斉メールの宛先抽出／除外件数。依存関数を一部だけ取り残さないよう、総合改修のFunctions公開に含める。
- Hosting：管理・スタッフ登録画面、区分モニター、名簿・Excel、メール未登録件数表示。
- Firestore Rules／インデックス：今回の追加変更なし。新規コレクションなし。既存参加者の移行更新なし。
- 定員設定がないイベントは「定員未設定・現場確認」の注意表示。既存イベント設定画面には定員編集UIがないため、公開前に運用上の扱いを確認する。HEBEL以外の未導入属性は対象外。
- 公開前に実機・実カメラ・Excel本体の確認が残る。終了済みイベントへの登録や実参加者への送信を検証に使わない。
- ビルドは既存 `python3 scripts/build_web_release.py` で行う。実施ログ・残件は `docs/overhaul_20261130.md` の2026-12-01追加節を参照。
- 今回の依頼は実装・検証まで。本番deployは承認後に別途実施する。

## 当日登録の公開実施方針（2026-12-01、今回の承認）

今回の指示により、当日登録追加分のcommit・push・本番公開を実施する。過去の「全Functions」「Rules」「mail-api」の公開手順を今回の対象には広げない。追加開発はしない。

- Hosting：検証済み `build/web`（main.dart.js SHA256 `9025cfb2b1bcc4e9ad17a43cffbffac8aa01c3baf9460e883b6e42bb88e65649`）。再ビルドせず、既存検証ログと `--verify-only` を確認する。
- Functions：次の15本のみ。新規2本、既存更新13本。既存当選メールの手動処理は `winner-` のジョブに限定され、今回の一斉メール対象抽出変更を呼ばないため対象外。
  - 登録：`getConfirmedWalkInOptions`, `registerConfirmedWalkIn`
  - 区分集計：`getConfirmedAttendanceReport`, `getConfirmedMonitorReport`, `getConfirmedMonitorSummary`
  - 一斉メール対象・確認・開始：`getConfirmedBroadcastSettings`, `previewConfirmedBroadcastMail`, `startConfirmedBroadcastDelivery`, `listConfirmedBroadcastTargets`
  - 配送回復時の対象再照合：`getConfirmedBroadcastRecovery`, `confirmConfirmedBroadcastRecovery`
  - 予約時／開始時の対象抽出：`createConfirmedBroadcastSchedule`, `updateConfirmedBroadcastSchedule`, `sendConfirmedBroadcastScheduleNow`
  - 既存定期処理の対象再照合：`sweepConfirmedMailDelivery`
- Rules／インデックス：差分なし、deployしない。その他のFunctions・共用mail-api・他JMシステムもdeployしない。
- 終了済みイベントの参加者・資格・受付履歴・メール履歴は読み取りによる件数／ハッシュで公開前後を照合する。書込みを伴う本番スモークテストは実施しない。
- `docs/device_test_overhaul.md` に当日登録の実機検証項目を追加。NETWORK技術引継ぎ資料は同じコミットに保全する。

## 当日参加者登録 本番公開完了（2026-12-01 17:34 JST）

- 実装コミット：`6a91548fc18f6e0f16bebfb281525dfcf8ab54b3`。origin/mainへpush後、上記Functions 15本（新規2・更新13）とHostingだけをdeploy。ともに終了コード0。
- 公開先：https://jm-quick.web.app ／ Hosting version `272dbe830dbd8c4e`。
- Functions：計111本すべてACTIVE。対象15本の配布ZIPからJS・package定義170ファイルずつを照合し、Git内容・ローカルのソースハッシュと完全一致。残り96本のupdateTimeは公開前と同じ。
- Hosting：Firebase生成の予約ファイル2件を除く配布35ファイルのgzip SHA256がビルドと一致。公開URLのmain.dart.js SHA256は `9025cfb2b1bcc4e9ad17a43cffbffac8aa01c3baf9460e883b6e42bb88e65649`。`/`・`/console`・`/console/walk-in` のHTMLとQR Workerもローカル／Gitと一致。
- Rules：ローカルと本番の内容が一致し、公開前後でRules releaseは不変。Rules・インデックスはdeployしていない。
- 新規API2本は、未認証リクエストをHTTP 401 / UNAUTHENTICATEDで拒否。登録を伴う本番スモークテストは行っていない。
- 全7イベントの11項目（events、participants、programAttendances、importBatches、sendJobs、mailDeliveries、mailLogs、mailJobs、broadcastSchedules、attendanceHistory、sendJobItems）の件数・全内容ハッシュが公開前後で一致。参加者527件、資格795件、受付履歴396件、配送1284件を維持。
- 11/29終了イベントは従前の10項目のハッシュにも一致。実来場217申込・延べ552名・受付済み311資格を維持。
- 送信ジョブ28件は全件completedのまま。送信待ち／送信中・予約・有効リマインドはゼロ。公開後の毎分処理3回はjobs / remindersCreated / schedulesStarted / schedulesMissed / processedがすべて0。メール送信は行っていない。
- 共用mail-api、JM Event Entry、JM EVENT NETWORKのコード・サービスは変更していない。NETWORK技術引継ぎは実装コミットに保全。定員UIなどの追加開発、新規ステージング、終了イベントのデータ書込みも行っていない。
- 実機手順：`docs/device_test_overhaul.md` の第6節。実機・実カメラ・Excel本体の検証は未実施。テスト専用イベントと架空参加者を用い、今回追加分のメール確認は対象抽出まで（送信しない）。
- ローカル証跡：`.build/walkin-release-20261201/` のrelease-manifest、verification、function-source-verification、data-before/after、auth-smoke、jobs-after、sweep-afterとdeployログ。個人情報の生データや認証情報はGitへ追加していない。
