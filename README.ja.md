# OpenCode fallback_models 設定

OpenCode でレート制限・一時エラーが起きたときに、内蔵無料モデルへ自動で切り替えるための設定・更新スクリプト・プラグ修正です。アプリ版・CLI 版のどちらでも同じチェーンを使います。
これはあくまで一例なので，応用すれば別のソフトにも使えると思います．

## ファイル

| ファイル | 役割 |
|---|---|
| `opencode-fallback.jsonc` | 切り替え先モデルと各種パラメータ。**唯一の情報源**。 |
| `update-fallback.sh` | モデルの在庫（live inventory）から最上位 variant を再計算して設定を更新する。 |
| `verify.sh` | 設定の健全性とプラグイン修正の適用状況を確認する。 |
| `apply-plugin-patch.sh` | サードパーティ製プラグ bundle の stale-session 競合修正を再適用する（冪等）。 |
| `apply-cli-toast-patch.sh` | CLI 実行ファイルのコピーにレート制限・一時エラーのトースト抑制を適用し、npm shim を差し替える（冪等）。元の exe は変更しない。 |
| `v2-compaction-session-not-found.patch` | 上記修正のソース／回帰テストの参照差分（上流 `youngbinkim0/opencode-fallback` 0.3.1 用）。適用には `apply-plugin-patch.sh` を使う。 |
| `automation.json` | 毎日 0:00（Asia/Tokyo）に更新スクリプトを実行する予約定義。 |
| `cli.json` | CLI のライトテーマ、Ctrl+V の日本語貼り付け、F4 外部エディタ、Alt 系コマンドキーバインド。 |

## 仕組み

`~/.config/opencode/opencode.jsonc` のプラグイン `options` は必ず `{}` にします。`options` を空にしないと、そこに書いた値が設定ファイルより優先され、更新スクリプトの変更が効きません。

```jsonc
{
  "plugins": [
    {
      "package": "opencode-runtime-fallback",
      "options": {}
    }
  ]
}
```

プラグイン（`opencode-runtime-fallback`）は `~/.config/opencode/opencode-fallback.jsonc` を読み込みます。

設定ファイルは JSONC です。コメントと末尾カンマを書けます。`update-fallback.sh` と `verify.sh` も同じ構文を解釈し、`timeout_seconds` / `cooldown_seconds` / `notify_on_fallback` / `retry_on_errors` / variant pin を保持します。モデル在庫 API の応答が壊れていても既存の pin は消さず、警告を出してスキップします。取得は最大 3 回リトライし、成功時は `Variant inventory attempt N: refreshed ... pin(s) from ... model(s)` をログします。

### 切り替わる条件

- `retry_on_errors` に指定した HTTP ステータス: `401 / 402 / 429 / 500 / 502 / 503 / 504`
- エラーメッセージがレート制限・過負荷・一時停止などを示す場合（`rate limit`、`too many requests`、`quota exceeded`、`overloaded`、`service unavailable`、`try again`、`insufficient credits` など）
- 最初のトークン（本文・推論・ツール呼び出し）が `timeout_seconds`（30 秒）以内に来ない場合（TTFT タイムアウト）。ストリーミング開始後は中断しません。
- 同一プロバイダ全体の上限を示す `workspace input tokens per minute` が出た場合

`cooldown_seconds`（60 秒）の間、失敗したモデルは同じチェーンから一時的に外されます。

### モデルチェーン（2026-11-28 時点）

```
opencode/beam-free#max
opencode/big-pickle
opencode/deepseek-v4.1-flash-free#max
opencode/flint-40b-free#max
opencode/hy4-flash-free#high
opencode/iceman-free
opencode/mimo-v2.6-flash-free
opencode/nemotron-3.5-lightning-free
opencode/nemotron-3.5-super-vl-free#xhigh
opencode/seaglass-alpha-free#max
opencode/tidepool-alpha-free#max
lmstudio/qwen/qwen3.5-9b                    (条件充足時のみ)
```

正確な一覧は `opencode-fallback.jsonc` を参照してください。

`low / default / high / xhigh / max` のような reasoning variant があるモデルは、live inventory から**最上位**を選んで `#variant` を付けます。存在しない variant を手書きすると、プラグインがそのモデルをチェーンから外すため、ピンは必ずスクリプトで再計算します。

順序は `none < minimal < low < medium < high < xhigh < max` です。`VARIANT_PINS=0` で無効化できます。

