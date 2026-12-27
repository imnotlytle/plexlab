#!/bin/sh
# Add a blocklist subscription to AdGuard Home's `filters:` section.
#
# Usage: add-adguard-filter.sh <id> <name> <url>
#
# Same constraints as add-adguard-rule.sh: the YAML is root-owned (edit via a throwaway root
# container), and AdGuard rewrites its config on shutdown (stop it first). The list is seeded with
# `docker cp` so blocking works immediately instead of waiting for the next filter refresh.
# Verifies DNS afterwards and rolls back automatically, since a bad config takes DNS down house-wide.
set -e

ID="$1"; NAME="$2"; URL="$3"
[ -n "$URL" ] || { echo "usage: $0 <id> <name> <url>" >&2; exit 2; }

CONF=/opt/adguardhome/conf/AdGuardHome.yaml
HOSTDIR=/volume1/docker/adguardhome/conf
STAMP=$(date +%Y%m%d-%H%M%S)
TMP=$(mktemp)

if docker exec adguardhome grep -qF -- "$URL" "$CONF"; then
    echo "already present: $NAME"; exit 0
fi

curl -fsS -m 120 "$URL" -o "$TMP"
RULES=$(grep -c '^||' "$TMP" || true)
[ "$RULES" -gt 1000 ] || { echo "list looks wrong ($RULES rules), aborting" >&2; exit 1; }
echo "downloaded $RULES rules"

docker exec adguardhome cp "$CONF" "$CONF.bak.$STAMP"
docker stop adguardhome >/dev/null

docker cp "$TMP" "adguardhome:/opt/adguardhome/work/data/filters/$ID.txt"
docker run --rm -v "$HOSTDIR":/conf -e ID="$ID" -e NAME="$NAME" -e URL="$URL" alpine sh -c '
awk "
  /^filters:/ && !done {
    print
    print \"  - enabled: true\"
    print \"    url: \" ENVIRON[\"URL\"]
    print \"    name: \" ENVIRON[\"NAME\"]
    print \"    id: \" ENVIRON[\"ID\"]
    done=1; next
  }
  { print }
" /conf/AdGuardHome.yaml > /conf/new && mv /conf/new /conf/AdGuardHome.yaml'

docker start adguardhome >/dev/null
rm -f "$TMP"

# A large list takes a moment to compile, so give DNS up to a minute to answer.
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    sleep 5
    if nslookup plex.home 192.168.68.56 >/dev/null 2>&1 && nslookup google.com 192.168.68.56 >/dev/null 2>&1; then
        echo "OK: DNS healthy after $((i * 5))s, $NAME active"
        exit 0
    fi
done

echo "!! DNS FAILED - rolling back" >&2
docker stop adguardhome >/dev/null
docker run --rm -v "$HOSTDIR":/conf alpine cp "/conf/AdGuardHome.yaml.bak.$STAMP" /conf/AdGuardHome.yaml
docker start adguardhome >/dev/null
exit 1
