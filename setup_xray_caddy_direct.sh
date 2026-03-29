#!/usr/bin/env bash
set -euo pipefail

if [[ $EUID -eq 0 ]]; then
  echo "Please run this script as a sudo-capable normal user, not root."
  exit 1
fi

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || { echo "Missing required command: $1"; exit 1; }
}

need_cmd sudo
need_cmd curl
need_cmd systemctl
need_cmd awk
need_cmd sed
need_cmd grep
need_cmd ss
need_cmd cut

DOMAIN="${DOMAIN:-}"
UUID="${UUID:-}"
WS_PATH="${WS_PATH:-}"
XRAY_PORT="${XRAY_PORT:-}"
EMAIL="${EMAIL:-}"
INSTALL_UFW="${INSTALL_UFW:-}"
ENABLE_BBR="${ENABLE_BBR:-}"
NODE_ALIAS="${NODE_ALIAS:-}"
FORCE_REPLACE_XRAY="${FORCE_REPLACE_XRAY:-no}"
FORCE_REPLACE_CADDY_SITE="${FORCE_REPLACE_CADDY_SITE:-no}"

XRAY_CONFIG="/usr/local/etc/xray/config.json"
CADDY_MAIN="/etc/caddy/Caddyfile"
CADDY_CONF_DIR="/etc/caddy/conf.d"

timestamp() {
  date +"%Y%m%d-%H%M%S"
}

backup_file() {
  local file="$1"
  if [[ -f "$file" ]]; then
    local ts
    ts="$(timestamp)"
    sudo cp "$file" "${file}.bak.${ts}"
    echo "==> Backup created: ${file}.bak.${ts}"
  fi
}

prompt_default() {
  local var_name="$1"
  local prompt_text="$2"
  local default_value="$3"
  if [[ -z "${!var_name}" ]]; then
    read -r -p "$prompt_text [$default_value]: " input
    if [[ -n "$input" ]]; then
      printf -v "$var_name" '%s' "$input"
    else
      printf -v "$var_name" '%s' "$default_value"
    fi
  fi
}

prompt_optional() {
  local var_name="$1"
  local prompt_text="$2"
  if [[ -z "${!var_name}" ]]; then
    read -r -p "$prompt_text: " input
    printf -v "$var_name" '%s' "$input"
  fi
}

prompt_yes_no() {
  local var_name="$1"
  local prompt_text="$2"
  local default_value="$3"
  if [[ -z "${!var_name}" ]]; then
    while true; do
      read -r -p "$prompt_text [$default_value]: " input
      input="${input:-$default_value}"
      case "$input" in
        yes|no)
          printf -v "$var_name" '%s' "$input"
          break
          ;;
        *)
          echo "Please enter yes or no."
          ;;
      esac
    done
  fi
}

confirm_action() {
  local msg="$1"
  local ans
  while true; do
    read -r -p "$msg [yes/no]: " ans
    case "$ans" in
      yes) return 0 ;;
      no) return 1 ;;
      *) echo "Please enter yes or no." ;;
    esac
  done
}

port_in_use() {
  local port="$1"
  ss -lnt | awk '{print $4}' | grep -qE "(^|:)$port$"
}

