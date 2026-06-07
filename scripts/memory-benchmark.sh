#!/bin/bash
# Automated memory benchmark for Ping Island
# Restarts app, samples memory every 1.5s, user performs workflow guided by prompts.
# Usage: ./scripts/memory-benchmark.sh [runs]

RUNS=${1:-3}
APP_NAME="Ping Island"
SAMPLE_INTERVAL=1.5

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

get_pid() {
    pgrep -f "MacOS/$APP_NAME" | head -1
}

measure() {
    local pid=$1
    if [ -z "$pid" ]; then
        echo "0 0"
        return
    fi
    local rss_kb
    rss_kb=$(ps -p "$pid" -o rss= 2>/dev/null | tr -d ' ')
    local rss_mb=$((rss_kb / 1024))
    local real_mb
    real_mb=$(footprint "$pid" 2>/dev/null | grep "phys_footprint:" | awk '{print $2}')
    echo "${rss_mb} ${real_mb:-0}"
}

beep() {
    printf '\a'
}

TMPDIR=$(mktemp -d)
RESULTS_FILE="$TMPDIR/results.csv"
echo "run,step,time,rss_mb,real_mb" > "$RESULTS_FILE"

echo -e "${BOLD}=== Ping Island Memory Benchmark ===${NC}"
echo "Runs: $RUNS | Sample interval: ${SAMPLE_INTERVAL}s"
echo ""
echo "Each run, you'll be guided to perform:"
echo "  1. Expand notch"
echo "  2. Open settings"
echo "  3. Browse ALL tabs (集成→显示→声音→宠物→快捷键→远程→关于→通用)"
echo "  4. Close settings"
echo "  5. Close notch"
echo ""
echo -e "${YELLOW}The script will BEEP to signal each step change.${NC}"
echo ""

for run in $(seq 1 "$RUNS"); do
    echo -e "${CYAN}========== Run $run/$RUNS ==========${NC}"

    # Kill and restart fresh
    kill $(get_pid) 2>/dev/null
    sleep 2
    open "/Applications/$APP_NAME.app"
    sleep 4

    PID=$(get_pid)
    if [ -z "$PID" ]; then
        echo -e "${RED}App failed to start!${NC}"
        continue
    fi

    echo -e "${GREEN}[BASELINE] App launched. Waiting 3s...${NC}"
    SECONDS=0
    while [ "$SECONDS" -lt 3 ]; do
        read rss real <<< $(measure "$PID")
        echo "$run,baseline,$SECONDS,$rss,$real" >> "$RESULTS_FILE"
        sleep "$SAMPLE_INTERVAL"
    done

    # Step 1: Expand notch
    beep
    echo -e "${GREEN}[STEP 1] >>> EXPAND NOTCH NOW <<<${NC}"
    sleep 5
    SECONDS=0
    while [ "$SECONDS" -lt 3 ]; do
        read rss real <<< $(measure "$PID")
        echo "$run,notch_open,$SECONDS,$rss,$real" >> "$RESULTS_FILE"
        sleep "$SAMPLE_INTERVAL"
    done

    # Step 2: Open settings
    beep
    echo -e "${GREEN}[STEP 2] >>> OPEN SETTINGS NOW <<<${NC}"
    sleep 5
    SECONDS=0
    while [ "$SECONDS" -lt 3 ]; do
        read rss real <<< $(measure "$PID")
        echo "$run,settings_open,$SECONDS,$rss,$real" >> "$RESULTS_FILE"
        sleep "$SAMPLE_INTERVAL"
    done

    # Step 3: Browse tabs
    beep
    echo -e "${GREEN}[STEP 3] >>> BROWSE ALL TABS NOW <<<${NC}"
    echo "         集成→显示→声音→宠物→快捷键→远程→关于→通用"
    sleep 12
    SECONDS=0
    while [ "$SECONDS" -lt 3 ]; do
        read rss real <<< $(measure "$PID")
        echo "$run,tabs_browsed,$SECONDS,$rss,$real" >> "$RESULTS_FILE"
        sleep "$SAMPLE_INTERVAL"
    done

    # Step 4: Close settings
    beep
    echo -e "${GREEN}[STEP 4] >>> CLOSE SETTINGS NOW <<<${NC}"
    sleep 5
    SECONDS=0
    while [ "$SECONDS" -lt 3 ]; do
        read rss real <<< $(measure "$PID")
        echo "$run,settings_closed,$SECONDS,$rss,$real" >> "$RESULTS_FILE"
        sleep "$SAMPLE_INTERVAL"
    done

    # Step 5: Close notch
    beep
    echo -e "${GREEN}[STEP 5] >>> CLOSE NOTCH NOW <<<${NC}"
    sleep 5
    SECONDS=0
    while [ "$SECONDS" -lt 3 ]; do
        read rss real <<< $(measure "$PID")
        echo "$run,notch_closed,$SECONDS,$rss,$real" >> "$RESULTS_FILE"
        sleep "$SAMPLE_INTERVAL"
    done

    # Step 6: Wait for deferred cleanup
    echo -e "${GREEN}[STEP 6] Waiting 10s for deferred cleanup...${NC}"
    sleep 10
    read rss real <<< $(measure "$PID")
    echo "$run,after_wait,10,$rss,$real" >> "$RESULTS_FILE"

    echo ""
