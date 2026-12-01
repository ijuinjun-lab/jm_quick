# JM QUICK → JM EVENT NETWORK 技術移転記録

JM QUICKの総合改修（2026-11-30〜）で実装・検証した技術を、JM EVENT NETWORK（デジタルシールラリーのQR読み取りを含む）でそのまま再利用できるよう、実装の要点・判断理由・検証結果・移植手順として整理する。両システムは統合しない。NETWORK側の実装変更は、対象ディレクトリと開発状況を確認したうえで、別の開発工程として行う。

凡例：【実測】本番を読み取りのみで確認／【Emulator】ローカルEmulator・架空データ／【自動テスト】Flutterのテスト／【未検証】実機未確認

---

## 1. Web版QRカメラの安定化（Flutter Web）

### 1-1 何が問題だったか（2026-11-29 本番受付でフリーズ・クラッシュが頻発）

| 症状の原因 | 旧実装 | 影響 |
|---|---|---|
| 資源の蓄積 | QRを1件読むたびに`<video>`・解析用`<canvas>`（カメラ解像度のまま。1920×1080で約8MB）・`registerViewFactory`を新規作成。Factoryの登録が古い要素を参照し続ける | iPhone Safariのcanvas総メモリ上限・メモリ不足でフリーズ・タブの強制再読込 |
| 起動と終了の競合 | `getUserMedia`の待ち中にdisposeされると、後から届いたstreamを止めない | カメラが使用中のまま残る。次の起動が失敗する |
| 起動のタイムアウトなし | `getUserMedia`・`play()`が返らないと永久に待つ | 画面が黒いまま止まる |
| 解析が重い | jsQRをメインスレッドで、高解像度のまま、反転画像の解析付き（既定 attemptBoth＝2回解析）で0.4秒ごと | CPU負荷・発熱・操作の引っかかり |
| 読み込み失敗が残る | jsQRの読み込み失敗が記憶され、再試行しない | 一度失敗するとページの再読込まで読めない |
| 画面ロック・アプリ切替 | 対応なし | 復帰後にカメラが止まったまま |

### 1-2 実装の要点（再利用できる形）

ファイル：`lib/confirmed/web_qr_camera_gateway.dart`（抽象・診断ログ）、`web_qr_camera_web.dart`（Web実装）、`web_qr_camera_stub.dart`（VM用）、`web_qr_camera.dart`（`QrCameraController`・表示Widget）、`web/vendor/jmq_qr_worker.js`（解析Worker）

1. **共有資源は1つだけ**
   - `<video>`・解析用`<canvas>`はモジュール変数で1つだけ作り、使い回す
   - `registerViewFactory`はページ内で1回だけ登録する。Factoryは表示のたびに空の`div`を返し、`HtmlElementView.onPlatformViewCreated` → `platformViewRegistry.getViewById(id)`で入れ物を取得して、共有の`<video>`を`append`で付け替える
2. **カメラの一生を1か所で管理（`QrCameraController`）**
   - セッション番号：起動・中断・検出の各コールバックは、自分のセッション番号が最新のときだけ処理する。古い起動が後から完了したら、すぐ閉じる
   - 終了の直列化：新しいカメラは、前のカメラの`close()`完了を待ってから`getUserMedia`する（2つ同時に開かない）
   - 常駐：QRを読んだ後の画面（受付画面）の間は、カメラを止めずに解析だけ止める（`setDetecting(false)`）。一定時間（60秒）たったら解放する
   - 自動復旧：`visibilitychange`・`pagehide`・`pageshow`で非表示なら解放し、表示に戻れば起動し直す。`MediaStreamTrack`の`ended`、映像の時刻が8秒進まない（フリーズ）を検知したら、作り直す（連続3回まで。超えたら「再試行」ボタン）
   - 重複検出の抑止：同じ文字列を1.5秒以内に続けて検出しても、2回目以降は渡さない
