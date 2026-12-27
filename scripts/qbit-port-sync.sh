#!/bin/sh
# Two jobs, both tied to qBittorrent's health. Runs as root every 5 min via /etc/cron.d/qbit-port-sync.
#
# 1. WATCHDOG (added 2026-09-07): restart qBittorrent if it is not running.
#    qBittorrent uses `network_mode: service:wireguard-pia`, so it lives inside the VPN
#    container's network namespace. When the VPN container restarts, that namespace is
#    replaced and qBittorrent dies with exit 255 — and Docker's restart policy cannot bring
#    it back, because the netns it wants no longer exists. It then stays down silently:
#    the VPN container still looks "healthy" and still publishes :8080, so nothing appears
#    broken from outside. This actually happened — qBittorrent was dead for 4 days, Sonarr/
#    Radarr could not reach a download client, and 4 days of episodes never downloaded.
#
# 2. PORT SYNC: keep qBittorrent's listening port matched to PIA's forwarded port, which can
#    change on VPN reconnect; a mismatch cripples incoming peers.

STACK=/volume1/docker/vpn-qbittorrent

STATE=$(docker inspect -f '{{.State.Status}}' qbittorrent 2>/dev/null)
if [ "$STATE" != "running" ]; then
    echo "$(date '+%F %T') qbittorrent is '$STATE' — restarting (VPN netns likely cycled)"
    cd "$STACK" && docker compose up -d qbittorrent >/dev/null 2>&1
    sleep 20
    NEW=$(docker inspect -f '{{.State.Status}}' qbittorrent 2>/dev/null)
    echo "$(date '+%F %T') qbittorrent now: $NEW"
    # Confirm the tunnel is actually carrying its traffic before letting it seed/leech.
    VPNIP=$(docker exec qbittorrent curl -s -m 20 https://ipinfo.io/ip 2>/dev/null)
    WANIP=$(curl -s -m 20 https://ipinfo.io/ip 2>/dev/null)
    if [ -n "$VPNIP" ] && [ "$VPNIP" = "$WANIP" ]; then
        echo "$(date '+%F %T') !! KILL-SWITCH FAIL: qbit exit IP == WAN IP ($WANIP) — stopping qbittorrent"
        docker stop qbittorrent >/dev/null 2>&1
        exit 1
    fi
    # No exit IP means qbit has no tunnel at all, so restarting qbit can't fix it; fall through
    # to the tunnel check. (2026-11-13: the VPN couldn't start and this loop logged "ok" with an
    # empty IP every 5 min for ~40 hours while never touching the VPN.)
    if [ -n "$VPNIP" ]; then
        echo "$(date '+%F %T') kill-switch ok (qbit exits via $VPNIP, wan is $WANIP)"
        exit 0    # let it settle; the next run in 5 min syncs the port
    fi
    echo "$(date '+%F %T') qbit has no egress after restart — checking the tunnel"
fi

# 1b. TUNNEL WATCHDOG (added 2026-10-12): qBittorrent running is not enough — the tunnel itself
#     can die while both containers stay "Up". That happened: PIA's server stopped answering,
#     thrnz's port-forward script exited with "Fatal error", wireguard-pia went unhealthy, and
#     every torrent sat at "stalled, no connections" for ~3 weeks (last import 2026-09-22) while
#     the check above saw nothing wrong. Now: if the VPN is unhealthy OR qbit has no egress,
#     reconnect (PIA assigns a random server per connect, so a retry also fixes servers that
#     refuse port-forwarding), then recreate qbit into the new namespace.
#     A 20-minute cooldown stops a genuinely-down PIA from causing a restart storm.
HEALTH=$(docker inspect -f '{{.State.Health.Status}}' wireguard-pia 2>/dev/null)
EGRESS=$(docker exec qbittorrent curl -s -m 15 -o /dev/null -w '%{http_code}' \
         https://1.1.1.1/cdn-cgi/trace 2>/dev/null)
MARK=/volume1/docker/_backups/.vpn-heal-last
if [ "$HEALTH" = "unhealthy" ] || [ "$EGRESS" != "200" ]; then
    LAST=$(cat "$MARK" 2>/dev/null || echo 0)
    NOW=$(date +%s)
    if [ $((NOW - LAST)) -lt 1200 ]; then
        echo "$(date '+%F %T') tunnel bad (health=$HEALTH egress=$EGRESS) — in cooldown, skipping"
        exit 0
    fi
    echo "$NOW" > "$MARK"
    echo "$(date '+%F %T') TUNNEL DOWN (health=$HEALTH egress=$EGRESS) — reconnecting VPN"
    cd "$STACK" || exit 1
    for i in 1 2 3; do
        docker compose restart wireguard-pia >/dev/null 2>&1
        sleep 50
        if docker logs wireguard-pia --since 60s 2>&1 | grep -q "Forwarding on port"; then
            echo "$(date '+%F %T') reconnect $i: port forwarding OK"
            break
        fi
        echo "$(date '+%F %T') reconnect $i: no port forward on this server, retrying"
    done
    docker compose up -d --force-recreate qbittorrent >/dev/null 2>&1
    sleep 25
    VPNIP=$(docker exec qbittorrent curl -s -m 20 https://ipinfo.io/ip 2>/dev/null)
    WANIP=$(curl -s -m 20 https://ipinfo.io/ip 2>/dev/null)
    if [ -z "$VPNIP" ]; then
        echo "$(date '+%F %T') !! still no egress after reconnect — will retry after cooldown"
        exit 1
    fi
    if [ "$VPNIP" = "$WANIP" ]; then
        echo "$(date '+%F %T') !! KILL-SWITCH FAIL after reconnect — stopping qbittorrent"
        docker stop qbittorrent >/dev/null 2>&1
        exit 1
    fi
    echo "$(date '+%F %T') tunnel restored (qbit exits via $VPNIP, wan is $WANIP)"
    # fall through: sync the (probably new) forwarded port right away
fi

# Credentials come from a gitignored file on the NAS, so this script is safe in a public repo.
CREDS=${CREDS:-/volume1/docker/scripts/.creds}
[ -f "$CREDS" ] && . "$CREDS"
QBIT_USER=${QBIT_USER:-admin}
: "${QBIT_PASS:?QBIT_PASS not set — create $CREDS}"

PORT=$(cat /volume1/docker/wireguard-pia/shared/port.dat 2>/dev/null)
[ -z "$PORT" ] && PORT=$(docker exec gluetun cat /tmp/gluetun/forwarded_port 2>/dev/null)   # gluetun fallback
case "$PORT" in ''|*[!0-9]*) exit 0 ;; esac   # no valid port yet

cj=$(mktemp)
curl -s -c "$cj" "http://localhost:8080/api/v2/auth/login" \
     --data-urlencode "username=$QBIT_USER" --data-urlencode "password=$QBIT_PASS" -o /dev/null
CUR=$(curl -s -b "$cj" "http://localhost:8080/api/v2/app/preferences" \
      | python3 -c "import sys,json;print(json.load(sys.stdin).get('listen_port'))" 2>/dev/null)
if [ "$PORT" != "$CUR" ]; then
  curl -s -b "$cj" "http://localhost:8080/api/v2/app/setPreferences" \
       --data-urlencode "json={\"listen_port\":$PORT}" -o /dev/null
  echo "$(date '+%F %T') qbit listen_port $CUR -> $PORT"
fi
rm -f "$cj"
