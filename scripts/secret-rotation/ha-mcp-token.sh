# shellcheck shell=bash
# shellcheck disable=SC2154 # $src, $OLD, $NEW come from scripts/rotate-secret
# Recipe for scripts/rotate-secret: doc1's Home Assistant control token
# (HA_TOKEN in proxmox-vm/homeassistant-mcp.env), a long-lived token of an HA
# admin user. Rendered to /run/secrets/mcp/homeassistant.env (abl030, 0400)
# and read by scripts/mcp-homeassistant.sh when an ha-mcp server starts:
# the homeassistant agent's MCP (per session) and Hermes' gateway, which
# keeps one ha-mcp child running. verify restarts Hermes when it is idle so
# no running ha-mcp keeps the old token, then revoke_old deletes the old
# token's refresh token over the HA websocket (_ha_ws.py).
# The winery-history token is a different value and user (ha-winery-token).
# docs/wiki/infrastructure/secret-rotation.md

# shellcheck disable=SC2034 # read by the driver
TARGETS=("secrets/hosts/proxmox-vm/homeassistant-mcp.env:HA_TOKEN")
# shellcheck disable=SC2034
DEPLOY_HOSTS=(proxmox-vm)

HA_ENV=/run/secrets/mcp/homeassistant.env
HA_WS=$src/scripts/secret-rotation/_ha_ws.py
_ha_url() { local u; u=$(sed -n 's/^HA_URL=//p' "$HA_ENV"); printf '%s' "${u:-https://home.ablz.au}"; }
_ha() { python3 -I "$HA_WS" "$1" "$(_ha_url)" "${@:2}"; }
_sha() { tr -d '\n' | sha256sum | cut -d' ' -f1; }

# sha256 of HOMEASSISTANT_TOKEN in every running ha-mcp process, one per line.
_ha_mcp_token_hashes() {
  local p
  for p in $(pgrep -f 'bin/ha-mcp$'); do
    tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | sed -n 's/^HOMEASSISTANT_TOKEN=//p' | _sha
  done
}

_hermes() { XDG_RUNTIME_DIR=/run/user/$(id -u) systemctl --user "$@" hermes-gateway.service; }

# Restart Hermes when its own drain count says it is idle (as
# hermes-gateway-refresh does); wait up to an hour for that (on 2026-12-07 it
# stayed busy for over 30 minutes and the first run stopped here).
_hermes_restart_idle() {
  local i pid
  _hermes is-active --quiet || { echo "Hermes gateway not running: nothing to restart" >&2; return 0; }
  for i in $(seq 1 180); do
    pid=$(_hermes show -p MainPID --value)
    if jq -e --argjson pid "$pid" '.pid == $pid and .gateway_state == "running" and .active_agents == 0' \
      "$HOME/.hermes/gateway_state.json" >/dev/null 2>&1; then
      _hermes restart && echo "Hermes gateway restarted (idle)" >&2 && return 0
    fi
    [ "$i" = 1 ] && echo "Hermes gateway busy; waiting for it to go idle" >&2
    sleep 20
  done
  echo "Hermes gateway never went idle" >&2
  return 1
}

preflight() {
  local r
  r=$(_ha check "$OLD")
  [ "$r" = ok ] || { echo "current HA token gets '$r'" >&2; return 1; }
  [ "$(_ha_url)" != "" ] && echo "current HA token accepted by $(_ha_url) ($(_ha whoami "$OLD" | cut -d' ' -f2))" >&2
}

new_value() {
  _ha mint "$OLD" "fleet-mcp $(date +%Y-%m-%dT%H%M)" "$NEW"
}

verify() {
  local want i old r
  want=$(_sha < "$NEW")
  [ "$(sed -n 's/^HA_TOKEN=//p' "$HA_ENV" | _sha)" = "$want" ] || { echo "$HA_ENV does not hold the new token" >&2; return 1; }
  r=$(sed -n 's/^HA_TOKEN=//p' "$HA_ENV" | (umask 077 && cat > "$NEW.live") && _ha check "$NEW.live")
  [ "$r" = ok ] || { echo "rendered HA token gets '$r'" >&2; return 1; }
  echo "verified: $HA_ENV holds the new token, HA websocket auth ok" >&2
  old=$(_sha < "$OLD")
  if _ha_mcp_token_hashes | grep -qx "$old"; then
    _hermes_restart_idle || return 1
  fi
  for i in 1 2 3 4 5 6; do
    _ha_mcp_token_hashes | grep -qx "$old" || break
    sleep 10
  done
  if _ha_mcp_token_hashes | grep -qx "$old"; then
    echo "an ha-mcp process still runs with the old token (pids: $(pgrep -f 'bin/ha-mcp$' | tr '\n' ' '))" >&2
    return 1
  fi
  echo "verified: no running ha-mcp holds the old token ($(_ha_mcp_token_hashes | grep -cx "$want") hold the new one)" >&2
}

revoke_old() {
  local r
  _ha revoke "$NEW" "$OLD" || return 1
  r=$(_ha check "$OLD")
  [ "$r" = refused ] || { echo "old HA token gets '$r' after revoke" >&2; return 1; }
  r=$(_ha check "$NEW")
  [ "$r" = ok ] || { echo "new HA token gets '$r' after revoke" >&2; return 1; }
  echo "verified: old HA token refused, new ok" >&2
}

after() {
  echo "Claude sessions that already had the homeassistant MCP running keep the old (now revoked) token until restarted."
}