3. **起動処理の安全策**
   - `getUserMedia`は15秒、`play()`は8秒でタイムアウト。タイムアウト後に届いたstreamも`then(stop)`で必ず止める
   - `open()`の各`await`の後で`_closed`を確認し、終了済みなら取得済みstreamを止めて終える
   - `close()`は何度呼んでも安全。タイマー・`ended`リスナー・トラック・`<video>`の`srcObject`・DOMからの取り外し・入れ物への参照をすべて解放する
4. **解析の軽量化**
   - 優先：`BarcodeDetector`（使える端末。Android Chromeなど）。200msごと
   - 代替：jsQR。300msごと
     - 映像中央の正方形を最大640pxへ縮小
     - `getContext('2d', {willReadFrequently: true})`
     - `inversionAttempts: 'dontInvert'`（受付QRは白地に黒）
   - jsQRはWeb Worker（`jmq_qr_worker.js`。`importScripts('jsqr.min.js')`）で実行する。画像のバッファは`postMessage`の transfer で複製せずに渡す
   - Workerの起動を確認できない・3回応答しない場合は、メインスレッドで解析する
   - jsQRの読み込みは最大3回再試行し、失敗を記憶しない
5. **障害調査用ログ（`QrDiagnostics`）**：イベント名と数値・理由コードだけを、メモリ（直近80件）とconsoleに記録する。QRの内容・参加者ID・秘密トークン・受付キーは記録しない。画面右上「ⓘ」で表示し、現場でスクリーンショットを撮れる

### 1-3 検証結果

- 【自動テスト】fakeのカメラを使った状態遷移の確認
  - 起動中dispose、500回連続読取でカメラが1つのまま（`open`1回・`close`0回）
  - アイドル解放→再開、非表示→復帰、フリーズの自動復旧と上限、古いセッションの中断通知の無視、権限拒否は自動再起動しない
  - 動作記録にQRの内容が残らない
  - 資源管理の静的検査：`registerViewFactory`は1回だけ、`open()`内でvideo/canvasを作らない、`close()`の解放項目
- 【自動テスト】dart2jsでのWeb向けコンパイル成功
- 【未検証】iPhone Safari・iPhone Chrome・Android Chrome・タブレットでの300〜500回連続読取、数時間の連続稼働、メモリ推移、画面ロック・アプリ切替。本番反映後に、正式運用と分離したテスト運用で確認する（手順は `docs/overhaul_20261130.md` 1-7）

### 1-4 NETWORKへの移植手順（案）

1. NETWORKのQR読み取り（受付・デジタルシールラリー）の実装を確認する（mobile_scanner・独自実装・ネイティブのいずれか）
2. Flutter Webの場合：上記4ファイル＋Workerをそのまま持ち込み、検出後の処理だけをNETWORK側の処理につなぐ（`QrCameraController.onDetected`）
3. シールラリーのように「読んだ後もすぐ次を読む」用途では、`pauseDetection`/`resumeDetection`で画面遷移の間だけ解析を止める（カメラは止めない）
4. 静的検査テスト（`test/qr_camera_stability_test.dart`の「静的検査」グループ）も移植し、資源の作り直しが再発しないようにする

---

## 2. 受付通信の高速化（Cloud Functions ＋ Firestore）

### 2-1 実測した遅延【実測：2026-11-29 本番のCloud Logging】

- 構成：Functionsは東京（asia-northeast1）、Firestoreは米国マルチリージョン（nam5）。1往復は約150ms
- ログイン端末は、QR1件ごとに「権限確認→方式確認→表示」の3APIを順番に呼んでいた。表示まで約6.2秒（中央値）、受付確定は4.3秒
- 受付キー端末：表示1.2秒、受付1.5秒（中央値）

### 2-2 実装の要点

1. **認可の読み取りを並行して始める**（`functions/auth.js` eventGuard）
   - 全体権限（accessRoles）・対象イベントの確定・イベント単位の権限（eventAssignments）を同時に読み始める
   - 判定の順序（admin→旧staff→入力不正→未確定→rank）は変えない
   - 判定に使わない先読みの失敗は`.catch(() => {})`で握り、未処理のrejectionにしない
