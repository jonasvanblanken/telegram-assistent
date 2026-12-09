#!/bin/bash
# WhatsApp-Erweiterung auf dem eigenen Server der Person (box/selbst.sh), als root.
#
# Die Person schickt ihrem Assistenten /whatsapp. Der Dienst schreibt dann einen Auftrag nach
#   /home/a-ich/.local/state/assistent/whatsapp-auftrag     (Inhalt: an, aus)
# und assistent-whatsapp.path startet dieses Skript. Es liest den Auftrag mit den Rechten der Person, löscht ihn und
# meldet den Stand in /var/lib/pearl-kit/whatsapp/stand (eine Zeile, lesbar für alle auf dem Server):
#   baut           Bridge und Connector werden eingerichtet (beim ersten Mal 10 bis 15 Minuten)
#   bereit         läuft, wartet darauf, dass das Handy den QR-Code scannt
#   verknuepft     gescannt, die Kontakte kommen an
#   fertig         Bridge neu gestartet, Chats haben Namen, der Assistent kann loslegen
#   aus            entfernt
#   fehler: …      ist schiefgegangen, der Satz geht so an die Person
#
#   bash /opt/pearl-kit/box/whatsapp.sh auftrag      was der Dienst bestellt hat (systemd)
#   bash /opt/pearl-kit/box/whatsapp.sh an           von Hand einrichten
#   bash /opt/pearl-kit/box/whatsapp.sh aus          von Hand entfernen
#
# Bridge: adelaidasofia/whatsapp-mcp (MIT), Tag v0.4.1 mit den Patches aus whatsapp/patches/, als verknüpftes Gerät,
# nur lesend. whatsmeow (das Protokoll) hebt das Skript auf WHATSMEOW_VERSION an, denn der Tag pinnt einen Stand vom
# 21.08.2026 und WhatsApp ändert sein Protokoll laufend. Neuer Pin oder neue Patches: patch_stand ändert sich, der
# Assistent bestellt nach dem Update von selbst einen Auftrag „an“, und die Bridge wird neu gebaut (die Kopplung bleibt).
# Bridge (8080) und Connector (8081) hören nur auf 127.0.0.1, kein nginx, keine Subdomain. Belegt beim ersten Einrichten
# schon ein anderes Programm einen der Ports, nimmt das Skript den nächsten freien, schreibt ihn in die env-Dateien und
# meldet beide in /var/lib/pearl-kit/whatsapp/ports (lesbar für alle), dort liest der Assistent nach. Die
# Nachrichtendatenbank ist mit SQLCipher verschlüsselt. Transkription bleibt aus.
# Nur für den eigenen Server einer Person: Auf einer Box mit mehreren Personen könnte jeder Linux-User die Bridge
# auf 127.0.0.1 lesen.
set -Eeuo pipefail
[ "$(id -u)" = 0 ] || { echo "Bitte als root ausführen" >&2; exit 1; }
# assistent-whatsapp.service startet ohne HOME. Die Tests der Bridge lesen es (LoadConfig ruft os.UserHomeDir), ohne
# HOME scheitert jede Einrichtung über den Assistenten bei „Bridge bauen“.
export HOME=${HOME:-/root}

KIT=${KIT:-/opt/pearl-kit}
BRIDGE_VERSION=${BRIDGE_VERSION:-v0.4.1}
BRIDGE_COMMIT=ba8e12332915565d80e90c838473361533c0f6c0   # v0.4.1; ein Tag lässt sich verschieben, ein Commit nicht
GO_VERSION=1.27.0   # fest, die Prüfsummen unten gehören zu genau dieser Version
# Prüfsummen von go.dev/dl und den Releases von astral-sh/uv, nachgerechnet am 25.11.2026. Neue Version: neue Summen.
GO_SHA256_amd64=675c26c449cbb18fc24b74650de1eabbae6e16f64326fd85a283fb3b58280685   # go1.27.0.linux-amd64
GO_SHA256_arm64=51798d2c42d0e1c6ed7fd9f48728b4193abac9e8aad6dbac2fe96a81f5909bda   # go1.27.0.linux-arm64
UV_VERSION=0.13.7
UV_SHA256_x86_64=c5221ff41b7892bfc223543883600125f6a47fe845093e0f5bdff4f359196d83
UV_SHA256_aarch64=71279f8d3c67241e807b9d8db872d1bf541579fb9f08b7d1eb1682196d1e57dc
# Geprüft am 25.11.2026: baut mit den Patches, go test ./... grün (Go 1.27.0)
WHATSMEOW_VERSION=${WHATSMEOW_VERSION:-v0.0.0-20261124172153-494ae5d707ac}
REPO_URL=https://github.com/adelaidasofia/whatsapp-mcp.git
APP_USER=whatsapp
OPT_DIR=/opt/whatsapp-mcp
DATA_DIR=/var/lib/whatsapp-mcp
CONF_DIR=/etc/whatsapp-mcp
STAND_DIR=/var/lib/pearl-kit/whatsapp
STAND=$STAND_DIR/stand
PORTS=$STAND_DIR/ports

