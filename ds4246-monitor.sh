#!/bin/bash
# =============================================================================
# DS4246 & System Monitor
# Monitors: NetApp DS4246 enclosure(s), disk SMART data, system temperatures
# =============================================================================

# --- Configuration -----------------------------------------------------------
SES_DEVICE="${SES_DEVICE:-}"          # Optional override; empty = auto-discover
SES_DEVICES=()                         # Populated by collect_ses_data()
REFRESH_INTERVAL="${REFRESH_INTERVAL:-30}"
LOG_DIR="${LOG_DIR:-/var/log/ds4246-monitor}"
LOG_RETENTION_DAYS="${LOG_RETENTION_DAYS:-30}"
JSON_OUTPUT_FILE="${JSON_OUTPUT_FILE:-/tmp/ds4246-monitor.json}"

TEMP_WARN=45
TEMP_CRIT=55
DISK_TEMP_WARN=45
DISK_TEMP_CRIT=55
CPU_TEMP_WARN=80
NVME_TEMP_WARN=70
FAN_MIN_RPM=1000

# Colors
RED='\033[0;31m'
YELLOW='\033[1;33m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

# --- Helper Functions --------------------------------------------------------

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Options:
  -t, --terminal     Compact terminal output (default)
  -j, --json         JSON output (for Home Assistant)
  -w, --watch        Auto-refresh mode (interval: ${REFRESH_INTERVAL}s)
  -c, --cron         Cronjob mode (logs to ${LOG_DIR})
  -d, --device DEV   SES device override (default: auto-discover)
  -i, --interval N   Refresh interval in seconds (default: ${REFRESH_INTERVAL})
  -h, --help         Show this help

Examples:
  $(basename "$0")              # Terminal output (auto-discover SES devices)
  $(basename "$0") -j           # JSON output
  $(basename "$0") -w           # Watch mode
  $(basename "$0") -c           # Cronjob mode
  $(basename "$0") -d /dev/sg2  # Use specific SES device

Cronjob (every 5 minutes):
  */5 * * * * $(readlink -f "$0") -c 2>/dev/null
EOF
    exit 0
}

check_dependencies() {
    local missing=""
    for cmd in sg_ses smartctl lsscsi; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing="$missing $cmd"
        fi
    done
    if [ -n "$missing" ]; then
        echo "Warning: Missing tools:$missing" >&2
        echo "Install with: apt install sg3-utils smartmontools lsscsi lm-sensors" >&2
    fi
}

colorize_temp() {
    local temp=$1 warn=${2:-$TEMP_WARN} crit=${3:-$TEMP_CRIT}
    if [ "$temp" -ge "$crit" ] 2>/dev/null; then
        echo -e "${RED}${temp}°C ✗${NC}"
    elif [ "$temp" -ge "$warn" ] 2>/dev/null; then
        echo -e "${YELLOW}${temp}°C ⚠${NC}"
    else
        echo -e "${GREEN}${temp}°C ✓${NC}"
    fi
}

# --- SES Device Discovery ----------------------------------------------------

discover_ses_devices() {
    local found=()

    # Use lsscsi -g to find enclosure devices directly
    # Example output: "[1:0:14:0]   enclosu NETAPP   DS424IOM6  0191  -  /dev/sg0"
    if command -v lsscsi >/dev/null 2>&1; then
        while IFS= read -r dev; do
            [ -c "$dev" ] && found+=("$dev")
        done < <(lsscsi -g 2>/dev/null | grep -i "enclo" | awk '{print $NF}' | grep '^/dev/')
    else
        echo "Warning: lsscsi not found, install with: apt install lsscsi" >&2
    fi

    SES_DEVICES=("${found[@]}")
}

# --- Data Collection ---------------------------------------------------------

