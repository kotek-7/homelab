# homelab

Surface Laptop Go 2（Omarchy）で動かす自宅サーバーの定義。rootless Podman のコンテナを Quadlet で systemd のユニットとして動かし、外からの入口は Cloudflare Tunnel にまとめる。

| サービス | 役割 | 入口 |
| --- | --- | --- |
| couchdb | Obsidian LiveSync の同期先 | obsidian-sync.kotek7.com（Access なし、CouchDB の認証） |
| mcp | [obsidian-sync-mcp](https://github.com/es617/obsidian-sync-mcp)。Codex と ChatGPT が使う | obsidian-mcp.kotek7.com（Access なし、OAuth） |
| beszel-hub、beszel-agent | ホストとコンテナの監視 | beszel.kotek7.com（Access） |
| cloudflared | Tunnel の接続 | ― |
| ホストの sshd（22）、Orca（6768） | ― | WARP → Tunnel → 10.67.68.1 |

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

## SSH と Orca を WARP でつなぐ

WARP を入れた端末から、Tunnel を通ってホストの固定 IP `10.67.68.1` に届くようにする。

```
ThinkPad（WARP）→ Cloudflare → cloudflared コンテナ → 10.67.68.1（ホストの homelab0）→ sshd :22、Orca :6768
```

- **固定 IP を使う理由**: ホスト名ルーティングは端末の DNS を WARP に任せる必要がある。IP で指定すれば、Linux では DNS に触らない Traffic only mode で済む。
- **ホストに専用の IP を持たせる理由**: LAN の IP は DHCP で変わるうえ、rootless コンテナからは自分自身を指すので届かない。ダミーのインターフェースの IP なら、cloudflared を `Network=host` にしなくても届く。
- **この IP を選んだ理由**: Podman と LAN のどちらとも重ならない。

### 1. ホストの準備（サーバー、sudo が必要）

固定 IP を作る。再起動後も残る。

```sh
sudo nmcli connection add type dummy con-name homelab0 ifname homelab0 \
  ipv4.method manual ipv4.addresses 10.67.68.1/32 ipv6.method disabled
ip -br addr show homelab0
```

ThinkPad の公開鍵を登録する。ThinkPad で `cat ~/.ssh/id_ed25519.pub`（なければ先に `ssh-keygen -t ed25519`）を実行し、出力を貼り付ける。この手順に sudo は要らない。

```sh
install -d -m 700 ~/.ssh
echo 'ssh-ed25519 ...' >> ~/.ssh/authorized_keys
chmod 600 ~/.ssh/authorized_keys
```

sshd を公開鍵だけで有効にする。

```sh
sudo tee /etc/ssh/sshd_config.d/10-homelab.conf <<'CONF'
PasswordAuthentication no
PermitRootLogin no
AllowUsers kotek
CONF
sudo ssh-keygen -A
sudo sshd -t && sudo systemctl enable --now sshd
```

LAN から直接届かないことを確かめる。Default の incoming が deny で、22 と 6768 を許可する行がなければよい。WARP からの通信はホストの内側から来るため、ufw の許可は要らない。

```sh
sudo ufw status verbose
```

コンテナから届くことを確かめる。

```sh
podman exec couchdb curl -s -o /dev/null -w '%{http_code}\n' http://10.67.68.1:6768/   # 200
podman exec couchdb bash -c 'head -1 </dev/tcp/10.67.68.1/22'                              # SSH-2.0-...
```

### 2. 経路を登録する（サーバー、Cloudflare を変更する）

```sh
cloudflared tunnel route ip add 10.67.68.1/32 obsidian-kotek7
cloudflared tunnel route ip show
```

cloudflared.yml の変更と再起動は要らない。

### 3. Zero Trust を設定する（Cloudflare の画面）

1. **登録できる人を自分に限る**: Zero Trust → Team & Resources → Devices → Device profiles → Management → Device enrollment permissions → Manage で、Include が Emails で自分のメールアドレスだけのポリシーを置く。登録した端末は 10.67.68.1 の全ポートに届くので、ここが入口の制限になる。
2. **プロキシを有効にする**: Zero Trust → Traffic controls → Traffic settings → Proxy and inspection で Allow Secure Web Gateway to proxy traffic をオンにし、TCP を選ぶ。
3. **ThinkPad 用のプロファイルを作る**: Zero Trust → Team & Resources → Devices → Device profiles → General profiles → Create new profile。名前は `thinkpad`、条件は Operating system が Linux、Service mode は Traffic only mode にして保存する。
4. **通す宛先を絞る**: 保存したプロファイルの Configure → Split Tunnels を Include IPs and domains に切り替え、Manage で次の 3 つだけを登録する。ほかの通信は WARP を通らない。
   - `10.67.68.1/32`（このサーバー）
   - `104.19.194.29/32` と `104.19.195.29/32`（チームの認証ページ。Traffic only mode ではドメインで指定できない）
5. **Pixel 用のプロファイルを作る**: 名前は `pixel`、条件は Operating system が Android、Service mode は Traffic and DNS mode（Android は Traffic only に対応していない）。Split Tunnels の Include には、上の 3 つに `kotek7.cloudflareaccess.com` を加える。

端末への反映には最大 10 分かかる。

### 4. ThinkPad をつなぐ（ThinkPad、sudo が必要）

```sh
curl -fsSL https://pkg.cloudflareclient.com/pubkey.gpg | sudo gpg --yes --dearmor --output /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg
echo "deb [signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://pkg.cloudflareclient.com/ $(lsb_release -cs) main" | sudo tee /etc/apt/sources.list.d/cloudflare-client.list
sudo apt-get update && sudo apt-get install cloudflare-warp
```

`<チーム名>` は kotek7。ブラウザーが開くので認証する。

```sh
warp-cli registration new <チーム名>
warp-cli settings    # TunnelOnly、Include、3 つの宛先になっているか
warp-cli connect
```

つながることを確かめる。

```sh
ip route get 10.67.68.1          # CloudflareWARP を通る
ssh kotek@10.67.68.1
curl -s -o /dev/null -w '%{http_code}\n' http://10.67.68.1:6768/   # 200
```

うまくいかないときは `warp-cli disconnect` で元に戻る。

Orca は、サーバーで発行したリンクを ThinkPad の Settings → Remote Orca Servers → Add Server に登録する。

```sh
orca pair --address 10.67.68.1
```

### 5. Pixel をつなぐ

Cloudflare One Agent を入れ、チーム名でログインして接続する。Orca は、サーバーで発行した QR コードを読み取る。

```sh
orca pair --mobile --address 10.67.68.1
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