person() {   # der eine Assistent auf dem eigenen Server
  local u
  u=$(sed -n 's/^WACHE_SELBST=//p' /etc/pearl-kit/box.env 2>/dev/null | tr -d ' "')
  [[ "$u" =~ ^a-[a-z0-9-]+$ ]] && id -u "$u" >/dev/null 2>&1 || return 1
  echo "$u"
}

stand() {
  install -d -m 755 "$STAND_DIR"
  echo "$1" > "$STAND.tmp" && chmod 644 "$STAND.tmp" && mv "$STAND.tmp" "$STAND"
  echo "== $1"
}

SCHRITT="Start"
trap 'stand "fehler: Die Einrichtung ist bei „$SCHRITT“ stehen geblieben. Schick /whatsapp_neu, dann versuche ich es noch einmal."' ERR

env_wert() {   # env_wert bridge.env WHATSAPP_BRIDGE_PORT: Wert aus einer der env-Dateien, sonst leer
  sed -n "s/^$2=//p" "$CONF_DIR/$1" 2>/dev/null | head -1 || true
}

belegt() {   # hört schon etwas auf diesem Port?
  [ -n "$(ss -Hltn "sport = :$1" 2>/dev/null)" ]
}

freier_port() {   # freier_port <wunsch> [<außer>]: der Wunschport oder der nächste freie darüber, nie <außer>
  local p=$1
  while { belegt "$p" || [ "$p" = "${2:-}" ]; } && [ "$p" -lt 65000 ]; do p=$((p + 1)); done
  echo "$p"
}

auth_state() {   # ohne bridge.env ist die Bridge nicht eingerichtet: leer
  local port
  port=$(env_wert bridge.env WHATSAPP_BRIDGE_PORT)
  [ -n "$port" ] || return 0
  curl -fsS -m 5 "http://127.0.0.1:$port/api/status" 2>/dev/null | python3 -c 'import sys,json; print(json.load(sys.stdin).get("auth_state",""))' 2>/dev/null || true
}

patch_stand() {
  echo "$BRIDGE_VERSION-$WHATSMEOW_VERSION-$(cat "$KIT"/whatsapp/patches/* "$KIT"/whatsapp/server_http.py | sha256sum | cut -c1-12)"
}