### LMStudio モデル

既定では追加しません。ローカルプロバイダは手動選択用に残します。工具呼び出しが可能でコンテキストが `LM_MIN_CONTEXT`（既定 32768、長文プロンプトには 65536 推奨）以上のモデルを読み込んだうえで、次を設定するとチェーンに加わります。

```bash
INCLUDE_LMSTUDIO=1 bash ~/.config/opencode/update-fallback.sh
```

`gemma` 系は OpenCode の連続ツール呼び出しロールを拒否するため既定で除外します（`LM_EXCLUDE_MODELS=""` で上書き可）。

## 導入

```bash
# 設定ディレクトリを作成
mkdir -p ~/.config/opencode

# plugin options を空にする（既存の opencode.jsonc を編集）
#   "options": {}

# ファイルを配置（opencode-runtime-fallback の導入済みが前提）
cp opencode-fallback.jsonc update-fallback.sh verify.sh apply-plugin-patch.sh cli.json ~/.config/opencode/
chmod +x ~/.config/opencode/update-fallback.sh ~/.config/opencode/verify.sh ~/.config/opencode/apply-plugin-patch.sh

# 在庫から最上位 variant を再計算し、プラグ修正も再適用
bash ~/.config/opencode/update-fallback.sh

# 設定と修正の適用を確認
bash ~/.config/opencode/verify.sh

# 設定を再読み込み
opencode reload
```

`apply-plugin-patch.sh` は Windows の既定場所に加えて `~/.cache/opencode/npm/...` も走査します。別の場所に導入している場合は `PLUGIN_DIR=/path/to/opencode-runtime-fallback bash ~/.config/opencode/apply-plugin-patch.sh` を指定してください。`verify.sh` も同じ `PLUGIN_DIR` を見ます。

`update-fallback.sh` は次も自動で維持します。

- `max_fallback_attempts` をチェーン長以上に引き上げ（既定 10 では長いチェーンの末尾に到達しない）
- `retry_on_errors` / `timeout_seconds` / `cooldown_seconds` / `notify_on_fallback` の保持
- `apply-plugin-patch.sh` の非致命的な再適用（プラグイン再インストール後に修正を復元）
- OpenCode の automation から日次実行することでモデル追加に追随

### 自動更新の予約

`automation.json` が実際の本番設定です。毎日 0:00（Asia/Tokyo）に次を実行します。

```
INCLUDE_LMSTUDIO=1 bash ~/.config/opencode/update-fallback.sh
```

OpenCode の automation は CLI コマンドではなくエージェントのツールで管理するため、次のように依頼して登録します。

> `automation.json` の内容どおりに automation を作成してください。

登録後は automation 一覧で `status=active`、`nextDueAt`、発火後の `runCount` / `lastOutcome=fired` を確認してください。発火機構は一時 automation で実証済みです（本番の初回発火は未観測の場合があります）。

`INCLUDE_LMSTUDIO=1` を外すとローカルモデルを除外できます。LMStudio が起動していない場合、スクリプトはそのエントリを追加しません。アプリは起動しているのに API だけ止まっているときは `~/.lmstudio/bin/lms.exe server start`（PowerShell なら `& "$env:USERPROFILE\.lmstudio\bin\lms.exe" server start`）で再開できます。

## 検証

```bash
bash -n ~/.config/opencode/update-fallback.sh ~/.config/opencode/verify.sh ~/.config/opencode/apply-plugin-patch.sh ~/.config/opencode/apply-cli-toast-patch.sh
bash ~/.config/opencode/verify.sh                    # CONFIG_OK / PATCH_OK / CLI_TOAST_OK / VERIFY_OK は必須。OPTIONS_OK は opencode.jsonc、AGENT_OK は opencode コマンド、KEYBINDS_OK は cli.json がある場合に表示
opencode debug config                                # options: {} と default_agent を確認
opencode run --agent general --model opencode/big-pickle "SMOKE_OK"  # 通常経路の煙テスト
```

`mock/fail` はこのリポジトリに同梱していないモックプロバイダです。モックを用意した環境では `opencode run --model mock/fail "FALLBACK_OK"` で `FALLBACK_OK` を確認できますが、出力に `Error: rate limit reached (simulated)` が残ることがあります（プラグインの既知の挙動）。`verify.sh` は `PATCH_MISSING` / `AGENT_MISSING` のとき非ゼロで終了します。

### 実施済みの検証（2026-11-28）

