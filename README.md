# Obsidian LiveSync + MCP

Obsidian は CouchDB に同期し、Codex と ChatGPT は同じ [obsidian-sync-mcp](https://github.com/es617/obsidian-sync-mcp) に OAuth で接続する。サーバー側の Obsidian、R2、初期化コンテナは不要。Docker Compose v2 以降と、Cloudflare で管理するドメインを使う。

このサーバーでは rootless Podman を使用する。新しいシェルでは次を実行してから Compose を操作する。通常の Docker ホストではこの設定は不要。

```sh
export DOCKER_HOST="unix://$XDG_RUNTIME_DIR/podman/podman.sock"
```

ユーザーの自動起動には linger、`podman.socket`、`podman-restart.service` を使用する。

## 初回セットアップ

### 1. 秘密情報を用意する

既に `.env` がある場合はそのまま使う。新規構築時のみ次を実行する。

```sh
test -e .env || install -m 600 .env.example .env
```

ローカル管理の Tunnel を1本作成する。既存の Tunnel では再実行しない。認証画面では kotek7.com を選ぶ。管理用の cert.pem はコンテナに渡さない。

```sh
cloudflared tunnel login
```

別のゾーンで認証すると、Cloudflare がホスト名の末尾にそのゾーン名を追加する。作成前に証明書の対象が kotek7.com と一致することを確認する。確認用のコマンドは認証情報を出力しない。

```sh
python3 - <<'PYTHON' && cloudflared tunnel create obsidian-kotek7
import base64, json, pathlib, urllib.request

pem = (pathlib.Path.home() / ".cloudflared/cert.pem").read_text()
cert = json.loads(base64.b64decode("".join(pem.splitlines()[1:-1])))
req = urllib.request.Request(
    "https://api.cloudflare.com/client/v4/zones/" + cert["zoneID"],
    headers={"Authorization": "Bearer " + cert["apiToken"]},
)
with urllib.request.urlopen(req, timeout=10) as res:
    zone = json.load(res)["result"]["name"]
if zone != "kotek7.com":
    raise SystemExit(f"Unexpected zone: {zone}")
PYTHON
```

- `TUNNEL_ID` に発行された UUID、`TUNNEL_CRED_CONTENTS` に ~/.cloudflared/配下の該当 UUID の JSON 全体を1行で設定する。値はシングルクォートで囲む。公開先は cloudflared.yml と `MCP_HOSTNAME` で管理する。
- `COUCHDB_ADMIN_PASSWORD`、`LIVESYNC_PASSWORD`、`LIVESYNC_PASSPHRASE`、`MCP_AUTH_TOKEN` はそれぞれ別の値にする。空欄なら `openssl rand -hex 32` で個別に生成する。
- `LIVESYNC_RECOVERY_CODE` は新規 DB の場合のみ `sls-id-v1:` に `openssl rand -hex 32` の出力を連結する。既存の DB では元の復旧コードを使う。`MCP_READ_ONLY=true` のまま開始する。
- MCP は復号鍵を保持し、読み取り専用でも Vault 全体を読める。サーバーと接続先を信頼できる範囲に限定する。秘密情報は別途パスワードマネージャーに保管する。

### 2. 初回だけ Fauxton で DB を作る

サーバーで次を実行する。通常の Compose 設定には公開ポートがない。

```sh
docker compose config --quiet
docker compose -f compose.yaml -f - up -d --wait couchdb <<'YAML'
services:
  couchdb:
    ports: ["127.0.0.1:5984:5984"]
YAML
```

別の PC で操作する場合はその PC で `ssh -N -L 5984:127.0.0.1:5984 サーバー名` を起動する。

1. [Fauxton](http://127.0.0.1:5984/_utils/) に `admin` と `COUCHDB_ADMIN_PASSWORD` の値でログインする。
2. 通常の非パーティション DB `obsidian` を作る。
3. `_users` で新規ドキュメントを作り、以下の password を `LIVESYNC_PASSWORD` の値に置き換えて保存する。

```json
{
  "_id": "org.couchdb.user:livesync",
  "name": "livesync",
  "type": "user",
  "roles": [],
  "password": "ここを置換"
}
```

4. `obsidian` の Permissions で Members の Names に `livesync` を追加する。Admins には追加しない。
5. ログアウトし、次のコマンドで一時ポートを外す。`docker compose port couchdb 5984` で割り当てがないことを確認する。

```sh
docker compose up -d --wait --force-recreate couchdb
```

### 3. Cloudflare Tunnel を接続する

cloudflared.yml は同期用にルートと obsidian DB だけを転送する。MCP ホストは OAuth のため全パスを転送する。両ホストのキャッシュをバイパスし、対話式チャレンジを挟まない。以下は新規 DNS 登録時の手順。

```sh
cloudflared tunnel --config cloudflared.yml ingress validate
docker compose up -d mcp cloudflared
cloudflared tunnel route dns obsidian-kotek7 obsidian-sync.kotek7.com
cloudflared tunnel route dns obsidian-kotek7 obsidian-mcp.kotek7.com
curl -i https://obsidian-sync.kotek7.com/_utils/
curl -i https://obsidian-sync.kotek7.com/obsidian
curl -u livesync https://obsidian-sync.kotek7.com/obsidian
```

順に 404、401、パスワード入力後に DB 情報が返ることを確認する。管理画面が見える場合は Tunnel を停止してルートを見直す。

### 4. LiveSync を接続する

1. 最初の端末の Vault をバックアップする。[Self-hosted LiveSync](https://github.com/vrtmrz/obsidian-livesync/blob/main/docs/settings.md) の CouchDB 設定で URI に `https://obsidian-sync.kotek7.com`、DB に `obsidian`、ユーザーに `livesync`、パスワードに `LIVESYNC_PASSWORD` の値を使う。
2. E2EE に `LIVESYNC_PASSPHRASE` を使い、パス難読化を有効にする。Set an ID key → Import an ID recovery code で `LIVESYNC_RECOVERY_CODE` をプレフィックスごと入力する。大文字小文字の区別はオフにする。
3. 新規 DB への初回同期はローカル Vault から行う。管理 API を使う自動修正は実行しない。他端末では Setup URI で設定を取り込み、リモートから取得する。Setup URI は秘密情報として扱う。
4. 日本語名のテストノートを作り、端末間で同期されることを確認する。

### 5. 共通の MCP に接続する

ChatGPT のカスタム MCP に `https://obsidian-mcp.kotek7.com/mcp` を OAuth で登録する。別 PC の Codex では以下を実行する。

```sh
codex mcp add obsidian --url https://obsidian-mcp.kotek7.com/mcp
codex mcp login obsidian
```

両クライアントで認証画面のドメインを確認し、`MCP_AUTH_TOKEN` の値を入力する。テストノートの検索と本文取得を確認する。

編集を許可するときは `.env` で `MCP_READ_ONLY=false` にし、`docker compose up -d mcp` を実行してクライアントのツール一覧を更新する。Vault 全体の削除・移動も許可される。範囲を絞るなら mcp の environment に `WRITE_FOLDERS: "Inbox:create+update"` を追加する。テストノートを作成・編集し、両端末で内容を確認する。

## 運用と復旧

- 停止は `docker compose down`、再開は `docker compose up -d`。データを消す `down -v` は使わない。再起動後にノートが検索できるか確認する。
- 同期した削除は他端末にも反映される。書き込みを許可する前に Vault のコピーを同期対象外に保管し、別フォルダで開けることを確認する。
- DB を失った場合は他端末の同期を止め、バックアップから新規 Vault を作って空の DB に手順2〜4で再構築する。新しいリカバリーコードに更新して MCP を再作成し、各端末を再接続する。
- R2 は使用しない。移行確認後に旧バケットと専用キーを削除する場合は、別用途と共有していないことを確認する。
