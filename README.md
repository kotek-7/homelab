# homelab

Surface Laptop Go 2（Omarchy）で動かす自宅サーバーの定義。rootless Podman のコンテナを Quadlet で systemd のユニットとして動かし、外からの入口は Cloudflare にまとめる（公開するサービスは Tunnel、SSH と Orca は Mesh）。

| サービス | 役割 | 入口 |
| --- | --- | --- |
| couchdb | Obsidian LiveSync の同期先 | obsidian-sync.kotek7.com（Access なし、CouchDB の認証） |
| mcp | [obsidian-sync-mcp](https://github.com/es617/obsidian-sync-mcp)。Codex と ChatGPT が使う | obsidian-mcp.kotek7.com（Access なし、OAuth） |
| beszel-hub、beszel-agent | ホストとコンテナの監視 | beszel.kotek7.com（Access） |
| cloudflared | Tunnel の接続 | ― |
| ホストの sshd（22）、Orca（6768） | ― | Cloudflare Mesh → 100.96.0.4 |

- quadlet/ … ユニットの定義。全コンテナの共通設定は quadlet/container.d/defaults.conf
- cloudflared.yml … 公開するホスト名と転送先
- compose.yaml … 移行前の構成。巻き戻しにだけ使う

ポートはホストに公開しない。リポジトリは ~/dev/homelab に置く（cloudflared のユニットがこの場所の .env を読む）。

## 操作

```sh
make check     # ユニットの生成と ingress を検証する
make pull      # イメージを取得する
make secrets   # .env の値を podman secret に登録する
make install   # ユニットを配置する
make status    # 状態を表示する
systemctl --user restart mcp       # 個別の再起動
journalctl --user -u mcp -f        # ログ
```

- **ユニットを変えたとき**: `systemctl --user daemon-reload` のあと、該当のサービスを再起動する。
- **秘密を変えたとき**: .env を直して `make secrets` を実行し、使っているサービスを再起動する。
- **イメージを更新するとき**: Image= のタグと digest を書き換え、`make check pull` のあと daemon-reload と再起動を行う。

自動起動は linger とユニットの `WantedBy=default.target` による。

## Compose からの切り替え

Compose のコンテナが使っていたボリューム `obsidian-infra_couchdb_data` と `obsidian-infra_mcp_data` をそのまま使う。見つからなければ、空のボリュームを作らずに起動が失敗する。

```sh
cd ~/dev/homelab
make cutover
```

検証、イメージの取得、秘密の登録を済ませてから Compose を止めるので、その前の段階で失敗しても稼働中のサービスには影響しない。止まるのは `docker compose down` から MCP が起動するまでで、30 秒ほど。終わったら確かめる。

```sh
curl -s -o /dev/null -w '%{http_code}\n' https://obsidian-sync.kotek7.com/_utils/    # 404
curl -s -o /dev/null -w '%{http_code}\n' https://obsidian-sync.kotek7.com/obsidian   # 401
curl -s -o /dev/null -w '%{http_code}\n' https://obsidian-mcp.kotek7.com/mcp         # 400 か 401
```

Obsidian の同期と、MCP からのノート検索も確認する。問題があれば Compose に戻す。

```sh
make rollback
```

rollback はユニットの配置もやめるため、Beszel も止まる。Compose と Quadlet を同時に動かしてはいけない。同じデータを2つの CouchDB が開くと壊れる。

しばらく使って問題がなければ、compose.yaml と Makefile の rollback、cutover を削除し、.env から `MCP_HOSTNAME` と `MCP_READ_ONLY` を消し、`systemctl --user disable podman-restart.service` を実行する。`podman.socket` は Beszel が使うので残す。

## Beszel を公開する

### 1. 起動する（サーバー）

```sh
make beszel
```

hub が初回起動時に作る鍵を取り出し、agent に渡して起動する。この時点では DNS がないため、外からは開けない。

### 2. Access アプリを作る（Cloudflare の画面）

**DNS より先に行う。** 逆にすると、管理者を作る前の Beszel が誰でも開ける状態になる。

1. [Cloudflare のダッシュボード](https://dash.cloudflare.com/) で Zero Trust → Access controls → Applications → Create new application → Self-hosted and private を選ぶ。
2. Add public hostname で `beszel.kotek7.com` を指定する。パスは空のままにする。
3. Access policies に、Action が Allow、Include が Emails で自分のメールアドレスだけのポリシーを追加する。
4. Create を押す。

### 3. DNS を登録する（サーバー）

```sh
cloudflared tunnel route dns obsidian-kotek7 beszel.kotek7.com
curl -s -o /dev/null -w '%{http_code} %{redirect_url}\n' https://beszel.kotek7.com/
```

302 で `cloudflareaccess.com` に転送されることを確かめる。200 が返ったら Access が効いていないので、すぐに `systemctl --user stop beszel-hub` で止める。

### 4. 計測対象を登録する（ブラウザー）

1. https://beszel.kotek7.com を開き、管理者を作る。
2. Add System で Name に `surface`、Host に `/beszel_socket/beszel.sock` を入れて追加する。鍵とトークンは設定済みなので、ダイアログの指示は無視してよい。
3. 1 分ほどで緑になり、ホストと全コンテナの値が表示される。

agent は計測のため Podman のソケットに接続する。`:ro` を付けても API の操作は制限されず、kotek の Podman を操作できる権限を持つ。

## SSH と Orca を Cloudflare Mesh でつなぐ

サーバーを Mesh node として Cloudflare Mesh に参加させ、ほかの端末から mesh の IP `100.96.0.4` で届くようにする。

```
ThinkPad / Pixel（Cloudflare One Client）→ Cloudflare Mesh → サーバー（Mesh node、100.96.0.4）→ sshd :22、Orca :6768
```

- **端末の device profile**: Default のまま使う。Mesh の設定で、mesh の範囲（`100.96.0.0/12`）が WARP を通るようになっている。
- **サーバーだけ device profile を分ける理由**: Default は全通信を WARP に通すので、cloudflared が Cloudflare につなぐ通信まで WARP に入る。profile `surface` は Default と同じ内容に、cloudflared の接続先の除外を足したもの。
- **Mesh node にする理由**: ユーザーのログインなしに、トークンで登録できる。

### 1. Mesh node を作る（Cloudflare の画面）

Zero Trust の Mesh で node を追加し、表示されるトークンを控える。端末の登録を自分のメールアドレスだけに許すポリシー（Device enrollment permissions）は、Mesh node には関係しない。

### 2. サーバーを参加させる（サーバー、sudo が必要）

`cloudflare-mesh-bin` は、公式の `cloudflare-mesh` の .deb を展開するだけの AUR パッケージ。

```sh
yay -S cloudflare-mesh-bin
sudo systemctl enable --now warp-svc
sudo warp-cli --accept-tos connector new <トークン>
sudo warp-cli --accept-tos connect
warp-cli --accept-tos status     # Connected
ip -br addr show CloudflareWARP  # 100.96.0.4
```

ufw で WARP の口から 22 と 6768 だけを受け付ける。LAN からは届かないまま。

```sh
sudo ufw allow in on CloudflareWARP to any port 22 proto tcp
sudo ufw allow in on CloudflareWARP to any port 6768 proto tcp
```

### 3. サーバー用の device profile を作る（Cloudflare の画面）

Zero Trust → Team & Resources → Devices → Device profiles → General profiles → Create new profile。

- 名前: `surface`
- 条件: User email が `warp_connector@kotek7.cloudflareaccess.com`
- Service mode: Traffic and DNS mode、Tunnel protocol: MASQUE
- Split Tunnels: Exclude。Default と同じ項目に、cloudflared の接続先を足す。
  - `198.41.192.0/24`、`198.41.200.0/24`
  - `2606:4700:a0::/48`、`2606:4700:a8::/48`

サーバーで反映を確かめる（最大 10 分かかる）。

```sh
warp-cli --accept-tos settings | grep -E 'protocol|Exclude'   # MASQUE、Exclude mode
ip route get 198.41.192.67    # CloudflareWARP を通らない
podman logs --since 5m cloudflared
```

### 4. 端末をつなぐ

ThinkPad（Linux）は Cloudflare One Client を入れて、チーム kotek7 で登録する。ブラウザーが開くので認証する。

```sh
curl -fsSL https://pkg.cloudflareclient.com/pubkey.gpg | sudo gpg --yes --dearmor --output /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg
echo "deb [signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://pkg.cloudflareclient.com/ $(lsb_release -cs) main" | sudo tee /etc/apt/sources.list.d/cloudflare-client.list
sudo apt-get update && sudo apt-get install cloudflare-warp
warp-cli registration new kotek7
warp-cli connect
```

Pixel は Cloudflare One Agent を入れ、チーム名でログインする。

つながることを確かめる。

```sh
ssh kotek@100.96.0.4
curl -s -o /dev/null -w '%{http_code}\n' http://100.96.0.4:6768/   # 200
```

Orca は、サーバーで発行したリンクを ThinkPad の Settings → Remote Orca Servers → Add Server に登録する。Pixel は QR コードを読み取る。

```sh
orca pair --address 100.96.0.4
orca pair --mobile --address 100.96.0.4
```

## 新しく構築する場合

### 1. Tunnel を作る

既存の Tunnel では再実行しない。認証画面では kotek7.com を選ぶ。管理用の cert.pem はコンテナに渡さない。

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

### 2. 秘密情報を用意する

```sh
test -e .env || install -m 600 .env.example .env
```

- `TUNNEL_ID` に発行された UUID、`TUNNEL_CRED_CONTENTS` に ~/.cloudflared/ にある該当 UUID の JSON 全体を 1 行で設定する。値はシングルクォートで囲む。
- `COUCHDB_ADMIN_PASSWORD`、`LIVESYNC_PASSWORD`、`LIVESYNC_PASSPHRASE`、`MCP_AUTH_TOKEN` は、それぞれ `openssl rand -hex 32` で別の値を生成する。
- `LIVESYNC_RECOVERY_CODE` は新規 DB の場合だけ、`sls-id-v1:` に `openssl rand -hex 32` の出力をつなげる。既存の DB では元の復旧コードを使う。
- MCP は復号鍵を持ち、Vault 全体を読める。サーバーと接続先を信頼できる範囲に限る。秘密情報はパスワードマネージャーにも保管する。

### 3. 起動して DB を作る

```sh
podman volume create obsidian-infra_couchdb_data
podman volume create obsidian-infra_mcp_data
make check pull secrets install
systemctl --user start couchdb
```

DB `obsidian` と、その DB だけに入れるユーザー `livesync` を作る。

```sh
set -a; . ./.env; set +a
podman exec -i -e LIVESYNC_PASSWORD couchdb sh -eu <<'SH'
put() { curl -fsS -u "$COUCHDB_USER:$COUCHDB_PASSWORD" -H 'Content-Type: application/json' -X PUT "http://127.0.0.1:5984/$1" ${2:+-d "$2"}; }
put obsidian
put _users/org.couchdb.user:livesync "{\"name\":\"livesync\",\"type\":\"user\",\"roles\":[],\"password\":\"$LIVESYNC_PASSWORD\"}"
put obsidian/_security '{"members":{"names":["livesync"],"roles":[]},"admins":{"names":[],"roles":[]}}'
SH
```

### 4. Tunnel をつなぐ

cloudflared.yml は、同期用にルートと obsidian DB だけを転送する。MCP は OAuth のため全パスを転送する。両ホストともキャッシュをバイパスし、対話式チャレンジを挟まない。

```sh
systemctl --user start mcp cloudflared
cloudflared tunnel route dns obsidian-kotek7 obsidian-sync.kotek7.com
cloudflared tunnel route dns obsidian-kotek7 obsidian-mcp.kotek7.com
```

「Compose からの切り替え」にある curl で確かめる。`/_utils/` で管理画面が見える場合は、cloudflared を止めてルートを見直す。

### 5. LiveSync を接続する

1. 最初の端末の Vault をバックアップする。[Self-hosted LiveSync](https://github.com/vrtmrz/obsidian-livesync/blob/main/docs/settings.md) の CouchDB 設定で URI に `https://obsidian-sync.kotek7.com`、DB に `obsidian`、ユーザーに `livesync`、パスワードに `LIVESYNC_PASSWORD` の値を使う。
2. E2EE に `LIVESYNC_PASSPHRASE` を使い、パス難読化を有効にする。Set an ID key → Import an ID recovery code で `LIVESYNC_RECOVERY_CODE` をプレフィックスごと入力する。大文字小文字の区別はオフにする。
3. 新規 DB への初回同期はローカル Vault から行う。管理 API を使う自動修正は実行しない。他端末では Setup URI で設定を取り込み、リモートから取得する。Setup URI は秘密情報として扱う。
4. 日本語名のテストノートを作り、端末間で同期されることを確認する。

### 6. MCP に接続する

ChatGPT のカスタム MCP に `https://obsidian-mcp.kotek7.com/mcp` を OAuth で登録する。Codex では次を実行する。

```sh
codex mcp add obsidian --url https://obsidian-mcp.kotek7.com/mcp
codex mcp login obsidian
```

認証画面のドメインを確認し、`MCP_AUTH_TOKEN` の値を入力する。テストノートの検索と本文の取得を確かめる。

quadlet/mcp.container は `READ_ONLY=false` で、Vault 全体の編集、削除、移動を許可している。読むだけにするなら `true` にする。範囲を絞るなら `Environment=WRITE_FOLDERS=Inbox:create+update` を追加する。変更後は daemon-reload と mcp の再起動を行い、クライアントのツール一覧を更新する。

## Obsidian の復旧

- 同期した削除は他の端末にも反映される。書き込みを許可する前に Vault のコピーを同期対象外に保管し、別フォルダーで開けることを確認する。
- DB を失った場合は他の端末の同期を止め、バックアップから新しい Vault を作り、「新しく構築する場合」の 3〜5 で空の DB に再構築する。リカバリーコードを新しくして `make secrets` と mcp の再起動を行い、各端末を再接続する。