- クリーンクローン（以前の HEAD `db7bd12`）: 別ディレクトリへ `git clone` し、`bash -n update-fallback.sh` / `bash -n verify.sh` / `bash verify.sh` が `CONFIG_OK models=12 max_attempts=12` / `OPTIONS_OK` / `AGENT_OK` / `VERIFY_OK` を返した。現行版では `CONFIG_OK ... retry=401,402,429,500,502,503,504` と表示され、`PATCH_OK` も必須。
- 更新スクリプトの手動実行: `INCLUDE_LMSTUDIO=1 bash ~/.config/opencode/update-fallback.sh` → `Updated ... with 11 free models and 1 LMStudio models (variant pins: 1).` / `Reloaded OpenCode configuration.`（本番 automation の初回発火前に経路を確認）。
- プラグイン v0.3.1 の旧ベースライン: `tsc --noEmit` 成功、`bun test v2-compaction.test.ts v2-notifications.test.ts` が **50 pass / 0 fail / 161 expect() calls**（v2 追加前の記録）。
- `verify.sh` は JSONC の重複・チェーン長・`retry_on_errors`・`plugin.options: {}` を検証する。コメント／末尾カンマを含む JSONC でも同じ結果になることを確認した。モデル在庫の変化は `update-fallback.sh` が日次で追随する。
- 独立レビュー対応（2026-11-28）: 一時 HOME にコメント・末尾カンマ・カスタム値・variant pin を含む JSONC を置き、壊れた `/api/model` 応答をモックして更新スクリプトを実行。`retry=400,401,503` / `timeout=77` / `cooldown=88` / `notify=false` / `opencode/a#max` がすべて保持され、`RETRY` などの既定値で上書きされないことを確認した。一時ヘルパーの残存なし。
- プラグイン修正（2026-11-28）: `tsc --noEmit` → RC=0、全 Bun テスト → **676 pass / 0 fail / 1551 expect() calls**。`apply-plugin-patch.sh` はグローバル `node_modules` と `~/.cache/opencode/npm/...` の両方を走査し、全試行の `Session.NotFoundError` を soft cancel に変え、親セッション削除も soft cancel にする v2 修正を適用する。`verify.sh` は両方の配置で `isSessionNotFound(outcome.error)` と `cancelRun(deletedRun, "soft")` を確認する。修正済み bundle は `node --check` 成功、再実行で `patched=0 already=2`。

### `Session failed` トーストについて

CLI / Desktop の `Session failed` は OpenCode 本体の `session.execution.failed` トーストです。ログ上の `Compaction fallback failed:  (cause: Session.NotFoundError)` と `GET /api/session/<id> http.status=404` から、削除済みセッションへの compaction fallback 競合が親セッション失敗として伝播していた例を確認しました。このリポジトリの修正は、その競合をプラグイン側で soft cancel にして本体トーストを出さないようにするものです。型名 `Session.NotFoundError` とそのラッパーだけを対象にし、単に「session not found」という文字列を含むプロバイダエラーは通常どおり失敗させます。

2026-11-28 の追加確認では、`AI.Error: Upstream request failed: Model is unavailable.` や `Free usage limit reached...` の一部は error type が `QuotaExceeded` / `InvalidRequest` でした。本体の `session.execution.failed` ハンドラは type が `provider.free-limit` / `provider.go-limit` のときだけトーストを抑止するため、これらが `Session failed` として表示されていました。`apply-cli-toast-patch.sh` は実行ファイルのコピーでその条件をメッセージの `limit` / `unavailable` / `quota` に置き換え、npm の `opencode` shim をコピーへ向けます。元の `opencode.exe` は稼働中プロセスにロックされていても変更しません。Desktop app 同梱の `resources/opencode-cli.exe` と platform 別 exe は、ロックされていないときは同じ 82 バイト同長ガードをインプレース適用します。

別原因（作業ディレクトリ削除による繰り返しツールエラー、レート制限そのもの）は対象外です。また、native compaction が同じ 404 を再現した場合は本体側の失敗が残る可能性があるため、live 再現は回帰テストとログ monitoring で代替しています。

### 日本語入力（IME）について

Windows の Git Bash（mintty）では、3.8.1 に日本語変換確定後にキー入力が壊れる既知の不具合（mintty issue #1345）があります。3.8.2 以降で修正されています。Explorer の右クリックから Git Bash を開く場合は、ユーザー-local の Git for Windows（3.8.3）を指すように `HKCU\Software\Classes\Directory\shell\git_shell` と `Directory\Background\shell\git_shell` を設定してください。登録済みなら実効 `HKCR` も同じになります。