bauen() {
  local arch tmp goenv
  arch=$(dpkg --print-architecture)
  [[ "$arch" =~ ^(amd64|arm64)$ ]] || { stand "fehler: Dieser Server hat eine Bauart, auf der die WhatsApp-Verbindung nicht läuft ($arch)."; exit 1; }

  SCHRITT="Speicher"
  if [ "$(awk '/MemTotal/ {print $2}' /proc/meminfo)" -lt 6000000 ] && ! swapon --show | grep -q .; then
    fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap -q /swapfile && swapon /swapfile
    grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  fi

  SCHRITT="Programme"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq curl git ca-certificates jq build-essential qrencode iproute2 >/dev/null

  SCHRITT="Ordner"
  id -u "$APP_USER" >/dev/null 2>&1 || useradd --system --home-dir "$DATA_DIR" --shell /usr/sbin/nologin "$APP_USER"
  mkdir -p "$OPT_DIR/bin" "$OPT_DIR/app" "$DATA_DIR/store" "$DATA_DIR/media" "$DATA_DIR/uv-cache" "$CONF_DIR"
  chown -R "$APP_USER:$APP_USER" "$DATA_DIR"
  chmod 700 "$DATA_DIR" "$CONF_DIR"

  if [ "$(cat "$OPT_DIR/stand" 2>/dev/null)" = "$(patch_stand)" ] \
      && [ -x "$OPT_DIR/bin/whatsapp-bridge" ] && [ -x "$OPT_DIR/app/whatsapp-mcp-server/.venv/bin/python" ]; then
    echo "   Bridge $(patch_stand) ist schon gebaut"
  else
    SCHRITT="Quellcode"
    if [ -d "$OPT_DIR/app/.git" ]; then
      git -C "$OPT_DIR/app" fetch --tags --quiet
      git -C "$OPT_DIR/app" checkout --quiet --force "$BRIDGE_COMMIT"
      git -C "$OPT_DIR/app" clean -qfd whatsapp-bridge
    else
      git clone --quiet "$REPO_URL" "$OPT_DIR/app"
      git -C "$OPT_DIR/app" checkout --quiet "$BRIDGE_COMMIT"
    fi
    [ "$(git -C "$OPT_DIR/app" rev-parse HEAD)" = "$BRIDGE_COMMIT" ] || { echo "Bridge nicht auf $BRIDGE_COMMIT" >&2; exit 1; }

    SCHRITT="Bridge bauen"
    tmp=$(mktemp -d)
    if [ "$(/opt/go/bin/go version 2>/dev/null | awk '{print $3}')" != "go$GO_VERSION" ]; then
      rm -rf /opt/go
      curl -fsSL "https://go.dev/dl/go$GO_VERSION.linux-$arch.tar.gz" -o "$tmp/go.tar.gz"
      sum=GO_SHA256_$arch
      [ -n "${!sum:-}" ] || { echo "Keine Prüfsumme für Go auf $arch" >&2; exit 1; }
      echo "${!sum}  $tmp/go.tar.gz" | sha256sum -c --quiet -
      tar -C /opt -xzf "$tmp/go.tar.gz"
    fi
    bash "$KIT/whatsapp/patches/apply.sh" "$OPT_DIR/app"
    goenv=(GOROOT=/opt/go GOPATH="$tmp/gopath" GOCACHE="$tmp/gocache" GOFLAGS=-modcacherw)
    SCHRITT="WhatsApp-Bibliothek"
    ( cd "$OPT_DIR/app/whatsapp-bridge" && env "${goenv[@]}" /opt/go/bin/go get "go.mau.fi/whatsmeow@$WHATSMEOW_VERSION" >/dev/null \
      && env "${goenv[@]}" /opt/go/bin/go mod tidy >/dev/null )
    SCHRITT="Bridge bauen"
    ( cd "$OPT_DIR/app/whatsapp-bridge" && env "${goenv[@]}" /opt/go/bin/go test ./... >/dev/null )
    ( cd "$OPT_DIR/app/whatsapp-bridge" && env "${goenv[@]}" /opt/go/bin/go build -o "$tmp/whatsapp-bridge" . )
    install -m 0755 -o root -g root "$tmp/whatsapp-bridge" "$OPT_DIR/bin/whatsapp-bridge"

    SCHRITT="Connector"
    install -m 0644 "$KIT/whatsapp/server_http.py" "$OPT_DIR/app/whatsapp-mcp-server/server_http.py"
    if [ "$("$OPT_DIR/bin/uv" --version 2>/dev/null | awk '{print $2}')" != "$UV_VERSION" ]; then
      m=$(uname -m)
      sum=UV_SHA256_$m
      [ -n "${!sum:-}" ] || { echo "Keine Prüfsumme für uv auf $m" >&2; exit 1; }
      curl -fsSL "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/uv-$m-unknown-linux-gnu.tar.gz" -o "$tmp/uv.tar.gz"
      echo "${!sum}  $tmp/uv.tar.gz" | sha256sum -c --quiet -
      tar -C "$tmp" -xzf "$tmp/uv.tar.gz"
      install -m 0755 -o root -g root "$tmp/uv-$m-unknown-linux-gnu/uv" "$OPT_DIR/bin/uv"
    fi
    ( cd "$OPT_DIR/app/whatsapp-mcp-server" && UV_CACHE_DIR="$DATA_DIR/uv-cache" "$OPT_DIR/bin/uv" sync --quiet )
    chown -R "$APP_USER:$APP_USER" "$OPT_DIR/app/whatsapp-mcp-server/.venv" "$DATA_DIR/uv-cache"
    rm -rf "$tmp"
    patch_stand > "$OPT_DIR/stand"
  fi

  SCHRITT="Schlüssel"
  # Einmal erzeugt, nie neu: ein neuer DB-Schlüssel macht die Nachrichten unlesbar, ein neues Token trennt den Assistenten.
  # Die Ports wählt der erste Lauf, danach gelten die aus den env-Dateien, auch von Hand geänderte.
  local bp mp neu
  if [ ! -f "$CONF_DIR/bridge.env" ]; then
    bp=$(freier_port 8080)
    [ "$bp" = 8080 ] || echo "   Port 8080 ist belegt, die Bridge nimmt $bp"
    cat > "$CONF_DIR/bridge.env" <<ENV
WHATSAPP_BRIDGE_HOST=127.0.0.1
WHATSAPP_BRIDGE_PORT=$bp
WHATSAPP_DB_PATH=$DATA_DIR/store/messages.db
WHATSAPP_MEDIA_PATH=$DATA_DIR/media
WHATSAPP_BACKUP_PATH=$DATA_DIR/store/backups
WHATSAPP_ENCRYPT_DB=true
WHATSAPP_DB_KEY=$(openssl rand -hex 32)
WHATSAPP_VAULT_CRM_PATH=
WHATSAPP_WHISPER_BACKEND=off
WHATSAPP_WHISPER_API_KEY=
WHATSAPP_WHISPER_API_MODEL=whisper-1
WHATSAPP_WHISPER_LANGUAGE=auto
WHATSAPP_WHISPER_ONLY_CHATS=
WHATSAPP_WHISPER_BIN_PATH=
WHATSAPP_WHISPER_MODEL_PATH=
WHATSAPP_FFMPEG_BIN_PATH=
WHATSAPP_SCRUB_PROMPT_INJECTION=true
WHATSAPP_AUDIT_LOG=true
WHATSAPP_AUDIT_LOG_PATH=$DATA_DIR/audit.log
WHATSAPP_ALLOWED_ORIGINS=
WHATSAPP_AUTO_DOWNLOAD_MEDIA=false
ENV
  fi
  bp=$(env_wert bridge.env WHATSAPP_BRIDGE_PORT)
  if [ ! -f "$CONF_DIR/mcp.env" ]; then
    mp=$(freier_port 8081 "$bp")
    [ "$mp" = 8081 ] || echo "   Port 8081 ist belegt, der Connector nimmt $mp"
    cat > "$CONF_DIR/mcp.env" <<ENV
WHATSAPP_MCP_TOKEN=$(openssl rand -hex 32)
WHATSAPP_MCP_HTTP_HOST=127.0.0.1
WHATSAPP_MCP_HTTP_PORT=$mp
WHATSAPP_MCP_HTTP_PATH=/mcp/
WHATSAPP_MCP_PUBLIC_URL=
WHATSAPP_MCP_ALLOWED_HOSTS=
WHATSAPP_BRIDGE_HOST=127.0.0.1
WHATSAPP_BRIDGE_PORT=$bp
WHATSAPP_SCRUB_PROMPT_INJECTION=true
WHATSAPP_AUDIT_LOG=true
WHATSAPP_AUDIT_LOG_PATH=$DATA_DIR/audit-mcp.log
WHATSAPP_VAULT_CRM_PATH=
ENV
  fi
  chmod 600 "$CONF_DIR"/*.env; chown root:root "$CONF_DIR"/*.env
  # Ältere Einrichtung, deren Port ein anderes Programm hält (der Dienst steht, der Port ist trotzdem belegt): Bridge
  # oder Connector ziehen auf einen freien um. Die Kopplung liegt in $DATA_DIR und bleibt.
  mp=$(env_wert mcp.env WHATSAPP_MCP_HTTP_PORT)
  if ! systemctl is-active -q whatsapp-bridge.service && belegt "$bp"; then
    neu=$(freier_port "$bp" "$mp")
    echo "   Port $bp hält ein anderes Programm, die Bridge zieht auf $neu um"
    sed -i "s/^WHATSAPP_BRIDGE_PORT=.*/WHATSAPP_BRIDGE_PORT=$neu/" "$CONF_DIR/bridge.env" "$CONF_DIR/mcp.env"
    bp=$neu
  fi
  if ! systemctl is-active -q whatsapp-mcp.service && belegt "$mp"; then
    neu=$(freier_port "$mp" "$bp")
    echo "   Port $mp hält ein anderes Programm, der Connector zieht auf $neu um"
    sed -i "s/^WHATSAPP_MCP_HTTP_PORT=.*/WHATSAPP_MCP_HTTP_PORT=$neu/" "$CONF_DIR/mcp.env"
  fi
  # Das Token für den Assistenten liegt in einem Ordner, der root gehört; im Home der Person schreibt root nichts
  install -d -m 755 "$STAND_DIR"
  sed -n 's/^WHATSAPP_MCP_TOKEN=//p' "$CONF_DIR/mcp.env" > "$STAND_DIR/token.tmp"
  chown "$1:$1" "$STAND_DIR/token.tmp"; chmod 600 "$STAND_DIR/token.tmp"; mv "$STAND_DIR/token.tmp" "$STAND_DIR/token"
  mp=$(env_wert mcp.env WHATSAPP_MCP_HTTP_PORT)
  [[ "$bp" =~ ^[0-9]+$ && "$mp" =~ ^[0-9]+$ ]] || { echo "Ports in $CONF_DIR unlesbar: Bridge „$bp“, Connector „$mp“" >&2; exit 1; }
  printf 'bridge=%s\nmcp=%s\n' "$bp" "$mp" > "$PORTS.tmp" && chmod 644 "$PORTS.tmp" && mv "$PORTS.tmp" "$PORTS"

  SCHRITT="Dienste"
  install -m 0644 "$KIT/whatsapp/whatsapp-bridge.service" "$KIT/whatsapp/whatsapp-mcp.service" /etc/systemd/system/
  systemctl daemon-reload
  systemctl enable -q whatsapp-bridge.service whatsapp-mcp.service
  systemctl restart whatsapp-bridge.service whatsapp-mcp.service
}