2. **表示用の読み取りをまとめる**（`pass_api.js` getReceptionView）：参加者・イベントは`getAll`、受付記録（参加者IDで検索）は同時に、取込回は2回目にまとめて`getAll`
3. **transaction内は`tx.getAll`で1往復**：参加者・イベント・受付記録を1往復、取込回を2往復目で読む
4. **書いた結果を読み直さない**：訂正・取消・既受付の応答はtransactionで確定した値から作る。サーバー時刻（`serverTimestamp`）を返す新規受付だけは、応答と保存値を一致させるため読み直す
5. **画面側で問い合わせを減らす**：カメラ画面の入口で権限を一度確認したら、QRごとの権限確認をしない。イベントの方式はイベントごとに1回だけ問い合わせて覚える（失敗は覚えない）。サーバーは呼び出しごとに認可する

### 2-3 検証結果【Emulator＋人工遅延】

Firestoreの1回の通信ごとに150msの遅延を加え、改修前後を同じ架空データで比較した。比較用スクリプト：`.build/overhaul-20261130/bench/bench.cjs`（`@google-cloud/firestore`の`Firestore.prototype.request/requestStream`に遅延を挟み、通信回数も数える）

| 処理 | 改修前 | 改修後 |
|---|---|---|
| 参加者表示 | 1,255ms（通信8回） | 473ms（5回） |
| 受付確定 | 1,569ms（通信10回） | 784ms（6回） |

本番での効果は、反映後にCloud Loggingで同じ指標を測って確認する。

### 2-4 NETWORKへの移植の考え方

- Functionsとデータベースの地域が離れている場合は、「1リクエストの中で順番に待つ往復の回数」を数え、`getAll`・`Promise.all`でまとめる。往復1回あたりの遅延×削減回数がそのまま短縮になる
- 比較スクリプトの遅延挿入の方法は、NETWORKでも使える（Emulatorで本番に近い遅延を再現できる）

---

## 3. 結果不明の通信と二重操作の防止（受付画面）

- 通信は20秒で打ち切る。通信の途絶・タイムアウト・5xxは「結果不明」とする
- 結果不明の受付・訂正・取消は、自動では再送しない。最新状態を読み直して「完了している／していない」を表示する（二重受付の防止はサーバーのtransactionが正本）
- 通信中は「次のQRを読み取る」「最新の状態に更新」を押せない
- 予定人数の超過・参加時間外は注意を表示するが、受付は止めない（現場判断を優先）

---

## 4. Firestoreトランザクションの「Transaction is invalid or closed」

- 現象：transaction内で複数の読み取りを並行して行うと、高負荷時に、競合で閉じられたtransactionへの読み取りが`INVALID_ARGUMENT: Transaction is invalid or closed`になる。Admin SDKは`ABORTED`と本番の文言「transaction has expired」だけを再試行するため、このエラーは再試行されずに失敗する
- 対策：`functions/confirmed/transaction_retry.js`の`runTransactionWithRetry`（ABORTEDと上記エラーだけを最大5回やり直す。業務上の拒否はやり直さない）。transactionは確定していないので、やり直しは安全
- 予防：transaction内の読み取りは、可能な限り`tx.getAll`の1回にまとめる
- NETWORKでも、transaction内で`Promise.all`による並列読み取りをしている箇所は、同じ対策の対象

---

## 5. ログイン不要の閲覧専用モニター（集計のみ）

- 構成：閲覧URLのtokenは256bit乱数をURLのフラグメント（`#`以降）に置き、サーバーには `sha256(token)` を文書IDとして保存する。公開入口はApp Check必須、IPとtokenでrate limitをかける
- 費用と負荷の抑制
  - 集計結果をイベントごとに30秒、インスタンス内で共有する。同時の取得は1つのPromiseを共有し、失敗時は直前の値を「更新できていない」として返す
  - 画面は前回の取得が終わってから次を予約し、非表示の間は取得しない
  - 読み取りは`select()`で必要な項目だけにする（個人情報を読まない）