done

# Analyze results
echo -e "${BOLD}=== Analysis ===${NC}"
echo "Results file: $RESULTS_FILE"
echo "File size: $(wc -c < "$RESULTS_FILE" 2>/dev/null || echo 0) bytes"
echo "Data rows: $(tail -n +2 "$RESULTS_FILE" 2>/dev/null | wc -l | tr -d ' ')"
echo ""

python3 -c "
import csv, sys
from collections import defaultdict

data = defaultdict(lambda: {'rss': [], 'real': []})
skipped = 0

with open('$RESULTS_FILE') as f:
    reader = csv.DictReader(f)
    for row in reader:
        step = row['step']
        try:
            rss = int(row['rss_mb'])
            real = int(row['real_mb'])
        except (ValueError, KeyError):
            skipped += 1
            continue
        if rss > 0 and real > 0:
            data[step]['rss'].append(rss)
            data[step]['real'].append(real)

if not data:
    print('No valid data collected. CSV file:', '$RESULTS_FILE')
    print('Skipped rows:', skipped)
    with open('$RESULTS_FILE') as f:
        print('CSV contents:')
        print(f.read())
    sys.exit(0)

steps = ['baseline', 'notch_open', 'settings_open', 'tabs_browsed', 'settings_closed', 'notch_closed', 'after_wait']
labels = {
    'baseline': 'Baseline',
    'notch_open': 'Notch expanded',
    'settings_open': 'Settings opened',
    'tabs_browsed': 'All tabs browsed',
    'settings_closed': 'Settings closed',
    'notch_closed': 'Notch closed',
    'after_wait': 'After 10s wait'
}

base_real = 0
print(f'{\"Step\":<20} {\"RSS (avg±std)\":>16} {\"Real (avg±std)\":>16} {\"Δ Real\":>10} {\"Samples\":>8}')
print('-' * 76)

for step in steps:
    if step in data and data[step]['rss']:
        rss_vals = data[step]['rss']
        real_vals = data[step]['real']
        rss_avg = sum(rss_vals) / len(rss_vals)
        real_avg = sum(real_vals) / len(real_vals)
        rss_std = (sum((x - rss_avg)**2 for x in rss_vals) / len(rss_vals)) ** 0.5
        real_std = (sum((x - real_avg)**2 for x in real_vals) / len(real_vals)) ** 0.5

        if step == 'baseline':
            base_real = real_avg
            delta = '-'
        else:
            d = real_avg - base_real
            delta = f'+{d:.0f}' if d >= 0 else f'{d:.0f}'
            delta += ' MB'

        n = len(rss_vals)
        print(f'{labels[step]:<20} {rss_avg:>6.0f}±{rss_std:<4.0f} MB  {real_avg:>6.0f}±{real_std:<4.0f} MB  {delta:>10} {n:>8}')

print('-' * 76)

# Memory delta analysis
if 'tabs_browsed' in data and 'baseline' in data:
    tab_real = sum(data['tabs_browsed']['real']) / len(data['tabs_browsed']['real'])
    base_real = sum(data['baseline']['real']) / len(data['baseline']['real'])
    delta = tab_real - base_real
    print(f'')
    print(f'Tab browsing delta: +{delta:.0f} MB real memory (baseline → tabs_browsed)')

if 'after_wait' in data and 'baseline' in data:
    wait_real = sum(data['after_wait']['real']) / len(data['after_wait']['real'])
    base_real = sum(data['baseline']['real']) / len(data['baseline']['real'])
    leak = wait_real - base_real
    print(f'After full cycle:   +{leak:.0f} MB residual (baseline → after_wait)')
    if leak > 10:
        print(f'  ⚠️  Residual > 10MB — possible memory accumulation')
    else:
        print(f'  ✅  Residual < 10MB — normal framework overhead')
"

# Cleanup
rm -rf "$TMPDIR"
echo ""
echo -e "${BOLD}Done.${NC}"
