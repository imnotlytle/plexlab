#!/bin/sh
# One-shot watcher (2026-12-27): finish the lvmcache writeback -> writethrough switch.
#
# `lvchange --cachemode writethrough` puts the cache on the `cleaner` policy, waits for dm-cache
# to write every dirty block back to the HDDs, then restores `smq`. That flush takes ~7-8 hours.
# If the lvchange process dies first (it was launched over SSH from Pat's PC), the table stays on
# `cleaner`, which never caches reads. This waits for the flush to finish and for lvchange to be
# gone, then sets writethrough + smq itself. It's a no-op if lvchange already did that.
#
# Run in a privileged alpine container with /dev, /run/lvm, /etc/lvm and the log dir mounted,
# plus --pid=host so it can see whether lvchange is still running.

LV=ug_3F9E7C_1738372479_pool1/volume1
DM=ug_3F9E7C_1738372479_pool1-volume1
LOG=/log/cache-switch.log
CFG='activation{udev_sync=0 udev_rules=0}'

apk add -q lvm2 device-mapper >/dev/null 2>&1
log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

log "watcher started"
while true; do
    STATUS=$(dmsetup status "$DM")
    # Field 14 of a dm-cache status line is the dirty block count.
    DIRTY=$(echo "$STATUS" | awk '{print $14}')
    # Field position shifts with the feature-arg count, so match the policy name instead.
    POLICY=$(dmsetup table "$DM" | grep -oE ' (smq|mq|cleaner) ' | tr -d ' ')
    if [ "$DIRTY" = "0" ] && ! pgrep -x lvchange >/dev/null; then
        if [ "$POLICY" = "cleaner" ]; then
            log "flush done, lvchange gone, policy still cleaner — restoring smq"
            lvchange -y --cachemode writethrough --cachepolicy smq --config "$CFG" "$LV" >> "$LOG" 2>&1
        else
            log "flush done, lvchange already restored policy ($POLICY)"
        fi
        log "final table: $(dmsetup table "$DM" | cut -d' ' -f8-)"
        exit 0
    fi
    log "dirty=$DIRTY policy=$POLICY"
    sleep 600
done
