# snapmon

撮った写真の被写体がモンスターになってバトルするゲームです。

企画・要件は @documents/PROJECT.md を参照してください。仮説・判定基準・決めたことは documents/DIRECTION.md にあり、issue に書かれていない利用者に見える振る舞い (仕様の穴) を決める時、「決めたこと」に追記する時、判定日の判定をする時に Read してください。

- Flutter のコード: @lib/ 。機能ごとにディレクトリを切り、実装の説明はコード上のコメントに書く
- コーディング規約・ルール: @.claude/rules/ に配置する。プロジェクト仕様書・ADR 等のドキュメントは @documents/ に配置する

## ビルド・テスト・検証方法

ビルド・テスト・Simulator・ブラウザをどのマシンで動かすかは、このリポジトリでは決めず、ユーザー設定 (`~/.claude/CLAUDE.md` と、verify skill `~/.claude/skills/verify/SKILL.md` の「実行場所の判定」、ios-simulator skill `~/.claude/skills/ios-simulator/SKILL.md` の Phase 1、agent-browser skill `~/.claude/skills/agent-browser/SKILL.md` の「ローカル / リモート (webtunnel) の使い分け」) に従う。下は、このリポジトリに固有の入口だけを書く。

- PR ごとの CI: ゲームの部分 (アプリのコード・素材・文書) の PR では、ビルド・テスト・撮影の workflow が自動では動かず、agent の動作確認とレビューだけでマージする (bannzai の決定。 https://github.com/bannzai/castle/issues/4122 ・ https://github.com/bannzai/snapmon/issues/451 )。PR で自動で動くのは、バックエンド (`functions/`・`firebase/`・`firebase.json` 等。対象のパスは `.github/workflows/firebase-ci.yml` の `on.pull_request.paths`) を変えた時の `firebase-ci.yml` と、`human-verification-check.yml` だけ。CI が無いことは動作確認を省く理由にならない。手で起動するだけの workflow を新しく足す時は、default ブランチに入るまで `gh workflow run` で起動できない (「This event will only trigger a workflow run if the workflow file exists on the default branch.」。 https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#workflow_dispatch ) ため、足す PR の中では起動できない前提で検証の手段を決める
- 静的解析・テスト: `.github/workflows/flutter-ci.yml` が `flutter analyze` / `dart format` / `flutter test` を実行する。GitHub Actions で確かめる時は、ブランチを push してから `gh workflow run flutter-ci.yml --ref <ブランチ>` で手で起動し、run の成否を PR 本文に書く。手元で実行する時のコマンドは `make verify` (CI の `flutter analyze` / `dart format` / `flutter test` と同じ内容。CI が実行する `scripts/test/test-restore-android-signing.sh` は含まない)。テストが無い変更にはテストを足す
- ビルド: 同じ workflow (手で起動した run と main への push) が Web (`flutter build web`)・Android (`flutter build apk --debug`) のビルドを行う。iOS のビルドは flutter-ci に置かない (macOS ランナーの同時実行数の上限をアカウント内の他のリポジトリ (Pilll 等) と共有していて、何時間も QUEUED のまま進まずマージを止めたため。bannzai の判断、2026-10-30。 https://github.com/bannzai/snapmon/pull/114 )。iOS のビルドが通るかは iOS の動作確認 (下の項目) とリリースの作業で確かめ、PR のマージの条件にしない
- 動作確認 (iOS の UI・挙動): `/ios-simulator` skill を起点にする
  - simtunnel (GitHub Actions macOS Runner 上のリモート iOS Simulator) を使う時: 検証対象のブランチを push してから `SIMTUNNEL_REPO=bannzai/snapmon ~/ghq/github.com/bannzai/simtunnel/local/simtunnel up <セッション名> --ref <ブランチ> --wait` で起動する (`--ref` を省略すると main がビルドされる)。caller workflow は `.github/workflows/simulator-session.yml`、セッション名は `snapmon-<worktree 名>` (例: `snapmon-issue-12`。tailnet ホスト名が repo 横断で衝突しないよう worktree 名だけにしない)。操作・スクリーンショットは `/ios-simulator` skill の `scripts/ios-wda.sh --session <セッション名>` (セッション途中から使う場合) か、`.mcp.json` に書き込んだ mobile-mcp 互換ツールで行う。確認が終わったら `SIMTUNNEL_REPO=bannzai/snapmon ~/ghq/github.com/bannzai/simtunnel/local/simtunnel down <セッション名>` で閉じる (`up` と同じ repo を渡す。macOS runner の並列上限を CI と共有するため放置しない)
  - 到達困難な状態 (所持モンスターの数・バトルの途中・課金状態等) は DEBUG ビルド限定の開発者メニューで作る。リモートでは `xcrun simctl` を使えないため、必要な操作が無ければ開発者メニューに追加してから検証する。Simulator にはカメラが無いため、撮影の代わりにアルバムから選ぶ経路か、開発者メニューに同梱した見本画像を読み込む経路で検証する
  - ローカルの simulator を使う時は、写真のサービスを残して起動する (`SIMSLIM_EXCEPT=store,photos sim-boot`。`make ios` はこの指定で起動する)。sim-boot の既定 (`store` だけを残す) は simslim の `photos` カテゴリ (`com.apple.assetsd` 等) を止め、「写真から選んではじめる」の写真の選択画面が「Unable to Load Photos」になって写真を選べない。起動済みの simulator は `simslim doctor <UDID> --requires photos` で確かめ、`BROKEN` なら `simslim on <UDID> --except store,photos` で直す (simulator が再起動する。2026-11-16 に issue #316 の動作確認で確認)
- 動作確認 (Web の UI・挙動)
  - webtunnel (`/webtunnel` skill。GitHub Actions の Linux Runner 上の Chromium) を使う時: 検証対象のブランチを push してから `WEBTUNNEL_REPO=bannzai/snapmon bash ~/.claude/skills/webtunnel/scripts/webtunnel-cli.sh up <セッション名> --ref <ブランチ> --wait` で起動する。caller workflow は `.github/workflows/browser-session.yml` で、runner 上で Flutter を取得して `flutter build web` した成果物を `http://localhost:8080/` で配信する。Flutter Web の描画は WebGL を使うため、caller workflow はソフトウェア WebGL を既定で有効にしている。操作・スクリーンショット・終了と録画の取得は `/webtunnel` skill の Phase 3・4 に従う
  - release ビルドの App Check を確かめる時: webtunnel の Chromium と headless の Chrome は reCAPTCHA Enterprise のスコアが低くトークン交換が 403 になる。release ビルドで App Check が通るかは、flutter-ci の artifact `web-build` (検証するブランチで手で起動した run か main への push の run が作る) を `gh run download <検証する commit の run ID> -n web-build -D tmp/web-build-<run ID>` で取り、`python3 -m http.server 8090 --bind 127.0.0.1 --directory tmp/web-build-<run ID>` で配信して `agent-browser --headed` の Chrome で開いて確かめる (手順は QA データベースの `_root` の項目)。webtunnel で Functions を呼ぶ時は debug ビルド (`-f flutter_build_mode=debug`。debug token で App Check を通す)
  - Firebase Emulator につなぐ (本番に出す前の Functions・Rules を画面から通して確かめる時。例: 人との対戦を 2 人の利用者で進める): `webtunnel-cli.sh up` は Emulator の入力を送らないため、`gh workflow run browser-session.yml --ref <ブランチ> -f session=<セッション名> -f flutter_build_mode=debug -f firebase_emulator=true` で起動し、`WEBTUNNEL_REPO=bannzai/snapmon bash ~/.claude/skills/webtunnel/scripts/webtunnel-cli.sh status <セッション名>` が応答するまで待つ。Web 版は `http://localhost:8090/` で配信される (Firestore の Emulator が 8080 を使うため)。agent-browser のセッションの最初の `open` に `--init-script scripts/add-functions-emulator-app-check-token.js` を付ける (`agent-browser --cdp <cdp が出す URL> --init-script scripts/add-functions-emulator-app-check-token.js open http://localhost:8090/`)。付けないと「対戦をする」などの Functions の呼び出しが `[firebase_functions/unauthenticated] Unauthenticated [401]` になり、後から付けても効かない (理由は同スクリプトの先頭)。2 人目の利用者は、同じセッションの `tab new http://127.0.0.1:8090/` で開く (origin が違うため別の匿名ユーザーになる)。匿名ログインした利用者には、`functions/scripts/seed-emulator-players.mjs` が見本のモンスター 3 体を図鑑と手持ちに入れる
- 動作確認 (Android): Android の UI を確かめるリモートの経路 (simtunnel・webtunnel に当たるもの) は未整備。リモートで確かめる時は、手で起動した flutter-ci の `flutter build apk --debug` が通ることまでを確認する。UI の確認が要る変更で Android の UI を確かめなかった時は、iOS と Web の確認結果と、Android で確認していない事実を PR に書く
- 手元で動かす入口: `make` (既定 target は `ios`。sim-boot で起動したプロジェクト固有の simulator へ `flutter run` する)。繋いだ iPhone の実機は `make ios-device`、手元の Chrome で Web 版は `make web` (macOS では、アプリケーションスイッチャーで普段使いの Chrome と見分けられるよう Chrome for Testing で開く)、Android Emulator は `make android`。Cursor・VS Code からは実行 (F5) の構成 `snapmon` (`.vscode/launch.json`) で、エディタで選んだデバイスへ `make` の各 target と同じ公開値の `--dart-define` を付けて起動する (Web の debug token は渡さない)
- 手元の Flutter SDK の版: `pubspec.yaml` の `environment: flutter:` が CI と同じ版の SSOT。`make ios` 等は先に `make flutter-version-check` で手元の版と比べ、違えば揃えるコマンドを出して止まる

<!-- ai-review-config begin -->
<!--
このブロックは自動生成です。直接編集せず、テンプレートを更新してから再生成してください。
内容は AI コードレビュー時の挙動指示であり、コードベース自体への規約ではありません。
-->

## レビュー時の応答スタイル

- 応答は日本語で行う

## レビュー範囲外

以下は自動レビューで指摘しない (別の検出経路があるため):

- コンパイルエラー・型エラー (ローカル/CI のビルドで検出される)
- Lint/フォーマット違反 (リンター・フォーマッターで検出される)
<!-- ai-review-config end -->
