SHELL := /bin/bash
.SHELLFLAGS := -euo pipefail -c

ENV_FILE  := $(CURDIR)/.env
UNIT_LINK := $(HOME)/.config/containers/systemd/homelab
GENERATOR := /usr/lib/systemd/system-generators/podman-system-generator
COMPOSE   := DOCKER_HOST=unix://$(XDG_RUNTIME_DIR)/podman/podman.sock docker compose -f $(CURDIR)/compose.yaml --env-file $(ENV_FILE)
OBSIDIAN  := couchdb.service mcp.service cloudflared.service
BESZEL    := beszel-hub.service beszel-agent.service

.PHONY: help check pull secrets install uninstall cutover rollback beszel status

help:
	@echo 'check     ユニットの生成と ingress を検証する'
	@echo 'pull      イメージを取得する'
	@echo 'secrets   .env の値を podman secret に登録する（再実行で上書き）'
	@echo 'install   ユニットを配置する（起動はしない）'
	@echo 'uninstall ユニットの配置をやめる'
	@echo 'cutover   Compose から Quadlet に切り替える'
	@echo 'rollback  Quadlet から Compose に戻す'
	@echo 'beszel    Beszel を起動し、hub の鍵を agent に渡す'
	@echo 'status    ユニットとコンテナの状態を表示する'

check:
	@QUADLET_UNIT_DIRS=$(CURDIR)/quadlet $(GENERATOR) --dryrun --user >/dev/null
	@cloudflared tunnel --config $(CURDIR)/cloudflared.yml ingress validate

pull:
	@sed -n 's/^Image=//p' quadlet/*.container | xargs -n1 podman pull -q

# podman の env-file は引用符を外さないため、シェルに読ませてから 1 件ずつ登録する。
secrets:
	@set -a; . $(ENV_FILE); set +a; \
	for name in COUCHDB_ADMIN_PASSWORD LIVESYNC_PASSWORD LIVESYNC_PASSPHRASE \
	    LIVESYNC_RECOVERY_CODE MCP_AUTH_TOKEN TUNNEL_CRED_CONTENTS; do \
	  : "$${!name:?が .env にありません}"; \
	  podman secret create --replace --env "$${name,,}" "$$name" >/dev/null; \
	  echo "登録: $${name,,}"; \
	done

# 同じデータを 2 つの CouchDB が開くと壊れるため、Compose のコンテナが残っていれば配置しない。
install:
	@if [ -n "$$(podman ps -aq --filter label=com.docker.compose.project=obsidian-infra)" ]; then \
	  echo 'Compose のコンテナが残っています。make cutover を使ってください。' >&2; exit 1; fi
	@mkdir -p $(dir $(UNIT_LINK))
	@ln -sfn $(CURDIR)/quadlet $(UNIT_LINK)
	@systemctl --user daemon-reload

uninstall:
	@systemctl --user stop $(OBSIDIAN) $(BESZEL) 2>/dev/null || true
	@rm -f $(UNIT_LINK)
	@systemctl --user daemon-reload

cutover: check pull secrets
	@podman volume exists obsidian-infra_couchdb_data
	@podman volume exists obsidian-infra_mcp_data
	$(COMPOSE) down
	@$(MAKE) --no-print-directory install
	systemctl --user start $(OBSIDIAN)
	@$(MAKE) --no-print-directory status

rollback: uninstall
	@! podman container exists couchdb
	$(COMPOSE) up -d --wait

# hub は初回起動時に鍵を作る。その公開鍵を agent に渡す。
beszel:
	systemctl --user start beszel-hub.service
	@key="$$(podman volume inspect --format '{{.Mountpoint}}' beszel-data)/id_ed25519"; \
	for _ in {1..30}; do [ -s "$$key" ] && break; sleep 1; done; \
	ssh-keygen -y -f "$$key" | podman secret create --replace beszel_hub_public_key - >/dev/null
	systemctl --user restart beszel-agent.service

status:
	@systemctl --user --no-pager list-units $(OBSIDIAN) $(BESZEL)
	@podman ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