- 公開終了：リンク文書だけを読んで終了の案内を返す。集計の読み取りは0
- 検証の方法：Firestoreへのクエリ回数をProxyで数え、「同時50件で1回」「終了後は0回」をテストで固定する（`functions/test/monitor.emulator.test.js`）
- 集計関数（`monitor_aggregate.js`）は純粋関数なので、NETWORKのデータ構造へ入力を合わせれば、そのまま使える
- 属性は定義の配列（キー・表示名・分類関数）で追加できる

## 6. Excel出力（ブラウザ上で作成）

- `lib/confirmed/xlsx_workbook.dart`：依存は`archive`パッケージだけで、複数シート・印刷設定（印刷範囲・印刷タイトル・横幅1ページ）・見出しの書式に対応する
- シート名の安全化 `safeSheetName`：半角・全角の`: \ / ? * [ ]`を除き、31文字・重複・Historyに対応する。時刻は「10時30分」にする
- Excel本体での確認手順（Mac）
  1. `open -a "Microsoft Excel" file.xlsx` で開く。AppleScriptで直接開くと、サンドボックスのアクセス許可ダイアログで止まる
  2. `System Events` でExcelのウィンドウを調べ、subroleが`AXDialog`のウィンドウがあれば修復警告とみなす
  3. 必ず対照として、壊したファイル（シート名に半角コロン）で修復ダイアログが出ることを確かめてから判定する

---

## 7. 一斉メールの対象選択・送信元・予約送信（JM QUICK 改修G・H）

- 対象選択：`functions/confirmed/broadcast_message.js` の `matchesAudience`
  - 全員・実来場者・未来場者 × プログラム・時間枠・属性で絞り込む
  - プログラムや時間枠を指定した場合は、その資格の受付状態で実来場・未来場を判定する
  - 送信直前に、条件と社内テスト参加者の指定を確認し直し、合わなくなった人には送らない
- 送信元：mail-apiに任意の `fromEmail`（許可リストだけ）・`replyTo` を追加した
  - 送信側は、mail-apiの `/health` の features に `sender` が無ければ送信元指定つきのメールを送らない（fail-closed）
  - 古い版は未知の項目を無視して既定のFromで送ってしまうため、この確認が必要
- 予約送信：`functions/confirmed/broadcast_schedule_api.js`
  - 既存の毎分の処理から `runDue()` を呼ぶ（新しいインフラなし）
  - 予約の確定時に原稿を固定する
  - 予約IDから送信ジョブIDを決める（何度開始してもジョブは1つ）
  - 開始と取消は、同じ文書のtransactionで判定する
  - 開始処理が中断した場合は、lease（5分）が切れてから同じジョブで再開する
  - 予定時刻から許容時間（既定30分）を過ぎたものは送らずに「見送り」にする
  - 対象者の決め方は「予約時に固定」と「送信時点で確定」を区別する
- 検証（Emulator）：`functions/test/broadcast_extended.emulator.test.js` 13件
  - 開始と取消の同時実行（6回）、同時実行した処理の二重開始なし、中断後の再開、遅延時の見送り、予約内容の固定、固定対象の変化

## 8. JM EVENT NETWORK の既存実装との比較と反映仕様（2026-12-01 時点。NETWORKは読み取りのみで確認）

確認したもの：`/Users/macbookair3/Desktop/JM_DEVELOPMENT/jm_event_network`（main・3fde78f。作業ツリーに未コミットの変更あり。触っていない）

