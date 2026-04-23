#!/bin/bash

# ==========================================
# SERVER AUDITOR v9.0
# Fixes: NVMe detection, FIO parsing, speedtest timeout,
#        API key via env, scoring normalization, cleanup bugs,
#        JSON permissions, star rating gap, TTY handling
# ==========================================

# ==========================================
# 1. CONFIGURATION
# ==========================================

# Set GEMINI_API_KEY as an environment variable before running:
#   export GEMINI_API_KEY="your_key_here"
#   sudo -E bash audit.sh
GEMINI_MODEL="gemini-2.5-flash"
SPEEDTEST_TIMEOUT=60  # seconds before giving up on speedtest

# ==========================================
# 2. SETUP & UTILS
# ==========================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
MAGENTA='\033[0;35m'
NC='\033[0m'

# Root check
if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}Error: Run as root (sudo -E bash audit.sh)${NC}"
    exit 1
fi

# Temp file cleanup on exit
temp_cleanup() {
    rm -f /tmp/_audit_fio_test* /tmp/_audit_speedtest* 2>/dev/null
}
trap temp_cleanup EXIT

# Full tool removal (called only on user request)
cleanup_tools() {
    echo -e "\n${YELLOW}[+] Removing installed tools...${NC}"
    local tools_to_remove=()
    for pkg in neofetch sysbench fio jq bc speedtest-cli; do
        dpkg -l "$pkg" &>/dev/null && tools_to_remove+=("$pkg")
    done
    if [ ${#tools_to_remove[@]} -gt 0 ]; then
        apt-get remove --purge -y "${tools_to_remove[@]}" >/dev/null 2>&1
        apt-get autoremove -y >/dev/null 2>&1
    fi
    rm -f /etc/apt/sources.list.d/speedtest.list
    echo -e "${GREEN}[✓] Cleanup complete.${NC}"
}

# Wait for apt lock
wait_for_apt() {
    local retries=0 max=6
    while fuser /var/lib/apt/lists/lock >/dev/null 2>&1 || \
          fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; do
        (( retries >= max )) && { echo -e "\n${RED}[!] Apt busy. Skipping install.${NC}"; return 1; }
        echo -ne "${YELLOW}[WAIT] Apt locked, retrying... ($((retries+1))/${max})\r${NC}"
        sleep 5
        (( retries++ ))
    done
}

# Detect package manager
detect_pkg_manager() {
    if command -v apt-get &>/dev/null; then echo "apt"
    elif command -v dnf &>/dev/null; then echo "dnf"
    elif command -v yum &>/dev/null; then echo "yum"
    else echo "unknown"
    fi
}

install_packages() {
    local pkg_mgr
    pkg_mgr=$(detect_pkg_manager)
    local pkgs=("sysbench" "fio" "jq" "bc" "curl" "speedtest-cli")

    case "$pkg_mgr" in
        apt)
            wait_for_apt || return 1
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -qq >/dev/null 2>&1
            apt-get install -y -qq "${pkgs[@]}" >/dev/null 2>&1
            ;;
        dnf|yum)
            $pkg_mgr install -y -q "${pkgs[@]}" >/dev/null 2>&1
            ;;
        *)
            echo -e "${RED}[!] Unknown package manager. Please install: ${pkgs[*]}${NC}"
            return 1
            ;;
    esac
}

echo -e "${CYAN}╔═══════════════════════════════════════╗${NC}"
echo -e "${CYAN}║    SERVER AUDITOR v9.0                ║${NC}"
echo -e "${CYAN}╚═══════════════════════════════════════╝${NC}"
echo ""

# ==========================================
# 3. INSTALLATION
# ==========================================
echo -e "${YELLOW}[+] Checking required tools...${NC}"

MISSING=()
for cmd in sysbench fio jq bc speedtest-cli; do
    command -v "$cmd" &>/dev/null || MISSING+=("$cmd")
done

