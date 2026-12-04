#!/bin/bash

# ==========================================
# SERVER AUDITOR v10.0
# Fixes: disk test on real storage with direct I/O, memory parsing,
#        cleanup removes only what was installed, network test
#        against the nearest Cloudflare edge, valid JSON numbers
# ==========================================

# ==========================================
# 1. CONFIGURATION
# ==========================================

# Set GEMINI_API_KEY as an environment variable before running:
#   export GEMINI_API_KEY="your_key_here"
#   sudo -E bash server-audit.sh
GEMINI_MODEL="gemini-2.5-flash"
NET_TIMEOUT=20                      # max seconds per network direction
DISK_DIR="${AUDIT_DIR:-/var/tmp}"    # filesystem to benchmark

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
    echo -e "${RED}Error: Run as root (sudo -E bash server-audit.sh)${NC}"
    exit 1
fi

# Temp file cleanup on exit
WORK_DIR=""
FIO_DIR=""
temp_cleanup() {
    [ -n "$WORK_DIR" ] && rm -rf "$WORK_DIR"
    [ -n "$FIO_DIR" ] && rm -rf "$FIO_DIR"
}
trap temp_cleanup EXIT
trap 'exit 130' INT TERM
WORK_DIR=$(mktemp -d) || exit 1

# Packages added by this run (the only ones cleanup may remove)
INSTALLED_BY_US=()

list_packages() {
    if command -v dpkg-query &>/dev/null; then
        dpkg-query -W -f='${db:Status-Abbrev} ${binary:Package}\n' 2>/dev/null | awk '$1=="ii"{print $2}'
    elif command -v rpm &>/dev/null; then
        rpm -qa --qf '%{NAME}.%{ARCH}\n'
    fi | sort
}

# Tool removal (called only on user request)
cleanup_tools() {
    if [ ${#INSTALLED_BY_US[@]} -eq 0 ]; then
        echo -e "${GREEN}[✓] Nothing was installed by this run.${NC}"
        return
    fi
    echo -e "\n${YELLOW}[+] Removing: ${INSTALLED_BY_US[*]}${NC}"
    case "$(detect_pkg_manager)" in
        apt) DEBIAN_FRONTEND=noninteractive apt-get purge -y "${INSTALLED_BY_US[@]}" >/dev/null 2>&1 ;;
        dnf|yum) "$(detect_pkg_manager)" remove -y --setopt=clean_requirements_on_remove=0 "${INSTALLED_BY_US[@]}" >/dev/null 2>&1 ;;
        *) false ;;
    esac && echo -e "${GREEN}[✓] Cleanup complete.${NC}" \
         || echo -e "${RED}[!] Cleanup failed. Remove manually: ${INSTALLED_BY_US[*]}${NC}"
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
    local pkgs=("$@")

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
echo -e "${CYAN}║    SERVER AUDITOR v10.0                ║${NC}"
echo -e "${CYAN}╚═══════════════════════════════════════╝${NC}"
echo ""

# ==========================================
# 3. INSTALLATION
# ==========================================
echo -e "${YELLOW}[+] Checking required tools...${NC}"

MISSING=()
for cmd in sysbench fio jq bc curl; do
    command -v "$cmd" &>/dev/null || MISSING+=("$cmd")
done

