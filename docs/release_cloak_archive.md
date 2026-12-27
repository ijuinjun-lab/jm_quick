# クローク管理・イベントアーカイブ 本番公開の手順

2026-12-27 作成。**未公開**。クローク管理とイベントアーカイブをまとめて公開する前提の計画。実施には、push・公開それぞれの承認が必要。

## 1. 公開する内容

| 区分 | 内容 | 現在の本番（2026-12-27 に読み取りで確認） |
|---|---|---|
| Git | `feature/cloak-management-20261227`（main `2b4193e` の後に、クローク、番号札QR、アーカイブ、用途別QRの4コミット） | main ＝ origin/main ＝ `2b4193e` |
| Functions | **全125本**（新規14本・更新111本・削除0本） | 111本、すべて ACTIVE |
| Firestore Rules | `cloakSettings`・`cloakItems`（履歴を含む）の全拒否を明記。既存の規則は変更なし | クロークの記載なし |
| インデックス | 変更なし | — |
| Hosting | 新しいWebアプリ | 2026-12-01 17:34 公開。`main.dart.js` の SHA-256 は `9025cfb2b1bc…` |
| データ | 移行なし。既存イベントは「通常・クローク無効」のまま | — |

全Functionsを更新するのは、共通の入口 `functions/auth.js` を変えたため。一部だけ更新すると、更新しなかった関数でアーカイブ済みイベントの変更を拒否できない。

新規の14本：
- クローク（10本）：`getConfirmedCloakSettings` `updateConfirmedCloakSettings` `issueConfirmedCloakTags` `getConfirmedCloakTags` `lookupConfirmedCloak` `getConfirmedCloakBoard` `depositConfirmedCloakItems` `returnConfirmedCloakItem` `manageConfirmedCloakItem` `getConfirmedCloakHistory`
- アーカイブ（4本）：`getConfirmedEventArchiveStatus` `archiveConfirmedEvent` `restoreConfirmedEvent` `setConfirmedEventCategory`

### 環境設定

新しい設定・秘密値・外部サービスの追加はない。既存の設定をそのまま使う。

- Functions：`functions/.env.jm-quick` と、既存の Secret `MAIL_API_KEY`・`RATE_LIMIT_HMAC_KEY`
- `APP_BASE_URL`：番号札のQRに入るURL。既定は `https://jm-quick.web.app`。**番号札を印刷した後に変えると、印刷済みのQRが使えなくなる**
- Hosting：App Check のサイトキー。ビルドスクリプトが登録済みの値を読んで組み込む

番号札の照合に使う秘密値は、イベントごとに最初の発行時に自動で作られ、`cloakSettings/{eventId}.tagSecret` に保存される。消えると印刷済みの番号札が使えなくなるため、この文書を手作業で変更・削除しない。

## 2. 公開前の保全

1. イベントの受付中・メール送信中でない時間を選ぶ。送信待ち・送信中のジョブ、予約がないことを読み取りで確認する。
2. `git status` で、未追跡の5ファイル以外に差分がないことを確認する。
3. 作業フォルダー `.build/cloak-archive-release/` を作り、次を保存する。
   - 現在の `build/web`（公開中のものと同じ。`main.dart.js` の SHA-256 で確認する）
   - Functions の一覧と更新時刻、Hosting の公開番号、現在の Rules
   - 全コレクションの件数と内容のハッシュ（読み取り専用。前回の `.build/walkin-release-20261201/data_snapshot.cjs` と同じ方法）
4. 戻すときに使うコミットが `2b4193e` であることを確認する。

## 3. 公開の順序

1. 全テストと `flutter analyze` を再実行する。
2. main へ統合し、push する（承認後）。
3. `python3 scripts/build_web_release.py` で Hosting 用のビルドを作る。`PASS` と SHA-256 を記録する。
4. `firebase deploy --only firestore:rules`
5. `firebase deploy --only functions`
   - 111本を超える更新のため、途中で割り当て超過（Quota Exceeded）と自動再試行が出ることがある。最後に「Deploy complete」と、125本すべて ACTIVE であることを確認する。
   - **削除の確認を求められたら中止する**（今回、削除する関数はない）。