if [ ${#MISSING[@]} -gt 0 ]; then
    echo -e "${YELLOW}[+] Installing: ${MISSING[*]}${NC}"
    install_packages
fi

# Verify critical tools after install
FAILED=()
for cmd in sysbench fio jq bc; do
    command -v "$cmd" &>/dev/null || FAILED+=("$cmd")
done
if [ ${#FAILED[@]} -gt 0 ]; then
    echo -e "${RED}[!] Could not install critical tools: ${FAILED[*]}. Aborting.${NC}"
    exit 1
fi

echo -e "${GREEN}[✓] Tools ready.${NC}"
sleep 1
clear

# ==========================================
# 4. SYSTEM SPECS
# ==========================================

RAM_KB=$(grep MemTotal /proc/meminfo | awk '{print $2}')
RAM_MB=$(( RAM_KB / 1024 ))
RAM_GB=$(echo "scale=2; $RAM_MB / 1024" | bc)

CPU_CORES=$(nproc)
CPU_MODEL=$(lscpu 2>/dev/null | awk -F: '/Model name/{gsub(/^[ \t]+/,"",$2); print $2; exit}')
CPU_MODEL=${CPU_MODEL:-"Unknown CPU"}

OS_NAME=$(grep PRETTY_NAME /etc/os-release 2>/dev/null | cut -d= -f2 | tr -d '"')
OS_NAME=${OS_NAME:-"Linux"}

KERNEL=$(uname -r)
UPTIME_STR=$(uptime -p 2>/dev/null || uptime | sed 's/.*up /up /' | cut -d, -f1-2)

# --- Correct disk type detection ---
DISK_TYPE="HDD"
for disk in $(lsblk -d -o NAME,TYPE 2>/dev/null | awk '$2=="disk"{print $1}'); do
    ROTA=$(cat /sys/block/${disk}/queue/rotational 2>/dev/null)
    if [[ "$ROTA" == "0" ]]; then
        # Non-rotating: check if NVMe by block device name
        if [[ "$disk" == nvme* ]]; then
            DISK_TYPE="NVMe"
        else
            DISK_TYPE="SSD"
        fi
        break
    fi
done

# --- CPU frequency ---
CPU_MHZ=$(lscpu 2>/dev/null | awk -F: '/CPU MHz/{gsub(/^[ \t]+/,"",$2); printf "%.0f", $2; exit}')
CPU_GHZ=""
if [[ -n "$CPU_MHZ" && "$CPU_MHZ" =~ ^[0-9]+$ ]]; then
    CPU_GHZ=$(echo "scale=2; $CPU_MHZ / 1000" | bc)" GHz"
fi

# --- Load average ---
LOAD_AVG=$(cut -d' ' -f1-3 /proc/loadavg)

# --- IP & Datacenter ---
SERVER_IP=$(curl -s --max-time 5 https://api.ipify.org 2>/dev/null || echo "Unknown")
DATACENTER=$(curl -s --max-time 5 "https://ipinfo.io/${SERVER_IP}/org" 2>/dev/null || echo "Unknown")

# --- Profile detection based on actual resources ---
RAM_INT=$(echo "$RAM_GB" | cut -d. -f1)
if (( RAM_INT <= 2 && CPU_CORES <= 2 )); then
    PROFILE="MICRO"
    NET_T=200; CPU_T=300; IOPS_T=1000; MEM_T=4000
elif (( RAM_INT <= 8 && CPU_CORES <= 4 )); then
    PROFILE="STANDARD"
    NET_T=500; CPU_T=800; IOPS_T=5000; MEM_T=8000
elif (( RAM_INT <= 16 && CPU_CORES <= 8 )); then
    PROFILE="PERFORMANCE"
    NET_T=1000; CPU_T=1500; IOPS_T=15000; MEM_T=15000
else
    PROFILE="ENTERPRISE"
    NET_T=2000; CPU_T=3000; IOPS_T=40000; MEM_T=25000
fi

echo -e "${BLUE}=== SYSTEM SNAPSHOT ===${NC}"
echo -e "OS:      $OS_NAME (Kernel $KERNEL)"
echo -e "CPU:     $CPU_MODEL ($CPU_CORES vCores${CPU_GHZ:+ @ $CPU_GHZ})"
echo -e "RAM:     ${CYAN}${RAM_GB} GB${NC}"
echo -e "Disk:    ${CYAN}${DISK_TYPE}${NC}"
echo -e "Uptime:  $UPTIME_STR"
echo -e "Load:    $LOAD_AVG (1m 5m 15m)"
echo -e "IP:      $SERVER_IP"
echo -e "Org:     $DATACENTER"
echo ""

# ==========================================
# 5. BENCHMARKS
# ==========================================

# --- NETWORK TEST ---
echo -ne "${YELLOW}[....] Running Network Speedtest (${SPEEDTEST_TIMEOUT}s timeout)... \r${NC}"

DL_MBPS=0; UL_MBPS=0; PING=0; NET_STATUS="FAILED"

if command -v speedtest-cli &>/dev/null; then
    ST_OUTPUT=$(timeout "$SPEEDTEST_TIMEOUT" speedtest-cli --simple --secure 2>/dev/null)

    if [ -n "$ST_OUTPUT" ]; then
        _PING=$(echo "$ST_OUTPUT" | awk '/^Ping:/{print $2}')
        _DL=$(echo  "$ST_OUTPUT" | awk '/^Download:/{print $2}')
        _UL=$(echo  "$ST_OUTPUT" | awk '/^Upload:/{print $2}')

        [[ "$_PING" =~ ^[0-9.]+$ ]] && PING=$_PING
        [[ "$_DL"   =~ ^[0-9.]+$ ]] && DL_MBPS=$_DL
        [[ "$_UL"   =~ ^[0-9.]+$ ]] && UL_MBPS=$_UL

        (( $(echo "$DL_MBPS > 0" | bc -l) )) && NET_STATUS="OK"
    fi
else
    # Fallback: crude curl-based estimate (not accurate, but better than nothing)
    echo -e "${YELLOW}[!] speedtest-cli unavailable. Using fallback download estimate.${NC}"
    DL_BYTES=$(curl -s --max-time 10 -w "%{size_download}" -o /dev/null \
        "https://speed.hetzner.de/100MB.bin" 2>/dev/null)
    if [[ "$DL_BYTES" =~ ^[0-9]+$ && "$DL_BYTES" -gt 0 ]]; then
        DL_MBPS=$(echo "scale=1; $DL_BYTES * 8 / 10 / 1000000" | bc)
        NET_STATUS="ESTIMATED"
    fi
fi

echo -e "${GREEN}[✓] Network Test Complete${NC}                          "

# --- CPU TEST ---
echo -ne "${YELLOW}[....] Running CPU Benchmark... \r${NC}"
CPU_RES=$(sysbench cpu --cpu-max-prime=20000 --threads="$CPU_CORES" run 2>/dev/null \
    | awk '/events per second/{print $4}')
[[ "$CPU_RES" =~ ^[0-9.]+$ ]] || CPU_RES=0
echo -e "${GREEN}[✓] CPU Test Complete (${CPU_RES} eps)${NC}                "

# --- MEMORY BANDWIDTH TEST ---
echo -ne "${YELLOW}[....] Running Memory Bandwidth Test... \r${NC}"
MEM_RES=$(sysbench memory --memory-block-size=1M --memory-total-size=4G \
    --threads="$CPU_CORES" run 2>/dev/null \
    | awk '/transferred.*MiB/{gsub(/[()]/,""); print $NF}' \
    | grep -o '[0-9.]*' | head -1)
[[ "$MEM_RES" =~ ^[0-9.]+$ ]] || MEM_RES=0
echo -e "${GREEN}[✓] Memory Test Complete (${MEM_RES} MiB/s)${NC}           "

# --- DISK TEST ---
echo -ne "${YELLOW}[....] Running Disk I/O Benchmark... \r${NC}"

FIO_JSON=$(fio \
    --name=rand_rw \
    --ioengine=libaio \
    --rw=randrw \
    --bs=4k \
    --size=256M \
    --numjobs=4 \
    --runtime=15 \
    --group_reporting \
    --time_based \
    --filename=/tmp/_audit_fio_test \
    --output-format=json \
    2>/dev/null)

READ_IOPS=0; WRITE_IOPS=0; TOTAL_IOPS=0

if [ -n "$FIO_JSON" ]; then
    READ_IOPS=$(echo "$FIO_JSON"  | jq -r '.jobs[0].read.iops  | floor' 2>/dev/null)
    WRITE_IOPS=$(echo "$FIO_JSON" | jq -r '.jobs[0].write.iops | floor' 2>/dev/null)
    [[ "$READ_IOPS"  =~ ^[0-9]+$ ]] || READ_IOPS=0
    [[ "$WRITE_IOPS" =~ ^[0-9]+$ ]] || WRITE_IOPS=0
    TOTAL_IOPS=$(( READ_IOPS + WRITE_IOPS ))
fi

rm -f /tmp/_audit_fio_test 2>/dev/null
echo -e "${GREEN}[✓] Disk Test Complete (${TOTAL_IOPS} IOPS)${NC}           "

# ==========================================
# 6. SCORING
# ==========================================

# Clamp score 0-10 based on ratio to profile target
calc_score() {
    local val=$1 target=$2
    (( $(echo "$val == 0" | bc -l) )) && { echo "0.0"; return; }
    local s
    s=$(echo "scale=2; ($val / $target) * 10" | bc -l)
    (( $(echo "$s > 10" | bc -l) )) && s="10.0"
    echo "$s"
}

S_NET=$(calc_score "$DL_MBPS"   "$NET_T")
S_CPU=$(calc_score "$CPU_RES"   "$CPU_T")
S_MEM=$(calc_score "$MEM_RES"   "$MEM_T")
S_DSK=$(calc_score "$TOTAL_IOPS" "$IOPS_T")

# Weighted: CPU 35%, Disk 30%, Network 25%, Memory 10%
FINAL_SCORE=$(echo "scale=1; ($S_CPU * 0.35) + ($S_DSK * 0.30) + ($S_NET * 0.25) + ($S_MEM * 0.10)" | bc -l)

get_stars() {
    local s=$1
    if (( $(echo "$s >= 9.0" | bc -l) )); then echo "★★★★★"
    elif (( $(echo "$s >= 7.0" | bc -l) )); then echo "★★★★☆"
    elif (( $(echo "$s >= 5.0" | bc -l) )); then echo "★★★☆☆"
    elif (( $(echo "$s >= 3.0" | bc -l) )); then echo "★★☆☆☆"
    else echo "★☆☆☆☆"
    fi
}

get_color() {
    local s=$1
    if (( $(echo "$s >= 7.0" | bc -l) ));  then echo "$GREEN"
    elif (( $(echo "$s >= 4.0" | bc -l) )); then echo "$YELLOW"
    else echo "$RED"
    fi
}

score_bar() {
    local score=$1  # 0.0 - 10.0
    local filled=$(echo "$score / 1" | bc)  # integer part
    local bar=""
    for (( i=0; i<10; i++ )); do
        if (( i < filled )); then bar+="█"; else bar+="░"; fi
    done
    echo "$bar"
}

# ==========================================
# 7. REPORT
# ==========================================
clear
echo -e "${BLUE}═══════════════════════════════════════════════════════${NC}"
echo -e "${BLUE}         SERVER PERFORMANCE REPORT v9.0                ${NC}"
echo -e "${BLUE}═══════════════════════════════════════════════════════${NC}"
echo -e "  System : ${OS_NAME}"
echo -e "  CPU    : ${CPU_MODEL} × ${CPU_CORES}"
echo -e "  RAM    : ${RAM_GB} GB  |  Disk: ${DISK_TYPE}"
echo -e "  Profile: ${CYAN}${PROFILE}${NC}"
echo -e "  Uptime : ${UPTIME_STR}"
echo -e "${BLUE}-------------------------------------------------------${NC}"

# Network
if [ "$NET_STATUS" = "FAILED" ]; then
    echo -e "  Network   ${RED}FAILED${NC}  (timeout or no connectivity)"
elif [ "$NET_STATUS" = "ESTIMATED" ]; then
    echo -e "  Network ↓ ${YELLOW}~${DL_MBPS} Mbps${NC} (estimated, no speedtest-cli)"
else
    echo -e "  Network ↓ ${GREEN}${DL_MBPS} Mbps${NC}  ↑ ${GREEN}${UL_MBPS} Mbps${NC}  ping ${PING}ms"
fi

echo -e "  CPU       ${GREEN}${CPU_RES} eps${NC}  (${CPU_CORES}-thread, prime to 20000)"
echo -e "  Memory    ${GREEN}${MEM_RES} MiB/s${NC}"
echo -e "  Disk      ${GREEN}${TOTAL_IOPS} IOPS${NC}  (4K random R+W)"
echo -e "${BLUE}-------------------------------------------------------${NC}"

# Subscores
echo -e "  Network  [$(score_bar $S_NET)] ${S_NET}/10"
echo -e "  CPU      [$(score_bar $S_CPU)] ${S_CPU}/10"
echo -e "  Memory   [$(score_bar $S_MEM)] ${S_MEM}/10"
echo -e "  Disk     [$(score_bar $S_DSK)] ${S_DSK}/10"
echo -e "${BLUE}-------------------------------------------------------${NC}"
echo -e "  OVERALL  $(get_color $FINAL_SCORE)[$(score_bar $FINAL_SCORE)] ${FINAL_SCORE}/10 $(get_stars $FINAL_SCORE)${NC}"
echo -e "${BLUE}═══════════════════════════════════════════════════════${NC}"

# ==========================================
# 8. GEMINI AI ANALYSIS
# ==========================================
if [ -z "$GEMINI_API_KEY" ]; then
    echo -e "\n${YELLOW}[!] AI analysis skipped. Set GEMINI_API_KEY env var and re-run with sudo -E.${NC}"
else
    echo -e "\n${MAGENTA}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo -e "${CYAN}  🤖 GEMINI AI ANALYSIS${NC}"
    echo -ne "${YELLOW}  Querying... ${NC}"

    PROMPT="You are a Linux infrastructure expert. Analyze this server benchmark report concisely.

Profile: ${PROFILE}
Specs: ${CPU_CORES} cores, ${RAM_GB} GB RAM, ${DISK_TYPE}
Network: ${DL_MBPS} Mbps down / ${UL_MBPS} Mbps up / ${PING}ms latency [score: ${S_NET}/10]
CPU: ${CPU_RES} events/sec [score: ${S_CPU}/10]
Memory Bandwidth: ${MEM_RES} MiB/s [score: ${S_MEM}/10]
Disk: ${TOTAL_IOPS} IOPS (4K random) [score: ${S_DSK}/10]
Overall: ${FINAL_SCORE}/10

Respond in exactly this format (no markdown, no extra lines):
Verdict: <one sentence overall assessment>
Bottleneck: <the weakest component and why it matters>
Best For: <2-3 specific workloads this server suits>
Optimize: <one concrete, actionable recommendation>"

    JSON_BODY=$(jq -n --arg text "$PROMPT" \
        '{contents: [{parts: [{text: $text}]}]}')

    RESPONSE=$(curl -s --max-time 20 -X POST \
        "https://generativelanguage.googleapis.com/v1beta/models/${GEMINI_MODEL}:generateContent?key=${GEMINI_API_KEY}" \
        -H 'Content-Type: application/json' \
        -d "$JSON_BODY" 2>/dev/null)

    AI_TEXT=$(echo "$RESPONSE" | jq -r '.candidates[0].content.parts[0].text' 2>/dev/null)

    if [ -n "$AI_TEXT" ] && [ "$AI_TEXT" != "null" ]; then
        echo -e "${GREEN}Done.${NC}\n"
        while IFS= read -r line; do
            echo -e "  ${line}"
        done <<< "$AI_TEXT"
    else
        ERR=$(echo "$RESPONSE" | jq -r '.error.message' 2>/dev/null)
        echo -e "${RED}Failed.${NC} ${ERR:-No response from API.}"
    fi

    echo -e "${MAGENTA}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
fi

# ==========================================
# 9. SAVE REPORT
# ==========================================
REPORT_FILE="/tmp/server-audit-$(date +%Y%m%d-%H%M%S).json"
cat > "$REPORT_FILE" <<EOF
{
  "timestamp": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "system": {
    "os": "$OS_NAME",
    "kernel": "$KERNEL",
    "cpu_model": "$CPU_MODEL",
    "cpu_cores": $CPU_CORES,
    "ram_gb": $RAM_GB,
    "disk_type": "$DISK_TYPE",
    "uptime": "$UPTIME_STR",
    "ip": "$SERVER_IP",
    "org": "$DATACENTER"
  },
  "metrics": {
    "download_mbps": $DL_MBPS,
    "upload_mbps": $UL_MBPS,
    "ping_ms": $PING,
    "cpu_eps": $CPU_RES,
    "memory_mibps": $MEM_RES,
    "disk_iops": $TOTAL_IOPS
  },
  "scores": {
    "network": $S_NET,
    "cpu": $S_CPU,
    "memory": $S_MEM,
    "disk": $S_DSK,
    "overall": $FINAL_SCORE
  },
  "profile": "$PROFILE"
}
EOF
chmod 600 "$REPORT_FILE"
echo -e "\n${CYAN}  Report saved to ${REPORT_FILE}${NC}"

# ==========================================
# 10. CLEANUP PROMPT
# ==========================================
echo ""
if [ -c /dev/tty ]; then
    read -rp "Keep audit tools installed? (y/N): " keep_tools < /dev/tty
else
    keep_tools="n"
fi

if [[ "$keep_tools" =~ ^[Yy]$ ]]; then
    echo -e "${GREEN}[+] Tools kept.${NC}"
else
    cleanup_tools
fi