if [ ${#MISSING[@]} -gt 0 ]; then
    echo -e "${YELLOW}[+] Installing: ${MISSING[*]}${NC}"
    list_packages > "$WORK_DIR/before"
    install_packages "${MISSING[@]}"
    list_packages > "$WORK_DIR/after"
    mapfile -t INSTALLED_BY_US < <(comm -13 "$WORK_DIR/before" "$WORK_DIR/after")
fi

# Verify critical tools after install
FAILED=()
for cmd in sysbench fio jq bc curl; do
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

# --- Type of the disk that holds the test directory ---
DISK_FS=$(findmnt -no FSTYPE -T "$DISK_DIR" 2>/dev/null)
DISK_SRC=$(findmnt -no SOURCE -T "$DISK_DIR" 2>/dev/null | sed 's/\[.*//')
DISK_TYPE="Unknown"
if [[ -b "$DISK_SRC" ]]; then
    # Walk down to the physical disk (handles partitions, LVM, md)
    read -r DISK_NAME ROTA < <(lblk=$(lsblk -snro NAME,TYPE,ROTA "$DISK_SRC" 2>/dev/null); awk '$2=="disk"{print $1, $3; exit}' <<< "$lblk")
    if   [[ "$ROTA" == "1" ]]; then DISK_TYPE="HDD"
    elif [[ "$DISK_NAME" == nvme* ]]; then DISK_TYPE="NVMe"
    elif [[ "$ROTA" == "0" ]]; then DISK_TYPE="SSD"
    fi
fi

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
# Four parallel streams against the nearest Cloudflare edge
NET_URL="https://speed.cloudflare.com"
NET_STREAMS=4

net_mbps() {  # $1 = down | up
    local i start end bytes
    rm -f "$WORK_DIR"/net.*
    start=$(date +%s.%N)
    for (( i=0; i<NET_STREAMS; i++ )); do
        if [[ "$1" == "down" ]]; then
            curl -s --max-time "$NET_TIMEOUT" -o /dev/null -w '%{http_code} %{size_download}\n' \
                "$NET_URL/__down?bytes=25000000" > "$WORK_DIR/net.$i" &
        else
            head -c 10000000 /dev/zero | curl -s --max-time "$NET_TIMEOUT" -o /dev/null \
                -H 'Content-Type: application/octet-stream' -w '%{http_code} %{size_upload}\n' \
                --data-binary @- "$NET_URL/__up" > "$WORK_DIR/net.$i" &
        fi
    done
    wait
    end=$(date +%s.%N)
    # 000 = timed out before a reply; the bytes moved still count
    bytes=$(cat "$WORK_DIR"/net.* | awk '$1==200 || $1==000 {s+=$2} END{printf "%.0f", s}')
    awk -v b="$bytes" -v s="$start" -v e="$end" 'BEGIN{printf "%.2f", (e>s) ? b*8/(e-s)/1000000 : 0}'
}

echo -ne "${YELLOW}[....] Running Network Test... \r${NC}"
PING=$(for i in 1 2 3 4 5; do
        curl -s --max-time 5 -o /dev/null -w '%{time_namelookup} %{time_connect}\n' "$NET_URL/__down?bytes=0"
    done | awk '$2>0 {v=($2-$1)*1000; if (m=="" || v<m) m=v} END{printf "%.1f", m}')
DL_MBPS=$(net_mbps down)
UL_MBPS=$(net_mbps up)
NET_STATUS="OK"
(( $(echo "$DL_MBPS > 0" | bc -l) )) || NET_STATUS="FAILED"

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
    | sed -n 's|.*(\([0-9.]*\) MiB/sec).*|\1|p')
[[ "$MEM_RES" =~ ^[0-9.]+$ ]] || MEM_RES=0
echo -e "${GREEN}[✓] Memory Test Complete (${MEM_RES} MiB/s)${NC}           "

# --- DISK TEST ---
echo -ne "${YELLOW}[....] Running Disk I/O Benchmark on ${DISK_DIR}... \r${NC}"

READ_IOPS=0; WRITE_IOPS=0; TOTAL_IOPS=0; DISK_ERR=""
FREE_MB=$(df -Pm "$DISK_DIR" 2>/dev/null | awk 'NR==2{print $4}')

if [[ "$DISK_FS" == "tmpfs" || "$DISK_FS" == "ramfs" ]]; then
    DISK_ERR="${DISK_DIR} is held in RAM; set AUDIT_DIR to a directory on disk"
elif (( ${FREE_MB:-0} < 2048 )); then
    DISK_ERR="less than 2 GB free in ${DISK_DIR}"
elif FIO_DIR=$(mktemp -d -p "$DISK_DIR" audit.XXXXXX); then
    # 4 jobs x queue depth 8, 1 GB total, bypassing the page cache
    if fio --name=rand_rw --ioengine=libaio --direct=1 --rw=randrw --bs=4k \
           --size=256M --numjobs=4 --iodepth=8 --runtime=30 --time_based \
           --group_reporting --directory="$FIO_DIR" \
           --output-format=json --output="$WORK_DIR/fio.json" >/dev/null 2>&1; then
        READ_IOPS=$(jq -r '.jobs[0].read.iops  | floor' "$WORK_DIR/fio.json" 2>/dev/null)
        WRITE_IOPS=$(jq -r '.jobs[0].write.iops | floor' "$WORK_DIR/fio.json" 2>/dev/null)
        [[ "$READ_IOPS"  =~ ^[0-9]+$ ]] || READ_IOPS=0
        [[ "$WRITE_IOPS" =~ ^[0-9]+$ ]] || WRITE_IOPS=0
        TOTAL_IOPS=$(( READ_IOPS + WRITE_IOPS ))
    else
        DISK_ERR="fio failed (does ${DISK_FS} support direct I/O?)"
    fi
    rm -rf "$FIO_DIR"
else
    DISK_ERR="cannot write to ${DISK_DIR}"
fi

[ -n "$DISK_ERR" ] && echo -e "${RED}[!] Disk test failed: ${DISK_ERR}${NC}"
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
    (( $(echo "$s > 10" | bc -l) )) && s="10"
    printf '%.2f\n' "$s"
}

S_NET=$(calc_score "$DL_MBPS"   "$NET_T")
S_CPU=$(calc_score "$CPU_RES"   "$CPU_T")
S_MEM=$(calc_score "$MEM_RES"   "$MEM_T")
S_DSK=$(calc_score "$TOTAL_IOPS" "$IOPS_T")

# Weighted: CPU 35%, Disk 30%, Network 25%, Memory 10%
FINAL_SCORE=$(echo "scale=1; ($S_CPU * 0.35) + ($S_DSK * 0.30) + ($S_NET * 0.25) + ($S_MEM * 0.10)" | bc -l)
FINAL_SCORE=$(printf '%.1f' "$FINAL_SCORE")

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
echo -e "${BLUE}         SERVER PERFORMANCE REPORT v10.0                ${NC}"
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
else
    echo -e "  Network ↓ ${GREEN}${DL_MBPS} Mbps${NC}  ↑ ${GREEN}${UL_MBPS} Mbps${NC}  ping ${PING}ms"
fi

echo -e "  CPU       ${GREEN}${CPU_RES} eps${NC}  (${CPU_CORES}-thread, prime to 20000)"
echo -e "  Memory    ${GREEN}${MEM_RES} MiB/s${NC}"
echo -e "  Disk      ${GREEN}${TOTAL_IOPS} IOPS${NC}  (4K random R+W, ${DISK_DIR} on ${DISK_TYPE})"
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
    "disk_test_dir": "$DISK_DIR",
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
keep_tools="n"
if [ ${#INSTALLED_BY_US[@]} -gt 0 ] && { : < /dev/tty; } 2>/dev/null; then
    read -rp "Keep audit tools installed? (y/N): " keep_tools < /dev/tty
fi

if [[ "$keep_tools" =~ ^[Yy]$ ]]; then
    echo -e "${GREEN}[+] Tools kept.${NC}"
else
    cleanup_tools
fi