古いウィンドウは起動時の exe イメージを保持するため、3.8.3 に差し替えた後も既存ウィンドウは再起動が必要です。OpenCode の TUI 内では、端末／ConPTY と IME コンポジションの確定が競合することがあるため、日本語は次の手順を推奨します（`cli.json` を同梱）。

- **推奨（検証済み）**: 他アプリで日本語を変換・コピーし、OpenCode のプロンプトで `Ctrl+V` を押します。右クリックと同じ `git-bash.exe --cd=<dir>` から起動した mintty 3.8.3 / OpenCode の経路で、日本語メッセージが DB にコードポイント単位で完全一致して保存されたことを確認しています（セッション `ses_ddf5f36beffeSWMEECBsbNpMMT`; Explorer の右クリック操作自体は別途確認していない）。当初の検証スクリプトは BOM なし UTF-8 の `.ps1` を PowerShell 5.1 が CP932 として読み、クリップボード投入前に文字化けしていたため、その結果は無効でした。検証スクリプトは日本語リテラルを使わず Unicode コードポイントで文字列を構築し、貼り付け前のクリップボード内容も確認してください。
- `F4` / `<leader>e`: 外部エディタで日本語を入力する経路です。Windows Terminal では Notepad の起動のみ確認済みで、日本語がプロンプトへ往復することと、右クリック Git Bash 経由での動作は未検証です。`verify.sh` が検証するのは `f4` だけです。
- `Alt+P` は mintty の TUI で貼り付けとして発火せず、リテラル `p` が挿入されたため、全キーバインドから削除しました。削除は全端末に適用され、他の環境で効いていた冗長な貼り付け手段は失われます。`Ctrl+L` / `Ctrl+Y` も IME と衝突するため割り当てません。

`verify.sh` は `KEYBINDS_OK` で `ctrl+v` / `f4` / `alt+o` を確認し、`alt+p` がどのアクションにも割り当てられていないことも検証します（文字列・配列・オブジェクト形式と大文字小文字を正規化して検査。`cli.json` を配置した環境のみ）。

`ime-paste-verify.ps1` は右クリックと同じ `git-bash.exe --cd=<dir>` から OpenCode を起動し、Unicode コードポイントから構築した日本語を `Ctrl+V` で貼って送信する再発防止用ハーネスです。日本語リテラルをスクリプトに置かないため、BOM なし UTF-8 を PowerShell 5.1 が CP932 として読む問題を回避します。クリップボードが期待値と一致しない場合は `CLIPBOARD_MISMATCH` をログして終了コード 5 で失敗します。mintty 起動直後にウィンドウハンドルがまだ取得できない場合は最大 15 秒待ち、取れない場合は `WINDOW_HANDLE_TIMEOUT` で失敗します。送信後は `ime-db-verify.py` が DB の最新 `CtrlV` user メッセージを照合し、不一致なら `DB_MISMATCH` + 終了コード 7 で失敗します（末尾に余分な文字が付いた場合も検出できます）。実行後はログの `EXPECTED_CP` / `CLIPBOARD_CP` / `DB DB_EXPECTED_CP` / `DB DB_ACTUAL_CP` と `DB_EXACT=True` を確認してください（verifier の stdout は `DB ` 付きでログへ記録されます）。verifier が見つからない場合は `DB_VERIFIER_NOT_FOUND` + 終了コード 8 で失敗します。別のマーカーで再実行する場合は `-Suffix` を指定してください。

## 注意

- `opencode-fallback.jsonc` に認証情報は含まれません。ローカルの service トークンは更新スクリプトが実行時に読み取るだけです。
- Desktop 版のトースト通知は `notify_on_fallback` で制御します。運用環境によっては `false` にしてください。
- プラグイン自体は第三者制作の `opencode-runtime-fallback` です。このリポジトリは設定・更新スクリプト・検証スクリプト・修正ヘルパーと参照差分を収録しています。plugins の再インストール後は `apply-plugin-patch.sh` を再実行してください。
- 2026-11-28 時点で GitHub API の `visibility` は `public`（作成時は private）でした。公開リポジトリなので認証情報・トークン・個人情報は一切含めていません（スキャン結果 `NO_SECRETS`）。非公開に戻す場合はリポジトリ設定の変更が必要です。