| 項目 | NETWORKの現状 | JM QUICKで検証した方式 | 反映の要否・仕様 |
|---|---|---|---|
| カメラ制御（受付・シールラリー） | `mobile_scanner` 7.1.4（Webはzxing-js）。`lib/ui/management_hierarchy_pages.dart`（受付、5520行付近）と `lib/ui/participant_portal_page.dart`（ブース読取＝シールラリー、1380行付近）が、画面ごとに `MobileScannerController` を作って破棄する | 自前の `<video>`（playsInline・muted・autoplay）と共有資源、`QrCameraController` | **要**。JM QUICKは、mobile_scannerのWeb版がiPhone Safariで黒画面になる不具合（playsinline未設定）で移行した。NETWORKはWebで同じパッケージを使うため、同じ問題とフリーズのおそれがある。1-4の手順で4ファイル＋Workerを移植する。シールラリーの「読んだらすぐ次」は `pause/resumeDetection` で実現する |
| QR解析 | zxing-js（Webのメインスレッド。stagingで切替可能） | BarcodeDetector優先、jsQRはWeb Worker・縮小・dontInvert | **要**（上と同時に） |
| メモリ管理 | 画面ごとにコントローラを生成・破棄 | ページ内で資源を1つにし、作り直さない | **要** |
| 連続QR読み取り | `DetectionSpeed.noDuplicates` | 同一文字列1.5秒の抑止＋受付画面の間は解析停止 | **要** |
| 受付の高速化 | Firestoreは asia-northeast1（Functionsと同じ地域）。`checkInParticipant`（functions/index.js 2812行付近）は、組織の確認→権限→参加者・イベント（並列）の順に待つ | 読み取りの並列化と `getAll` | **任意**。同じ地域なので1往復は数ms。効果は小さいため、実測してから判断する |
| transaction内の並列読み取り | `checkInParticipant` のtransaction内で `Promise.all([tx.get, tx.get])` | `transaction_retry.js`（競合による中断だけをやり直す） | **要**。JM QUICKで負荷時に「Transaction is invalid or closed」が出た書き方と同じ。`retryTransaction` で包むか、`tx.getAll` 1回にまとめる |
| 参加者検索・正式QR表示 | 受付に手動受付（`receptionMethod: manual`）がある | 検索（NFKC・かな正規化・15秒の候補共有）＋発行済みQRの表示 | **要検討**。検索の正規化と「発行済みQRを表示しても書き込まない」原則を共有する |
| QRなし直接受付 | 手動受付あり（`reception_manual`） | 既存の受付APIをそのまま使い、同じ記録・履歴に残す | 方式は同じ。結果不明時の確認（自動で再送しない）を共有する |
| 二重受付防止 | `checkedInAt` の有無でtransaction判定 | 同じ（資格単位） | 同等 |
| リアルタイムモニター | 運営向けの概要画面（`event_operations_overview.dart`）。ログイン不要の主催者向けURLは無い | 5章 | **要検討**。`monitor_aggregate.js`（純粋関数）と30秒共有キャッシュの方式を移植できる |
| 属性別集計 | 参加者情報の拡張あり（intelligence系） | `ATTRIBUTE_DEFINITIONS` | 必要に応じて |
| Excel出力 | 取込（exhibitor_import）中心 | `xlsx_workbook.dart`・`safeSheetName`・Excel本体での確認手順 | **要**（出力を作る場合はシート名の安全化と本体での確認を必須にする） |
| 実来場者限定メール | `participant_mail_targeting.js`・`organization_target_list_mail.js` | `matchesAudience`（受付状態での絞り込み、送信直前の再確認） | **要検討**。受付状態による絞り込みと送信直前の再確認を追加する |
| 送信元 | `mail_sender_registry.js`（組織ごとの送信元・SendGrid認証済みドメイン）。専用mail-api（`jm-event-network-mail-api`、許可ドメイン） | 許可リスト＋features確認（fail-closed） | NETWORKの方が進んでいる。JM QUICK側が参考にできる |
| 任意日時の予約送信 | `participant_reminder.js`（リマインドの `scheduledAtMillis`、onScheduleで期限判定） | 予約文書＋transactionで開始と取消を判定＋決まったジョブID＋遅延時の見送り | **要**。遅延時の扱い（無条件に送らない）と、取消・開始の競合の判定を1か所にする仕様を移植する |
| 実機耐久試験 | 不明（docsに記録なし） | 1-7の手順（300〜500回連続・数時間・画面ロック・通信断） | **要**。同じ手順を受付とシールラリーの両方に適用する |