collect_ses_data() {
    if [ -n "$SES_DEVICE" ]; then
        # User specified a device explicitly
        if [ ! -e "$SES_DEVICE" ]; then
            echo "ERROR: SES device $SES_DEVICE not found" >&2
            return 1
        fi
        SES_DEVICES=("$SES_DEVICE")
    else
        # Auto-discover SES enclosures
        discover_ses_devices
        if [ ${#SES_DEVICES[@]} -eq 0 ]; then
            echo "ERROR: No SES enclosure devices found." >&2
            echo "       Check connections and that sg3-utils is installed." >&2
            return 1
        fi
    fi

    # Validate at least one device is readable
    local ok=0
    for dev in "${SES_DEVICES[@]}"; do
        if sg_ses --join "$dev" >/dev/null 2>&1; then
            ok=1
            break
        fi
    done
    if [ $ok -eq 0 ]; then
        echo "ERROR: Cannot read SES data from any device: ${SES_DEVICES[*]}" >&2
        return 1
    fi

    # Pre-load SES_RAW from first working device (used by parse functions)
    for dev in "${SES_DEVICES[@]}"; do
        SES_RAW=$(sg_ses --join "$dev" 2>/dev/null) && break
    done
}

load_ses_raw() {
    local dev="$1"
    SES_RAW=$(sg_ses --join "$dev" 2>/dev/null)
}

parse_enclosure_temps() {
    echo "$SES_RAW" | grep "Temperature=" | grep -v "reserved" | sed 's/.*Temperature=\([0-9]*\).*/\1/'
}

parse_fans() {
    echo "$SES_RAW" | grep "Actual speed=" | grep -v "speed=0" | sed 's/.*Actual speed=\([0-9]*\).*/\1/'
}

parse_voltages() {
    echo "$SES_RAW" | grep "Voltage:" | sed 's/.*Voltage: \([0-9.]*\).*/\1/' | grep -v "^0\.00$"
}

parse_currents() {
    echo "$SES_RAW" | grep "Current:" | sed 's/.*Current: \([0-9.]*\).*/\1/' | grep -v "^0\.00$"
}

parse_disk_slots() {
    local count
    count=$(echo "$SES_RAW" | grep "Element type: Device slot" -A5 | grep -c "status: Noncritical\|status: OK") || count=0
    echo "$count"
}

get_disk_smart() {
    local disks
    disks=$(lsblk -dno NAME,TRAN 2>/dev/null | awk '$2=="sas" || $2=="sata" {print "/dev/"$1}')

    for disk in $disks; do
        [ -b "$disk" ] || continue

        local smart_out model temp health serial

        smart_out=$(smartctl -A -H -i "$disk" 2>/dev/null)
        if [ $? -gt 1 ]; then
            smart_out=$(smartctl -A -H -i -d sat "$disk" 2>/dev/null) || continue
        fi

        model=$(echo "$smart_out" | grep -i "Device Model\|Product:\|Model Number" | head -1 | sed 's/.*: *//' | xargs)
        serial=$(echo "$smart_out" | grep -i "Serial [Nn]umber" | head -1 | sed 's/.*: *//' | xargs)
        health=$(echo "$smart_out" | grep -i "SMART overall-health\|SMART Health Status" | head -1 | sed 's/.*: *//' | xargs)
        # SATA format: "194 Temperature_Celsius  0x0022  111  099  000  Old_age  Always  -  36"
        temp=$(echo "$smart_out" | awk '$1=="194" {print $10}' | head -1)
        # SAS format: "Current Drive Temperature:     36 C"
        if [ -z "$temp" ]; then
            temp=$(echo "$smart_out" | grep -i "Current Drive Temperature" | head -1 | grep -o '[0-9]*' | head -1)
        fi
        # NVMe/generic format: "Temperature:     36 Celsius"
        if [ -z "$temp" ]; then
            temp=$(echo "$smart_out" | grep -i "^Temperature:" | head -1 | grep -o '[0-9]*' | head -1)
        fi

        [ -z "$model" ] && model="unknown"
        [ -z "$serial" ] && serial="unknown"
        [ -z "$health" ] && health="unknown"
        [ -z "$temp" ] && temp="-"

        echo "${disk}|${model}|${serial}|${health}|${temp}"
    done
}

get_cpu_temps() {
    # Method 1: lm-sensors
    if command -v sensors >/dev/null 2>&1; then
        local cpu_temp
        cpu_temp=$(sensors 2>/dev/null | grep -E "Tctl|Tdie|Package id 0" | head -1 | grep -o '+[0-9.]*' | head -1 | tr -d '+')
        if [ -n "$cpu_temp" ]; then
            echo "CPU:${cpu_temp%.*}"
            return
        fi
    fi

    # Method 2: sysfs thermal zones
    for tz in /sys/class/thermal/thermal_zone*/; do
        [ -d "$tz" ] || continue
        local type temp_raw
        type=$(cat "${tz}type" 2>/dev/null) || continue
        temp_raw=$(cat "${tz}temp" 2>/dev/null) || continue
        case "$type" in
            *k10temp*|*coretemp*|*x86_pkg*)
                echo "CPU:$(( temp_raw / 1000 ))"
                return
                ;;
        esac
    done
}

get_nvme_temps() {
    for nvme_dev in /dev/nvme[0-9]n1; do
        [ -b "$nvme_dev" ] || continue
        local smart_out model temp
        smart_out=$(smartctl -A -i "$nvme_dev" 2>/dev/null) || continue
        model=$(echo "$smart_out" | grep "Model Number" | sed 's/.*: *//' | xargs)
        temp=$(echo "$smart_out" | grep "Temperature:" | head -1 | grep -o '[0-9]*' | head -1)
        [ -n "$temp" ] && echo "${nvme_dev}|${model:-unknown}|${temp}"
    done
}

# --- Terminal Output ---------------------------------------------------------

print_header() {
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    local num_enc=${#SES_DEVICES[@]}
    local enc_info="${num_enc} enclosure(s) found"
    echo -e "\n${BOLD}╔══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${BOLD}║        DS4246 & System Monitor  │  ${ts}        ║${NC}"
    echo -e "${BOLD}╚══════════════════════════════════════════════════════════════╝${NC}"
    echo -e "  ${DIM}SES devices: ${SES_DEVICES[*]}  (${enc_info})${NC}"
}

print_section() {
    local title="$1"
    local pad=$(( 56 - ${#title} ))
    [ $pad -lt 0 ] && pad=0
    local line=""
    local i=0
    while [ $i -lt $pad ]; do line="${line}─"; i=$((i+1)); done
    echo -e "\n${CYAN}${BOLD}── ${title} ${line}${NC}"
}

output_terminal_enclosure() {
    local dev="$1"
    local label="$2"   # e.g. " [/dev/sg0]" or ""

    if ! load_ses_raw "$dev"; then
        echo -e "  ${RED}Cannot read SES data from ${dev}${NC}"
        return
    fi

    # --- Enclosure Temperatures ---
    print_section "Enclosure Temperatures${label}"
    local temps
    temps=$(parse_enclosure_temps)
    if [ -n "$temps" ]; then
        local i=0 max_temp=0
        while IFS= read -r temp; do
            printf "  Sensor %-2d: %b\n" "$i" "$(colorize_temp "$temp" "$TEMP_WARN" "$TEMP_CRIT")"
            [ "$temp" -gt "$max_temp" ] 2>/dev/null && max_temp=$temp
            i=$((i+1))
        done <<< "$temps"
        echo -e "  ${DIM}Max: ${max_temp}°C | Sensors: ${i}${NC}"
    else
        echo -e "  ${DIM}No temperature data available${NC}"
    fi

    # --- Fans ---
    print_section "Fans${label}"
    local fans
    fans=$(parse_fans)
    if [ -n "$fans" ]; then
        local i=0
        while IFS= read -r rpm; do
            local status
            if [ "$rpm" -lt "$FAN_MIN_RPM" ] 2>/dev/null; then
                status="${RED}${rpm} rpm ✗${NC}"
            else
                status="${GREEN}${rpm} rpm ✓${NC}"
            fi
            printf "  Fan %-2d:    %b\n" "$i" "$status"
            i=$((i+1))
        done <<< "$fans"
    else
        echo -e "  ${DIM}No fan data available${NC}"
    fi

    # --- Power ---
    print_section "Power & Voltage${label}"
    local voltages
    voltages=$(parse_voltages)
    if [ -n "$voltages" ]; then
        local i=0
        while IFS= read -r volt; do
            local vl
            if [ $((i % 2)) -eq 0 ]; then
                vl="5V Rail"
            else
                vl="12V Rail"
            fi
            printf "  %-10s ${GREEN}%sV ✓${NC}\n" "$vl:" "$volt"
            i=$((i+1))
        done <<< "$voltages"
    fi

    local currents
    currents=$(parse_currents)
    if [ -n "$currents" ]; then
        local total_watts=0 i=0
        while IFS= read -r amp; do
            local watts
            if [ $((i % 2)) -eq 0 ]; then
                watts=$(awk "BEGIN {printf \"%d\", $amp * 5}")
            else
                watts=$(awk "BEGIN {printf \"%d\", $amp * 12}")
            fi
            total_watts=$((total_watts + watts))
            i=$((i+1))
        done <<< "$currents"
        printf "  %-10s ${BOLD}~${total_watts}W${NC}\n" "Power:"
    fi

    # --- Disk Slots ---
    print_section "Disk Slots${label}"
    local slot_count
    slot_count=$(parse_disk_slots)
    echo -e "  Populated: ${BOLD}${slot_count}/24${NC} slots"
}

output_terminal() {
    print_header

    local num_enc=${#SES_DEVICES[@]}
    for dev in "${SES_DEVICES[@]}"; do
        local label=""
        [ $num_enc -gt 1 ] && label=" [${dev}]"
        output_terminal_enclosure "$dev" "$label"
    done

    # --- Disk SMART (system-wide) ---
    print_section "Disk SMART Health"
    local smart_data
    smart_data=$(get_disk_smart)
    if [ -n "$smart_data" ]; then
        printf "  ${DIM}%-10s %-28s %-8s %s${NC}\n" "Device" "Model" "Temp" "Health"
        while IFS='|' read -r dev model serial health temp; do
            local temp_str health_str
            if [ "$temp" != "-" ] && [ -n "$temp" ]; then
                temp_str=$(colorize_temp "$temp" "$DISK_TEMP_WARN" "$DISK_TEMP_CRIT")
            else
                temp_str="${DIM}N/A${NC}"
            fi
            if echo "$health" | grep -qi "PASSED\|OK"; then
                health_str="${GREEN}PASSED${NC}"
            elif [ "$health" != "unknown" ]; then
                health_str="${RED}${health}${NC}"
            else
                health_str="${DIM}N/A${NC}"
            fi
            printf "  %-10s %-28s %b  %b\n" "$(basename "$dev")" "${model:0:28}" "$temp_str" "$health_str"
        done <<< "$smart_data"
    else
        echo -e "  ${DIM}No disks found or smartctl not available${NC}"
    fi

    # --- System Temps ---
    print_section "System Temperatures"
    local cpu_temps
    cpu_temps=$(get_cpu_temps)
    if [ -n "$cpu_temps" ]; then
        while IFS=':' read -r label temp; do
            printf "  %-12s %b\n" "${label}:" "$(colorize_temp "$temp" "$CPU_TEMP_WARN" 95)"
        done <<< "$cpu_temps"
    else
        echo -e "  ${DIM}CPU: No sensor data (install lm-sensors)${NC}"
    fi

    local nvme_temps
    nvme_temps=$(get_nvme_temps)
    if [ -n "$nvme_temps" ]; then
        while IFS='|' read -r dev model temp; do
            printf "  %-12s %b  ${DIM}(%s)${NC}\n" "NVMe:" "$(colorize_temp "$temp" "$NVME_TEMP_WARN" 80)" "${model:0:30}"
        done <<< "$nvme_temps"
    fi

    echo ""
}

# --- JSON Output -------------------------------------------------------------

json_escape() {
    printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

output_json_enclosure() {
    local dev="$1"
    local first_entry="$2"   # "true" / "false" for comma handling

    [ "$first_entry" = "true" ] || printf ','

    if ! load_ses_raw "$dev"; then
        printf '{"device":"%s","error":"cannot read SES data"}' "$(json_escape "$dev")"
        return
    fi

    printf '{\n'
    printf '    "device": "%s",\n' "$(json_escape "$dev")"
    printf '    "model": "NetApp DS4246",\n'

    local slot_count
    slot_count=$(parse_disk_slots)
    printf '    "slots_populated": %s,\n' "$slot_count"
    printf '    "slots_total": 24,\n'

    # Temperatures
    printf '    "temperatures": ['
    local temps first=true i=0
    temps=$(parse_enclosure_temps)
    if [ -n "$temps" ]; then
        while IFS= read -r temp; do
            [ "$first" = true ] || printf ','
            local status="ok"
            [ "$temp" -ge "$TEMP_CRIT" ] 2>/dev/null && status="critical"
            [ "$temp" -ge "$TEMP_WARN" ] 2>/dev/null && [ "$temp" -lt "$TEMP_CRIT" ] 2>/dev/null && status="warning"
            printf '{"sensor":%d,"temperature":%d,"status":"%s"}' "$i" "$temp" "$status"
            first=false
            i=$((i+1))
        done <<< "$temps"
    fi
    printf '],\n'

    # Fans
    printf '    "fans": ['
    local fans
    fans=$(parse_fans)
    first=true i=0
    if [ -n "$fans" ]; then
        while IFS= read -r rpm; do
            [ "$first" = true ] || printf ','
            local status="ok"
            [ "$rpm" -lt "$FAN_MIN_RPM" ] 2>/dev/null && status="warning"
            printf '{"fan":%d,"rpm":%d,"status":"%s"}' "$i" "$rpm" "$status"
            first=false
            i=$((i+1))
        done <<< "$fans"
    fi
    printf '],\n'

    # Voltages
    printf '    "voltages": ['
    local voltages
    voltages=$(parse_voltages)
    first=true i=0
    if [ -n "$voltages" ]; then
        while IFS= read -r volt; do
            [ "$first" = true ] || printf ','
            local rail="5v"
            [ $((i % 2)) -eq 1 ] && rail="12v"
            printf '{"rail":"%s","voltage":%s}' "$rail" "$volt"
            first=false
            i=$((i+1))
        done <<< "$voltages"
    fi
    printf '],\n'

    # Power
    local total_watts=0
    local currents
    currents=$(parse_currents)
    if [ -n "$currents" ]; then
        i=0
        while IFS= read -r amp; do
            local watts
            if [ $((i % 2)) -eq 0 ]; then
                watts=$(awk "BEGIN {printf \"%d\", $amp * 5}")
            else
                watts=$(awk "BEGIN {printf \"%d\", $amp * 12}")
            fi
            total_watts=$((total_watts + watts))
            i=$((i+1))
        done <<< "$currents"
    fi
    printf '    "power_watts": %d\n' "$total_watts"
    printf '  }'
}

output_json() {
    local ts
    ts=$(date -u '+%Y-%m-%dT%H:%M:%SZ')

    printf '{\n'
    printf '  "timestamp": "%s",\n' "$ts"
    printf '  "enclosure_count": %d,\n' "${#SES_DEVICES[@]}"
    printf '  "enclosures": ['

    local first=true
    for dev in "${SES_DEVICES[@]}"; do
        output_json_enclosure "$dev" "$first"
        first=false
    done

    printf '],\n'

    # Disks (system-wide)
    printf '  "disks": ['
    local smart_data
    smart_data=$(get_disk_smart)
    first=true
    if [ -n "$smart_data" ]; then
        while IFS='|' read -r dev model serial health temp; do
            [ "$first" = true ] || printf ','
            local health_status="unknown"
            echo "$health" | grep -qi "PASSED\|OK" && health_status="ok"
            echo "$health" | grep -qi "FAILED" && health_status="failed"
            [ "$temp" = "-" ] && temp="null"
            printf '{"device":"%s","model":"%s","serial":"%s","health":"%s","temperature":%s}' \
                "$(json_escape "$dev")" "$(json_escape "$model")" "$(json_escape "$serial")" "$health_status" "$temp"
            first=false
        done <<< "$smart_data"
    fi
    printf '],\n'

    # System
    printf '  "system": {\n'

    printf '    "cpu": ['
    local cpu_temps
    cpu_temps=$(get_cpu_temps)
    first=true
    if [ -n "$cpu_temps" ]; then
        while IFS=':' read -r label temp; do
            [ "$first" = true ] || printf ','
            printf '{"label":"%s","temperature":%s}' "$label" "${temp%.*}"
            first=false
        done <<< "$cpu_temps"
    fi
    printf '],\n'

    printf '    "nvme": ['
    local nvme_temps
    nvme_temps=$(get_nvme_temps)
    first=true
    if [ -n "$nvme_temps" ]; then
        while IFS='|' read -r dev model temp; do
            [ "$first" = true ] || printf ','
            printf '{"device":"%s","model":"%s","temperature":%s}' \
                "$(json_escape "$dev")" "$(json_escape "$model")" "${temp:--1}"
            first=false
        done <<< "$nvme_temps"
    fi
    printf ']\n'

    printf '  }\n'
    printf '}\n'
}

# --- Modes -------------------------------------------------------------------

mode_watch() {
    while true; do
        clear
        # Re-discover on each iteration in case devices change
        SES_DEVICES=()
        collect_ses_data || { sleep "$REFRESH_INTERVAL"; continue; }
        if [ "$OUTPUT_FORMAT" = "json" ]; then
            output_json | tee "$JSON_OUTPUT_FILE"
        else
            output_terminal
            echo -e "${DIM}  Auto-refresh every ${REFRESH_INTERVAL}s | Ctrl+C to exit${NC}"
        fi
        sleep "$REFRESH_INTERVAL"
    done
}

mode_cron() {
    mkdir -p "$LOG_DIR"
    collect_ses_data || return 1
    echo "SES devices: ${SES_DEVICES[*]}" >&2
    output_terminal | sed 's/\x1b\[[0-9;]*m//g' >> "${LOG_DIR}/monitor_$(date +%Y%m%d).log"
    output_json > "$JSON_OUTPUT_FILE"
    output_json >> "${LOG_DIR}/monitor_$(date +%Y%m%d).json"
    find "$LOG_DIR" -name "monitor_*.log" -mtime +"$LOG_RETENTION_DAYS" -delete 2>/dev/null || true
    find "$LOG_DIR" -name "monitor_*.json" -mtime +"$LOG_RETENTION_DAYS" -delete 2>/dev/null || true
}

# --- Main --------------------------------------------------------------------

main() {
    local mode="terminal"
    OUTPUT_FORMAT="terminal"

    while [ $# -gt 0 ]; do
        case "$1" in
            -t|--terminal)  OUTPUT_FORMAT="terminal"; shift ;;
            -j|--json)      OUTPUT_FORMAT="json"; shift ;;
            -w|--watch)     mode="watch"; shift ;;
            -c|--cron)      mode="cron"; shift ;;
            -d|--device)    SES_DEVICE="$2"; shift 2 ;;
            -i|--interval)  REFRESH_INTERVAL="$2"; shift 2 ;;
            -h|--help)      usage ;;
            *)              echo "Unknown option: $1"; usage ;;
        esac
    done

    check_dependencies

    case "$mode" in
        terminal)
            collect_ses_data || exit 1
            if [ "$OUTPUT_FORMAT" = "json" ]; then
                output_json
            else
                output_terminal
            fi
            ;;
        watch)  mode_watch ;;
        cron)   mode_cron ;;
    esac
}

main "$@"