warten() {   # bis das Handy gescannt hat, höchstens 30 Minuten, danach Bridge einmal neu starten (Kontaktnamen)
  local i
  SCHRITT="Warten auf den Dienst"
  for i in $(seq 1 60); do
    [ -n "$(auth_state)" ] && break
    sleep 5
  done
  [ -n "$(auth_state)" ] || { stand "fehler: Die WhatsApp-Verbindung auf dem Server startet nicht. Schick /whatsapp_neu."; exit 1; }
  if [ "$(auth_state)" = paired ]; then
    stand fertig
    return 0
  fi
  stand bereit
  for i in $(seq 1 360); do
    if [ "$(auth_state)" = paired ]; then
      stand verknuepft
      sleep 120
      systemctl restart whatsapp-bridge
      for i in $(seq 1 24); do [ "$(auth_state)" = paired ] && break; sleep 5; done
      stand fertig
      return 0
    fi
    sleep 5
  done
  echo "   30 Minuten ohne Scan, bleibe bereit"
}

entfernen() {
  SCHRITT="Entfernen"
  systemctl disable -q --now whatsapp-mcp.service whatsapp-bridge.service 2>/dev/null || true
  rm -f /etc/systemd/system/whatsapp-mcp.service /etc/systemd/system/whatsapp-bridge.service
  systemctl daemon-reload
  rm -rf "$DATA_DIR" "$CONF_DIR" "$OPT_DIR" "$STAND_DIR/token" "$PORTS"
  if id -u "$APP_USER" >/dev/null 2>&1; then userdel "$APP_USER" 2>/dev/null || true; fi
  stand aus
}

U=$(person) || { echo "Kein eigener Server einer Person (WACHE_SELBST in /etc/pearl-kit/box.env fehlt)" >&2; exit 1; }
WAS=${1:-}
if [ "$WAS" = auftrag ]; then
  DATEI=$(getent passwd "$U" | cut -d: -f6)/.local/state/assistent/whatsapp-auftrag
  WAS=$(runuser -u "$U" -- cat "$DATEI" 2>/dev/null | head -c 20 | tr -dc 'a-z' || true)
  runuser -u "$U" -- rm -f "$DATEI"
fi
case "$WAS" in
  an) [ "$(auth_state)" = paired ] || stand baut; bauen "$U"; warten ;;
  aus) entfernen ;;
  *) echo "Aufruf: whatsapp.sh an|aus|auftrag (Auftrag war: „$WAS“)" >&2; exit 2 ;;
esac