**次の開発工程の進め方（提案）**
1. NETWORKの作業ツリーにある未コミット変更の扱いを、NETWORKの担当工程で確定する（今回は触っていない）
2. カメラ（受付・シールラリー）の置き換えを最優先にする
   - 1章の4ファイル＋Workerを `lib/services/` へ移植し、`MobileScanner` の利用2か所を置き換える
   - `mobile_scanner_registration_web.dart` と zxing-js の読み込みは、置き換えの完了後に外す
3. `checkInParticipant` のtransactionを `retryTransaction` で包む
4. 予約送信の安全性（開始・取消の競合、遅延時の見送り）を、`participant_reminder.js` の期限判定に追加する
5. 実機耐久試験の手順を共通化する

## 当日参加者登録・即時受付（2026-12-01 追加）

今回NETWORK側のコードは変更していない。移植時は次を引継ぐ。

- QUICKの `functions/confirmed/walk_in_api.js`、`lib/confirmed/walk_in_page.dart` を参照。新しい参加者台帳は作らず、既存 `participants` / `programAttendances` / 受付 `history` に保存する。参加者に `registrationType: walkIn`、サーバー登録日時、操作照合ハッシュを追加。既存レコードに区分がなければ事前登録と解釈し、移行更新しない。
- メールは空文字を許容。架空アドレスの生成、登録に伴う配送ジョブの作成はしない。QRは既存 `pub_` トークン規則・URL・PNG生成を利用する。
- イベントと操作IDから参加者ID・申込番号を決定し、同じ操作IDの再送には同じ結果を返す。内容が変わった同一操作は拒否。参加者、全資格、選択した受付、履歴を単一トランザクションで保存する。
- 重複候補と定員の確認内容をハッシュで照合。確認後に候補や超過状況が変われば再確認。同姓同名は確認後に別申込として登録できる。未選択のプログラムは未受付で保存する。
- ログイン済みの対象イベントのスタッフ以上に限定。公開登録API・受付キー端末に権限を追加しない。終了済みイベントへの新規書込みを拒否する。
- Webの未確定要求は、イベント・ログインアカウントごとの `sessionStorage` に送信前に保存し、再読込で復元、成功で削除する。タブを閉じた場合は検索・重複候補で既存登録を確認する。別タブ・別端末で発行した操作IDは別申込であり、氏名だけでは自動統合しない。
- 既存報告の有効資格・取込確定判定を流用する。事前／当日の区分集計は `monitor_aggregate.js` と各Excelへ伝播。来場率は事前実来場申込件数÷事前参加確定申込件数。当日がゼロなら従来の簡潔な表示を維持。人数は既存仕様と同じプログラム別延べ人数であり、複数プログラム間の実人数を推測しない。
- 実来場者限定メールを含む一斉メールの対象抽出で、メール未登録者を除外し `missingEmailCount` を返す。配送指紋の宛先配列には未登録者を含めない。
- 現行属性はHEBEL分類を再利用。任意属性の新しい別台帳は導入していない。定員は `event.programs[].capacity`（任意の正整数）を参照するが、既存のイベント設定画面には定員編集機能がない。未設定時には現場確認を明示する。時間枠別の定員管理は別途設計が必要。
- テスト：`functions/test/walk_in.emulator.test.js`（原子性・並行再送・QR・受付訂正取消・資格変更・権限・メール・集計）、`test/walk_in_test.dart`（390/768/1280幅、再読込再試行、メールなし名簿・Excel）。