ensure_caddy_import() {
  sudo mkdir -p "$CADDY_CONF_DIR"

  if [[ ! -f "$CADDY_MAIN" ]]; then
    echo "==> Creating main Caddyfile"
    sudo tee "$CADDY_MAIN" >/dev/null <<CADDY
{
}
import /etc/caddy/conf.d/*.conf
CADDY
    return
  fi

  if ! sudo grep -qF 'import /etc/caddy/conf.d/*.conf' "$CADDY_MAIN"; then
    echo "==> Existing main Caddyfile detected"
    backup_file "$CADDY_MAIN"
    echo "==> Appending conf.d import to main Caddyfile"
    printf '\nimport /etc/caddy/conf.d/*.conf\n' | sudo tee -a "$CADDY_MAIN" >/dev/null
  fi
}

detect_existing_xray_config() {
  [[ -f "$XRAY_CONFIG" && -s "$XRAY_CONFIG" ]]
}

detect_xray_uuid_conflict() {
  local uuid="$1"
  [[ -f "$XRAY_CONFIG" ]] && sudo grep -q "\"id\": *\"$uuid\"" "$XRAY_CONFIG"
}

detect_xray_path_conflict() {
  local path="$1"
  [[ -f "$XRAY_CONFIG" ]] && sudo grep -q "\"path\": *\"$path\"" "$XRAY_CONFIG"
}

detect_caddy_domain_conflict() {
  local domain="$1"
  if [[ -d "$CADDY_CONF_DIR" ]]; then
    sudo grep -Rqs "$domain" "$CADDY_CONF_DIR" && return 0
  fi
  [[ -f "$CADDY_MAIN" ]] && sudo grep -q "$domain" "$CADDY_MAIN"
}

prompt_optional DOMAIN "Domain (e.g. jpaws.example.com)"
if [[ -z "$DOMAIN" ]]; then
  echo "DOMAIN is required."
  exit 1
fi

if [[ -z "$UUID" ]]; then
  if command -v uuidgen >/dev/null 2>&1; then
    GENERATED_UUID="$(uuidgen)"
  else
    GENERATED_UUID=""
  fi

  if [[ -n "$GENERATED_UUID" ]]; then
    read -r -p "UUID (press Enter to auto-generate: $GENERATED_UUID): " input_uuid
    UUID="${input_uuid:-$GENERATED_UUID}"
  else
    prompt_optional UUID "UUID (leave empty to generate later)"
  fi
fi

prompt_default WS_PATH "WebSocket path" "/vless"
prompt_default XRAY_PORT "Xray local listen port" "18888"
prompt_optional EMAIL "Email for Caddy TLS notifications (optional)"
prompt_optional NODE_ALIAS "Node alias (optional, default: prefix-vless)"
prompt_yes_no INSTALL_UFW "Configure UFW and allow OpenSSH/80/443" "no"
prompt_yes_no ENABLE_BBR "Enable BBR congestion control" "no"

if [[ "$WS_PATH" != /* ]]; then
  echo "WS_PATH must start with /. Example: /vless"
  exit 1
fi

if ! [[ "$XRAY_PORT" =~ ^[0-9]+$ ]] || (( XRAY_PORT < 1 || XRAY_PORT > 65535 )); then
  echo "XRAY_PORT must be a valid port number (1-65535)."
  exit 1
fi

echo "==> Updating apt packages"
sudo apt update
sudo apt install -y curl gnupg debian-keyring debian-archive-keyring apt-transport-https uuid-runtime ca-certificates

if [[ -z "$UUID" ]]; then
  UUID="$(uuidgen)"
  echo "==> Auto-generated UUID: $UUID"
fi

if [[ -z "$NODE_ALIAS" ]]; then
  NODE_ALIAS="$(echo "$DOMAIN" | cut -d. -f1)-vless"
fi

echo "==> Pre-flight checks"

if port_in_use "$XRAY_PORT"; then
  echo "Port ${XRAY_PORT} is already in use."
  exit 1
fi

if detect_existing_xray_config; then
  echo "==> Existing Xray config detected at ${XRAY_CONFIG}"

  if detect_xray_uuid_conflict "$UUID"; then
    echo "Conflict: UUID already exists in current Xray config."
    exit 1
  fi

  if detect_xray_path_conflict "$WS_PATH"; then
    echo "Conflict: WS path ${WS_PATH} already exists in current Xray config."
    exit 1
  fi

  if [[ "$FORCE_REPLACE_XRAY" != "yes" ]]; then
    echo "Refusing to overwrite existing Xray config by default."
    echo "If you really want to replace it, rerun with FORCE_REPLACE_XRAY=yes"
    exit 1
  fi
fi

if detect_caddy_domain_conflict "$DOMAIN"; then
  echo "==> Existing Caddy domain config detected for ${DOMAIN}"
  if [[ "$FORCE_REPLACE_CADDY_SITE" != "yes" ]]; then
    echo "Refusing to overwrite existing Caddy site by default."
    echo "If you really want to replace it, rerun with FORCE_REPLACE_CADDY_SITE=yes"
    exit 1
  fi
fi

if ! command -v xray >/dev/null 2>&1; then
  echo "==> Installing Xray"
  cd /tmp
  curl -Ls https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh -o install-release.sh
  sudo bash install-release.sh
else
  echo "==> Xray already installed, skipping install"
fi

if detect_existing_xray_config; then
  backup_file "$XRAY_CONFIG"
fi

echo "==> Writing Xray config"
sudo mkdir -p /usr/local/etc/xray
sudo tee "$XRAY_CONFIG" >/dev/null <<JSON
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "tag": "vless-ws-${NODE_ALIAS}",
      "port": ${XRAY_PORT},
      "listen": "127.0.0.1",
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${UUID}",
            "email": "${NODE_ALIAS}",
            "flow": ""
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "ws",
        "wsSettings": {
          "path": "${WS_PATH}"
        }
      }
    }
  ],
  "outbounds": [
    {
      "protocol": "freedom",
      "tag": "direct"
    }
  ],
  "routing": {
    "domainStrategy": "AsIs"
  }
}
JSON

sudo systemctl daemon-reload
sudo systemctl enable xray
sudo systemctl restart xray
sudo systemctl --no-pager --full status xray | sed -n '1,12p'

echo "==> Installing Caddy"
if ! command -v caddy >/dev/null 2>&1; then
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | sudo gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
  curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' | sudo tee /etc/apt/sources.list.d/caddy-stable.list >/dev/null
  sudo apt update
  sudo apt install -y caddy
else
  echo "==> Caddy already installed, skipping install"
fi

ensure_caddy_import

CADDY_SITE_FILE="${CADDY_CONF_DIR}/${DOMAIN}.conf"
if [[ -f "$CADDY_SITE_FILE" ]]; then
  backup_file "$CADDY_SITE_FILE"
fi

echo "==> Writing Caddy site file: ${CADDY_SITE_FILE}"
if [[ -n "$EMAIL" ]]; then
  sudo tee "$CADDY_SITE_FILE" >/dev/null <<CADDY
${DOMAIN} {
    tls ${EMAIL}

    @vless_ws {
        path ${WS_PATH}
        header Connection *Upgrade*
        header Upgrade websocket
    }

    reverse_proxy @vless_ws http://127.0.0.1:${XRAY_PORT}
}
CADDY
else
  sudo tee "$CADDY_SITE_FILE" >/dev/null <<CADDY
${DOMAIN} {
    @vless_ws {
        path ${WS_PATH}
        header Connection *Upgrade*
        header Upgrade websocket
    }

    reverse_proxy @vless_ws http://127.0.0.1:${XRAY_PORT}
}
CADDY
fi

sudo caddy validate --config "$CADDY_MAIN"
sudo systemctl enable caddy
sudo systemctl restart caddy
sudo systemctl --no-pager --full status caddy | sed -n '1,12p'

if [[ "$INSTALL_UFW" == "yes" ]]; then
  echo "==> Configuring UFW for OpenSSH, 80/tcp, 443/tcp"
  sudo apt install -y ufw
  sudo ufw allow OpenSSH
  sudo ufw allow 80/tcp
  sudo ufw allow 443/tcp
  sudo ufw --force enable
  sudo ufw status verbose
fi

if [[ "$ENABLE_BBR" == "yes" ]]; then
  echo "==> Enabling BBR"
  sudo tee /etc/sysctl.d/99-bbr.conf >/dev/null <<SYSCTL
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
SYSCTL
  sudo sysctl --system >/dev/null
  sysctl net.ipv4.tcp_congestion_control | sed -n '1p'
fi

ENCODED_PATH="${WS_PATH//\//%2F}"

cat <<INFO

Setup complete.

Selected values:
- Domain: ${DOMAIN}
- UUID: ${UUID}
- Alias: ${NODE_ALIAS}
- WS Path: ${WS_PATH}
- Xray Port: ${XRAY_PORT}
- UFW: ${INSTALL_UFW}
- BBR: ${ENABLE_BBR}

Safety behavior:
- Existing Xray config is NOT replaced unless FORCE_REPLACE_XRAY=yes
- Existing Caddy site for same domain is NOT replaced unless FORCE_REPLACE_CADDY_SITE=yes
- Existing files are backed up before overwrite
- Caddy site config is written to: ${CADDY_SITE_FILE}

Before using the node, confirm:
1. DNS A/AAAA for ${DOMAIN} points to this server.
2. Cloudflare proxy is OFF (DNS only) if you want direct origin access.
3. Security group / firewall allows TCP 80 and 443.

Client parameters:
- Address: ${DOMAIN}
- Port: 443
- UUID: ${UUID}
- Network: ws
- TLS: enabled
- Host/SNI: ${DOMAIN}
- Path: ${WS_PATH}
- Alias: ${NODE_ALIAS}

Share link:
vless://${UUID}@${DOMAIN}:443?encryption=none&security=tls&type=ws&host=${DOMAIN}&path=${ENCODED_PATH}#${NODE_ALIAS}

Useful checks:
- sudo journalctl -u xray -n 50 --no-pager
- sudo journalctl -u caddy -n 50 --no-pager
- sudo ss -lntp | grep -E ':80|:443|:${XRAY_PORT}'
- sudo ls -l /etc/caddy/conf.d
- sudo cat ${CADDY_SITE_FILE}

INFO
