#!/bin/bash
# Memory usage monitor for Ping Island
# Usage: ./scripts/memory-test.sh [duration_seconds] [interval_seconds]

DURATION=${1:-60}
INTERVAL=${2:-5}
APP_NAME="Ping Island"

echo "=== Memory Test: $APP_NAME ==="
echo "Duration: ${DURATION}s, Interval: ${INTERVAL}s"
echo "-------------------------------------------"
printf "%-8s  %-12s  %-12s\n" "Time" "RSS (MB)" "VSZ (MB)"
echo "-------------------------------------------"

START_TIME=$(date +%s)
PEAK_RSS=0

while true; do
    NOW=$(date +%s)
    ELAPSED=$((NOW - START_TIME))
    if [ "$ELAPSED" -ge "$DURATION" ]; then
        break
    fi

    LINE=$(ps aux | grep "[M]acOS/$APP_NAME" | head -1)
    if [ -z "$LINE" ]; then
        printf "%-8s  %-12s  %-12s\n" "${ELAPSED}s" "NOT RUNNING" "-"
        sleep "$INTERVAL"
        continue
    fi

    RSS_KB=$(echo "$LINE" | awk '{print $6}')
    VSZ_KB=$(echo "$LINE" | awk '{print $5}')
    RSS_MB=$((RSS_KB / 1024))
    VSZ_MB=$((VSZ_KB / 1024))

    if [ "$RSS_MB" -gt "$PEAK_RSS" ]; then
        PEAK_RSS=$RSS_MB
    fi

    printf "%-8s  %-12s  %-12s\n" "${ELAPSED}s" "${RSS_MB}MB" "${VSZ_MB}MB"
    sleep "$INTERVAL"
done

echo "-------------------------------------------"
echo "Peak RSS: ${PEAK_RSS}MB"
echo "=== Done ==="
