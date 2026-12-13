# Obsidian LiveSync + MCP

Obsidian は CouchDB に同期し、Codex と ChatGPT は同じ [obsidian-sync-mcp](https://github.com/es617/obsidian-sync-mcp) に OAuth で接続する。サーバー側の Obsidian、R2、初期化コンテナは不要。Docker Compose v2 以降と、Cloudflare で管理するドメインを使う。

## 初回セットアップ

### 1. 秘密情報を用意する

既に `.env` がある場合はそのまま使う。新規構築時のみ次を実行する。

```sh
test -e .env || install -m 600 .env.example .env
```

- Cloudflare でリモート管理の Tunnel を作り、`TUNNEL_TOKEN` にトークンだけを設定する。`MCP_HOSTNAME` は例として `mcp.kotek7.com` のようにスキームとパスを除く。
- `COUCHDB_ADMIN_PASSWORD`、`LIVESYNC_PASSWORD`、`LIVESYNC_PASSPHRASE`、`MCP_AUTH_TOKEN` はそれぞれ別の値にする。空欄なら `openssl rand -hex 32` で個別に生成する。
- `LIVESYNC_RECOVERY_CODE` は手順4まで空欄にする。`MCP_READ_ONLY=true` のまま開始する。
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

Cloudflare の Tunnel に次の Published application routes を登録する。DNS では `sync` と `mcp` が同じ `<Tunnel UUID>.cfargotunnel.com` を指すプロキシ済み CNAME になっていることを確認する。同じホストのレコードは1つでよい。両ホストのキャッシュはバイパスし、対話式のログイン画面やチャレンジを挟まない。

| ホスト | Path | Service |
| --- | --- | --- |
| sync.kotek7.com | `^/obsidian(/.*)?$` | `http://couchdb:5984` |
| sync.kotek7.com | `^/$` | `http://couchdb:5984` |
| mcp.kotek7.com | 空欄 | `http://mcp:8787` |

同期ホストには全パスを転送するルールを追加しない。MCP ホストは OAuth の検出と認証にも使うので /mcp に限定しない。

```sh
docker compose up -d cloudflared
curl -i https://sync.kotek7.com/_utils/
curl -i https://sync.kotek7.com/obsidian
curl -u livesync https://sync.kotek7.com/obsidian
```

順に 404、401、パスワード入力後に DB 情報が返ることを確認する。管理画面が見える場合は Tunnel を停止してルートを見直す。

### 4. LiveSync で先に初期化する

1. 最初の端末の Vault をバックアップする。[Self-hosted LiveSync](https://github.com/vrtmrz/obsidian-livesync) の接続先を CouchDB にし、URI は `https://sync.kotek7.com`、DB は `obsidian`、ユーザーは `livesync`、パスワードは `LIVESYNC_PASSWORD` の値を使う。
2. E2EE を有効にして `LIVESYNC_PASSPHRASE` の値を入力する。パス難読化を有効にし、大文字小文字の区別はオフにする。最初の端末のローカル Vault から空の DB にアップロードし、LiveSync を有効にする。管理用 API を使うサーバー設定の自動修正は実行しない。
3. 「Show current recovery code」で表示される `sls-id-v1:...` をプレフィックスごと `.env` の `LIVESYNC_RECOVERY_CODE` に入れる。Setup URI は秘密情報として扱い、他端末に取り込んでリモートから取得する。
4. 日本語名のテストノートを作り、端末間で同期されるまで待つ。空の DB で先に MCP を起動するとパスの扱いが確定するため、この段階で初めて MCP を起動する。

```sh
docker compose up -d
docker compose ps
docker compose logs --tail 30 mcp
```

### 5. 共通の MCP に接続する

ChatGPT のカスタム MCP に `https://mcp.kotek7.com/mcp` を OAuth で登録する。別 PC の Codex では以下を実行する。

```sh
codex mcp add obsidian --url https://mcp.kotek7.com/mcp
codex mcp login obsidian
```

両クライアントで認証画面のドメインを確認し、`MCP_AUTH_TOKEN` の値を入力する。テストノートの検索と本文取得を確認する。

編集を許可するときは `.env` で `MCP_READ_ONLY=false` にし、`docker compose up -d mcp` を実行してクライアントのツール一覧を更新する。Vault 全体の削除・移動も許可される。範囲を絞るなら mcp の environment に `WRITE_FOLDERS: "Inbox:create+update"` を追加する。テストノートを作成・編集し、両端末で内容を確認する。

## 運用と復旧

- 停止は `docker compose down`、再開は `docker compose up -d`。データを消す `down -v` は使わない。再起動後にノートが検索できるか確認する。
- 同期した削除は他端末にも反映される。書き込みを許可する前に Vault のコピーを同期対象外に保管し、別フォルダで開けることを確認する。
- DB を失った場合は他端末の同期を止め、バックアップから新規 Vault を作って空の DB に手順2〜4で再構築する。新しいリカバリーコードに更新して MCP を再作成し、各端末を再接続する。
- R2 は使用しない。移行確認後に旧バケットと専用キーを削除する場合は、別用途と共有していないことを確認する。
