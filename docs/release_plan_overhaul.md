# 総合改修 本番公開の準備と手順（承認待ち）

対象：JM QUICK（Firebase `jm-quick`）と、共用の mail-api（`jm-common-mail-api`、プロジェクト `jm-event-entry`）。
この文書は**手順の準備だけ**であり、deploy・push・本番データの変更・SendGridの設定変更は、まだ何も行っていない。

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
