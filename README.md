# OpenCode fallback_models 設定

OpenCode でレート制限・一時エラーが起きたときに、内蔵無料モデルへ自動で切り替えるための設定と更新スクリプトです。アプリ版・CLI 版のどちらでも同じチェーンを使います。
これはあくまで一例なので，応用すれば別のソフトにも使えると思います．

## ファイル

| ファイル | 役割 |
|---|---|
| `opencode-fallback.jsonc` | 切り替え先モデルと各種パラメータ。**唯一の情報源**。 |
| `update-fallback.sh` | モデルの在庫（live inventory）から最上位 variant を再計算して設定を更新する。 |
| `verify.sh` | 設定の健全性と実フォールバックを確認する。 |
| `automation.json` | 毎日 0:00（Asia/Tokyo）に更新スクリプトを実行する予約定義。 |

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

設定ファイルは JSONC です。コメントと末尾カンマを書けます。`update-fallback.sh` と `verify.sh` も同じ構文を解釈し、`timeout_seconds` / `cooldown_seconds` / `notify_on_fallback` / `retry_on_errors` / variant pin を保持します。モデル在庫 API の応答が壊れていても既存の pin は消さず、警告を出してスキップします。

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

# ファイルを配置
cp opencode-fallback.jsonc ~/.config/opencode/
cp update-fallback.sh ~/.config/opencode/
chmod +x ~/.config/opencode/update-fallback.sh

# 在庫から最上位 variant を再計算
bash ~/.config/opencode/update-fallback.sh

# 設定を再読み込み
opencode reload
```

`update-fallback.sh` は次も自動で維持します。

- `max_fallback_attempts` をチェーン長以上に引き上げ（既定 10 では長いチェーンの末尾に到達しない）
- `retry_on_errors` / `timeout_seconds` / `cooldown_seconds` / `notify_on_fallback` の保持
- OpenCode の automation から日次実行することでモデル追加に追随

### 自動更新の予約

`automation.json` が実際の本番設定です。毎日 0:00（Asia/Tokyo）に次を実行します。

```
INCLUDE_LMSTUDIO=1 bash ~/.config/opencode/update-fallback.sh
```

OpenCode の automation は CLI コマンドではなくエージェントのツールで管理するため、次のように依頼して登録します。

> `automation.json` の内容どおりに automation を作成してください。

登録後は automation 一覧で `status=active`、`nextDueAt`、発火後の `runCount` / `lastOutcome=fired` を確認してください。発火機構は一時 automation で実証済みです（本番の初回発火は未観測の場合があります）。

`INCLUDE_LMSTUDIO=1` を外すとローカルモデルを除外できます。LMStudio が起動していない場合、スクリプトはそのエントリを追加しません。

## 検証

```bash
bash -n ~/.config/opencode/update-fallback.sh        # 構文
opencode debug config                                # options: {} と default_agent を確認
opencode run --model mock/fail "FALLBACK_OK"         # 実際に別モデルへ切り替わるか
```

モック検証では `FALLBACK_OK` が出る一方で `Error: rate limit reached (simulated)` 行が残ることがありますが、プラグインの既知の挙動です。

### 実施済みの検証（2026-11-28）

- クリーンクローン: 別ディレクトリへ `git clone` し、`bash -n update-fallback.sh` / `bash -n verify.sh` / `bash verify.sh` が `CONFIG_OK models=12 max_attempts=12` / `OPTIONS_OK` / `AGENT_OK` / `VERIFY_OK` を返した。
- 更新スクリプトの手動実行: `INCLUDE_LMSTUDIO=1 bash ~/.config/opencode/update-fallback.sh` → `Updated ... with 11 free models and 1 LMStudio models (variant pins: 1).` / `Reloaded OpenCode configuration.`（本番 automation の初回発火前に経路を確認）。
- プラグイン v0.3.1 の回帰: `tsc --noEmit` 成功、`bun test v2-compaction.test.ts v2-notifications.test.ts` が **50 pass / 0 fail / 161 expect() calls**。
- `verify.sh` は JSONC の重複・チェーン長・`retry_on_errors`・`plugin.options: {}` を検証する。コメント／末尾カンマを含む JSONC でも同じ結果になることを確認した。モデル在庫の変化は `update-fallback.sh` が日次で追随する。
- 独立レビュー対応（2026-11-28）: 一時 HOME にコメント・末尾カンマ・カスタム値・variant pin を含む JSONC を置き、壊れた `/api/model` 応答をモックして更新スクリプトを実行。`retry=400,401,503` / `timeout=77` / `cooldown=88` / `notify=false` / `opencode/a#max` がすべて保持され、`RETRY` などの既定値で上書きされないことを確認した。一時ヘルパーの残存なし。

## 注意

- `opencode-fallback.jsonc` に認証情報は含まれません。ローカルの service トークンは更新スクリプトが実行時に読み取るだけです。
- Desktop 版のトースト通知は `notify_on_fallback` で制御します。運用環境によっては `false` にしてください。
- プラグイン自体は第三者制作の `opencode-runtime-fallback` です。このリポジトリは設定と更新スクリプトのみを収録しています。
- 2026-11-28 時点で GitHub API の `visibility` は `public`（作成時は private）でした。公開リポジトリなので認証情報・トークン・個人情報は一切含めていません（スキャン結果 `NO_SECRETS`）。非公開に戻す場合はリポジトリ設定の変更が必要です。