6. `firebase deploy --only hosting`

必ず Functions を先に行う。Hosting が先だと、画面だけが新しくなり、クロークとアーカイブの操作がエラーになる。Functions が先でも、公開中の古い画面は従来どおり動く。

## 4. 既存機能への影響

- 入場受付・メール・集計・参加証の処理内容は変わらない。クロークは専用の保存場所だけに書き込む。
- イベントごとの操作では、アーカイブ状態の確認のために読み取りが1〜2回増える。
- イベント一覧に「通常」「アーカイブ」「テスト」の切り替えが付く。公開直後は、すべて「通常」に表示される。
- イベント管理画面に「クローク設定」が、システム管理者にはさらに「アーカイブ・テスト区分」が増える。「クローク管理」は、有効にしたイベントだけに表示される。
- Functions の更新直後は、最初の操作が数秒遅くなることがある。

## 5. 元に戻す手順

| 状況 | 戻し方 |
|---|---|
| 画面だけに問題がある | Firebase コンソールの Hosting のリリース履歴から、1つ前（2026-12-01 17:34）へ戻す |
| 既存の受付・メールに問題がある | Hosting を戻し、`2b4193e` を別フォルダーへ取り出して既存の111本を再デプロイする |
| クロークだけに問題がある | 該当イベントのクロークを使わず、紙台帳で運営する。未返却品がなければ「クローク設定」で無効にする |

- **注意**：イベントを1件でもアーカイブした後に Functions を戻すと、そのイベントの変更禁止が働かなくなる。先に対象イベントを復元するか、戻している間は操作しない。
- クロークの使用を始めた後は、`cloakSettings`・`cloakItems` を削除しない（預かりの記録が失われる）。
- Rules は戻す必要がない（追加分は拒否の明記だけ）。

## 6. 公開後の最小限の確認

書き込みを伴う確認は、社内テスト専用イベントと架空の参加者だけで行う。実参加者のイベントでは読み取りだけを行う。

自動で行うもの（人の操作は不要）：
1. 公開中の `main.dart.js` がビルドと一致する。Functions が125本で、すべて ACTIVE。
2. 新規14本が、ログインなしの呼び出しを拒否する。
3. 全コレクションの件数とハッシュが公開前と一致する。毎分の送信処理が0件のまま正常に動く。

人が1回だけ行うもの：
1. PCでイベント一覧を開き、既存イベントがすべて「通常」に出る。
2. 社内テスト専用イベントでクロークを有効にし、番号札を5組だけ発行して、倍率100%で印刷する。
3. iPhoneで受付スタッフ個人のアカウントでログインし、預かりから返却まで1往復する。途中で控えを2回読み、「預かり品取付用」を求める表示が出て進めないことを見る。
4. 2台目の端末で保管数が一致する。

アーカイブの実行と分類の変更は、対象ごとの承認後に行う。

## 7. 公開前の検証記録（2026-12-27）

公開候補のコードでの結果。

- 番号札 001〜120：240個のQRを、PDF（端末の読み取り機能と、アプリが使う解析処理の2通り）とPNGで読み取り、番号・用途・印刷文字がすべて一致。再印刷のPDFは初回と完全に同じ。
- 読み取った文字列だけを使った預かり→返却：120組すべて成功。控えでの預かり、同じ札の2回読み（控え・取付用）、逆の読み取り、異なる番号、二重預かり、二重返却は、120組すべてで拒否。
- 公開用と同じ条件のWebビルド：成功（App Checkキーの組み込みを確認）。`build/web` は公開中のものから変えていない。
- 自動テスト：サーバー 1,276件中 1,274件合格・スキップ1・失敗1。画面 909件合格・スキップ1。`flutter analyze` は0件。
- 新しい失敗はない。失敗の1件は既知の `reception_staff_key.emulator.test.js`（テストの中で固定した時刻が期限切れになったもの。機能の不具合ではなく、今回の変更前から失敗している）。
- サーバーのテストは `functions/test`・`functions/confirmed/test`・`functions/tools/test` の3か所にある。分けて実行するときは、3か所とも含める。
