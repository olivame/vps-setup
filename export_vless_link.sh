
#!/usr/bin/env bash

set -euo pipefail



CONFIG="/usr/local/etc/xray/config.json"



if [[ ! -f "$CONFIG" ]]; then

  echo "Xray config not found at $CONFIG"

  exit 1

fi



DOMAIN="${DOMAIN:-}"

if [[ -z "$DOMAIN" ]]; then

  read -r -p "Domain (e.g. kraws.olivame.xyz): " DOMAIN

fi



TLS_PORT="${TLS_PORT:-443}"



UUID="$(jq -r '.inbounds[0].settings.clients[0].id' "$CONFIG")"

WS_PATH="$(jq -r '.inbounds[0].streamSettings.wsSettings.path' "$CONFIG")"

[[ "$WS_PATH" == "null" || -z "$WS_PATH" ]] && WS_PATH="/vless"



NODE_ALIAS="${NODE_ALIAS:-$(echo "$DOMAIN" | cut -d. -f1)-vless}"



ENC_PATH="$(printf '%s' "$WS_PATH" | sed 's/\//%2F/g')"



LINK="vless://${UUID}@${DOMAIN}:${TLS_PORT}?encryption=none&security=tls&type=ws&host=${DOMAIN}&path=${ENC_PATH}#${NODE_ALIAS}"



echo

echo "Current node link:"

echo "$LINK"

echo



