#!/bin/bash
# Memory workflow test for Ping Island
# Measures RSS, VSZ, and Real Memory (via footprint) at each workflow step.
# Usage: ./scripts/memory-workflow-test.sh

APP_NAME="Ping Island"
BUNDLE_ID="com.wudanwu.pingisland"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

get_pid() {
    pgrep -f "MacOS/$APP_NAME" | head -1
}

measure_memory() {
    local label="$1"
    local pid
    pid=$(get_pid)

    if [ -z "$pid" ]; then
        echo -e "${RED}[$label] App not running!${NC}"
        return
    fi

    # RSS and VSZ via ps
    local ps_line
    ps_line=$(ps -p "$pid" -o rss=,vsz= 2>/dev/null)
    local rss_kb
    rss_kb=$(echo "$ps_line" | awk '{print $1}')
    local vsz_kb
    vsz_kb=$(echo "$ps_line" | awk '{print $2}')
    local rss_mb=$((rss_kb / 1024))
    local vsz_mb=$((vsz_kb / 1024))

    # Real Memory via footprint
    local real_mb="-"
    local dirty_mb="-"
    local json_file
    json_file=$(mktemp /tmp/footprint_XXXXXX.json)
    if footprint --json "$json_file" "$pid" &>/dev/null; then
        real_mb=$(python3 -c "
import json, sys
with open('$json_file') as f:
    data = json.load(f)
# footprint JSON structure: processes[0].dirty (bytes)
procs = data.get('processes', [])
if procs:
    dirty = procs[0].get('dirty', 0)
    resident = procs[0].get('resident', 0)
    shared = procs[0].get('shared', 0)
    # 'dirty' is closest to Activity Monitor's 'Real Memory'
    print(f'{dirty // (1024*1024)}')
else:
    print('-')
" 2>/dev/null)
        dirty_mb=$(python3 -c "
import json
with open('$json_file') as f:
    data = json.load(f)
procs = data.get('processes', [])
if procs:
    # Try to get private memory breakdown
    dirty = procs[0].get('dirty', 0)
    print(f'{dirty // (1024*1024)}')
else:
    print('-')
" 2>/dev/null)
    fi
    rm -f "$json_file"

    echo -e "${CYAN}[$label]${NC}"
    echo -e "  PID:        $pid"
    echo -e "  RSS:        ${BOLD}${rss_mb} MB${NC}"
    echo -e "  VSZ:        ${vsz_mb} MB"
    echo -e "  Real Mem:   ${BOLD}${real_mb} MB${NC} (dirty pages via footprint)"

    # Store values for delta calculation
    echo "$rss_mb" >> /tmp/pi_rss.log
    echo "$real_mb" >> /tmp/pi_real.log
    echo "$label" >> /tmp/pi_labels.log
}

print_delta() {
    local labels=()
    local rss_vals=()
    local real_vals=()

    while IFS= read -r line; do labels+=("$line"); done < /tmp/pi_labels.log
    while IFS= read -r line; do rss_vals+=("$line"); done < /tmp/pi_rss.log
    while IFS= read -r line; do real_vals+=("$line"); done < /tmp/pi_real.log

    echo ""
    echo -e "${BOLD}=== Memory Delta Summary ===${NC}"
    printf "%-25s  %-10s  %-10s\n" "Step" "RSS Δ" "Real Δ"
    echo "---------------------------------------------"

    local base_rss=${rss_vals[0]}
    local base_real=${real_vals[0]}

    for i in "${!labels[@]}"; do
        local rss_d="-"
        local real_d="-"
        if [ "$i" -gt 0 ] && [ "${rss_vals[$i]}" != "-" ] && [ "$base_rss" != "-" ]; then
            rss_d=$(( rss_vals[i] - base_rss ))
            [ "$rss_d" -ge 0 ] && rss_d="+${rss_d}"
            rss_d="${rss_d} MB"
        fi
        if [ "$i" -gt 0 ] && [ "${real_vals[$i]}" != "-" ] && [ "$base_real" != "-" ] && [ "${real_vals[$i]}" != "-" ]; then
            real_d=$(( real_vals[i] - base_real ))
            [ "$real_d" -ge 0 ] && real_d="+${real_d}"
            real_d="${real_d} MB"
        fi
        printf "%-25s  %-10s  %-10s\n" "${labels[$i]}" "$rss_d" "$real_d"
    done
    echo "---------------------------------------------"
}

cleanup() {
    rm -f /tmp/pi_rss.log /tmp/pi_real.log /tmp/pi_labels.log
}

wait_for_step() {
    echo -e "\n${YELLOW}Press ENTER to measure after: $1${NC}"
    read -r
}

# Main
cleanup
touch /tmp/pi_rss.log /tmp/pi_real.log /tmp/pi_labels.log

echo -e "${BOLD}=== Ping Island Memory Workflow Test ===${NC}"
echo ""
echo "This script measures memory at each step of the workflow."
echo "Perform each action, then press ENTER to record the measurement."
echo ""

# Step 0: Baseline (app running, notch closed)
echo -e "${GREEN}Step 0: Make sure the app is running with the notch CLOSED.${NC}"
echo -e "       Close the notch panel if it's open."
wait_for_step "Baseline (notch closed)"
measure_memory "0_Baseline_notch_closed"

# Step 1: Expand notch
echo -e "${GREEN}Step 1: EXPAND the notch panel.${NC}"
wait_for_step "Notch expanded"
measure_memory "1_Notch_expanded"

# Step 2: Open settings
echo -e "${GREEN}Step 2: OPEN the Settings panel.${NC}"
wait_for_step "Settings opened"
measure_memory "2_Settings_opened"

# Step 3: Browse tabs
echo -e "${GREEN}Step 3: Click through ALL settings tabs:${NC}"
echo "       集成 → 显示 → 声音 → 宠物 → 快捷键 → 远程 → 关于 → 通用"
wait_for_step "All tabs browsed"
measure_memory "3_All_tabs_browsed"

# Step 4: Close settings
echo -e "${GREEN}Step 4: CLOSE the Settings panel.${NC}"
wait_for_step "Settings closed"
measure_memory "4_Settings_closed"

# Step 5: Close notch
echo -e "${GREEN}Step 5: CLOSE the notch panel.${NC}"
wait_for_step "Notch closed"
measure_memory "5_Notch_closed"

# Step 6: Wait and measure (check for delayed release)
echo -e "${GREEN}Step 6: Wait 10 seconds for deferred cleanup...${NC}"
sleep 10
measure_memory "6_After_10s_wait"

# Print summary
print_delta

# Cleanup
cleanup

echo ""
echo -e "${BOLD}Done.${NC}"
