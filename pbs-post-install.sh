#!/bin/bash
# =============================================================================
#   PBS Post-Install  ·  Proxmox Backup Server + Synology iSCSI
# =============================================================================
# Safe PBS post-install script with iSCSI setup, so you can back up via iSCSI
# to your Synology NAS.
# 
# Thanks to Derek Seaman's Tech Blog who inspired me to make this.
#
# Version 1.17.0  22/12-2026
# Author MorphyDK
# License MIT
#
# Usage:  ./pbs-post-install.sh              interactive installer
#         ./pbs-post-install.sh --status     health dashboard (no changes)
#         ./pbs-post-install.sh --fix-login  re-enter the CHAP login of an installed target
#         ./pbs-post-install.sh --add-drive  connect one more Synology LUN
#         ./pbs-post-install.sh --remove-drive  take a drive away again
#         ./pbs-post-install.sh --refresh-monitor  give existing drives the monitor script of this version
#         ./pbs-post-install.sh --web        browser guide (the same installation in 4 steps with progress)
#         ./pbs-post-install.sh --panel      control panel in your browser: live overview, drives menu, safe buttons
#         ./pbs-post-install.sh --offsite    offsite copy of your backups to Backblaze B2 (add --dry-run to just look)
#         ./pbs-post-install.sh --uninstall  remove everything this installer set up (backups on the Synology stay)
#         ./pbs-post-install.sh --dry-run    with the installer, --add-drive, --remove-drive, --refresh-monitor or --uninstall: change nothing
#         ./pbs-post-install.sh --motd       install / update only the login screen
#         ./pbs-post-install.sh --motd-remove  remove the login screen again
#         ./pbs-post-install.sh --motd-update  install this file as the login screen, keeps settings
#         ./pbs-post-install.sh --help
#
# What changed in each version: https://github.com/MorphyDK/pbs-synology-iscsi/releases

set -eE
export LC_ALL=C.UTF-8

VERSION="1.17.0"
LOG_FILE="/var/log/pbs-post-install.log"
FS_LABEL="pbs-data"
FOUR_TIB=4398046511104
# How long the kernel waits for a lost iSCSI connection before it reports I/O
# errors (open-iscsi default: 120). 600 = 10 minutes, enough for a DSM update.
REPLACEMENT_TIMEOUT=600
DS_CFG="${DS_CFG:-/etc/proxmox-backup/datastore.cfg}"

# ---------------------------------------------------------------------------
# Colours
# ---------------------------------------------------------------------------
RED=$'\e[1;31m'
GREEN=$'\e[1;32m'
YELLOW=$'\e[1;33m'
BLUE=$'\e[1;34m'
MAGENTA=$'\e[1;35m'
CYAN=$'\e[1;36m'
WHITE=$'\e[1;37m'
DIM=$'\e[2m'
BOLD=$'\e[1m'
NC=$'\e[0m'
# Readline-safe versions (so line editing in prompts does not get confused)
P_RED=$'\001'"$RED"$'\002'
P_CYAN=$'\001'"$CYAN"$'\002'
P_WHITE=$'\001'"$WHITE"$'\002'
P_DIM=$'\001'"$DIM"$'\002'
P_NC=$'\001'"$NC"$'\002'

if [[ "$(tput colors 2>/dev/null || echo 8)" -ge 256 ]]; then
    GRAD=($'\e[38;5;51m' $'\e[38;5;45m' $'\e[38;5;39m' $'\e[38;5;33m' $'\e[38;5;27m' $'\e[38;5;21m')
else
    GRAD=("$CYAN" "$CYAN" "$CYAN" "$BLUE" "$BLUE" "$BLUE")
fi
RULE=$(printf '━%.0s' $(seq 1 64))
PANEL_C="$BLUE"

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------
PHASE="setup"
INSTALL_STARTED=0
INSTALL_START=0
NEED_REBOOT=0
APT_UPDATED=0
APT_WARN=""
DO_REPO=1
DO_UPGRADE=1
DO_ISCSI=1
DO_DS=1
DO_NAG=0              # off by default: hiding the subscription popup is opt-in
DO_MOTD=1
DRY_RUN=0            # 1 = --dry-run: show what would happen, change nothing
DRY_OFFLINE=0        # 1 = dry run on a server without the iSCSI tools: no Synology test, you describe the LUN
ADD_DRIVE=0          # 1 = --add-drive: only connect another drive (no repo/upgrade/popup/login-screen steps)
MOTD_MODE="prompt"   # prompt | dashboard | live
GUIDE_DONE=0
declare -a NOTES=()
OS_CODENAME=""
OS_PRETTY=""
PBS_VERSION=""
HOST_IP=""
HOST_NAME=""
INITIATOR_IQN=""
REUSE_OK=""

PORTAL_IP=""
TARGET_IQN=""
CHAP_MODE=1
CHAP_USER=""
CHAP_PASS=""
declare -a DISCOVERED_TARGETS=()
declare -a NODES_CREATED=()
PROBE_SESSION=0
PROBE_TMP=""
LOGIN_RC=0

CHAP_KEEP=0          # 1 = keep the CHAP login already stored in the node record
NODE_PREEXISTED=0
declare -a KNOWN_NODES=()
NOTIFY_MODE="none"   # none | url | mail
NOTIFY_URL=""
NOTIFY_MAIL=""
SELF_CMD=""

DEVICE_PATH=""
declare -a LUN_DEVS=()
LUN_SIZE=""
LUN_SIZE_H=""
LUN_WWN=""
LUN_SERIAL=""
LUN_NUM=""
LUN_MODEL=""
LUN_DISCARD=0
LUN_PROV=""
LUN_EMPTY=0
LUN_LAYOUT=""
PROBE_NODE=""
PROBE_FS=""
PROBE_UUID=""
PROBE_OTHER=""
PROBE_MOUNTED_AT=""
PROBE_INSPECTED=0
PROBE_PBS=0
PROBE_PBS_SUB=""
PROBE_GROUPS=0
PROBE_LATEST=""
PROBE_USED=""
PROBE_FILES=0

DISK_ACTION=""      # new | format | keep | mounted
FS_TYPE="ext4"
MOUNT_PATH=""
DS_NAME=""
DS_PATH=""
DS_REUSE=0
DS_SKIP=0

PARTITION=""
UUID=""
FSTAB_ENTRY=""
ISCSI_SERVICE=""
CHECK_ISCSI_SCRIPT=""
BG_PID=""
RUN_RC=0
KEY=""
CURRENT_TASK="starting up"
CURRENT_STEP=-1

APT_ENV=(env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a APT_LISTCHANGES_FRONTEND=none)
APT_OPTS=(-y -q -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

# ---------------------------------------------------------------------------
# Setup stepper + install checklist
# ---------------------------------------------------------------------------
SETUP_NAMES=("Welcome" "Options" "iSCSI tools" "Synology guide" "Connection" "LUN & filesystem" "Mount, datastore, extras" "Review")

STEP_NAMES=(
    "APT repositories"
    "System upgrade"
    "Connect to iSCSI target"
    "Prepare disk"
    "Mount via /etc/fstab"
    "Monitoring & boot order"
    "PBS datastore"
    "Subscription popup"
    "Login screen (MOTD)"
    "Finish"
)
S_REPO=0; S_UPG=1; S_CONN=2; S_DISK=3; S_MOUNT=4; S_MON=5; S_DS=6; S_NAG=7; S_MOTD=8; S_FIN=9
TOTAL_STEPS=${#STEP_NAMES[@]}
BAR_WIDTH=36
declare -a STEP_STATUS STEP_DETAIL
for (( _i = 0; _i < TOTAL_STEPS; _i++ )); do
    STEP_STATUS[_i]="pending"
    STEP_DETAIL[_i]=""
done

# ---------------------------------------------------------------------------
# Terminal helpers
# ---------------------------------------------------------------------------
hide_cursor() { if [[ -t 1 ]]; then printf '\e[?25l'; fi; }
show_cursor() { if [[ -t 1 ]]; then printf '\e[?25h'; fi; }

term_cols() {
    local c
    c=$(tput cols 2>/dev/null || echo 80)
    if ! [[ "$c" =~ ^[0-9]+$ ]]; then c=80; fi
    echo "$c"
}

term_rows() {
    local r
    r=$(tput lines 2>/dev/null || echo 24)
    if ! [[ "$r" =~ ^[0-9]+$ ]]; then r=24; fi
    echo "$r"
}

# Seconds from a monotonic clock (/proc/uptime). Bash's own $SECONDS follows the wall
# clock, so it jumps when time sync corrects the clock of a VM in the middle of the install.
MONO=0
mono() {
    local u
    read -r u _ < /proc/uptime || u=0
    MONO=${u%.*}
}

trunc() {
    local s="$1" w="$2"
    if (( w < 4 )); then w=4; fi
    if (( ${#s} > w )); then
        printf '%s…' "${s:0:w-1}"
    else
        printf '%s' "$s"
    fi
}

# ---------------------------------------------------------------------------
# Screens
# ---------------------------------------------------------------------------
render_banner() {
    local i
    local -a art=(
        "██████╗ ██████╗ ███████╗"
        "██╔══██╗██╔══██╗██╔════╝"
        "██████╔╝██████╔╝███████╗"
        "██╔═══╝ ██╔══██╗╚════██║"
        "██║     ██████╔╝███████║"
        "╚═╝     ╚═════╝ ╚══════╝"
    )
    local -a side=(
        ""
        "${WHITE}Post-Install${NC}  ${DIM}v${VERSION}${NC}"
        "${CYAN}Proxmox Backup Server${NC}"
        "${DIM}+ Synology iSCSI LUN${NC}"
        "${DIM}by MorphyDK${NC}"
        ""
    )
    echo
    for (( i = 0; i < 6; i++ )); do
        printf '   %s%s%s   %s\n' "${GRAD[i]}" "${art[i]}" "$NC" "${side[i]}"
    done
    echo "  ${CYAN}${RULE}${NC}"
}

render_header() {
    printf '\033[2J\033[H'
    echo "${CYAN}${RULE}${NC}"
    echo "  ${WHITE}PBS Post-Install${NC}  ${DIM}v${VERSION} · Proxmox Backup Server + Synology iSCSI${NC}"
    echo "${CYAN}${RULE}${NC}"
}

render_setup() {
    local idx="$1" i n dots=""
    n=${#SETUP_NAMES[@]}
    CURRENT_TASK="Setup: ${SETUP_NAMES[idx]}"
    render_header
    for (( i = 0; i < n; i++ )); do
        if (( i < idx )); then
            dots+="${GREEN}●${NC}"
        elif (( i == idx )); then
            dots+="${CYAN}◉${NC}"
        else
            dots+="${DIM}○${NC}"
        fi
        if (( i < n - 1 )); then
            dots+="${DIM}─${NC}"
        fi
    done
    echo
    printf '  %sSetup%s  %s  %sstep %d of %d%s\n' "$WHITE" "$NC" "$dots" "$DIM" $(( idx + 1 )) "$n" "$NC"
    printf '  %s%s%s%s\n\n' "$BOLD" "$CYAN" "${SETUP_NAMES[idx]}" "$NC"
}

count_done() {
    local n=0 s
    for s in "${STEP_STATUS[@]}"; do
        if [[ "$s" == "done" || "$s" == "skipped" ]]; then
            n=$(( n + 1 ))
        fi
    done
    echo "$n"
}

draw_bar() {
    local done_steps pct filled empty colour bar_full bar_empty
    done_steps=$(count_done)
    pct=$(( done_steps * 100 / TOTAL_STEPS ))
    filled=$(( done_steps * BAR_WIDTH / TOTAL_STEPS ))
    empty=$(( BAR_WIDTH - filled ))
    colour="$GREEN"
    if (( pct < 34 )); then
        colour="$RED"
    elif (( pct < 67 )); then
        colour="$YELLOW"
    fi
    bar_full=$(printf '%*s' "$filled" '' | sed 's/ /█/g')
    bar_empty=$(printf '%*s' "$empty" '' | sed 's/ /░/g')
    printf '  %sProgress%s %s[%s%s]%s %s%3d%%%s %s(%d/%d steps)%s\n' \
        "$WHITE" "$NC" "$colour" "$bar_full" "$bar_empty" "$NC" "$colour" "$pct" "$NC" "$DIM" "$done_steps" "$TOTAL_STEPS" "$NC"
}

render_screen() {
    local i icon colour el
    render_header
    echo
    draw_bar
    mono
    el=$(( MONO - INSTALL_START ))
    printf '  %sElapsed %02d:%02d%s\n\n' "$DIM" $(( el / 60 )) $(( el % 60 )) "$NC"
    for (( i = 0; i < TOTAL_STEPS; i++ )); do
        case "${STEP_STATUS[i]}" in
            done)    icon="✔"; colour="$GREEN" ;;
            running) icon="►"; colour="$CYAN" ;;
            skipped) icon="↷"; colour="$YELLOW" ;;
            failed)  icon="✘"; colour="$RED" ;;
            *)       icon="○"; colour="$DIM" ;;
        esac
        printf '  %s%s %-26s%s' "$colour" "$icon" "${STEP_NAMES[i]}" "$NC"
        if [[ -n "${STEP_DETAIL[i]}" ]]; then
            printf ' %s%s%s' "$DIM" "${STEP_DETAIL[i]}" "$NC"
        fi
        printf '\n'
    done
    echo
}

begin_step()  { CURRENT_STEP=$1; STEP_STATUS[$1]="running"; CURRENT_TASK="${STEP_NAMES[$1]}"; render_screen; }
finish_step() { STEP_STATUS[$1]="done"; STEP_DETAIL[$1]="${2:-}"; }
skip_step()   { STEP_STATUS[$1]="skipped"; STEP_DETAIL[$1]="${2:-skipped}"; }
fail_step()   { STEP_STATUS[$1]="failed"; STEP_DETAIL[$1]="${2:-}"; NOTES+=("${STEP_NAMES[$1]}: ${2:-failed}"); log_msg "FAIL  ${STEP_NAMES[$1]}: ${2:-}"; }

# ---------------------------------------------------------------------------
# Messages and panels
# ---------------------------------------------------------------------------
# Every message is also written to the log (without colours)
log_msg() {
    printf '%s  %s\n' "$(date '+%F %T')" "$*" | sed 's/\x1b\[[0-9;]*m//g' >> "$LOG_FILE" 2>/dev/null || true
}
# During the installation, warnings and errors are also collected for the finish screen
add_note() {
    if [[ "$PHASE" == "install" ]]; then
        NOTES+=("$*")
    fi
}
info()  { echo "  ${BLUE}ℹ${NC} $*"; log_msg "INFO  $*"; }
ok()    { echo "  ${GREEN}✔${NC} $*"; log_msg "OK    $*"; }
warn()  { echo "  ${YELLOW}⚠ $*${NC}"; log_msg "WARN  $*"; add_note "$*"; }
err()   { echo "  ${RED}✘ $*${NC}"; log_msg "ERROR $*"; add_note "$*"; }
note()  { echo "  ${BLUE}ℹ${NC} $*"; log_msg "NOTE  $*"; add_note "$*"; }
fatal() { show_cursor; log_msg "FATAL $*"; echo -e "\n  ${RED}✘ $*${NC}" >&2; echo "  ${DIM}Log: ${LOG_FILE}${NC}" >&2; exit 1; }

panel_top()    { PANEL_C="${2:-$BLUE}"; printf '  %s╭─%s %s%s%s\n' "$PANEL_C" "$NC" "$WHITE" "$1" "$NC"; }
panel_line()   { printf '  %s│%s %s\n' "$PANEL_C" "$NC" "$*"; }
panel_blank()  { printf '  %s│%s\n' "$PANEL_C" "$NC"; }
panel_bottom() { printf '  %s╰─%s\n' "$PANEL_C" "$NC"; PANEL_C="$BLUE"; }
kv()           { printf '  %s│%s %s%-14s%s %s\n' "$PANEL_C" "$NC" "$DIM" "$1" "$NC" "$2"; }

# ---------------------------------------------------------------------------
# Traps
# ---------------------------------------------------------------------------
cleanup() {
    local n
    show_cursor
    stty echo 2>/dev/null || true
    if [[ -n "$PROBE_TMP" ]]; then
        umount "$PROBE_TMP" >/dev/null 2>&1 || true
        rmdir "$PROBE_TMP" >/dev/null 2>&1 || true
    fi
    if [[ $INSTALL_STARTED -eq 0 ]]; then
        # Setup was cancelled: leave the system as we found it
        if [[ $PROBE_SESSION -eq 1 ]]; then
            iscsiadm -m node -T "$TARGET_IQN" -p "$PORTAL_IP" --logout >/dev/null 2>&1 || true
        fi
        for n in "${NODES_CREATED[@]}"; do
            iscsiadm -m node -T "${n%%|*}" -p "${n#*|}" -o delete >/dev/null 2>&1 || true
        done
    fi
}
trap cleanup EXIT

on_error() {
    show_cursor
    if [[ "$PHASE" == "install" && $CURRENT_STEP -ge 0 ]]; then
        STEP_STATUS[CURRENT_STEP]="failed"
    fi
    echo -e "\n  ${RED}✘ Script failed on line $1 during: ${CURRENT_TASK}${NC}" >&2
    echo "  ${DIM}Log: ${LOG_FILE}${NC}" >&2
}
trap 'on_error $LINENO' ERR

on_interrupt() {
    if [[ "${WEB_MODE:-0}" -eq 1 ]]; then exit 130; fi
    echo
    warn "Interrupted - waiting for the running task to finish safely..."
    if [[ -n "${BG_PID:-}" ]]; then
        wait "$BG_PID" 2>/dev/null || true
    fi
    echo "  ${YELLOW}Stopped by user.${NC}"
    exit 130
}
trap on_interrupt INT TERM

quit_clean() {
    show_cursor
    echo
    echo "  ${YELLOW}Setup cancelled - no disks were touched.${NC}"
    echo
    exit 0
}

# ---------------------------------------------------------------------------
# Input widgets
# ---------------------------------------------------------------------------
read_key() {
    local k="" rest=""
    IFS= read -rsn1 k || true
    if [[ "$k" == $'\e' ]]; then
        IFS= read -rsn2 -t 0.05 rest || true
        k+="$rest"
    fi
    case "$k" in
        $'\e[A'|$'\eOA'|k|K) KEY="up" ;;
        $'\e[B'|$'\eOB'|j|J) KEY="down" ;;
        "")                  KEY="enter" ;;
        " ")                 KEY="space" ;;
        [1-9])               KEY="num$k" ;;
        *)                   KEY="other" ;;
    esac
}

# menu_select VAR default_index "Label|hint" "Label|hint" ...   -> VAR = chosen index
menu_select() {
    local __var="$1" sel="$2"
    shift 2
    local -a labels=() hints=()
    local item n i cols first=1 d
    for item in "$@"; do
        labels+=("${item%%|*}")
        if [[ "$item" == *"|"* ]]; then
            hints+=("${item#*|}")
        else
            hints+=("")
        fi
    done
    n=${#labels[@]}
    cols=$(term_cols)
    echo
    printf '  %s↑/↓ choose · Enter select%s\n' "$DIM" "$NC"
    hide_cursor
    while true; do
        if [[ $first -eq 0 ]]; then
            printf '\e[%dA' $(( n + 1 ))
        fi
        first=0
        for (( i = 0; i < n; i++ )); do
            if [[ $i -eq $sel ]]; then
                printf '\r\e[K  %s❯ %d%s  %s%s%s\n' "$CYAN" $(( i + 1 )) "$NC" "$WHITE" "${labels[i]}" "$NC"
            else
                printf '\r\e[K    %s%d%s  %s\n' "$DIM" $(( i + 1 )) "$NC" "${labels[i]}"
            fi
        done
        printf '\r\e[K       %s%s%s\n' "$DIM" "$(trunc "${hints[sel]}" $(( cols - 9 )))" "$NC"
        read_key
        case "$KEY" in
            up)    sel=$(( (sel - 1 + n) % n )) ;;
            down)  sel=$(( (sel + 1) % n )) ;;
            enter) break ;;
            num*)
                d=${KEY#num}
                if (( d >= 1 && d <= n )); then sel=$(( d - 1 )); fi
                ;;
        esac
    done
    show_cursor
    printf -v "$__var" '%s' "$sel"
}

# Uses the global arrays CL_LABELS, CL_HINTS and CL_STATE (1 = on)
checklist_select() {
    local n i sel=0 first=1 cols box d
    n=${#CL_LABELS[@]}
    cols=$(term_cols)
    printf '  %s↑/↓ move · Space toggle · Enter continue%s\n\n' "$DIM" "$NC"
    hide_cursor
    while true; do
        if [[ $first -eq 0 ]]; then
            printf '\e[%dA' $(( n + 2 ))
        fi
        first=0
        for (( i = 0; i < n; i++ )); do
            if [[ ${CL_STATE[i]} -eq 1 ]]; then
                box="${GREEN}[✔]${NC}"
            else
                box="${DIM}[ ]${NC}"
            fi
            if [[ $i -eq $sel ]]; then
                printf '\r\e[K  %s❯%s %s %s%s%s\n' "$CYAN" "$NC" "$box" "$WHITE" "${CL_LABELS[i]}" "$NC"
            else
                printf '\r\e[K    %s %s\n' "$box" "${CL_LABELS[i]}"
            fi
        done
        printf '\r\e[K\n'
        printf '\r\e[K    %s%s%s\n' "$YELLOW" "$(trunc "${CL_HINTS[sel]}" $(( cols - 6 )))" "$NC"
        read_key
        case "$KEY" in
            up)    sel=$(( (sel - 1 + n) % n )) ;;
            down)  sel=$(( (sel + 1) % n )) ;;
            space) CL_STATE[sel]=$(( 1 - CL_STATE[sel] )) ;;
            enter) break ;;
            num*)
                d=${KEY#num}
                if (( d >= 1 && d <= n )); then
                    sel=$(( d - 1 ))
                    CL_STATE[sel]=$(( 1 - CL_STATE[sel] ))
                fi
                ;;
        esac
    done
    show_cursor
}

# ask_yn "Question" [danger] [default y|n]   -> exit status 0 = yes
ask_yn() {
    local q="$1" danger="${2:-}" def="${3:-n}" reply hint prompt
    if [[ "$def" == "y" ]]; then hint="[Y/n]"; else hint="[y/N]"; fi
    if [[ -n "$danger" ]]; then
        prompt="  ${P_RED}⚠ ${q}${P_NC} ${P_DIM}${hint}${P_NC} "
    else
        prompt="  ${P_CYAN}?${P_NC} ${P_WHITE}${q}${P_NC} ${P_DIM}${hint}${P_NC} "
    fi
    read -e -r -p "$prompt" reply
    reply="${reply:-$def}"
    [[ "$reply" =~ ^[Yy]$ ]]
}

# ask_input VAR "Label" ["hint"] ["default"]
ask_input() {
    local __var="$1" label="$2" hint="${3:-}" def="${4:-}" val
    if [[ -n "$hint" ]]; then
        echo "    ${DIM}${hint}${NC}"
    fi
    read -e -r -i "$def" -p "  ${P_CYAN}➜${P_NC} ${P_WHITE}${label}:${P_NC} " val
    printf -v "$__var" '%s' "$val"
}

# ask_required VAR "Label" ["hint"] ["default"]  - repeats until non-empty
ask_required() {
    local __name="$1"
    while true; do
        ask_input "$@"
        if [[ -n "${!__name}" ]]; then
            return 0
        fi
        err "This field cannot be empty."
    done
}

# ask_secret VAR "Label"  - hidden input, repeats until non-empty
ask_secret() {
    local __var="$1" label="$2" val=""
    while true; do
        printf '  %s➜%s %s%s:%s %s(hidden)%s ' "$CYAN" "$NC" "$WHITE" "$label" "$NC" "$DIM" "$NC"
        read -r -s val
        echo
        if [[ -n "$val" ]]; then
            break
        fi
        err "This field cannot be empty."
    done
    printf -v "$__var" '%s' "$val"
}

press_enter() {
    local _x
    read -r -s -p "  ${DIM}Press Enter to continue...${NC}" _x || true
    echo
}

confirm_erase() {
    local ans
    echo
    echo "  ${RED}⚠  Formatting permanently deletes EVERYTHING on this ${LUN_SIZE_H} LUN.${NC}"
    if [[ $PROBE_PBS -eq 1 ]]; then
        echo "  ${RED}   That includes the PBS datastore with ${PROBE_GROUPS} backup group(s).${NC}"
    fi
    read -e -r -p "  ${P_WHITE}Type ${P_RED}ERASE${P_WHITE} to confirm, or press Enter to go back:${P_NC} " ans
    [[ "$ans" == "ERASE" ]]
}

# ---------------------------------------------------------------------------
# Quiet command runner: hides output, shows a spinner, logs to $LOG_FILE
# (the command line itself is NOT logged, so secrets never end up in the log)
# ---------------------------------------------------------------------------
_run_with_spinner() {
    local desc="$1"
    shift
    local frames=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏) i=0 start el
    local sz last_sz=-1 last_change last_line="" stall cols room extra="" colour
    { echo; echo "=== $(date '+%F %T')  $desc"; } >> "$LOG_FILE"
    hide_cursor
    mono; start=$MONO; last_change=$MONO
    "$@" </dev/null >> "$LOG_FILE" 2>&1 &
    BG_PID=$!
    cols=$(term_cols)
    while kill -0 "$BG_PID" 2>/dev/null; do
        # About once a second: has the command printed anything new?
        if (( i % 8 == 0 )); then
            sz=$(stat -c %s "$LOG_FILE" 2>/dev/null || echo 0)
            if [[ "$sz" != "$last_sz" ]]; then
                last_sz=$sz
                last_change=$MONO
                # Progress meters (mkfs) redraw one line with \r and backspaces: show the newest value
                # shellcheck disable=SC2020
                last_line=$(tail -c 400 "$LOG_FILE" 2>/dev/null | tr '\b\r' '\n\n' | tr -cd '[:print:]\n' \
                    | grep -v '^[[:space:]]*$' | tail -n 1 | sed 's/^[[:space:]]*//')
                if [[ "$last_line" =~ ^([0-9]+)/([0-9]+)$ && ${BASH_REMATCH[2]} -gt 0 ]]; then
                    last_line="progress ${last_line} ($(( BASH_REMATCH[1] * 100 / BASH_REMATCH[2] ))%)"
                fi
            fi
        fi
        mono
        el=$(( MONO - start ))
        stall=$(( MONO - last_change ))
        room=$(( cols - ${#desc} - 18 ))
        extra=""
        colour="$DIM"
        if (( stall >= 300 )); then
            colour="$YELLOW"
            extra=" ⚠ no output for $(( stall / 60 )) min - may be stuck (log: ${LOG_FILE})"
        elif [[ -n "$last_line" ]]; then
            extra=" · ${last_line}"
        fi
        if (( room > 8 )); then
            extra=$(trunc "$extra" "$room")
        else
            extra=""
        fi
        printf '\r  %s%s%s %s %s(%02d:%02d)%s%s%s%s\033[K' "$CYAN" "${frames[i % 10]}" "$NC" "$desc" \
            "$DIM" $(( el / 60 )) $(( el % 60 )) "$NC" "$colour" "$extra" "$NC"
        i=$(( i + 1 ))
        sleep 0.12
    done
    RUN_RC=0
    wait "$BG_PID" || RUN_RC=$?
    BG_PID=""
    echo "--- exit code $RUN_RC" >> "$LOG_FILE"
    printf '\r\033[K'
    show_cursor
    if [[ $RUN_RC -eq 0 ]]; then
        mono
        el=$(( MONO - start ))
        printf '  %s✔%s %s %s(%02d:%02d)%s\n' "$GREEN" "$NC" "$desc" "$DIM" $(( el / 60 )) $(( el % 60 )) "$NC"
    fi
}

# Fatal on failure
run_quiet() {
    _run_with_spinner "$@"
    if [[ $RUN_RC -ne 0 ]]; then
        echo "  ${RED}✘ $1 failed (exit code ${RUN_RC})${NC}" >&2
        echo "  ${DIM}Last lines of ${LOG_FILE}:${NC}" >&2
        tail -n 15 "$LOG_FILE" | sed 's/^/    /' >&2
        exit 1
    fi
}

# Non-fatal: caller checks $RUN_RC
run_quiet_soft() {
    _run_with_spinner "$@"
}

# Is any APT source still pointing at the (subscription-only) enterprise repo?
enterprise_repo_active() {
    local f
    shopt -s nullglob
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
        grep -qE '^[[:space:]]*deb .*enterprise\.proxmox\.com' "$f" 2>/dev/null && { shopt -u nullglob; return 0; }
    done
    for f in /etc/apt/sources.list.d/*.sources; do
        if grep -qi 'enterprise\.proxmox\.com' "$f" 2>/dev/null \
            && ! grep -qiE '^Enabled:[[:space:]]*(no|false)' "$f"; then
            shopt -u nullglob; return 0
        fi
    done
    shopt -u nullglob
    return 1
}

# Switch the enterprise repo off (it answers 401 without a paid subscription).
disable_enterprise_repos() {
    local f changed=0
    shopt -s nullglob
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
        if grep -qE '^[[:space:]]*deb .*enterprise\.proxmox\.com' "$f" 2>/dev/null; then
            sed -i '/enterprise\.proxmox\.com/s/^[[:space:]]*deb /# deb /' "$f"
            ok "Disabled the enterprise repository in $(basename "$f")"; changed=1
        fi
    done
    for f in /etc/apt/sources.list.d/*.sources; do
        if grep -qi 'enterprise\.proxmox\.com' "$f" 2>/dev/null \
            && ! grep -qiE '^Enabled:[[:space:]]*(no|false)' "$f"; then
            if grep -qi '^Enabled:' "$f"; then
                sed -i 's/^Enabled:.*/Enabled: false/I' "$f"
            else
                echo "Enabled: false" >> "$f"
            fi
            ok "Disabled the enterprise repository in $(basename "$f")"; changed=1
        fi
    done
    shopt -u nullglob
    # Last resort: still active? move the file out of the way.
    if enterprise_repo_active; then
        shopt -s nullglob
        for f in /etc/apt/sources.list.d/*enterprise*; do
            [[ "$f" == *.disabled ]] && continue
            mv "$f" "$f.disabled" && ok "Moved $(basename "$f") out of the way" && changed=1
        done
        shopt -u nullglob
    fi
    [[ $changed -eq 1 ]]
}

apt_update() {
    run_quiet_soft "Updating package lists" apt-get -q update
    if [[ $RUN_RC -ne 0 ]]; then
        if enterprise_repo_active; then
            APT_WARN="enterprise repo needs a subscription"
            warn "The Proxmox ENTERPRISE repository answers 401 without a paid subscription."
            if [[ ${DO_REPO:-0} -eq 1 ]]; then
                disable_enterprise_repos || true
                run_quiet_soft "Updating package lists (enterprise repo off)" apt-get -q update
                [[ $RUN_RC -eq 0 ]] && APT_WARN=""
            else
                warn "Re-run the installer and tick the no-subscription repository option."
            fi
        else
            APT_WARN="apt update had warnings"
            warn "apt update reported warnings (see $LOG_FILE) - continuing"
        fi
    fi
    APT_UPDATED=1
}

# ---------------------------------------------------------------------------
# iSCSI helpers
# ---------------------------------------------------------------------------
detect_iscsi_service() {
    if systemctl list-unit-files iscsid.service 2>/dev/null | grep -q '^iscsid.service'; then
        ISCSI_SERVICE="iscsid.service"
    elif systemctl list-unit-files open-iscsi.service 2>/dev/null | grep -q '^open-iscsi.service'; then
        ISCSI_SERVICE="open-iscsi.service"
    else
        fatal "Neither iscsid nor open-iscsi service found - is open-iscsi installed?"
    fi
}

ensure_iscsi_service() {
    detect_iscsi_service
    if ! systemctl is-active "$ISCSI_SERVICE" >/dev/null 2>&1; then
        systemctl start "$ISCSI_SERVICE" >/dev/null 2>&1 || true
        sleep 2
        if ! systemctl is-active "$ISCSI_SERVICE" >/dev/null 2>&1; then
            systemctl status "$ISCSI_SERVICE" --no-pager --lines=5 >&2 || true
            fatal "Failed to start $ISCSI_SERVICE"
        fi
    fi
}

# Exact match on the IQN (so ...Target-1 never matches ...Target-10)
session_active() {
    iscsiadm -m session 2>/dev/null | awk -v t="$TARGET_IQN" '$4 == t { f = 1 } END { exit !f }'
}

node_update() {
    iscsiadm -m node -T "$TARGET_IQN" -p "$PORTAL_IP" -o update -n "$1" -v "$2" >/dev/null
}

# Creates a node record for ONLY the chosen target (discovery itself stores nothing)
create_node_record() {
    NODE_PREEXISTED=1
    if ! iscsiadm -m node -T "$TARGET_IQN" -p "$PORTAL_IP" >/dev/null 2>&1; then
        iscsiadm -m node -T "$TARGET_IQN" -p "$PORTAL_IP" -o new >/dev/null
        NODES_CREATED+=("${TARGET_IQN}|${PORTAL_IP}")
        NODE_PREEXISTED=0
    fi
}

# Value of one setting in a node record:  node_field PORTAL IQN node.startup
node_field() {
    iscsiadm -m node -T "$2" -p "$1" -o show 2>/dev/null \
        | awk -F' = ' -v k="$3" '$1 == k { print $2; exit }' || true
}

# chap | none | incomplete | missing        node_auth_state PORTAL IQN
# (iscsiadm masks the stored password, so "chap" means: method CHAP, and both the
#  username and the password are set - an empty password shows up as <empty>)
node_auth_state() {
    local am user pw
    if ! iscsiadm -m node -T "$2" -p "$1" >/dev/null 2>&1; then
        echo missing
        return 0
    fi
    am=$(node_field "$1" "$2" node.session.auth.authmethod)
    user=$(node_field "$1" "$2" node.session.auth.username)
    pw=$(node_field "$1" "$2" node.session.auth.password)
    if [[ "$am" == "CHAP" ]]; then
        if [[ -n "$user" && "$user" != "<empty>" && -n "$pw" && "$pw" != "<empty>" ]]; then
            echo chap
        else
            echo incomplete
        fi
    else
        echo none
    fi
}

stored_chap_state() {
    node_auth_state "$PORTAL_IP" "$TARGET_IQN"
}

# "iqn|portal" of every drive that was set up by this script (read from its monitor script)
installed_nodes() {
    local f TARGET PORTAL
    for f in /usr/local/bin/check-iscsi-session-*.sh; do
        if [[ ! -f "$f" ]]; then continue; fi
        TARGET=""; PORTAL=""
        # shellcheck disable=SC1090
        source <(grep -E '^(TARGET|PORTAL)=' "$f")
        if [[ -n "$TARGET" ]]; then
            echo "${TARGET}|$(norm_portal "$PORTAL")"
        fi
    done
}

# "address:port" without the ",tpgt" that iscsiadm appends
norm_portal() {
    local p="${1%%,*}"
    if [[ ! "$p" =~ :[0-9]+$ ]]; then
        p="${p}:3260"
    fi
    echo "$p"
}

# Prints "portal|iqn" for every node record stored on this server
list_node_records() {
    iscsiadm -m node 2>/dev/null | awk 'NF >= 2 { split($1, a, ","); print a[1] "|" $2 }' || true
}

# Records that no installation uses (not in KNOWN_NODES) and that have no running
# session. Prints "portal|iqn|startup|auth-state".
find_stale_records() {
    local rec portal iqn k is_known
    while IFS= read -r rec; do
        if [[ -z "$rec" ]]; then continue; fi
        portal="${rec%%|*}"
        iqn="${rec#*|}"
        is_known=0
        for k in "${KNOWN_NODES[@]}"; do
            if [[ "$k" == "${iqn}|$(norm_portal "$portal")" ]]; then
                is_known=1
            fi
        done
        if [[ $is_known -eq 1 ]]; then continue; fi
        if iscsiadm -m session 2>/dev/null | awk -v t="$iqn" '$4 == t { f = 1 } END { exit !f }'; then
            continue
        fi
        echo "${portal}|${iqn}|$(node_field "$portal" "$iqn" node.startup)|$(node_auth_state "$portal" "$iqn")"
    done < <(list_node_records)
}

# During setup: shows leftover records (old tests, other portals, older script
# versions) and offers to remove them. They log in at boot and fill the
# Synology's log with failed logins when they have no valid CHAP login.
offer_stale_cleanup() {
    if [[ $DRY_RUN -eq 1 ]]; then return 0; fi   # a dry run never deletes anything
    local -a stale=()
    local rec portal iqn startup auth broken=0 choice def=1 line
    KNOWN_NODES=("${TARGET_IQN}|$(norm_portal "$PORTAL_IP")")
    mapfile -t -O 1 KNOWN_NODES < <(installed_nodes)    # drives set up earlier are never "stale"
    mapfile -t stale < <(find_stale_records)
    if [[ ${#stale[@]} -eq 0 ]]; then
        return 0
    fi
    echo
    panel_top "Other iSCSI records on this server" "$YELLOW"
    panel_line "Not used by this installation, and no running session:"
    panel_blank
    for rec in "${stale[@]}"; do
        IFS='|' read -r portal iqn startup auth <<< "$rec"
        line="${iqn##*:}  ${portal}  ${DIM}boot login: ${startup:-?} · CHAP: ${auth}${NC}"
        if [[ "$startup" == "automatic" && "$auth" != "chap" ]]; then
            broken=$(( broken + 1 ))
            panel_line "${RED}✘${NC} ${line}"
        else
            panel_line "• ${line}"
        fi
    done
    if [[ $broken -gt 0 ]]; then
        panel_blank
        panel_line "${RED}✘ = tries to log in at boot without a valid CHAP login. The Synology${NC}"
        panel_line "${RED}  logs every attempt as a failed login.${NC}"
    fi
    panel_bottom
    if [[ $broken -eq ${#stale[@]} ]]; then
        def=0
    fi
    menu_select choice "$def" \
        "Remove these ${#stale[@]} record(s)|Deletes only the saved iSCSI settings on this server - nothing on the Synology" \
        "Keep them|Leave everything as it is"
    if [[ $choice -eq 0 ]]; then
        for rec in "${stale[@]}"; do
            IFS='|' read -r portal iqn startup auth <<< "$rec"
            if iscsiadm -m node -T "$iqn" -p "$portal" -o delete >/dev/null 2>&1; then
                ok "Removed ${iqn##*:} at ${portal}"
            else
                warn "Could not remove ${iqn##*:} at ${portal}"
            fi
        done
    fi
}

# Writes the authentication settings into the node record (never on screen or in the log)
apply_auth() {
    if [[ $CHAP_KEEP -eq 1 ]]; then
        return 0    # keep the CHAP login that is already stored in the record
    fi
    if [[ $CHAP_MODE -eq 1 ]]; then
        if [[ -z "$CHAP_USER" || -z "$CHAP_PASS" ]]; then
            fatal "Safety stop: no CHAP username/password is available - refusing to overwrite the stored login with empty values."
        fi
        node_update node.session.auth.authmethod CHAP
        node_update node.session.auth.username "$CHAP_USER"
        node_update node.session.auth.password "$CHAP_PASS"
    else
        node_update node.session.auth.authmethod None
    fi
}

# Removes node records created during setup that are not the chosen target
prune_other_nodes() {
    local n
    for n in "${NODES_CREATED[@]}"; do
        if [[ $DO_ISCSI -eq 0 || "${n%%|*}" != "$TARGET_IQN" ]]; then
            iscsiadm -m node -T "${n%%|*}" -p "${n#*|}" -o delete >/dev/null 2>&1 || true
        fi
    done
    NODES_CREATED=()
}

logout_probe() {
    if [[ $PROBE_SESSION -eq 1 ]]; then
        iscsiadm -m node -T "$TARGET_IQN" -p "$PORTAL_IP" --logout >/dev/null 2>&1 || true
        udevadm settle >/dev/null 2>&1 || true
        PROBE_SESSION=0
    fi
}

# Prints every /dev/sdX that is attached (and running) for $TARGET_IQN, one per line
get_target_devices() {
    iscsiadm -m session -P 3 2>/dev/null | awk -v t="$TARGET_IQN" '
        /^[[:space:]]*Target:/ { in_t = ($2 == t) }
        in_t && /Attached scsi disk/ && /State: running/ { print "/dev/" $4 }
    ' || true
}

# Waits (max ~20s, with one rescan) for the target's disk(s) to show up.
# Prints all of them, one per line (a target can hold several LUNs).
wait_for_devices() {
    local devs d attempt rescanned=0 all_ready
    # A LUN mapped on the Synology after this server logged in is only seen after a rescan:
    # ask the target's session first, so --add-drive finds a LUN created a minute ago
    if session_active; then
        timeout 30 iscsiadm -m node -T "$TARGET_IQN" -p "$PORTAL_IP" --rescan >/dev/null 2>&1 || true
        sleep 2
        udevadm settle >/dev/null 2>&1 || true
    fi
    for attempt in $(seq 1 20); do
        devs=$(get_target_devices)
        if [[ -n "$devs" ]]; then
            # give further LUNs of the same target a moment to appear
            sleep 2
            udevadm settle >/dev/null 2>&1 || true
            devs=$(get_target_devices)
            all_ready=1
            while IFS= read -r d; do
                if [[ -n "$d" && ! -b "$d" ]]; then
                    all_ready=0
                fi
            done <<< "$devs"
            if [[ $all_ready -eq 1 && -n "$devs" ]]; then
                echo "$devs"
                return 0
            fi
        fi
        if [[ $attempt -eq 10 && $rescanned -eq 0 ]]; then
            iscsiadm -m session --rescan >/dev/null 2>&1 || true
            rescanned=1
        fi
        sleep 1
    done
    return 1
}

# lun_attr /dev/sdX COLUMN  ->  one lsblk value (WWN, SERIAL, SIZE, HCTL ...), trimmed
lun_attr() {
    lsblk -dno "$2" "$1" 2>/dev/null | head -n 1 | xargs || true
}

# SCSI LUN number of a disk (last field of the H:C:T:L address)
lun_number() {
    local h
    h=$(lun_attr "$1" HCTL)
    echo "${h##*:}"
}

# One-line description of what is on a disk (used by the LUN picker)
lun_summary() {
    local dev="$1" mnt types parts
    mnt=$(lsblk -nro MOUNTPOINT "$dev" 2>/dev/null | grep -m1 '[^[:space:]]' || true)
    if [[ -n "$mnt" ]]; then
        echo "mounted at ${mnt}"
        return 0
    fi
    types=$(lsblk -nro FSTYPE "$dev" 2>/dev/null | awk 'NF' | sort -u | paste -sd, - || true)
    parts=$(lsblk -nlo TYPE "$dev" 2>/dev/null | grep -c '^part$' || true)
    if [[ -n "$types" ]]; then
        echo "contains: ${types}"
    elif [[ "${parts:-0}" -gt 0 ]]; then
        echo "partitioned, no filesystem"
    else
        echo "empty - no partition table"
    fi
}

# From a list of devices (one per line), prints the one that is the LUN chosen
# during setup. Matches on WWN, then serial, then SCSI LUN number.
pick_chosen_lun() {
    local devs="$1" d count
    count=$(grep -c . <<< "$devs" || true)
    if [[ -z "$LUN_WWN" && -z "$LUN_SERIAL" && -z "$LUN_NUM" ]]; then
        if [[ "$count" -eq 1 ]]; then
            echo "$devs"
            return 0
        fi
        return 1
    fi
    while IFS= read -r d; do
        if [[ -z "$d" ]]; then continue; fi
        if [[ -n "$LUN_WWN" ]]; then
            if [[ "$(lun_attr "$d" WWN)" == "$LUN_WWN" ]]; then echo "$d"; return 0; fi
        elif [[ -n "$LUN_SERIAL" ]]; then
            if [[ "$(lun_attr "$d" SERIAL)" == "$LUN_SERIAL" ]]; then echo "$d"; return 0; fi
        else
            if [[ "$(lun_number "$d")" == "$LUN_NUM" ]]; then echo "$d"; return 0; fi
        fi
    done <<< "$devs"
    return 1
}

# Lets the user choose between several LUNs on the target -> sets DEVICE_PATH
# lun_drive_info /dev/sdX -> sets LD_MNT (mount point or ""), LD_NAME (drive set up here or "") and LD_DS (its datastores)
lun_drive_info() {
    local s mp
    LD_MNT=$(lsblk -nro MOUNTPOINT "$1" 2>/dev/null | grep -m1 '[^[:space:]]' || true)
    LD_NAME=""; LD_DS=""
    if [[ -z "$LD_MNT" ]]; then return 0; fi
    for s in /usr/local/bin/check-iscsi-session-*.sh; do
        [[ -f "$s" ]] || continue
        mp=$(awk -F= '/^MOUNT_PATH=/ { print $2; exit }' "$s" | tr -d "\"'")
        if [[ "$mp" == "$LD_MNT" ]]; then
            LD_NAME=$(basename "$mp")
            LD_DS=$(datastores_on "$mp" | paste -sd, - || true)
            break
        fi
    done
}

choose_lun() {
    local -a items=() free=() used=() ord=()
    local d sz model num choice wwn state hint i
    local -A STATE=() HINT=()
    for d in "${LUN_DEVS[@]}"; do
        sz=$(lun_attr "$d" SIZE)
        model=$(lsblk -dno VENDOR,MODEL "$d" 2>/dev/null | head -n 1 | xargs || true)
        num=$(lun_number "$d")
        wwn=$(lun_attr "$d" WWN)
        lun_drive_info "$d"
        if [[ -n "$LD_NAME" ]]; then
            state="in use · ${LD_DS:-no datastore}"
            hint="Already a drive here: ${LD_NAME} · ${LD_MNT}"
            used+=("$d")
        else
            state="$(lun_summary "$d")"
            hint="Free to use"
            free+=("$d")
        fi
        STATE[$d]="${d}  ${sz}  (LUN ${num:-?})  ·  ${state}"
        HINT[$d]="${hint}  ·  ${model:-?}  ·  ID …${wwn: -8}"
    done
    ord=("${free[@]}" "${used[@]}")
    while true; do
        items=()
        for d in "${ord[@]}"; do items+=("${STATE[$d]}|${HINT[$d]}"); done
        echo
        panel_top "This target holds ${#LUN_DEVS[@]} LUNs" "$YELLOW"
        panel_line "Pick the one that should store the backups. LUNs that are free come first."
        panel_line "${DIM}The Synology does not send the LUN name to this server, so size and LUN number identify it.${NC}"
        panel_line "${DIM}The other LUNs are not touched.${NC}"
        panel_bottom
        menu_select choice 0 "${items[@]}" "Quit|Nothing has been changed"
        if [[ $choice -ge ${#ord[@]} ]]; then
            quit_clean
        fi
        DEVICE_PATH="${ord[choice]}"
        lun_drive_info "$DEVICE_PATH"
        if [[ $ADD_DRIVE -eq 1 && -n "$LD_NAME" ]]; then
            err "That LUN is already a drive here (${LD_NAME}). Choose one that is free."
            continue
        fi
        break
    done
    ok "LUN: ${DEVICE_PATH}"
}

# Raises the reconnect patience of the LIVE session (the node record only
# applies at the next login). Returns 1 if there is no session to change.
apply_live_timeout() {
    local sid f
    sid=$(iscsiadm -m session 2>/dev/null | awk -v t="$TARGET_IQN" '$4 == t { gsub(/\[|\]/, "", $2); print $2; exit }')
    f="/sys/class/iscsi_session/session${sid}/recovery_tmo"
    if [[ -n "$sid" && -w "$f" ]]; then
        echo "$REPLACEMENT_TIMEOUT" > "$f" 2>/dev/null || return 1
        return 0
    fi
    return 1
}

# Removes device-mapper volumes (e.g. auto-activated LVM) that sit on top of the LUN
release_holders() {
    local base blk h dm_name
    base=$(basename "$DEVICE_PATH")
    for blk in "/sys/block/${base}" "/sys/block/${base}/${base}"*; do
        if [[ ! -d "$blk/holders" ]]; then continue; fi
        for h in "$blk"/holders/*; do
            if [[ ! -e "$h" ]]; then continue; fi
            dm_name=$(cat "/sys/block/$(basename "$h")/dm/name" 2>/dev/null || true)
            if [[ -n "$dm_name" ]]; then
                dmsetup remove "$dm_name" >> "$LOG_FILE" 2>&1 || true
                ok "Released device-mapper volume ${dm_name}"
            fi
        done
    done
}

# ---------------------------------------------------------------------------
# LUN inspection (read-only)
# ---------------------------------------------------------------------------
# Thin or thick? The disk reports it itself (SCSI "Logical Block Provisioning" page and the
# kernel's discard mode). Prints one of:
#   thin      thin LUN, space reclamation (UNMAP) works
#   thin-off  thin LUN, but space reclamation is switched off on the NAS
#   thick     thick LUN: space is reserved, nothing can be given back
#   unknown   the disk does not say
lun_provisioning() {
    local d="$1" mode b6 type=0
    mode=$(cat /sys/block/"${d}"/device/scsi_disk/*/provisioning_mode 2>/dev/null | head -n 1 || true)
    read -r _ b6 < <(od -An -tu1 -j5 -N2 "/sys/block/${d}/device/vpd_pgb2" 2>/dev/null) || true
    if [[ "${b6:-}" =~ ^[0-9]+$ ]]; then
        type=$(( b6 & 7 ))        # 1 = resource provisioned (thick), 2 = thin provisioned
    fi
    if (( type == 1 )); then
        echo thick
    elif [[ "$mode" == "unmap" ]]; then
        echo thin
    elif (( type == 2 )); then
        echo thin-off
    elif [[ -n "$mode" ]]; then
        echo thick
    else
        echo unknown
    fi
}

probe_lun() {
    local dev="$DEVICE_PATH" base disc devfs pttype t p opts dir chunks ds_root
    local -a parts=() candidates=()
    base=$(basename "$dev")

    PROBE_NODE=""; PROBE_FS=""; PROBE_UUID=""; PROBE_OTHER=""
    PROBE_MOUNTED_AT=""; PROBE_INSPECTED=0; PROBE_PBS=0; PROBE_PBS_SUB=""
    PROBE_GROUPS=0; PROBE_LATEST=""; PROBE_USED=""; PROBE_FILES=0

    LUN_SIZE=$(lsblk -dnbo SIZE "$dev" 2>/dev/null | tr -d ' ' || true)
    LUN_SIZE_H=$(lsblk -dno SIZE "$dev" 2>/dev/null | tr -d ' ' || true)
    LUN_WWN=$(lsblk -dno WWN "$dev" 2>/dev/null | tr -d ' ' || true)
    LUN_SERIAL=$(lun_attr "$dev" SERIAL)
    LUN_NUM=$(lun_number "$dev")
    LUN_MODEL=$(lsblk -dno VENDOR,MODEL "$dev" 2>/dev/null | xargs || true)
    LUN_PROV=$(lun_provisioning "$base")
    LUN_DISCARD=0
    case "$LUN_PROV" in
        thin) LUN_DISCARD=1 ;;
        unknown)
            disc=$(cat "/sys/block/${base}/queue/discard_max_bytes" 2>/dev/null || echo 0)
            if [[ "$disc" =~ ^[0-9]+$ ]] && (( disc > 0 )); then
                LUN_DISCARD=1
            fi
            ;;
    esac

    pttype=$(blkid -p -s PTTYPE -o value "$dev" 2>/dev/null || true)
    devfs=$(blkid -p -s TYPE -o value "$dev" 2>/dev/null || true)
    mapfile -t parts < <(lsblk -nlo NAME,TYPE "$dev" 2>/dev/null | awk '$2 == "part" { print "/dev/" $1 }')
    LUN_LAYOUT=$(lsblk -no NAME,SIZE,FSTYPE,LABEL "$dev" 2>/dev/null || true)

    LUN_EMPTY=0
    if [[ -z "$pttype" && -z "$devfs" && ${#parts[@]} -eq 0 ]]; then
        LUN_EMPTY=1
        return 0
    fi

    if [[ -n "$devfs" ]]; then
        candidates=("$dev")
    else
        candidates=("${parts[@]}")
    fi
    for p in "${candidates[@]}"; do
        t=$(blkid -p -s TYPE -o value "$p" 2>/dev/null || true)
        case "$t" in
            ext2|ext3|ext4|xfs)
                if [[ -z "$PROBE_NODE" ]]; then
                    PROBE_NODE="$p"
                    PROBE_FS="$t"
                fi
                ;;
            "") ;;
            *) PROBE_OTHER+="$t " ;;
        esac
    done
    PROBE_OTHER="${PROBE_OTHER% }"

    if [[ -z "$PROBE_NODE" ]]; then
        return 0
    fi
    PROBE_UUID=$(blkid -p -s UUID -o value "$PROBE_NODE" 2>/dev/null || true)
    PROBE_MOUNTED_AT=$(findmnt -nro TARGET -S "$PROBE_NODE" 2>/dev/null | head -n 1 || true)

    dir=""
    if [[ -n "$PROBE_MOUNTED_AT" ]]; then
        dir="$PROBE_MOUNTED_AT"
    else
        PROBE_TMP=$(mktemp -d /tmp/pbs-lun-probe.XXXXXX)
        if [[ "$PROBE_FS" == "xfs" ]]; then opts="ro,norecovery"; else opts="ro,noload"; fi
        if mount -o "$opts" "$PROBE_NODE" "$PROBE_TMP" >> "$LOG_FILE" 2>&1; then
            dir="$PROBE_TMP"
        fi
    fi

    if [[ -n "$dir" ]]; then
        PROBE_INSPECTED=1
        chunks=$(find "$dir" -maxdepth 3 -type d -name .chunks -print -quit 2>/dev/null || true)
        if [[ -n "$chunks" ]]; then
            PROBE_PBS=1
            ds_root=$(dirname "$chunks")
            PROBE_PBS_SUB="${ds_root#"$dir"}"
            PROBE_GROUPS=$(find "$ds_root/vm" "$ds_root/ct" "$ds_root/host" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)
            PROBE_LATEST=$(find "$ds_root/vm" "$ds_root/ct" "$ds_root/host" -mindepth 2 -maxdepth 2 -type d -name '20*' -printf '%f\n' 2>/dev/null | sort | tail -n 1)
        fi
        PROBE_USED=$(df -h --output=used "$dir" 2>/dev/null | tail -n 1 | tr -d ' ')
        PROBE_FILES=$(find "$dir" -mindepth 1 -maxdepth 1 ! -name lost+found 2>/dev/null | head -n 50 | wc -l)
    fi

    if [[ -n "$PROBE_TMP" ]]; then
        umount "$PROBE_TMP" >> "$LOG_FILE" 2>&1 || true
        rmdir "$PROBE_TMP" 2>/dev/null || true
        PROBE_TMP=""
    fi
}

show_lun_report() {
    local line
    panel_top "LUN on ${TARGET_IQN##*:}"
    kv "Device" "${DEVICE_PATH}  ${DIM}${LUN_MODEL}${NC}"
    kv "Size" "${WHITE}${LUN_SIZE_H}${NC}"
    case "$LUN_PROV" in
        thin)
            kv "LUN type" "${GREEN}thin${NC} ${DIM}· space reclamation is on - weekly TRIM gives space back${NC}" ;;
        thin-off)
            kv "LUN type" "${YELLOW}thin, space reclamation is OFF${NC}"
            kv "" "${DIM}Deleted backups will not free space. DSM › SAN Manager › LUN › Edit${NC}" ;;
        thick)
            kv "LUN type" "${CYAN}thick${NC} ${DIM}· space is reserved on the NAS, TRIM is not needed${NC}" ;;
        *)
            if [[ $LUN_DISCARD -eq 1 ]]; then
                kv "LUN type" "${DIM}not reported · accepts TRIM${NC}"
            else
                kv "LUN type" "${DIM}not reported · no TRIM${NC}"
            fi ;;
    esac

    if [[ $LUN_EMPTY -eq 1 ]]; then
        kv "Contents" "${GREEN}empty - ready to be prepared${NC}"
        panel_bottom
        return 0
    fi

    panel_blank
    while IFS= read -r line; do
        panel_line "  ${DIM}${line}${NC}"
    done <<< "$LUN_LAYOUT"
    panel_blank

    if [[ -n "$PROBE_MOUNTED_AT" ]]; then
        kv "Status" "${CYAN}already mounted on this server at ${PROBE_MOUNTED_AT}${NC}"
    fi
    if [[ $PROBE_PBS -eq 1 ]]; then
        kv "Contents" "${YELLOW}existing PBS datastore${NC} ${DIM}(${PROBE_PBS_SUB:-/} on the LUN)${NC}"
        kv "Backup groups" "${PROBE_GROUPS}"
        if [[ -n "$PROBE_LATEST" ]]; then
            kv "Latest backup" "${PROBE_LATEST}"
        fi
        kv "Used space" "${PROBE_USED}"
    elif [[ -n "$PROBE_NODE" && $PROBE_INSPECTED -eq 1 ]]; then
        if [[ $PROBE_FILES -gt 0 ]]; then
            kv "Contents" "${YELLOW}${PROBE_FS} filesystem with data${NC} ${DIM}(${PROBE_USED} used)${NC}"
        else
            kv "Contents" "${GREEN}empty ${PROBE_FS} filesystem${NC}"
        fi
    elif [[ -n "$PROBE_NODE" ]]; then
        kv "Contents" "${YELLOW}${PROBE_FS} filesystem (could not be opened read-only)${NC}"
    fi
    if [[ "$PROBE_OTHER" == *LVM2_member* ]]; then
        kv "Warning" "${RED}LVM found - this LUN may belong to a Proxmox VE or other server!${NC}"
    elif [[ -n "$PROBE_OTHER" ]]; then
        kv "Other" "${YELLOW}unsupported content: ${PROBE_OTHER}${NC}"
    elif [[ -z "$PROBE_NODE" ]]; then
        kv "Contents" "${YELLOW}partition table without a usable filesystem${NC}"
    fi
    panel_bottom
}

# ---------------------------------------------------------------------------
# Datastore helpers
# ---------------------------------------------------------------------------
reuse_supported() {
    if [[ -z "$REUSE_OK" ]]; then
        REUSE_OK=0
        if { proxmox-backup-manager help datastore create --verbose 2>&1 || true
             proxmox-backup-manager datastore create 2>&1 || true; } | grep -q 'reuse-datastore'; then
            REUSE_OK=1
        fi
    fi
    [[ $REUSE_OK -eq 1 ]]
}

ds_overlapping() {   # ds_overlapping PATH -> names of datastores that are the same folder, inside it or around it
    awk -v p="$1" '
        /^datastore:/ { name = $2 }
        $1 == "path" && ($2 == p || index($2, p "/") == 1 || index(p, $2 "/") == 1) { print name }
    ' "$DS_CFG" 2>/dev/null || true
}
ds_exists() {
    proxmox-backup-manager datastore show "$1" >/dev/null 2>&1
}

valid_ds_name() {
    [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{2,31}$ ]]
}
valid_iqn() {
    [[ "$1" =~ ^(iqn\.[0-9]{4}-[0-9]{2}\.[^[:space:]]+|eui\.[0-9A-Fa-f]+|naa\.[0-9A-Fa-f]+)$ ]]
}
valid_portal() {   # an IP address or host name, optionally with :port
    [[ "$1" =~ ^[][A-Za-z0-9._:-]+$ ]]
}
valid_alert_url() {
    [[ "$1" =~ ^https?://[^[:space:]]+$ ]]
}
valid_alert_mail() {
    [[ "$1" =~ ^[^[:space:]@]+@[^[:space:]@]+$ ]]
}

# ===========================================================================
# SETUP (interactive - nothing on any disk is changed here)
# ===========================================================================
preflight() {
    if [[ $EUID -ne 0 ]]; then
        echo "${RED}This script must be run as root${NC}" >&2
        exit 1
    fi
    if [[ ! -t 0 || ! -t 1 ]]; then
        echo "This installer is interactive - run it directly in a terminal (not piped)." >&2
        echo "Download the file first, read it, then run it from a terminal: ./pbs-post-install.sh" >&2
        exit 1
    fi
    touch "$LOG_FILE"
    chmod 600 "$LOG_FILE"
    echo "=== PBS post-install v${VERSION} started $(date '+%F %T')" >> "$LOG_FILE"

    # shellcheck disable=SC1091
    OS_CODENAME=$(. /etc/os-release && echo "${VERSION_CODENAME:-}")
    # shellcheck disable=SC1091
    OS_PRETTY=$(. /etc/os-release && echo "${PRETTY_NAME:-Debian}")
    if [[ -z "$OS_CODENAME" ]]; then
        OS_CODENAME=$(lsb_release -cs 2>/dev/null || true)
    fi
    if [[ -z "$OS_CODENAME" ]]; then
        fatal "Could not detect the Debian codename (e.g. bookworm / trixie). Aborting."
    fi
    PBS_VERSION=$(proxmox-backup-manager versions 2>/dev/null | head -n 1 | awk '{print $2}' || true)
    HOST_NAME=$(hostname -f 2>/dev/null || hostname)
    HOST_IP=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
    INITIATOR_IQN=$(awk -F= '/^InitiatorName=/ {print $2}' /etc/iscsi/initiatorname.iscsi 2>/dev/null || true)
}

setup_welcome() {
    local choice cols rows
    CURRENT_TASK="Welcome"
    cols=$(term_cols)
    rows=$(term_rows)
    printf '\033[2J\033[H'
    render_banner
    echo
    panel_top "This server"
    kv "Hostname" "$HOST_NAME"
    kv "IP address" "${HOST_IP:-unknown}"
    kv "PBS version" "${PBS_VERSION:-${YELLOW}not detected${NC}}"
    kv "OS" "$OS_PRETTY"
    panel_bottom
    echo
    panel_top "What this installer does"
    panel_line "${GREEN}●${NC} Switches to the free no-subscription repository and upgrades"
    panel_line "${GREEN}●${NC} Guides you through creating the LUN on your Synology"
    panel_line "${GREEN}●${NC} Connects and inspects the LUN - formats only if you allow it"
    panel_line "${GREEN}●${NC} Mounts it safely, monitors the connection, enables TRIM"
    panel_line "${GREEN}●${NC} Creates - or re-attaches - the PBS datastore"
    panel_line "${GREEN}●${NC} Removes the \"No valid subscription\" popup"
    panel_line "${GREEN}●${NC} Adds a live dashboard + menu that greets you at login"
    panel_bottom
    echo
    echo "  ${WHITE}All questions come first.${NC} ${DIM}No disk is changed until you confirm the plan.${NC}"
    if [[ -z "$PBS_VERSION" ]]; then
        warn "proxmox-backup-manager was not found - this does not look like a Proxmox Backup Server."
    fi
    if (( cols < 80 || rows < 30 )); then
        warn "Your terminal is ${cols}x${rows} - 80x30 or larger looks best."
    fi
    menu_select choice 0 \
        "Start the setup|About 2 minutes of questions - then the installer runs on its own" \
        "Quit|Nothing has been changed"
    if [[ $choice -ne 0 ]]; then
        quit_clean
    fi
}

setup_options() {
    while true; do
        render_setup 1
        echo "  Choose what the installer should do. ${DIM}(the subscription popup removal is off until you tick it)${NC}"
        echo
        CL_LABELS=(
            "Switch to the no-subscription repository"
            "Upgrade all packages (apt full-upgrade)"
            "Connect a Synology iSCSI LUN"
            "Create a PBS datastore"
            "Remove the subscription popup"
            "Login screen (MOTD dashboard + menu)"
        )
        CL_HINTS=(
            "Disables the enterprise repo (needs a paid subscription) and enables the free repo"
            "Recommended on a fresh install - can take a few minutes"
            "Installs open-iscsi, connects, inspects and mounts the LUN"
            "Registers the storage in PBS so backups can be stored there"
            "Optional, off by default: hides the \"No valid subscription\" message - please consider a subscription"
            "Live status when you log in: server, Synology link, free space, backups - plus a menu"
        )
        CL_STATE=("$DO_REPO" "$DO_UPGRADE" "$DO_ISCSI" "$DO_DS" "$DO_NAG" "$DO_MOTD")
        checklist_select
        DO_REPO=${CL_STATE[0]}
        DO_UPGRADE=${CL_STATE[1]}
        DO_ISCSI=${CL_STATE[2]}
        DO_DS=${CL_STATE[3]}
        DO_NAG=${CL_STATE[4]}
        DO_MOTD=${CL_STATE[5]}
        if [[ $(( DO_REPO + DO_UPGRADE + DO_ISCSI + DO_DS + DO_NAG + DO_MOTD )) -gt 0 ]]; then
            return 0
        fi
        err "Nothing selected - pick at least one option."
        sleep 2
    done
}

# The monitor is a cron job, and a minimal Debian has no cron. Done here, before any disk is
# touched, so a missing cron can never stop the install halfway.
ensure_cron() {
    if ! command -v crontab >/dev/null 2>&1; then
        run_quiet "Installing cron (the monitor runs from cron)" \
            "${APT_ENV[@]}" apt-get "${APT_OPTS[@]}" install cron
    fi
    if ! command -v crontab >/dev/null 2>&1; then
        err "cron could not be installed, and the monitor needs it. Install it with:  apt install cron"
        err "Nothing on any disk has been changed."
        exit 1
    fi
    systemctl enable --now cron >> "$LOG_FILE" 2>&1 || true
}

# Sets the crontab from a file - but only if there is a crontab command at all
# (removing a drive or uninstalling on a server without cron has nothing to remove).
crontab_set() {
    command -v crontab >/dev/null 2>&1 || return 0
    crontab "$1"
}

setup_tools() {
    local rc
    render_setup 2
    if [[ $DRY_RUN -eq 1 ]]; then
        rc=0
        if command -v iscsiadm >/dev/null 2>&1; then
            iscsiadm -m node >/dev/null 2>&1 || rc=$?   # 0 or 21 (no records yet) = iscsid answers
        else
            rc=127
        fi
        if [[ $rc -eq 0 || $rc -eq 21 ]] && command -v parted >/dev/null 2>&1 && command -v mkfs.xfs >/dev/null 2>&1; then
            ok "iSCSI tools are installed - nothing is changed here in a dry run"
            if ! command -v crontab >/dev/null 2>&1; then
                info "cron is not installed - the real installer would install it."
            fi
            INITIATOR_IQN=$(awk -F= '/^InitiatorName=/ {print $2}' /etc/iscsi/initiatorname.iscsi 2>/dev/null || true)
            ok "This server's initiator name: ${WHITE}${INITIATOR_IQN:-unknown}${NC}"
            echo
            press_enter
            return 0
        fi
        DRY_OFFLINE=1
        INITIATOR_IQN="${INITIATOR_IQN:-(created when open-iscsi is installed)}"
        panel_top "Dry run without the iSCSI tools" "$CYAN"
        panel_line "open-iscsi, parted or xfsprogs is missing, or the iSCSI service does not answer (iscsiadm exit ${rc})."
        panel_line "A dry run never installs anything, so it cannot talk to the Synology."
        panel_line "${WHITE}It will skip the connection test and ask you what the LUN looks like instead.${NC}"
        panel_line "The plan at the end is what the real installer would do - it installs the tools first."
        panel_bottom
        echo
        press_enter
        return 0
    fi
    if command -v iscsiadm >/dev/null 2>&1 && command -v parted >/dev/null 2>&1 \
        && command -v mkfs.xfs >/dev/null 2>&1; then
        ok "iSCSI tools are already installed"
    else
        panel_top "Why this happens now"
        panel_line "To talk to the Synology - and safely look at the LUN before"
        panel_line "anything is changed - the iSCSI tools are installed first."
        panel_line "${GREEN}This does not touch any disk.${NC}"
        panel_bottom
        echo
        if [[ ${DO_REPO:-0} -eq 1 ]]; then
            disable_enterprise_repos || true
        fi
        apt_update
        run_quiet "Installing open-iscsi, parted and xfsprogs" \
            "${APT_ENV[@]}" apt-get "${APT_OPTS[@]}" install open-iscsi parted xfsprogs
    fi
    ensure_cron
    run_quiet "Loading iSCSI kernel modules" bash -c 'modprobe iscsi_tcp && modprobe scsi_transport_iscsi'
    grep -qxF "iscsi_tcp" /etc/modules || echo "iscsi_tcp" >> /etc/modules
    grep -qxF "scsi_transport_iscsi" /etc/modules || echo "scsi_transport_iscsi" >> /etc/modules
    run_quiet "Starting the iSCSI service" systemctl enable --now iscsid open-iscsi
    ensure_iscsi_service
    INITIATOR_IQN=$(awk -F= '/^InitiatorName=/ {print $2}' /etc/iscsi/initiatorname.iscsi 2>/dev/null || true)
    echo
    ok "This server's initiator name: ${WHITE}${INITIATOR_IQN:-unknown}${NC}"
    echo
    press_enter
}

guide_page_lun() {
    panel_top "1 · Create the LUN   ${DIM}DSM › SAN Manager › LUN › Create${NC}"
    panel_line "${WHITE}Name${NC}        e.g. PBS-Backup"
    panel_line "${WHITE}Location${NC}    the volume that should hold the backups"
    panel_line "${WHITE}Capacity${NC}    PBS deduplicates, but plan room for many versions"
    panel_line "${WHITE}Allocation${NC}  Thin or Thick - see below"
    panel_bottom
    panel_top "THIN provisioning · flexible, saves space" "$GREEN"
    panel_line "${GREEN}+${NC} Only uses NAS space for data that is actually written"
    panel_line "${GREEN}+${NC} With ${WHITE}Space reclamation${NC} enabled, space from pruned backups"
    panel_line "  goes back to the NAS (this installer enables weekly TRIM)"
    panel_line "${RED}−${NC} A little slower · the NAS volume can fill up if over-committed"
    panel_bottom
    panel_top "THICK provisioning · fastest, predictable" "$MAGENTA"
    panel_line "${GREEN}+${NC} Best and most consistent backup / restore performance"
    panel_line "${GREEN}+${NC} Space is reserved - backups can never fail because the NAS is full"
    panel_line "${RED}−${NC} Uses the full size on the NAS right away · no space reclamation"
    panel_bottom
    echo "  ${YELLOW}Tip:${NC} not sure? Pick ${WHITE}Thin + Space reclamation${NC} if the volume is shared with"
    echo "       other data. Pick ${WHITE}Thick${NC} if the volume is dedicated to backups."
}

guide_page_target() {
    panel_top "2 · Create the iSCSI target   ${DIM}in the LUN wizard, or SAN Manager › iSCSI${NC}"
    panel_line "Choose ${WHITE}Create a new iSCSI target${NC} and map the LUN to it"
    panel_line "Enable ${WHITE}CHAP${NC} and set a username + password ${DIM}(Synology: 12-16 characters)${NC}"
    panel_line "${DIM}You don't need to copy the IQN - you'll pick it from a list.${NC}"
    panel_bottom
    panel_top "3 · Allow only this PBS server"
    panel_line "Give this initiator access to the target / LUN (permissions / masking):"
    panel_line "  ${WHITE}${INITIATOR_IQN:-shown after the iSCSI tools are installed}${NC}"
    panel_line "Keep ${WHITE}Allow multiple sessions${NC} disabled on the target"
    panel_bottom
    panel_top "Important" "$RED"
    panel_line "Never connect the same LUN to two servers at the same time."
    panel_line "ext4 and XFS are not cluster filesystems - the data WILL be corrupted."
    panel_bottom
    panel_top "Network tips"
    panel_line "Use a wired link - ideally a dedicated NIC or VLAN for iSCSI -"
    panel_line "and the same MTU on both sides (jumbo frames on both, or on neither)."
    panel_bottom
}

setup_synology_guide() {
    local choice page=1
    if [[ $GUIDE_DONE -eq 1 ]]; then
        return 0
    fi
    while true; do
        render_setup 3
        if [[ $page -eq 1 ]]; then
            guide_page_lun
            menu_select choice 0 \
                "Next: target, CHAP and permissions|Page 2 of 2" \
                "Skip - my LUN and target are already set up|Go straight to the connection details" \
                "Quit|Come back when the LUN is ready - nothing has been changed"
            case "$choice" in
                0) page=2 ;;
                1) GUIDE_DONE=1; return 0 ;;
                *) quit_clean ;;
            esac
        else
            guide_page_target
            menu_select choice 0 \
                "Done - the LUN and target are ready|Continue to the connection details" \
                "Back to page 1|Thin vs thick provisioning" \
                "Quit|Come back when the LUN is ready - nothing has been changed"
            case "$choice" in
                0) GUIDE_DONE=1; return 0 ;;
                1) page=1 ;;
                *) quit_clean ;;
            esac
        fi
    done
}

choose_portal() {
    local host port rc out choice
    while true; do
        echo
        ask_required PORTAL_IP "Synology IP address" "the NAS address on your iSCSI network, e.g. 192.168.2.100" "$PORTAL_IP"
        PORTAL_IP="${PORTAL_IP// /}"
        host="$PORTAL_IP"
        port=3260
        if [[ "$PORTAL_IP" =~ ^(.+):([0-9]+)$ ]]; then
            host="${BASH_REMATCH[1]}"
            port="${BASH_REMATCH[2]}"
        fi
        if ! timeout 4 bash -c "exec 3<>/dev/tcp/${host}/${port}" 2>/dev/null; then
            err "Cannot reach ${host} on port ${port}"
            echo "    ${YELLOW}Check the IP, that iSCSI is enabled on the Synology, and your network / firewall.${NC}"
            menu_select choice 0 "Enter the IP again" "Quit"
            if [[ $choice -ne 0 ]]; then quit_clean; fi
            continue
        fi
        ok "The Synology answers on ${host}:${port}"

        rc=0
        out=$(timeout 30 iscsiadm -m discovery -t sendtargets -p "$PORTAL_IP" -o nonpersistent 2>&1) || rc=$?
        mapfile -t DISCOVERED_TARGETS < <(awk '$2 ~ /^iqn\./ { print $2 }' <<< "$out" | sort -u)
        if [[ $rc -ne 0 || ${#DISCOVERED_TARGETS[@]} -eq 0 ]]; then
            err "The Synology did not offer any iSCSI targets"
            echo "    ${DIM}$(head -n 2 <<< "$out" | tr '\n' ' ')${NC}"
            echo "    ${YELLOW}Create a target (see the guide) and check that it is enabled.${NC}"
            menu_select choice 0 "Try again|Press Enter to keep the same IP" "Quit"
            if [[ $choice -ne 0 ]]; then quit_clean; fi
            continue
        fi
        ok "Found ${#DISCOVERED_TARGETS[@]} target(s)"
        return 0
    done
}

choose_target() {
    local -a items=()
    local t label sel=0 i choice
    for (( i = 0; i < ${#DISCOVERED_TARGETS[@]}; i++ )); do
        t="${DISCOVERED_TARGETS[i]}"
        label="$t"
        if [[ "$t" == "$TARGET_IQN" ]]; then sel=$i; fi
        if iscsiadm -m session 2>/dev/null | awk -v t="$t" '$4 == t { f = 1 } END { exit !f }'; then
            label+=" ${GREEN}(connected)${NC}"
        fi
        items+=("${label}|Target: ${t##*:}")
    done
    items+=("Enter an IQN manually|If your target is not in the list")
    echo
    echo "  ${WHITE}Which target holds the backup LUN?${NC}"
    menu_select choice "$sel" "${items[@]}"
    if [[ $choice -eq ${#DISCOVERED_TARGETS[@]} ]]; then
        while true; do
            ask_required TARGET_IQN "Target IQN" "e.g. iqn.2000-01.com.synology:DS923.Target-1.2c0d1f17e14" "$TARGET_IQN"
            if valid_iqn "$TARGET_IQN"; then
                break
            fi
            err "That is not an iSCSI name. It starts with iqn. followed by a year and month, like iqn.2000-01.com.synology:..."
            TARGET_IQN=""
        done
    else
        TARGET_IQN="${DISCOVERED_TARGETS[choice]}"
    fi
    ok "Target: ${TARGET_IQN}"
}

# ask_chap [fresh]   - "fresh" = do not offer the stored login (it was just rejected)
ask_chap() {
    local fresh="${1:-}" choice mode="new" st user
    st=$(stored_chap_state)
    echo
    echo "  ${WHITE}Authentication${NC}"
    if [[ "$st" == "chap" && "$fresh" != "fresh" ]]; then
        user=$(node_field "$PORTAL_IP" "$TARGET_IQN" node.session.auth.username)
        menu_select choice 0 \
            "Use the CHAP login already stored here (user: ${user})|Recommended - nothing has to be typed" \
            "Enter a new CHAP login|Replaces the stored one" \
            "No authentication|Only if CHAP is disabled on the target"
        case "$choice" in
            0) mode="keep" ;;
            1) mode="new" ;;
            *) mode="none" ;;
        esac
    else
        menu_select choice $(( CHAP_MODE == 1 ? 0 : 1 )) \
            "CHAP - username + password (recommended)|As set on the Synology: Target › Edit › Authentication" \
            "No authentication|Only if CHAP is disabled on the target"
        if [[ $choice -ne 0 ]]; then mode="none"; fi
    fi
    case "$mode" in
        keep)
            CHAP_MODE=1
            CHAP_KEEP=1
            ok "Using the stored CHAP login"
            ;;
        none)
            CHAP_MODE=0
            CHAP_KEEP=0
            CHAP_USER=""
            CHAP_PASS=""
            ;;
        *)
            CHAP_MODE=1
            CHAP_KEEP=0
            ask_required CHAP_USER "CHAP username" "" "$CHAP_USER"
            ask_secret CHAP_PASS "CHAP password"
            if (( ${#CHAP_PASS} < 12 || ${#CHAP_PASS} > 16 )); then
                warn "Synology CHAP passwords are normally 12-16 characters - double-check it."
            fi
            ;;
    esac
}

test_login() {
    create_node_record
    apply_auth
    # A fresh record must not log in by itself before the install; an existing
    # one keeps whatever boot setting it already has.
    if [[ $NODE_PREEXISTED -eq 0 ]]; then
        node_update node.startup manual
    fi
    echo
    run_quiet_soft "Logging in to ${TARGET_IQN##*:}" \
        timeout 30 iscsiadm -m node -T "$TARGET_IQN" -p "$PORTAL_IP" --login
    LOGIN_RC=$RUN_RC
    if [[ $LOGIN_RC -eq 0 ]]; then
        PROBE_SESSION=1
        ok "IP address, target and credentials are correct"
        return 0
    fi
    if [[ $LOGIN_RC -eq 15 ]]; then
        PROBE_SESSION=0
        return 0
    fi
    return 1
}

show_login_error() {
    local tailout
    tailout=$(grep -v '^===\|^---' "$LOG_FILE" | tail -n 2 | tr '\n' ' ')
    echo
    if [[ $LOGIN_RC -eq 24 ]]; then
        panel_top "Login rejected by the Synology" "$RED"
        panel_line "Usually one of these:"
        panel_line "  • the CHAP username or password is wrong"
        panel_line "  • this server is not allowed to use the target (permissions / masking)"
        panel_line "    This server's initiator name: ${WHITE}${INITIATOR_IQN:-unknown}${NC}"
    elif [[ $LOGIN_RC -eq 124 || $LOGIN_RC -eq 8 ]]; then
        panel_top "The Synology did not answer in time" "$RED"
        panel_line "Check the network and that the target is enabled."
    else
        panel_top "Login failed (exit code ${LOGIN_RC})" "$RED"
        panel_line "${DIM}${tailout}${NC}"
        panel_line "Check the target's permissions and that a LUN is mapped to it."
        panel_line "This server's initiator name: ${WHITE}${INITIATOR_IQN:-unknown}${NC}"
    fi
    panel_bottom
}

dry_offline_connection() {   # dry run without iSCSI tools: type the details, nothing is tested
    render_setup 4
    echo "  ${DIM}Offline dry run: nothing is tested against the Synology.${NC}"
    echo
    ask_required PORTAL_IP "Synology IP address" "the NAS address on your iSCSI network, e.g. 192.168.2.100" "$PORTAL_IP"
    PORTAL_IP="${PORTAL_IP// /}"
    while true; do
        ask_required TARGET_IQN "Target IQN" "DSM › SAN Manager › iSCSI › Target, e.g. iqn.2000-01.com.synology:DS923.Target-1.2c0d1f17e14" "$TARGET_IQN"
        if valid_iqn "$TARGET_IQN"; then
            break
        fi
        err "That is not an iSCSI name. It starts with iqn. followed by a year and month, like iqn.2000-01.com.synology:..."
        TARGET_IQN=""
    done
    ok "Target: ${TARGET_IQN}"
    ask_chap fresh
}

dry_offline_lun() {   # dry run without iSCSI tools: say what the LUN is like
    local choice
    render_setup 5
    panel_top "Describe the LUN" "$CYAN"
    panel_line "The real installer would look at the LUN and decide. Here you say what it is like,"
    panel_line "so the plan shows the right steps."
    panel_bottom
    LUN_SIZE=""; LUN_SIZE_H="(size unknown)"; LUN_EMPTY=0; PROBE_PBS=0; PROBE_PBS_SUB=""
    menu_select choice 0 \
        "A new, empty LUN|The installer creates a partition and a filesystem" \
        "A LUN that already holds my PBS backups|Keep everything and re-attach the datastore" \
        "A LUN I want erased and formatted|Everything on it is lost"
    case "$choice" in
        0) DISK_ACTION="new"; choose_filesystem ;;
        1)
            DISK_ACTION="keep"; PROBE_PBS=1
            menu_select choice 0 "ext4|The existing filesystem is ext4" "XFS|The existing filesystem is XFS"
            if [[ $choice -eq 0 ]]; then FS_TYPE="ext4"; else FS_TYPE="xfs"; fi
            ;;
        *) DISK_ACTION="format"; choose_filesystem ;;
    esac
    menu_select choice 0 \
        "Thin|Allocation on the Synology, with space reclamation (weekly TRIM)" \
        "Thick|Space reserved on the Synology, no TRIM needed"
    if [[ $choice -eq 0 ]]; then LUN_PROV="thin"; LUN_DISCARD=1; else LUN_PROV="thick"; LUN_DISCARD=0; fi
}

setup_connection() {
    local choice
    if [[ $DRY_OFFLINE -eq 1 ]]; then dry_offline_connection; return 0; fi
    render_setup 4
    echo "  ${DIM}Everything is tested right away - before anything on this server is changed.${NC}"
    choose_portal
    while true; do
        choose_target
        if session_active; then
            ok "This server is already connected to that target"
            PROBE_SESSION=0
            case "$(stored_chap_state)" in
                chap)
                    CHAP_MODE=1
                    CHAP_KEEP=1
                    ok "Keeping the CHAP login already stored for this target"
                    ;;
                none)
                    CHAP_MODE=0
                    CHAP_KEEP=0
                    CHAP_USER=""
                    CHAP_PASS=""
                    ;;
                *)
                    warn "No complete CHAP login is stored for this target - enter it now."
                    echo "    ${DIM}It is saved for the next reconnect; the running connection is not touched.${NC}"
                    ask_chap fresh
                    ;;
            esac
            offer_stale_cleanup
            return 0
        fi
        ask_chap
        while true; do
            if test_login; then
                offer_stale_cleanup
                return 0
            fi
            show_login_error
            menu_select choice 0 \
                "Re-enter the login details|Username, password or authentication type" \
                "Try again|After fixing something on the Synology" \
                "Choose another target|Back to the target list" \
                "Quit|No disks have been touched"
            case "$choice" in
                0) ask_chap fresh ;;
                1) : ;;
                2) break ;;
                *) quit_clean ;;
            esac
        done
    done
}

choose_filesystem() {
    local choice def=0 rec="ext4"
    if [[ "$LUN_SIZE" =~ ^[0-9]+$ ]] && (( LUN_SIZE >= FOUR_TIB )); then
        def=1
        rec="XFS"
    fi
    echo
    panel_top "Choose a filesystem for the backups"
    panel_line "${WHITE}ext4${NC}  the proven Linux default · easy to repair · can be grown"
    panel_line "${WHITE}XFS${NC}   built for big volumes and millions of files · very fast to"
    panel_line "      format and check · can be grown, but never shrunk"
    panel_blank
    panel_line "Both are fully supported for PBS datastores. PBS stores backups as"
    panel_line "many small 'chunk' files - XFS handles that best on large LUNs."
    panel_line "Recommended for this ${LUN_SIZE_H} LUN: ${GREEN}${rec}${NC}"
    panel_bottom
    menu_select choice "$def" \
        "ext4|Created with 0% reserved blocks, so the whole LUN is usable for backups" \
        "XFS|Best choice for LUNs of 4 TB and larger"
    if [[ $choice -eq 0 ]]; then FS_TYPE="ext4"; else FS_TYPE="xfs"; fi
    ok "Filesystem: ${FS_TYPE}"
}

setup_lun() {
    local choice keep_label devs
    if [[ $DRY_OFFLINE -eq 1 ]]; then dry_offline_lun; return 0; fi
    while true; do
        render_setup 5
        info "Waiting for the LUN to appear..."
        devs=$(wait_for_devices) || devs=""
        if [[ -n "$devs" ]]; then
            mapfile -t LUN_DEVS <<< "$devs"
            break
        fi
        err "The login worked, but no disk appeared."
        echo "    ${YELLOW}Most likely no LUN is mapped to this target on the Synology.${NC}"
        menu_select choice 0 "Try again|After mapping a LUN to the target" "Quit"
        if [[ $choice -ne 0 ]]; then quit_clean; fi
        iscsiadm -m session --rescan >/dev/null 2>&1 || true
    done
    if [[ ${#LUN_DEVS[@]} -gt 1 ]]; then
        choose_lun
        render_setup 5
    else
        DEVICE_PATH="${LUN_DEVS[0]}"
    fi
    info "Inspecting the LUN ${DIM}(read-only - nothing is written)${NC}"
    probe_lun
    render_setup 5
    show_lun_report

    if [[ -n "$PROBE_MOUNTED_AT" ]]; then
        DISK_ACTION="mounted"
        FS_TYPE="$PROBE_FS"
        echo
        ok "This LUN is already set up on this server - it will be kept exactly as it is."
        sleep 2
    elif [[ $LUN_EMPTY -eq 1 ]]; then
        DISK_ACTION="new"
        choose_filesystem
    else
        while true; do
            echo
            if [[ -n "$PROBE_NODE" ]]; then
                if [[ $PROBE_PBS -eq 1 ]]; then
                    keep_label="Keep it and re-attach the existing PBS datastore (recommended)"
                    warn "This LUN already contains backups."
                else
                    keep_label="Keep the existing ${PROBE_FS} filesystem and its data"
                    warn "This LUN is not empty."
                fi
                menu_select choice 0 \
                    "${keep_label}|Nothing on the LUN is erased" \
                    "${RED}Format the LUN - erase everything${NC}|Creates a new partition + filesystem" \
                    "Quit|Nothing has been changed"
                case "$choice" in
                    0)
                        DISK_ACTION="keep"
                        FS_TYPE="$PROBE_FS"
                        ok "The existing data will be kept"
                        break
                        ;;
                    2) quit_clean ;;
                esac
            else
                warn "This LUN contains something this installer cannot use."
                menu_select choice 0 \
                    "${RED}Format the LUN - erase everything${NC}|Only if you are sure nothing else uses this LUN" \
                    "Quit|Nothing has been changed"
                if [[ $choice -ne 0 ]]; then quit_clean; fi
            fi
            if confirm_erase; then
                DISK_ACTION="format"
                choose_filesystem
                break
            fi
            info "Not formatted - choose again."
        done
    fi
    logout_probe
    sleep 1
}

# check_mount_path VALUE - the rules for a mount path, shared by the terminal and the web guide.
# Returns 0 when usable. Sets MP_NORM (cleaned path), MP_ERR (what is wrong), MP_HINT (more lines,
# separated by newlines) and MP_WARN (a note that does not stop the install).
check_mount_path() {
    local src old_script old_target old_ds
    MP_NORM="$1"; MP_ERR=""; MP_HINT=""; MP_WARN=""
    if [[ "$MP_NORM" != /* || "$MP_NORM" =~ [[:space:]] ]]; then
        MP_ERR="The mount path must be absolute (start with /) and contain no spaces."
        return 1
    fi
    if [[ "$MP_NORM" != "/" ]]; then
        MP_NORM="${MP_NORM%/}"
    fi
    case "$MP_NORM" in
        /|/bin|/bin/*|/boot|/boot/*|/dev|/dev/*|/etc|/etc/*|/lib*|/proc|/proc/*|/root|/run|/run/*|/sbin|/sbin/*|/sys|/sys/*|/usr|/usr/*|/var|/tmp|/home)
            MP_ERR="${MP_NORM} is a system directory - choose something like /mnt/synology."
            return 1
            ;;
    esac
    if mountpoint -q "$MP_NORM" 2>/dev/null; then
        src=$(findmnt -nro SOURCE "$MP_NORM" 2>/dev/null || true)
        MP_ERR="${MP_NORM} is already in use by ${src:-another device}."
        return 1
    fi
    if [[ -d "$MP_NORM" && -n "$(ls -A "$MP_NORM" 2>/dev/null)" ]]; then
        MP_ERR="${MP_NORM} exists and is not empty - choose an empty or new directory."
        return 1
    fi
    if [[ $ADD_DRIVE -eq 1 && -e "/usr/local/bin/check-iscsi-session-$(basename "$MP_NORM").sh" ]]; then
        MP_ERR="A drive called '$(basename "$MP_NORM")' is already set up - choose a different last part of the path."
        return 1
    fi
    old_script="/usr/local/bin/check-iscsi-session-$(basename "$MP_NORM").sh"
    old_target=""
    if [[ -f "$old_script" ]]; then
        old_target=$(awk -F= '/^TARGET=/ { print $2; exit }' "$old_script" | tr -d "\"'")
    fi
    old_ds=$(datastores_on "$MP_NORM" | paste -sd' ' - || true)
    if [[ -n "$old_target" && "$old_target" != "${TARGET_IQN:-}" ]] || [[ -z "$old_target" && -n "$old_ds" ]]; then
        MP_ERR="${MP_NORM} already belongs to another drive${old_target:+ (target ${old_target##*:})}${old_ds:+, datastore ${old_ds}}."
        MP_HINT="Installing here would overwrite that drive's mount, monitor and datastore path.
Choose a different path, or remove the old drive first: pbs-post-install.sh --remove-drive"
        return 1
    fi
    if awk -v p="$MP_NORM" '!/^[[:space:]]*#/ && $2 == p { f = 1 } END { exit !f }' /etc/fstab; then
        MP_WARN="/etc/fstab already has an entry for ${MP_NORM} - it will be replaced (a backup is kept)."
    fi
    return 0
}

ask_mount_path() {
    local line
    while true; do
        echo
        ask_required MOUNT_PATH "Mount path" "where the LUN is mounted on this server" "${MOUNT_PATH:-/mnt/synology}"
        if ! check_mount_path "$MOUNT_PATH"; then
            MOUNT_PATH="$MP_NORM"
            err "$MP_ERR"
            if [[ -n "$MP_HINT" ]]; then
                while IFS= read -r line; do echo "    ${DIM}${line}${NC}"; done <<< "$MP_HINT"
            fi
            continue
        fi
        MOUNT_PATH="$MP_NORM"
        if [[ -n "$MP_WARN" ]]; then warn "$MP_WARN"; fi
        ok "Mount path: ${MOUNT_PATH}"
        return 0
    done
}

# check_ds_path PATH iscsi|local - the rules for a datastore path, shared with the web guide.
# Sets DP_NORM, DP_ERR, DP_HINT and DP_WARN (local mode: not a mount point - needs a yes from the user)
check_ds_path() {
    local clash
    DP_NORM="${1%/}"; DP_ERR=""; DP_HINT=""; DP_WARN=""
    if [[ "$2" == "iscsi" ]]; then
        if [[ "$DP_NORM" != "$MOUNT_PATH" && "$DP_NORM" != "$MOUNT_PATH"/* ]]; then
            DP_ERR="The datastore path must be on the LUN (${MOUNT_PATH} or a folder below it)."
            return 1
        fi
        clash=$(ds_overlapping "$DP_NORM" | paste -sd' ' - || true)
        if [[ -n "$clash" ]]; then
            DP_ERR="${DP_NORM} overlaps the datastore ${clash}. PBS does not allow datastores inside each other."
            DP_HINT="Choose another path, or remove that datastore first (pbs-post-install.sh --remove-drive)."
            return 1
        fi
        return 0
    fi
    if [[ "$DP_NORM" != /* ]]; then
        DP_ERR="The path must be absolute (start with /)."
        return 1
    fi
    if ! mountpoint -q "$DP_NORM" 2>/dev/null; then
        DP_WARN="${DP_NORM} is not a mount point - backups would land on the local system disk."
    fi
    return 0
}

setup_datastore_questions() {
    local default_path="" choice clash
    DS_REUSE=0
    DS_SKIP=0
    echo
    panel_top "PBS datastore"
    if [[ $DO_ISCSI -eq 1 ]]; then
        if [[ $PROBE_PBS -eq 1 && ( "$DISK_ACTION" == "keep" || "$DISK_ACTION" == "mounted" ) ]]; then
            DS_REUSE=1
            DS_PATH="${MOUNT_PATH}${PROBE_PBS_SUB}"
            panel_line "The existing datastore will be ${GREEN}re-attached${NC} - all backups stay."
            panel_line "Path: ${WHITE}${DS_PATH}${NC}"
            if ! reuse_supported; then
                panel_line "${YELLOW}This PBS version cannot re-attach from the command line (needs 3.3+).${NC}"
                panel_line "${YELLOW}The LUN is still mounted - add it afterwards in the web UI.${NC}"
            fi
        elif [[ "$DISK_ACTION" == "keep" && $PROBE_FILES -gt 0 ]]; then
            default_path="${MOUNT_PATH}/pbs-datastore"
            panel_line "The LUN contains other files, so a sub-folder is suggested."
        else
            default_path="$MOUNT_PATH"
            panel_line "The datastore will use the whole LUN."
        fi
    else
        panel_line "The datastore needs an existing directory - ideally a mounted disk."
    fi
    panel_bottom

    while true; do
        ask_required DS_NAME "Datastore name" "3-32 characters: letters, digits, . _ -" "${DS_NAME:-synology-backup}"
        if ! valid_ds_name "$DS_NAME"; then
            err "Use 3-32 characters: letters, digits, dot, underscore or dash (not starting with . or -)."
            continue
        fi
        if ds_exists "$DS_NAME"; then
            warn "A datastore called '${DS_NAME}' already exists on this server."
            menu_select choice 0 "Choose another name" "Keep the existing datastore - skip this step"
            if [[ $choice -eq 1 ]]; then
                DS_SKIP=1
                return 0
            fi
            continue
        fi
        break
    done

    if [[ $DS_REUSE -eq 1 ]]; then
        clash=$(ds_overlapping "$DS_PATH" | paste -sd' ' - || true)
        if [[ -n "$clash" ]]; then
            warn "${DS_PATH} is already used by the datastore ${clash} - it is left as it is and no new datastore is added."
            DS_SKIP=1
        fi
        return 0
    fi

    if [[ $DO_ISCSI -eq 1 ]]; then
        while true; do
            ask_input DS_PATH "Datastore path" "press Enter for the suggested path" "$default_path"
            if [[ -z "$DS_PATH" ]]; then
                DS_PATH="$default_path"
            fi
            if ! check_ds_path "$DS_PATH" iscsi; then
                DS_PATH="$DP_NORM"
                err "$DP_ERR"
                if [[ -n "$DP_HINT" ]]; then echo "    ${DIM}${DP_HINT}${NC}"; fi
                continue
            fi
            DS_PATH="$DP_NORM"
            break
        done
    else
        while true; do
            ask_required DS_PATH "Datastore path" "e.g. /mnt/datastore/backup" "$DS_PATH"
            if ! check_ds_path "$DS_PATH" local; then
                DS_PATH="$DP_NORM"
                err "$DP_ERR"
                continue
            fi
            DS_PATH="$DP_NORM"
            if [[ -z "$DP_WARN" ]]; then
                break
            fi
            warn "$DP_WARN"
            if ask_yn "Use it anyway?" danger; then
                break
            fi
        done
    fi
}

setup_alerts() {
    local choice def=0
    case "$NOTIFY_MODE" in
        url)  def=1 ;;
        mail) def=2 ;;
    esac
    echo
    panel_top "Alerts from the monitor"
    panel_line "The monitor repairs a lost iSCSI connection by itself."
    panel_line "It can also tell you when something is wrong - and when it is fixed."
    panel_bottom
    while true; do
        menu_select choice "$def" \
            "No alerts|The monitor only writes to /var/log/iscsi-monitor.log" \
            "Push message / webhook|ntfy.sh, or any URL that accepts a plain POST request" \
            "Email|Sent with this server's sendmail / postfix"
        case "$choice" in
            0)
                NOTIFY_MODE="none"
                NOTIFY_URL=""
                NOTIFY_MAIL=""
                break
                ;;
            1)
                while true; do
                    ask_required NOTIFY_URL "Alert URL" "e.g. https://ntfy.sh/my-secret-topic  (keep the topic name secret)" "$NOTIFY_URL"
                    if valid_alert_url "$NOTIFY_URL"; then
                        break
                    fi
                    err "The URL must start with http:// or https:// and contain no spaces."
                done
                if ! command -v curl >/dev/null 2>&1 && [[ $DRY_RUN -eq 1 ]]; then
                    info "curl is not installed - the real installer would install it."
                elif ! command -v curl >/dev/null 2>&1; then
                    run_quiet "Installing curl" "${APT_ENV[@]}" apt-get "${APT_OPTS[@]}" install curl
                fi
                NOTIFY_MODE="url"
                NOTIFY_MAIL=""
                break
                ;;
            2)
                if ! command -v sendmail >/dev/null 2>&1; then
                    err "sendmail was not found on this server - set up postfix first, or use a push message."
                    continue
                fi
                while true; do
                    ask_required NOTIFY_MAIL "Email address" "where the alerts are sent" "$NOTIFY_MAIL"
                    if valid_alert_mail "$NOTIFY_MAIL"; then
                        break
                    fi
                    err "That does not look like an email address."
                done
                NOTIFY_MODE="mail"
                NOTIFY_URL=""
                break
                ;;
        esac
    done
}

setup_mount_ds() {
    if [[ $DO_ISCSI -eq 0 && $DO_DS -eq 0 && $DO_MOTD -eq 0 ]]; then
        return 0
    fi
    render_setup 6
    if [[ $DO_ISCSI -eq 1 ]]; then
        if [[ "$DISK_ACTION" == "mounted" ]]; then
            MOUNT_PATH="$PROBE_MOUNTED_AT"
            if [[ $ADD_DRIVE -eq 1 && -f "/usr/local/bin/check-iscsi-session-$(basename "$MOUNT_PATH").sh" ]]; then
                err "This LUN is already set up as a drive (${MOUNT_PATH}). Nothing was changed."
                echo "  ${DIM}To add another drive, create a new LUN on the Synology and choose that one.${NC}"
                exit 0
            fi
            ok "The LUN stays mounted at ${MOUNT_PATH}"
        else
            ask_mount_path
        fi
    fi
    if [[ $DO_DS -eq 1 ]]; then
        setup_datastore_questions
    fi
    if [[ $DO_ISCSI -eq 1 ]]; then
        setup_alerts
    fi
    setup_motd
}

setup_motd() {
    local choice def=0 cur
    if [[ $DO_MOTD -ne 1 ]]; then
        return 0
    fi
    # an earlier choice (also made in pbs-menu > Settings) is the preselected one
    cur=$(motd_conf_val MODE)
    case "$cur" in dashboard|live|prompt) MOTD_MODE="$cur" ;; esac
    case "$MOTD_MODE" in dashboard) def=1 ;; live) def=2 ;; esac
    echo
    panel_top "Login screen"
    panel_line "When you log in you are met by a live dashboard: server health,"
    panel_line "the Synology connection, free space and the latest backups."
    panel_line "Press ${CYAN}m${NC} for a menu: live view, repair, logs, updates and help."
    panel_bottom
    menu_select choice "$def" \
        "Dashboard + menu prompt|After the dashboard press m for the menu - it waits 5 seconds, then your shell" \
        "Dashboard only|Shows the dashboard and your shell right away - the menu is still there as: pbs-menu" \
        "Live dashboard|Stays open and refreshes every 3 seconds until you press q - with a key bar (menu, log, repair, updates)"
    case "$choice" in
        1) MOTD_MODE="dashboard" ;;
        2) MOTD_MODE="live" ;;
        *) MOTD_MODE="prompt" ;;
    esac
}

# The "Your plan" table (also used by the web guide)
review_table() {
    local trim_txt="" lun_txt="" alert_txt=""
    panel_top "Your plan"
    kv "Repository" "$( [[ $DO_REPO -eq 1 ]] && echo 'switch to no-subscription' || echo 'unchanged' )"
    kv "Upgrade" "$( [[ $DO_UPGRADE -eq 1 ]] && echo 'apt full-upgrade' || echo 'no' )"
    if [[ $DO_ISCSI -eq 1 ]]; then
        kv "Synology" "$PORTAL_IP"
        kv "Target" "$TARGET_IQN"
        if [[ $CHAP_MODE -eq 1 ]]; then
            kv "Login" "CHAP · ${CHAP_USER} / ••••••••"
        else
            kv "Login" "no authentication"
        fi
        if [[ ${#LUN_DEVS[@]} -gt 1 ]]; then
            lun_txt=" · LUN ${LUN_NUM:-?} (1 of ${#LUN_DEVS[@]} on this target)"
        fi
        kv "LUN" "${LUN_SIZE_H} · $( case "$LUN_PROV" in thin) echo 'thin · weekly TRIM' ;; thin-off) echo 'thin · reclamation off' ;; thick) echo 'thick · no TRIM needed' ;; *) [[ $LUN_DISCARD -eq 1 ]] && echo 'TRIM supported' || echo 'no TRIM' ;; esac )${lun_txt}"
        case "$DISK_ACTION" in
            new)     kv "Disk" "${GREEN}create GPT partition + ${FS_TYPE}${NC}" ;;
            format)  kv "Disk" "${RED}ERASE the LUN and format it as ${FS_TYPE}${NC}" ;;
            keep)    kv "Disk" "${GREEN}keep the existing ${FS_TYPE} - no data is touched${NC}" ;;
            mounted) kv "Disk" "${GREEN}already mounted - unchanged${NC}" ;;
        esac
        kv "Mount path" "$MOUNT_PATH"
        if [[ $LUN_DISCARD -eq 1 ]]; then trim_txt=" · weekly TRIM"; fi
        kv "Monitoring" "health check + auto-repair every minute${trim_txt}"
        kv "Resilience" "waits $(( REPLACEMENT_TIMEOUT / 60 )) min for the NAS · PBS starts after the mount"
        case "$NOTIFY_MODE" in
            url)  alert_txt="push message / webhook ($(sed -E 's#^(https?://[^/]+).*#\1#' <<< "$NOTIFY_URL"))" ;;
            mail) alert_txt="email to ${NOTIFY_MAIL}" ;;
            *)    alert_txt="none - log file only" ;;
        esac
        kv "Alerts" "$alert_txt"
    else
        kv "iSCSI" "no"
    fi
    if [[ $DO_DS -eq 1 ]]; then
        if [[ $DS_SKIP -eq 1 ]]; then
            kv "Datastore" "'${DS_NAME}' already exists - unchanged"
        elif [[ $DS_REUSE -eq 1 ]]; then
            kv "Datastore" "${GREEN}re-attach${NC} '${DS_NAME}' at ${DS_PATH}"
        else
            kv "Datastore" "create '${DS_NAME}' at ${DS_PATH}"
        fi
    else
        kv "Datastore" "no"
    fi
    kv "Popup" "$( [[ $DO_NAG -eq 1 ]] && echo 'remove the subscription popup (you chose this)' || echo 'unchanged' )"
    kv "Login screen" "$( [[ $DO_MOTD -eq 1 ]] && case "$MOTD_MODE" in prompt) echo 'dashboard + menu prompt' ;; dashboard) echo 'dashboard only' ;; live) echo 'live dashboard (stays open until q)' ;; esac || echo 'unchanged' )"
    panel_bottom
}

setup_review() {
    local choice
    render_setup 7
    review_table
    local start_item="Start the installation|Runs on its own from here - grab a coffee"
    if [[ $DRY_RUN -eq 1 ]]; then start_item="Show the dry-run plan|Nothing is changed"; fi
    menu_select choice 0 \
        "$start_item" \
        "Go back and change something|Your answers are kept as defaults" \
        "Quit|Nothing on any disk has been changed"
    case "$choice" in
        0) return 0 ;;
        1) return 1 ;;
        *) quit_clean ;;
    esac
}

run_setup() {
    if [[ $ADD_DRIVE -eq 0 ]]; then
        setup_welcome
    fi
    while true; do
        if [[ $ADD_DRIVE -eq 0 ]]; then
            setup_options
        fi
        if [[ $DO_ISCSI -eq 1 ]]; then
            setup_tools
            setup_synology_guide
            setup_connection
            setup_lun
        else
            DISK_ACTION=""
            PROBE_PBS=0
        fi
        setup_mount_ds
        if setup_review; then
            return 0
        fi
    done
}

# ===========================================================================
# INSTALLATION (unattended)
# ===========================================================================
step_repos() {
    local f
    if [[ $DO_REPO -ne 1 ]]; then
        skip_step $S_REPO "unchanged"
        return 0
    fi
    begin_step $S_REPO
    disable_enterprise_repos || ok "Enterprise repository already off"

    if grep -rqsE '^[[:space:]]*deb .*pbs-no-subscription' /etc/apt/sources.list /etc/apt/sources.list.d/ \
        || grep -rqsE '^Components:.*pbs-no-subscription' /etc/apt/sources.list.d/; then
        ok "No-subscription repository already present"
    elif [[ -f /usr/share/keyrings/proxmox-archive-keyring.gpg ]]; then
        cat > /etc/apt/sources.list.d/pbs-no-subscription.sources <<EOF
Types: deb
URIs: http://download.proxmox.com/debian/pbs
Suites: ${OS_CODENAME}
Components: pbs-no-subscription
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
EOF
        ok "Added the no-subscription repository (deb822)"
    else
        echo "deb http://download.proxmox.com/debian/pbs ${OS_CODENAME} pbs-no-subscription" \
            > /etc/apt/sources.list.d/pbs-no-subscription.list
        ok "Added the no-subscription repository"
    fi
    APT_WARN=""
    apt_update
    finish_step $S_REPO "no-subscription enabled${APT_WARN:+ ($APT_WARN)}"
}

step_upgrade() {
    if [[ $DO_UPGRADE -ne 1 ]]; then
        skip_step $S_UPG "not requested"
        return 0
    fi
    begin_step $S_UPG
    if [[ $APT_UPDATED -eq 0 ]]; then
        apt_update
    fi
    run_quiet "Upgrading packages (this can take a few minutes)" \
        "${APT_ENV[@]}" apt-get "${APT_OPTS[@]}" full-upgrade
    NEED_REBOOT=1
    finish_step $S_UPG "packages upgraded"
}

step_connect() {
    local dev_size dev_wwn devs
    begin_step $S_CONN
    ensure_iscsi_service
    create_node_record
    apply_auth
    node_update node.startup automatic
    node_update node.session.timeo.replacement_timeout "$REPLACEMENT_TIMEOUT"
    ok "Only this target is set to log in automatically at boot"
    ok "Reconnect patience: $(( REPLACEMENT_TIMEOUT / 60 )) minutes ${DIM}(survives a Synology reboot or update)${NC}"

    if session_active; then
        ok "Session already active"
    else
        run_quiet_soft "Logging in to the target" \
            timeout 30 iscsiadm -m node -T "$TARGET_IQN" -p "$PORTAL_IP" --login
        if [[ $RUN_RC -ne 0 && $RUN_RC -ne 15 ]]; then
            fatal "Login failed (exit code ${RUN_RC}) even though the test during setup worked."
        fi
    fi

    if apply_live_timeout; then
        ok "The running session uses the longer reconnect patience right away"
    fi

    info "Waiting for the disk to appear..."
    devs=$(wait_for_devices) || devs=""
    if [[ -z "$devs" ]]; then
        fatal "Could not detect a running iSCSI disk for target ${TARGET_IQN}."
    fi
    DEVICE_PATH=$(pick_chosen_lun "$devs") || DEVICE_PATH=""
    if [[ -z "$DEVICE_PATH" ]]; then
        fatal "The LUN chosen during setup (${LUN_WWN:-LUN ${LUN_NUM:-?}}) is no longer offered by the target - stopping to protect your data."
    fi

    # Make sure this is the very same LUN that was inspected during setup
    dev_size=$(lsblk -dnbo SIZE "$DEVICE_PATH" 2>/dev/null | tr -d ' ' || true)
    dev_wwn=$(lsblk -dno WWN "$DEVICE_PATH" 2>/dev/null | tr -d ' ' || true)
    if [[ "$dev_size" != "$LUN_SIZE" || ( -n "$LUN_WWN" && "$dev_wwn" != "$LUN_WWN" ) ]]; then
        fatal "The LUN looks different from the one inspected during setup - stopping to protect your data."
    fi
    ok "LUN identity confirmed (${LUN_SIZE_H}${LUN_WWN:+, WWN $LUN_WWN})"
    finish_step $S_CONN "$DEVICE_PATH"
}

step_disk() {
    local p part_name attempt
    case "$DISK_ACTION" in
        mounted)
            PARTITION="$PROBE_NODE"
            UUID="$PROBE_UUID"
            skip_step $S_DISK "kept - already mounted"
            return 0
            ;;
        keep)
            begin_step $S_DISK
            PARTITION=$(blkid -U "$PROBE_UUID" 2>/dev/null || true)
            if [[ -z "$PARTITION" || ! -b "$PARTITION" ]]; then
                fatal "The existing filesystem (UUID ${PROBE_UUID}) was not found on the LUN."
            fi
            FS_TYPE=$(blkid -p -s TYPE -o value "$PARTITION" 2>/dev/null || echo "$PROBE_FS")
            UUID="$PROBE_UUID"
            ok "Keeping the existing ${FS_TYPE} filesystem on ${PARTITION}"
            finish_step $S_DISK "kept ${FS_TYPE} on ${PARTITION}"
            return 0
            ;;
    esac

    begin_step $S_DISK
    release_holders
    for p in $(lsblk -nlo NAME,TYPE "$DEVICE_PATH" | awk '$2 == "part" { print "/dev/" $1 }'); do
        wipefs -a "$p" >> "$LOG_FILE" 2>&1 || true
    done
    run_quiet "Removing old signatures" wipefs -a "$DEVICE_PATH"
    run_quiet "Creating GPT partition table" parted -s "$DEVICE_PATH" mklabel gpt
    run_quiet "Creating partition" parted -s -a optimal "$DEVICE_PATH" mkpart "$FS_LABEL" "$FS_TYPE" 0% 100%
    partprobe "$DEVICE_PATH" >/dev/null 2>&1 || true
    udevadm settle >/dev/null 2>&1 || true

    PARTITION=""
    for attempt in $(seq 1 10); do
        part_name=$(lsblk -nlo NAME,TYPE "$DEVICE_PATH" | awk '$2 == "part" { print $1; exit }')
        if [[ -n "$part_name" && -b "/dev/$part_name" ]]; then
            PARTITION="/dev/$part_name"
            break
        fi
        sleep 1
    done
    if [[ -z "$PARTITION" ]]; then
        fatal "The partition was not created on ${DEVICE_PATH}."
    fi

    if [[ "$FS_TYPE" == "xfs" ]]; then
        run_quiet "Formatting ${PARTITION} as XFS" mkfs.xfs -f -K -L "$FS_LABEL" "$PARTITION"
    else
        run_quiet "Formatting ${PARTITION} as ext4" \
            mkfs.ext4 -F -m 0 -E nodiscard -L "$FS_LABEL" "$PARTITION"
    fi
    udevadm settle >/dev/null 2>&1 || true

    UUID=$(blkid -p -s UUID -o value "$PARTITION" 2>/dev/null || true)
    if [[ -z "$UUID" ]]; then
        fatal "Cannot determine the UUID of ${PARTITION}"
    fi
    finish_step $S_DISK "${FS_TYPE} on ${PARTITION}"
}

step_mount() {
    local unit unit_name tmp_fstab service_name current
    begin_step $S_MOUNT
    FSTAB_ENTRY="UUID=${UUID} ${MOUNT_PATH} ${FS_TYPE} defaults,_netdev,nofail,x-systemd.device-timeout=30 0 0"

    if [[ "$DISK_ACTION" == "mounted" ]]; then
        # v1.5: also correct an existing line written by an older version
        current=$(awk -v p="$MOUNT_PATH" '!/^[[:space:]]*#/ && $2 == p' /etc/fstab | head -n 1)
        if [[ "$current" == "$FSTAB_ENTRY" ]]; then
            ok "Already mounted and /etc/fstab is correct"
        else
            cp /etc/fstab "/etc/fstab.backup.$(date +%Y%m%d-%H%M%S)"
            tmp_fstab=$(mktemp)
            awk -v p="$MOUNT_PATH" '/^[[:space:]]*#/ || $2 != p' /etc/fstab > "$tmp_fstab"
            cat "$tmp_fstab" > /etc/fstab
            rm -f "$tmp_fstab"
            echo "$FSTAB_ENTRY" >> /etc/fstab
            systemctl daemon-reload
            if [[ -n "$current" ]]; then
                ok "Updated the /etc/fstab entry to the current format (backup saved)"
            else
                ok "Added the missing /etc/fstab entry (backup saved)"
            fi
        fi
        finish_step $S_MOUNT "$MOUNT_PATH (already mounted)"
        return 0
    fi

    service_name=$(basename "$MOUNT_PATH")
    mkdir -p "$MOUNT_PATH"

    # Remove stale systemd units left over from older versions of this script
    for unit in \
        "/etc/systemd/system/mnt-datastore-${service_name}.mount" \
        "/etc/systemd/system/mnt-datastore-${service_name}.automount" \
        "/etc/systemd/system/$(systemd-escape --path --suffix=mount "$MOUNT_PATH")" \
        "/etc/systemd/system/$(systemd-escape --path --suffix=automount "$MOUNT_PATH")"; do
        if [[ -f "$unit" ]]; then
            unit_name=$(basename "$unit")
            systemctl stop "$unit_name" 2>/dev/null || true
            systemctl disable "$unit_name" 2>/dev/null || true
            rm -f "$unit"
        fi
    done

    if mountpoint -q "$MOUNT_PATH"; then
        fatal "${MOUNT_PATH} was mounted by something else after setup - stopping."
    fi

    cp /etc/fstab "/etc/fstab.backup.$(date +%Y%m%d-%H%M%S)"
    # Remove existing entries for exactly this mount point (2nd field); keep comments
    tmp_fstab=$(mktemp)
    awk -v p="$MOUNT_PATH" '/^[[:space:]]*#/ || $2 != p' /etc/fstab > "$tmp_fstab"
    cat "$tmp_fstab" > /etc/fstab
    rm -f "$tmp_fstab"
    echo "$FSTAB_ENTRY" >> /etc/fstab
    ok "fstab entry written (backup saved)"
    systemctl daemon-reload

    # While nothing is mounted, make the bare directory immutable so nothing
    # (e.g. PBS) can ever write into it on the local disk if the mount is missing.
    chattr +i "$MOUNT_PATH" 2>/dev/null || warn "Could not set the immutable flag on ${MOUNT_PATH}"

    run_quiet "Mounting ${MOUNT_PATH}" mount "$MOUNT_PATH"
    if ! mountpoint -q "$MOUNT_PATH"; then
        fatal "Mount failed"
    fi
    finish_step $S_MOUNT "$MOUNT_PATH ($(df -h --output=size "$MOUNT_PATH" | tail -n 1 | tr -d ' '))"
}

# Writes the monitor script to $1. Target, portal and mount path are baked in;
# the alert settings live in a separate root-only config file.
write_monitor_script() {
    local dest="$1" service_name
    service_name=$(basename "$MOUNT_PATH")
    {
        echo '#!/bin/bash'
        echo "# Auto-generated iSCSI session, mount and health monitor for $service_name (pbs-post-install v${VERSION})"
        printf 'TARGET=%q\n' "$TARGET_IQN"
        printf 'PORTAL=%q\n' "$PORTAL_IP"
        printf 'MOUNT_PATH=%q\n' "$MOUNT_PATH"
        printf 'LOCK_FILE=%q\n' "/run/lock/iscsi-monitor-${service_name}.lock"
        printf 'STATE_FILE=%q\n' "/run/iscsi-monitor-${service_name}.state"
        printf 'CONF_FILE=%q\n' "/etc/pbs-iscsi-monitor-${service_name}.conf"
        cat <<'MONITOR_EOF'
LOG_FILE="/var/log/iscsi-monitor.log"
WRITE_TEST_SECS=20      # a write that takes longer = the storage is not answering
REPAIR_COOLDOWN=300     # at most one automatic repair every 5 minutes
RESTART_PBS=1           # restart the PBS services after a successful repair
AUTH_RETRY=900          # after a rejected login (wrong/missing CHAP) try only every 15 minutes
NOTIFY_MODE="none"
NOTIFY_URL=""
NOTIFY_MAIL=""
# shellcheck disable=SC1090
[ -r "$CONF_FILE" ] && . "$CONF_FILE"
AUTH_FILE="${STATE_FILE}.authfail"

# Never run two copies at once (cron fires every minute). A write test that is
# stuck on dead storage keeps this lock, so runs can never pile up behind it.
exec 9>"$LOCK_FILE"
flock -n 9 || exit 0

log_message() {
    echo "$(date '+%Y-%m-%d %H:%M:%S'): $1" >> "$LOG_FILE"
}

notify() {
    case "$NOTIFY_MODE" in
        url)
            if [ -n "$NOTIFY_URL" ]; then
                timeout 20 curl -fsS -m 15 -H "Title: $1" -d "$2" "$NOTIFY_URL" >/dev/null 2>&1 \
                    || log_message "Could not send the alert (webhook)"
            fi
            ;;
        mail)
            if [ -n "$NOTIFY_MAIL" ]; then
                printf 'To: %s\nSubject: %s\n\n%s\n' "$NOTIFY_MAIL" "$1" "$2" | timeout 20 sendmail -t >/dev/null 2>&1 \
                    || log_message "Could not send the alert (email)"
            fi
            ;;
    esac
    return 0
}

# The session exists AND is logged in (a login command that "succeeds" is not proof)
session_logged_in() {
    timeout 20 iscsiadm -m session -P 3 2>/dev/null | awk -v t="$TARGET" '
        /^[[:space:]]*Target:/ { in_t = ($2 == t) }
        in_t && /iSCSI Session State:/ { st = $NF }
        END { exit !(st == "LOGGED_IN") }'
}

# Exact IQN match (field 4 of "iscsiadm -m session")
session_present() {
    timeout 20 iscsiadm -m session 2>/dev/null | awk -v t="$TARGET" '$4 == t { f = 1 } END { exit !f }'
}

# Logs in. 0 = connected, 24 = the Synology rejected the login (authentication),
# anything else = failed. A rejected login is NOT retried every minute: repeating
# a wrong password floods the Synology's log and can lock the account.
do_login() {
    local rc=0 out
    out=$(timeout 30 iscsiadm -m node -T "$TARGET" -p "$PORTAL" --login 2>&1) || rc=$?
    if [ "$rc" -eq 0 ] || [ "$rc" -eq 15 ]; then
        rm -f "$AUTH_FILE"
        return 0
    fi
    if [ "$rc" -eq 24 ] || printf '%s' "$out" | grep -qiE 'authentication failed|authorization failure|failed to authenticate'; then
        date +%s > "$AUTH_FILE"
        log_message "Login REJECTED by the Synology: the stored CHAP username/password is missing or wrong."
        log_message "Not retrying for $(( AUTH_RETRY / 60 )) minutes. Fix it with:  pbs-post-install.sh --fix-login  (or run the installer with --fix-login)"
        return 24
    fi
    return 1
}

# findmnt only reads /proc/self/mountinfo, so it can never hang on dead storage
is_mounted() {
    findmnt -rn -M "$MOUNT_PATH" >/dev/null 2>&1
}

mount_is_readonly() {
    local o
    o=$(findmnt -rn -M "$MOUNT_PATH" -o OPTIONS 2>/dev/null)
    case ",${o}," in
        *,ro,*) return 0 ;;
    esac
    return 1
}

# Creates, syncs and removes a small file on the LUN.
# 0 = ok, 2 = the write failed, 3 = no answer within WRITE_TEST_SECS
write_test() {
    local f="$MOUNT_PATH/.pbs-monitor-test" pid
    ( : > "$f" && sync -d "$f" && rm -f "$f" ) 2>/dev/null &
    pid=$!
    for _ in $(seq 1 "$WRITE_TEST_SECS"); do
        if ! kill -0 "$pid" 2>/dev/null; then
            break
        fi
        sleep 1
    done
    if kill -0 "$pid" 2>/dev/null; then
        return 3
    fi
    if wait "$pid"; then
        return 0
    fi
    return 2
}

# 0 = healthy, 1 = storage not answering (wait: a repair would hang too), 2 = broken
check_health() {
    local rc=0
    if ! is_mounted; then
        return 2
    fi
    if mount_is_readonly; then
        log_message "$MOUNT_PATH is mounted read-only (the filesystem hit an I/O error)"
        return 2
    fi
    write_test || rc=$?
    case "$rc" in
        0) return 0 ;;
        3)
            log_message "Write test on $MOUNT_PATH got no answer within ${WRITE_TEST_SECS}s - the Synology may be restarting"
            return 1
            ;;
        *)
            log_message "Write test on $MOUNT_PATH failed"
            return 2
            ;;
    esac
}

repair() {
    local now last
    now=$(date +%s)
    last=$(cat "${STATE_FILE}.repair" 2>/dev/null || echo 0)
    if [ $(( now - last )) -lt "$REPAIR_COOLDOWN" ]; then
        log_message "Repair skipped - the last attempt was less than $(( REPAIR_COOLDOWN / 60 )) minutes ago"
        return 1
    fi
    echo "$now" > "${STATE_FILE}.repair"
    log_message "Repairing: unmount > logout > login > mount"
    if is_mounted; then
        timeout -k 5 60 umount "$MOUNT_PATH" >/dev/null 2>&1 \
            || timeout -k 5 30 umount -l "$MOUNT_PATH" >/dev/null 2>&1
    fi
    timeout 30 iscsiadm -m node -T "$TARGET" -p "$PORTAL" --logout >/dev/null 2>&1
    sleep 2
    if ! do_login || ! session_logged_in; then
        log_message "Repair failed: could not log in to $TARGET"
        return 1
    fi
    udevadm settle --timeout=20 >/dev/null 2>&1
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        # mount returns 0 for a "nofail" entry whose disk is missing, so check that it is really mounted
        if timeout -k 5 60 mount "$MOUNT_PATH" >/dev/null 2>&1 && is_mounted; then
            break
        fi
        sleep 3
    done
    if ! is_mounted || mount_is_readonly; then
        log_message "Repair failed: $MOUNT_PATH could not be mounted read-write"
        return 1
    fi
    log_message "Repair succeeded: $MOUNT_PATH is mounted again"
    if [ "$RESTART_PBS" = "1" ]; then
        if timeout 90 systemctl restart proxmox-backup proxmox-backup-proxy >/dev/null 2>&1; then
            log_message "Restarted the PBS services"
        else
            log_message "Could not restart the PBS services"
        fi
    fi
    notify "PBS storage repaired on $(hostname)" "The iSCSI connection to $TARGET was repaired automatically and $MOUNT_PATH is mounted again."
    return 0
}

problem=0

if ! session_present; then
    last_auth=$(cat "$AUTH_FILE" 2>/dev/null || echo 0)
    if [ $(( $(date +%s) - last_auth )) -lt "$AUTH_RETRY" ]; then
        # The login was rejected recently - stay quiet and do not try again yet
        problem=1
    else
        log_message "iSCSI session for $TARGET not found. Attempting to reconnect..."
        # Timeout so a login to an unreachable Synology can never block the monitor
        if do_login && session_logged_in; then
            log_message "Successfully reconnected to $TARGET"
            udevadm settle --timeout=20 >/dev/null 2>&1
            sleep 2
        else
            log_message "Failed to reconnect to $TARGET"
            problem=1
        fi
    fi
else
    rm -f "$AUTH_FILE"
    # Session exists - "iSCSI Session State: LOGGED_IN" when healthy
    session_state=$(timeout 20 iscsiadm -m session -P 3 2>/dev/null | awk -v t="$TARGET" '
        /^[[:space:]]*Target:/ { in_t = ($2 == t) }
        in_t && /iSCSI Session State:/ { print $NF; exit }
    ')
    if [ -n "$session_state" ] && [ "$session_state" != "LOGGED_IN" ]; then
        log_message "iSCSI session for $TARGET exists but state is $session_state"
    fi
fi

if [ "$problem" -eq 0 ] && ! is_mounted; then
    log_message "Mount point $MOUNT_PATH not mounted. Attempting to mount..."
    # Timeout so a hanging mount can never block the monitor
    # mount returns 0 for a "nofail" entry whose disk is missing, so check that it is really mounted
    if timeout -k 5 60 mount "$MOUNT_PATH" >/dev/null 2>&1 && is_mounted; then
        log_message "Successfully mounted $MOUNT_PATH"
    else
        log_message "Failed to mount $MOUNT_PATH"
        problem=1
    fi
fi

if [ "$problem" -eq 0 ]; then
    check_health
    case $? in
        0) ;;
        1) problem=1 ;;
        *) repair || problem=1 ;;
    esac
fi

# Alerts only when the state changes (no message every minute)
prev=$(cat "$STATE_FILE" 2>/dev/null || echo ok)
if [ "$problem" -eq 1 ]; then cur=bad; else cur=ok; fi
echo "$cur" > "$STATE_FILE"
if [ "$prev" = "ok" ] && [ "$cur" = "bad" ]; then
    notify "PBS storage problem on $(hostname)" "The iSCSI storage ($TARGET, mounted at $MOUNT_PATH) is not responding or could not be reconnected. Details: $LOG_FILE"
elif [ "$prev" = "bad" ] && [ "$cur" = "ok" ]; then
    log_message "Storage is healthy again"
    notify "PBS storage recovered on $(hostname)" "The iSCSI storage ($TARGET) is healthy again."
fi
MONITOR_EOF
    } > "$dest"
}

# Sends one test message with the alert settings chosen in setup
send_test_alert() {
    local text="Test alert from ${HOST_NAME:-this server}: the iSCSI monitor can reach you."
    case "$NOTIFY_MODE" in
        url)
            timeout 20 curl -fsS -m 15 -H "Title: PBS installer test" -d "$text" "$NOTIFY_URL" >/dev/null 2>&1
            ;;
        mail)
            printf 'To: %s\nSubject: %s\n\n%s\n' "$NOTIFY_MAIL" "PBS installer test" "$text" \
                | timeout 20 sendmail -t >/dev/null 2>&1
            ;;
        *) return 0 ;;
    esac
}

# The crontab without the monitor line of one drive (exact name: "synology" never matches "synology2")
cron_without_monitor() {
    crontab -l 2>/dev/null | awk -v s="# iSCSI monitor for $1" '
        !(length($0) >= length(s) && substr($0, length($0) - length(s) + 1) == s)' || true
}

step_monitor() {
    local service_name cron_job tmp_cron detail="health check + auto-repair every minute"
    local mount_unit svc dir conf
    begin_step $S_MON
    service_name=$(basename "$MOUNT_PATH")
    CHECK_ISCSI_SCRIPT="/usr/local/bin/check-iscsi-session-${service_name}.sh"
    write_monitor_script "$CHECK_ISCSI_SCRIPT"
    chmod +x "$CHECK_ISCSI_SCRIPT"

    cron_job="*/1 * * * * $CHECK_ISCSI_SCRIPT # iSCSI monitor for $service_name"
    tmp_cron=$(mktemp)
    cron_without_monitor "$service_name" > "$tmp_cron" || true
    echo "$cron_job" >> "$tmp_cron"
    crontab "$tmp_cron"
    rm -f "$tmp_cron"
    ok "Monitor installed: ${CHECK_ISCSI_SCRIPT}"
    ok "It checks the session, the mount and a test write - and repairs by itself"

    # Alert settings (root-only file; the URL may contain a secret topic name)
    conf="/etc/pbs-iscsi-monitor-${service_name}.conf"
    (
        umask 077
        {
            printf 'NOTIFY_MODE=%q\n' "$NOTIFY_MODE"
            printf 'NOTIFY_URL=%q\n' "$NOTIFY_URL"
            printf 'NOTIFY_MAIL=%q\n' "$NOTIFY_MAIL"
        } > "$conf"
    )
    chmod 600 "$conf"
    if [[ "$NOTIFY_MODE" != "none" ]]; then
        if send_test_alert; then
            ok "Test alert sent - check that it arrived"
            detail+=" · alerts on"
        else
            warn "The test alert could not be sent - check the address and this server's internet / mail setup"
        fi
    fi

    cat > /etc/logrotate.d/pbs-iscsi-monitor <<'LOGROTATE_EOF'
/var/log/iscsi-monitor.log {
    weekly
    rotate 8
    compress
    delaycompress
    missingok
    notifempty
}
LOGROTATE_EOF
    ok "Monitor log rotation: weekly, 8 weeks kept"

    # Start PBS only after the iSCSI mount has been tried. "Wants" (not "Requires"),
    # so a dead NAS never keeps PBS - and its web UI - from starting.
    mount_unit=$(systemd-escape --path --suffix=mount "$MOUNT_PATH")
    for svc in proxmox-backup proxmox-backup-proxy; do
        dir="/etc/systemd/system/${svc}.service.d"
        mkdir -p "$dir"
        cat > "${dir}/10-iscsi-${service_name}.conf" <<EOF
# Written by pbs-post-install: start PBS after the iSCSI disk is mounted.
[Unit]
Wants=${mount_unit}
After=${mount_unit}
EOF
    done
    systemctl daemon-reload
    ok "PBS now starts after ${MOUNT_PATH} is mounted ${DIM}(boot order)${NC}"
    detail+=" · boot order"

    # Keep a copy of this script, so "--status" works from anywhere
    SELF_CMD="re-run the installer with --status"
    if [[ -f "$0" ]]; then
        if [[ "$0" -ef /usr/local/sbin/pbs-post-install.sh ]] || cp "$0" /usr/local/sbin/pbs-post-install.sh 2>/dev/null; then
            chmod 755 /usr/local/sbin/pbs-post-install.sh
            SELF_CMD="pbs-post-install.sh --status"
        fi
    fi

    if [[ $LUN_DISCARD -eq 1 ]]; then
        run_quiet_soft "Enabling weekly TRIM (space reclamation)" systemctl enable --now fstrim.timer
        if [[ $RUN_RC -eq 0 ]]; then
            detail+=" · weekly TRIM"
        fi
        if [[ "$DISK_ACTION" == "keep" || "$DISK_ACTION" == "format" ]]; then
            # The first TRIM of an existing filesystem can take a long time over iSCSI,
            # so it runs in the background instead of holding up the installer
            if systemctl start --no-block fstrim.service >/dev/null 2>&1; then
                note "Unused space is being given back to the Synology in the background (can take a while). Check: systemctl status fstrim.service"
                detail+=" · first TRIM running"
            fi
        fi
    fi
    finish_step $S_MON "$detail"
}

# ===========================================================================
# LOGIN SCREEN (MOTD)  - dashboard + menu shown when someone logs in
# ===========================================================================
write_motd_script() {
    local dest="$1"
    {
        echo '#!/bin/bash'
        # before the first command, so it covers the whole file: the screens are started
        # indirectly (page_run screen_lun), which ShellCheck reads as "unreachable"
        echo '# shellcheck disable=SC2317'
        printf 'PBS_MOTD_VERSION=%q\n' "$VERSION"
        cat <<'MOTD_EOF'
# pbs-motd - login dashboard, live view and menu for Proxmox Backup Server.
# Written by pbs-post-install. Read-only: it never changes storage by itself.
#   pbs-motd              show the dashboard
#   pbs-motd --login      what runs at login (honours MODE in /etc/pbs-motd.conf)
#   pbs-motd --watch      live view, refreshes every 3 seconds
#   pbs-motd --update-installer   install the newest release (asks first)
#   pbs-motd --rollback   go back to the version before the last update
#   pbs-motd --menu       interactive menu   (also: pbs-menu)
#   pbs-motd --help       key commands       (also: pbs-help)
export LC_ALL=C.UTF-8
CONF=/etc/pbs-motd.conf
MODE="prompt"          # off | dashboard | prompt | live
PROMPT_SECS=5
UPDATE_PROMPT=1        # 1 = at login, offer to install available updates
UPDATE_CHECK=1         # 1 = look once a day on GitHub for a newer version of this installer
AUTO_UPDATE=0          # 1 = also install a newer version by itself (off by default)
REFRESH_SECS=3         # live dashboard: seconds between redraws
if [ -r "$CONF" ] && [ "$(stat -c %u "$CONF" 2>/dev/null)" = "0" ]; then
    # shellcheck disable=SC1090
    . "$CONF"
fi
INSTALLER=/usr/local/sbin/pbs-post-install.sh
DS_CFG="${DS_CFG:-/etc/proxmox-backup/datastore.cfg}"
TASK_DIR=/var/log/proxmox-backup/tasks
MON_LOG=/var/log/iscsi-monitor.log
UPD_FILE=/var/lib/pbs-motd/updates
REL_FILE=/var/lib/pbs-motd/release
BACKUP_DIR=/var/lib/pbs-motd/backup
UPD_LOG=/var/log/pbs-motd-update.log
GH_REPO="${GH_REPO:-MorphyDK/pbs-synology-iscsi}"
SNOOZE_FILE=/var/lib/pbs-motd/snooze
BOOT_DIR="${BOOT_DIR:-/boot}"

# ---------------------------------------------------------------- colours
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    RED=$'\e[1;31m'; GREEN=$'\e[1;32m'; YELLOW=$'\e[1;33m'; BLUE=$'\e[1;34m'
    CYAN=$'\e[1;36m'; WHITE=$'\e[1;37m'; DIM=$'\e[2m'; NC=$'\e[0m'
    ALERT=$'\e[1;5;97;41m'      # bold, blinking where the terminal supports it, white on sharp red
    if [ "$(tput colors 2>/dev/null || echo 8)" -ge 256 ]; then
        GRAD=($'\e[38;5;51m' $'\e[38;5;45m' $'\e[38;5;39m' $'\e[38;5;33m' $'\e[38;5;27m' $'\e[38;5;21m')
    else
        GRAD=("$CYAN" "$CYAN" "$CYAN" "$BLUE" "$BLUE" "$BLUE")
    fi
else
    RED=""; GREEN=""; YELLOW=""; BLUE=""; CYAN=""; WHITE=""; DIM=""; NC=""; ALERT=""
    GRAD=("" "" "" "" "" "")
fi
PANEL_C="$BLUE"
PROBLEMS=0
WARNINGS=0

term_cols() {
    local c
    c=$(tput cols 2>/dev/null || echo 80)
    case "$c" in ''|*[!0-9]*) c=80 ;; esac
    echo "$c"
}
COLS=$(term_cols)

trunc() {
    local s="$1" w="$2"
    [ "$w" -lt 4 ] && w=4
    if [ "${#s}" -gt "$w" ]; then printf '%s…' "${s:0:w-1}"; else printf '%s' "$s"; fi
}

panel_top()    { PANEL_C="${2:-$BLUE}"; printf '  %s╭─%s %s%s%s\n' "$PANEL_C" "$NC" "$WHITE" "$1" "$NC"; }
panel_line()   { printf '  %s│%s %s\n' "$PANEL_C" "$NC" "$*"; }
panel_blank()  { printf '  %s│%s\n' "$PANEL_C" "$NC"; }
panel_bottom() { printf '  %s╰─%s\n' "$PANEL_C" "$NC"; PANEL_C="$BLUE"; }
kv()           { printf '  %s│%s %s%-14s%s %s\n' "$PANEL_C" "$NC" "$DIM" "$1" "$NC" "$2"; }
st_info() { kv "$1" "$2"; }
st_good() { kv "$1" "${GREEN}✔${NC} $2"; }
st_warn() { kv "$1" "${YELLOW}⚠ $2${NC}"; WARNINGS=$(( WARNINGS + 1 )); }
st_bad()  { kv "$1" "${RED}✘ $2${NC}"; PROBLEMS=$(( PROBLEMS + 1 )); }

uptime_secs() { cut -d' ' -f1 /proc/uptime 2>/dev/null | cut -d. -f1; }

# Like st_bad, but only a warning in the first minutes after a boot: the iSCSI link and the
# mount are still being set up (the monitor connects them within a minute)
st_down() {
    if [ "$(uptime_secs)" -lt 240 ]; then
        st_warn "$1" "$2  ${DIM}(just booted - connecting, refresh in a minute)${NC}"
    else
        st_bad "$1" "$2"
    fi
}

# thin | thin-off | thick | unknown  (see pbs-post-install.sh, lun_provisioning)
lun_provisioning() {
    local d="$1" mode b6 type=0
    mode=$(cat /sys/block/"${d}"/device/scsi_disk/*/provisioning_mode 2>/dev/null | head -n 1)
    read -r _ b6 < <(od -An -tu1 -j5 -N2 "/sys/block/${d}/device/vpd_pgb2" 2>/dev/null)
    case "${b6:-}" in ''|*[!0-9]*) ;; *) type=$(( b6 & 7 )) ;; esac
    if [ "$type" -eq 1 ]; then echo thick
    elif [ "$mode" = "unmap" ]; then echo thin
    elif [ "$type" -eq 2 ]; then echo thin-off
    elif [ -n "$mode" ]; then echo thick
    else echo unknown; fi
}

# bar PERCENT [WIDTH]   yellow from 85 %, red from 95 %
bar() {
    local pct="$1" width="${2:-24}" filled colour="$GREEN" full empty
    case "$pct" in ''|*[!0-9]*) pct=0 ;; esac
    [ "$pct" -gt 100 ] && pct=100
    filled=$(( pct * width / 100 ))
    if [ "$pct" -ge 95 ]; then colour="$RED"; elif [ "$pct" -ge 85 ]; then colour="$YELLOW"; fi
    full=$(printf '%*s' "$filled" '' | sed 's/ /█/g')
    empty=$(printf '%*s' $(( width - filled )) '' | sed 's/ /░/g')
    printf '%s%s%s%s%s %s%3d%%%s' "$colour" "$full" "$DIM" "$empty" "$NC" "$colour" "$pct" "$NC"
}

hb() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "${1}B"; }

age() {   # seconds -> "5m ago"
    local s="$1"
    if [ "$s" -lt 90 ]; then echo "${s}s ago"
    elif [ "$s" -lt 5400 ]; then echo "$(( (s + 30) / 60 ))m ago"
    elif [ "$s" -lt 129600 ]; then echo "$(( (s + 1800) / 3600 ))h ago"
    else echo "$(( s / 86400 ))d ago"; fi
}

# ---------------------------------------------------------------- data
SESS1=""; SESS3=""
gather_sessions() {
    SESS1=$(timeout 10 iscsiadm -m session 2>/dev/null)
    SESS3=$(timeout 10 iscsiadm -m session -P 3 2>/dev/null)
}

# ---------------------------------------------------------------- updates
# Cache file: COUNT|TIMESTAMP|IMPORTANT(0/1)|first package names.
# Written by the apt hook after every apt update / dpkg run, daily by cron, and again at
# login when dpkg or apt changed since it was written - so it never shows old news.
refresh_updates() {
    local raw out n imp names
    mkdir -p "$(dirname "$UPD_FILE")"
    raw=$(timeout 30 apt-get -s dist-upgrade 2>/dev/null) || return 0
    out=$(awk '/^Inst /{print $2}' <<< "$raw")
    n=0
    [ -n "$out" ] && n=$(printf '%s\n' "$out" | wc -l)
    imp=0
    if printf '%s\n' "$out" | grep -Eq '^(proxmox-kernel|pve-kernel|linux-image|proxmox-backup-server$|libc6$|systemd$|udev$)'; then
        imp=1
    fi
    names=$(printf '%s\n' "$out" | head -n 6 | paste -sd, -)
    [ "$n" -gt 6 ] && names="${names},…"
    echo "${n}|$(date +%s)|${imp}|${names}" > "$UPD_FILE"
}

UPD_N=""; UPD_STAMP=0; UPD_IMP=0; UPD_NAMES=""
load_updates() {
    local mt
    UPD_N=""; UPD_STAMP=0; UPD_IMP=0; UPD_NAMES=""
    mt=$(stat -c %Y "$UPD_FILE" 2>/dev/null || echo 0)
    if [ "$(id -u)" -eq 0 ]; then
        if [ ! -r "$UPD_FILE" ] || [ /var/lib/dpkg/status -nt "$UPD_FILE" ] \
            || [ /var/lib/apt/lists -nt "$UPD_FILE" ] || [ $(( $(date +%s) - mt )) -gt 21600 ]; then
            refresh_updates
        fi
    fi
    if [ -r "$UPD_FILE" ]; then
        IFS='|' read -r UPD_N UPD_STAMP UPD_IMP UPD_NAMES < "$UPD_FILE"
    fi
    case "$UPD_N" in ''|*[!0-9]*) UPD_N="" ;; esac
    return 0
}

# Is a newer kernel installed than the one that is running?
REBOOT_NEEDED=0; RUNNING_K=""; INSTALLED_K=""
reboot_info() {
    local newest
    RUNNING_K=$(uname -r)
    # shellcheck disable=SC2012
    newest=$(ls -1 "$BOOT_DIR"/vmlinuz-* 2>/dev/null | sed 's#.*/vmlinuz-##' | sort -V | tail -n 1)
    INSTALLED_K="${newest:-$RUNNING_K}"
    REBOOT_NEEDED=0
    [ -f /var/run/reboot-required ] && REBOOT_NEEDED=1
    if [ "$(printf '%s\n%s\n' "$RUNNING_K" "$INSTALLED_K" | sort -V | tail -n 1)" != "$RUNNING_K" ]; then
        REBOOT_NEEDED=1
    fi
    return 0
}

# ---------------------------------------------------------------- installer updates
# Once a day (cron, or in the background at login when the cache is old) the newest release
# tag is read from GitHub: one small request to api.github.com, nothing is sent about you.
# Cache file: LATEST|LAST_OK|LAST_TRY   (seconds since 1970)
ver_gt() {   # ver_gt A B -> true when A is a newer version than B
    [ -n "$1" ] && [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" = "$1" ]
}

http_get() {   # http_get URL  -> body on stdout
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --max-time 25 -H 'User-Agent: pbs-motd' "$1"
    elif command -v wget >/dev/null 2>&1; then
        wget -qO- --timeout=25 --user-agent=pbs-motd "$1"
    else
        return 127
    fi
}

check_release() {
    local json new tag ok now
    now=$(date +%s)
    mkdir -p "$(dirname "$REL_FILE")"
    tag=""; ok=0
    [ -r "$REL_FILE" ] && IFS='|' read -r tag ok _ < "$REL_FILE"
    json=$(http_get "https://api.github.com/repos/${GH_REPO}/releases/latest" 2>/dev/null) || json=""
    new=$(sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' <<< "$json" | head -n 1)
    new=${new#v}
    case "$new" in
        [0-9]*) echo "${new}|${now}|${now}" > "$REL_FILE"; return 0 ;;
    esac
    echo "${tag:-}|${ok:-0}|${now}" > "$REL_FILE"
    return 1
}

REL_LATEST=""; REL_NEW=0; REL_OK=0; REL_TRY=0; REL_SKIPPED=0
load_release() {
    local now skip
    REL_LATEST=""; REL_NEW=0; REL_OK=0; REL_TRY=0; REL_SKIPPED=0
    [ "$UPDATE_CHECK" = "1" ] || [ "${1:-}" = "force" ] || return 0
    [ -r "$REL_FILE" ] && IFS='|' read -r REL_LATEST REL_OK REL_TRY < "$REL_FILE"
    case "$REL_OK" in ''|*[!0-9]*) REL_OK=0 ;; esac
    case "$REL_TRY" in ''|*[!0-9]*) REL_TRY=0 ;; esac
    skip=$(cat "$BACKUP_DIR/skip" 2>/dev/null)
    if ver_gt "$REL_LATEST" "${PBS_MOTD_VERSION:-0}"; then
        if [ "$REL_LATEST" = "$skip" ]; then REL_SKIPPED=1; else REL_NEW=1; fi
    fi
    # Cache older than a day (the server was off at the cron hour)? Look again in the background
    if [ "$(id -u)" -eq 0 ] && [ "$UPDATE_CHECK" = "1" ]; then
        now=$(date +%s)
        if [ $(( now - REL_OK )) -gt 90000 ] && [ $(( now - REL_TRY )) -gt 21600 ]; then
            echo "${REL_LATEST}|${REL_OK}|${now}" > "$REL_FILE" 2>/dev/null
            ( timeout 60 /usr/local/sbin/pbs-motd --check-release </dev/null >/dev/null 2>&1 & )
        fi
    fi
    return 0
}

ulog() {   # ulog "text" - screen unless quiet, and the log file
    [ "${QUIET_UPDATE:-0}" = "1" ] || echo "  $*"
    # shellcheck disable=SC2001
    printf '%s %s\n' "$(date '+%F %T')" "$(sed 's/\x1b\[[0-9;]*m//g' <<< "$*")" >> "$UPD_LOG" 2>/dev/null
    return 0
}

restore_version() {   # restore_version VERSION - copy the saved files back (atomic rename)
    local v="$1" name
    for name in pbs-motd pbs-post-install.sh; do
        if [ -f "$BACKUP_DIR/$name.$v" ]; then
            cp -p "$BACKUP_DIR/$name.$v" "/usr/local/sbin/$name.new" \
                && mv -f "/usr/local/sbin/$name.new" "/usr/local/sbin/$name"
        fi
    done
    if [ -f "$BACKUP_DIR/pbs-motd.conf.$v" ]; then
        cp -p "$BACKUP_DIR/pbs-motd.conf.$v" "$CONF"
    fi
}

prune_backups() {   # keep the 3 newest saved versions
    local f
    for f in pbs-motd pbs-motd.conf pbs-post-install.sh; do
        # shellcheck disable=SC2012
        ls -1t "$BACKUP_DIR/$f".[0-9]* 2>/dev/null | tail -n +4 | xargs -r rm -f
    done
}

# installer_update [auto]  - download, check, install; goes back by itself when anything fails
UPDATED=0
installer_update() {
    local mode="${1:-ask}" old="${PBS_MOTD_VERSION:-0}" tmp url tag fver got=0 inst=/usr/local/sbin
    UPDATED=0
    QUIET_UPDATE=0; [ "$mode" = auto ] && QUIET_UPDATE=1
    need_root || return 1
    exec 9>/var/lock/pbs-motd-update.lock
    flock -n 9 || { ulog "${YELLOW}Another update is running.${NC}"; return 1; }
    if [ "$mode" != auto ]; then
        echo
        printf '  %sLooking for a newer version…%s' "$DIM" "$NC"
        if ! check_release; then
            printf '\r\e[K'
            ulog "${YELLOW}⚠ Could not reach GitHub (https://github.com/${GH_REPO}). Try again later.${NC}"
            return 1
        fi
        printf '\r\e[K'
    fi
    load_release force
    if [ -z "$REL_LATEST" ]; then
        ulog "${YELLOW}⚠ Could not reach GitHub (https://github.com/${GH_REPO}). Try again later.${NC}"
        return 1
    fi
    if ! ver_gt "$REL_LATEST" "$old"; then
        ulog "${GREEN}✔ You have the newest version (v${old}).${NC}"
        return 0
    fi
    if [ "$mode" != auto ]; then
        echo
        panel_top "New version of this installer" "$YELLOW"
        kv "Installed" "v${old}"
        kv "Available" "${WHITE}v${REL_LATEST}${NC}"
        kv "Release notes" "${DIM}https://github.com/${GH_REPO}/releases${NC}"
        panel_blank
        panel_line "Only the login screen and the installer script are replaced."
        panel_line "${DIM}Your iSCSI connection, mount, datastores and backups are not touched.${NC}"
        panel_line "${DIM}The current version is saved first - pbs-motd --rollback goes back.${NC}"
        panel_bottom
        ask_yn "Install v${REL_LATEST} now?" || { echo "  ${DIM}Nothing was changed.${NC}"; return 0; }
    fi
    tmp=$(mktemp /tmp/pbs-post-install.XXXXXX) || return 1
    for tag in "v${REL_LATEST}" "${REL_LATEST}"; do
        url="https://raw.githubusercontent.com/${GH_REPO}/${tag}/pbs-post-install.sh"
        if http_get "$url" > "$tmp" 2>/dev/null && [ -s "$tmp" ]; then got=1; break; fi
    done
    if [ "$got" -ne 1 ]; then
        ulog "${RED}✘ The download failed - nothing was changed.${NC}"
        rm -f "$tmp"; return 1
    fi
    # --- check the file before it is allowed anywhere near the system ---
    fver=$(sed -n 's/^VERSION="\([^"]*\)".*/\1/p' "$tmp" | head -n 1)
    if [ "$(stat -c %s "$tmp")" -lt 50000 ] || [ "$(head -c 11 "$tmp")" != '#!/bin/bash' ] \
        || ! bash -n "$tmp" 2>/dev/null || ! grep -q -- '--motd-update' "$tmp"; then
        ulog "${RED}✘ The downloaded file does not look right (syntax or size check failed) - nothing was changed.${NC}"
        rm -f "$tmp"; return 1
    fi
    if [ "$fver" != "$REL_LATEST" ]; then
        ulog "${RED}✘ The file says v${fver:-?} but the release is v${REL_LATEST} - nothing was changed.${NC}"
        mkdir -p "$BACKUP_DIR"; echo "$REL_LATEST" > "$BACKUP_DIR/skip"
        rm -f "$tmp"; return 1
    fi
    ulog "${GREEN}✔${NC} Downloaded v${fver} and checked it"
    # --- save the current version ---
    mkdir -p "$BACKUP_DIR"
    [ -f "$inst/pbs-motd" ] && cp -p "$inst/pbs-motd" "$BACKUP_DIR/pbs-motd.$old"
    [ -f "$inst/pbs-post-install.sh" ] && cp -p "$inst/pbs-post-install.sh" "$BACKUP_DIR/pbs-post-install.sh.$old"
    [ -f "$CONF" ] && cp -p "$CONF" "$BACKUP_DIR/pbs-motd.conf.$old"
    ulog "${GREEN}✔${NC} Saved v${old} in ${BACKUP_DIR}"
    # --- install, then try it; on any failure put the old files back ---
    if bash "$tmp" --motd-update >/dev/null 2>&1 \
        && [ "$("$inst/pbs-motd" --version 2>/dev/null)" = "pbs-motd v${fver}" ] \
        && bash -n "$inst/pbs-motd" 2>/dev/null && bash -n "$inst/pbs-post-install.sh" 2>/dev/null \
        && NO_COLOR=1 timeout 90 "$inst/pbs-motd" >/dev/null 2>&1; then
        rm -f "$BACKUP_DIR/skip"
        prune_backups
        UPDATED=1
        ulog "${GREEN}✔ Updated to v${fver}.${NC} It is active at the next login (or now: pbs-motd)."
    else
        restore_version "$old"
        echo "$REL_LATEST" > "$BACKUP_DIR/skip"
        ulog "${RED}✘ v${fver} did not pass the test - v${old} has been put back.${NC}"
        ulog "${DIM}This version will not be tried again automatically. Log: ${UPD_LOG}${NC}"
        rm -f "$tmp"; return 1
    fi
    rm -f "$tmp"
    return 0
}

do_rollback() {
    local f v
    need_root || return 1
    # shellcheck disable=SC2012
    f=$(ls -1t "$BACKUP_DIR"/pbs-motd.[0-9]* 2>/dev/null | head -n 1)
    if [ -z "$f" ]; then
        echo "  ${YELLOW}No earlier version is saved.${NC}"
        return 1
    fi
    v=${f##*/pbs-motd.}
    echo
    ask_yn "Go back to v${v} (the version before the last update)?" || return 0
    restore_version "$v"
    mkdir -p "$BACKUP_DIR"; echo "${PBS_MOTD_VERSION:-}" > "$BACKUP_DIR/skip"
    ulog "${GREEN}✔ Back on v${v}.${NC} The newer version will not be offered again until a newer one appears."
}

# Daily job: read the newest tag; install it when AUTO_UPDATE=1
run_check_release() {
    [ "$UPDATE_CHECK" = "1" ] || return 0
    check_release || true
    load_release
    if [ "$AUTO_UPDATE" = "1" ] && [ "$REL_NEW" -eq 1 ]; then
        installer_update auto
    fi
    return 0
}

# ---------------------------------------------------------------- traffic to the NAS
# The live views sample /sys/block/<disk>/stat every refresh and keep the last 20 values.
declare -A IO_PREV IO_RH IO_WH IO_LR IO_LW
IO_LIVE=0
IO_POINTS=20

mount_disk() {   # mount_disk /mnt/path -> disk name (sdb)
    local src dd
    src=$(findmnt -rn -M "$1" -o SOURCE 2>/dev/null)
    [ -n "$src" ] || return 1
    dd=$(lsblk -no PKNAME "$src" 2>/dev/null | head -n 1)
    [ -n "$dd" ] || dd=$(basename "$src")
    echo "$dd"
}

sample_io() {
    local s MOUNT_PATH dd a c d e g h cs pcs pa pc pd pe pg ph dt rr wr dio lr lw prev
    cs=$(cut -d' ' -f1 /proc/uptime)
    cs=$(( 10#${cs/./} ))
    IO_LIVE=1
    while read -r -u 3 s; do
        [ -z "$s" ] && continue
        MOUNT_PATH=""
        # shellcheck disable=SC1090
        source <(grep -E '^MOUNT_PATH=' "$s")
        dd=$(mount_disk "$MOUNT_PATH") || continue
        [ -r "/sys/block/${dd}/stat" ] || continue
        read -r a _ c d e _ g h _ < "/sys/block/${dd}/stat"
        prev="${IO_PREV[$dd]:-}"
        IO_PREV[$dd]="$cs $a $c $d $e $g $h"
        [ -n "$prev" ] || continue
        read -r pcs pa pc pd pe pg ph <<< "$prev"
        dt=$(( cs - pcs ))
        [ "$dt" -ge 1 ] || continue
        rr=$(( (c - pc) * 512 * 100 / dt ))
        wr=$(( (g - pg) * 512 * 100 / dt ))
        dio=$(( a - pa )); lr=0
        [ "$dio" -gt 0 ] && lr=$(( (d - pd) / dio ))
        dio=$(( e - pe )); lw=0
        [ "$dio" -gt 0 ] && lw=$(( (h - ph) / dio ))
        [ "$rr" -lt 0 ] && rr=0
        [ "$wr" -lt 0 ] && wr=0
        # shellcheck disable=SC2086
        { set -- ${IO_RH[$dd]:-} "$rr"; while [ $# -gt "$IO_POINTS" ]; do shift; done; IO_RH[$dd]="$*"; }
        # shellcheck disable=SC2086
        { set -- ${IO_WH[$dd]:-} "$wr"; while [ $# -gt "$IO_POINTS" ]; do shift; done; IO_WH[$dd]="$*"; }
        IO_LR[$dd]="$lr"; IO_LW[$dd]="$lw"
    done 3< <(mon_scripts)
}

spark() {   # spark MAX v1 v2 ... -> · ░ ▒ ▓ █   (only characters every terminal font has)
    local max="$1" v i out=""
    local -a blocks=(· ░ ▒ ▓ █)
    shift
    [ "$max" -lt 1 ] && max=1
    for v in "$@"; do
        if [ "$v" -le 0 ]; then i=0; else i=$(( 1 + v * 3 / max )); fi
        [ "$i" -gt 4 ] && i=4
        out+="${blocks[i]}"
    done
    printf '%s' "$out"
}

rate_fmt() {
    awk -v b="${1:-0}" 'BEGIN {
        if (b >= 1073741824) printf "%.1f GB/s", b / 1073741824
        else if (b >= 1048576) printf "%.1f MB/s", b / 1048576
        else if (b >= 1024) printf "%.0f KB/s", b / 1024
        else printf "%d B/s", b }'
}

lat_colour() {   # milliseconds per request
    if [ "$1" -ge 1000 ]; then printf '%s' "$RED"
    elif [ "$1" -ge 200 ]; then printf '%s' "$YELLOW"
    else printf '%s' "$GREEN"; fi
}

panel_io() {
    local dd="$1" rh wh max v rn wn rpk=0 wpk=0 lr lw
    rh="${IO_RH[$dd]:-}"; wh="${IO_WH[$dd]:-}"
    if [ -z "$rh" ]; then
        kv "Traffic" "${DIM}measuring…${NC}"
        return 0
    fi
    max=1048576    # a flat line below 1 MB/s, so an idle disk looks idle
    # shellcheck disable=SC2086
    for v in $rh; do [ "$v" -gt "$max" ] && max=$v; [ "$v" -gt "$rpk" ] && rpk=$v; done
    # shellcheck disable=SC2086
    for v in $wh; do [ "$v" -gt "$max" ] && max=$v; [ "$v" -gt "$wpk" ] && wpk=$v; done
    rn=${rh##* }; wn=${wh##* }
    lr="${IO_LR[$dd]:-0}"; lw="${IO_LW[$dd]:-0}"
    # shellcheck disable=SC2086
    kv "Reads" "${CYAN}$(spark "$max" $rh)${NC} ${WHITE}$(rate_fmt "$rn")${NC}  ${DIM}peak $(rate_fmt "$rpk")${NC}"
    # shellcheck disable=SC2086
    kv "Writes" "${CYAN}$(spark "$max" $wh)${NC} ${WHITE}$(rate_fmt "$wn")${NC}  ${DIM}peak $(rate_fmt "$wpk")${NC}"
    kv "Latency" "read $(lat_colour "$lr")${lr} ms${NC} · write $(lat_colour "$lw")${lw} ms${NC}  ${DIM}average per request, last refresh${NC}"
}

panel_server() {
    local os kernel up load ncpu mt ma mpct rsz rused rpct d h m
    # shellcheck disable=SC1091
    os=$( . /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-Linux}" )
    kernel=$(uname -r)
    up=$(cut -d' ' -f1 /proc/uptime | cut -d. -f1)
    d=$(( up / 86400 )); h=$(( up % 86400 / 3600 )); m=$(( up % 3600 / 60 ))
    load=$(cut -d' ' -f1-3 /proc/loadavg)
    ncpu=$(nproc 2>/dev/null || echo 1)
    mt=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
    ma=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
    mpct=0
    [ "${mt:-0}" -gt 0 ] && mpct=$(( (mt - ma) * 100 / mt ))
    read -r rsz rused < <(timeout 3 df -B1 --output=size,used / 2>/dev/null | tail -n 1)
    rpct=0
    [ "${rsz:-0}" -gt 0 ] && rpct=$(( rused * 100 / rsz ))

    panel_top "Server"
    kv "System" "${os} ${DIM}· kernel ${kernel}${NC}"
    kv "Uptime" "$( [ "$d" -gt 0 ] && echo "${d}d " )${h}h ${m}m   ${DIM}load ${load}  (${ncpu} cores)${NC}"
    kv "Memory" "$(bar "$mpct")  ${DIM}$(hb $(( (mt - ma) * 1024 ))) of $(hb $(( mt * 1024 )))${NC}"
    kv "System disk" "$(bar "$rpct")  ${DIM}$(hb "${rused:-0}") of $(hb "${rsz:-0}")${NC}"
    load_updates
    reboot_info
    if [ -n "$UPD_N" ]; then
        if [ "$UPD_N" -eq 0 ]; then
            st_good "Updates" "up to date ${DIM}(checked $(age $(( $(date +%s) - ${UPD_STAMP:-0} ))))${NC}"
        else
            kv "Updates" "${ALERT} ⚠ ${UPD_N} UPDATE(S) AVAILABLE ${NC}  ${DIM}$(trunc "$UPD_NAMES" $(( COLS - 44 )))${NC}"
            if [ "$UPD_IMP" = "1" ]; then
                kv "" "${RED}Kernel or core update - a reboot is needed afterwards${NC}"
            fi
            kv "" "${DIM}Install: press u at login, or pbs-menu › System updates${NC}"
        fi
    fi
    if [ "$REBOOT_NEEDED" -eq 1 ]; then
        kv "Reboot" "${ALERT} ⚠ REBOOT RECOMMENDED ${NC}  ${DIM}running ${RUNNING_K}, installed ${INSTALLED_K}${NC}"
        WARNINGS=$(( WARNINGS + 1 ))
    fi
    load_release
    if [ "$REL_NEW" -eq 1 ]; then
        kv "Installer" "${ALERT} ⚠ NEW VERSION v${REL_LATEST} ${NC}  ${DIM}you have v${PBS_MOTD_VERSION:-?}${NC}"
        kv "" "${DIM}Install: press i at login, or pbs-menu › Installer update${NC}"
    elif [ "$REL_SKIPPED" -eq 1 ]; then
        kv "Installer" "v${PBS_MOTD_VERSION:-?} ${DIM}· v${REL_LATEST} exists but was rolled back here - not offered again${NC}"
    elif [ "$UPDATE_CHECK" = "1" ] && [ "$REL_OK" -gt 0 ]; then
        st_good "Installer" "v${PBS_MOTD_VERSION:-?} ${DIM}· newest version (checked $(age $(( $(date +%s) - REL_OK ))))${NC}"
    fi
    panel_bottom
}

panel_iscsi() {
    local script="$1" TARGET="" PORTAL="" MOUNT_PATH="" STATE_FILE=""
    local state sid rt src fstype opts size used avail pct dev dsize tmo
    local auth_file last events cutoff ago disc dd
    # shellcheck disable=SC1090
    source <(grep -E '^(TARGET|PORTAL|MOUNT_PATH|STATE_FILE)=' "$script" 2>/dev/null)
    [ -z "$TARGET" ] || [ -z "$MOUNT_PATH" ] && return 0
    echo
    panel_top "iSCSI storage · ${MOUNT_PATH}"
    st_info "Synology" "${PORTAL%%:*}   ${DIM}${TARGET##*:}${NC}"

    # --- session ---
    state=$(awk -v t="$TARGET" '/^[[:space:]]*Target:/ { in_t = ($2 == t) } in_t && /iSCSI Session State:/ { print $NF; exit }' <<< "$SESS3")
    sid=$(awk -v t="$TARGET" '$4 == t { gsub(/\[|\]/, "", $2); print $2; exit }' <<< "$SESS1")
    auth_file="${STATE_FILE}.authfail"
    if [ -n "$sid" ]; then
        if [ -z "$state" ] || [ "$state" = "LOGGED_IN" ]; then
            tmo=$(cat "/sys/class/iscsi_session/session${sid}/recovery_tmo" 2>/dev/null)
            st_good "Connection" "connected${tmo:+ ${DIM}· waits $(( tmo / 60 )) min for the NAS${NC}}"
        else
            st_bad "Connection" "${state} - the link is down or recovering"
        fi
    elif [ -f "$auth_file" ]; then
        st_bad "Connection" "not connected - the Synology REJECTED the CHAP login   ${DIM}pbs-post-install.sh --fix-login${NC}"
    else
        st_down "Connection" "not connected"
    fi

    # --- mount ---
    src=$(findmnt -rn -M "$MOUNT_PATH" -o SOURCE 2>/dev/null)
    if [ -z "$src" ]; then
        st_down "Mount" "not mounted"
    else
        fstype=$(findmnt -rn -M "$MOUNT_PATH" -o FSTYPE 2>/dev/null)
        opts=$(findmnt -rn -M "$MOUNT_PATH" -o OPTIONS 2>/dev/null)
        dsize=$(timeout 3 lsblk -bdno SIZE "$src" 2>/dev/null | head -n 1)
        dev="${src}${dsize:+ · $(hb "$dsize")} · ${fstype}"
        case ",${opts}," in
            *,ro,*) st_bad "Mount" "READ-ONLY - ${dev} hit an I/O error" ;;
            *)      st_good "Mount" "${dev} · read-write" ;;
        esac
        read -r size used avail < <(timeout 3 df -B1 --output=size,used,avail "$MOUNT_PATH" 2>/dev/null | tail -n 1)
        case "${size:-x}" in
            ''|*[!0-9]*) st_warn "Space" "df did not answer - the storage may be hanging" ;;
            *)
                pct=0
                [ "$size" -gt 0 ] && pct=$(( used * 100 / size ))
                kv "Space" "$(bar "$pct" 30)"
                kv "" "${WHITE}$(hb "$avail")${NC} free  ${DIM}· $(hb "$used") used of $(hb "$size")${NC}"
                if [ "$pct" -ge 95 ]; then
                    st_bad "" "almost full - backups will fail"
                elif [ "$pct" -ge 85 ]; then
                    st_warn "" "getting full - check prune and garbage collection"
                fi
                ;;
        esac
        # TRIM
        dd=$(basename "$(lsblk -no PKNAME "$src" 2>/dev/null | head -n 1)")
        [ -z "$dd" ] || [ "$dd" = "." ] && dd=$(basename "$src")
        disc=$(cat "/sys/block/${dd}/queue/discard_max_bytes" 2>/dev/null || echo 0)
        case "$(lun_provisioning "$dd")" in
            thin)
                if timeout 5 systemctl is-active --quiet fstrim.timer 2>/dev/null; then
                    st_info "LUN type" "thin ${DIM}· weekly TRIM gives deleted backups back to the Synology${NC}"
                else
                    st_warn "LUN type" "thin, but fstrim.timer is not running"
                fi
                ;;
            thin-off) st_warn "LUN type" "thin, but space reclamation is OFF on the Synology" ;;
            thick)    st_info "LUN type" "thick ${DIM}· space is reserved on the NAS, TRIM not needed${NC}" ;;
            *)
                if [ "${disc:-0}" -gt 0 ] 2>/dev/null; then
                    st_info "LUN type" "${DIM}not reported · accepts TRIM${NC}"
                else
                    st_info "LUN type" "${DIM}not reported${NC}"
                fi
                ;;
        esac
        if [ "$IO_LIVE" = "1" ]; then panel_io "$dd"; fi
    fi

    # --- monitor ---
    if crontab -l 2>/dev/null | grep -qF "$script"; then
        ago=""
        if [ -f "$STATE_FILE" ]; then
            ago=" ${DIM}· last check $(age $(( $(date +%s) - $(stat -c %Y "$STATE_FILE") )))${NC}"
        fi
        st_good "Monitor" "checks every minute, repairs by itself${ago}"
    else
        st_bad "Monitor" "the cron job is missing"
    fi
    cutoff=$(date -d '24 hours ago' '+%F %T')
    events=0
    if [ -r "$MON_LOG" ]; then
        events=$(awk -v c="$cutoff" 'substr($0, 1, 19) >= c' "$MON_LOG" \
            | grep -cE 'Failed|failed|Repairing|read-only|no answer|state is|REJECTED' || true)
        last=$(tail -n 1 "$MON_LOG" 2>/dev/null)
    fi
    if [ "${events:-0}" -gt 0 ]; then
        st_warn "Last 24 hours" "${events} problem event(s)   ${DIM}pbs-menu › Monitor log${NC}"
        [ -n "$last" ] && kv "Last log line" "${DIM}$(trunc "$last" $(( COLS - 22 )))${NC}"
    else
        st_good "Last 24 hours" "no problems logged"
    fi
    panel_bottom
}

# Name | path of every datastore
list_datastores() {
    awk '
        /^datastore:/ { name = $2 }
        $1 == "path" && name != "" { print name "|" $2; name = "" }
    ' "$DS_CFG" 2>/dev/null
}

# jobs_check: did the last run of every PBS job go well? Reads PBS' own task archive, changes nothing.
# Prints  LEVEL|KIND|WHAT|AGE_SECONDS|OFFSITE|STATUS   LEVEL: bad (failed), warn (stopped running) or ok (offsite setups only)
# Only things that still exist count (a removed datastore or job is no longer a problem), and only the newest run of each.
# (The login screen and the installer both have this function: keep the two copies identical.)
jobs_check() {
    local dir="${TASK_DIR:-/var/log/proxmox-backup/tasks}" cfg="${PBS_CFG_DIR:-/etc/proxmox-backup}"
    local off="${OFF_DIR:-/var/lib/pbs-post-install/offsite}" f k n m
    [ -r "$dir/archive" ] || return 0
    {
        for k in datastore sync; do
            sed -n "s/^[a-z][a-z0-9-]*:[[:space:]]*\([^[:space:]]*\).*/cfg $k \1/p" "$cfg/$k.cfg" 2>/dev/null
        done
        for f in "$off"/*.conf; do
            [ -r "$f" ] || continue
            n=$(sed -n "s/^NAME='*\([a-z0-9-]*\)'*\$/\1/p" "$f" | head -n 1)
            m=$(sed -n "s/^MODE='*\([a-z]*\)'*\$/\1/p" "$f" | head -n 1)
            [ -n "$n" ] && echo "off $n ${m:-copy} $(stat -c %Y "$f" 2>/dev/null || echo 0)"
        done
        sed -n 's/^UPID:/run UPID:/p' "$dir/active" 2>/dev/null
        echo "--"
        tail -n 3000 "$dir/archive"
    } | awk -v now="$(date +%s)" '
        function hex(s,   i, v) { v = 0; s = tolower(s); for (i = 1; i <= length(s); i++) v = v * 16 + index("0123456789abcdef", substr(s, i, 1)) - 1; return v }
        function dec(s,   r, i) {   # the worker id in a UPID is escaped: "-" is "/", "\x2d" is "-"
            r = ""
            while (length(s) > 0) {
                if (substr(s, 1, 2) == "\\x") { i = hex(substr(s, 3, 2)); r = r (i > 31 && i < 127 ? sprintf("%c", i) : "?"); s = substr(s, 5) }
                else { r = r (substr(s, 1, 1) == "-" ? "/" : substr(s, 1, 1)); s = substr(s, 2) }
            }
            return r
        }
        function job(kind, id,   i) {   # the configured job this task belongs to ("" = the job does not exist any more)
            for (i = 1; i <= nj[kind]; i++) if (index(":" id ":", ":" jobs[kind, i] ":")) return jobs[kind, i]
            return ""
        }
        function offname(c, store, what,   i) { for (i = 1; i <= no; i++) if (store == on[i] || (c == "copy job" && what == on[i] "-sync")) return on[i]; return "" }
        !body && $0 == "--" { body = 1; next }
        !body && $1 == "cfg" { if ($2 == "datastore") have[$3] = 1; else jobs[$2, ++nj[$2]] = $3; next }
        !body && $1 == "off" { on[++no] = $2; mode[$2] = $3; since[$2] = $4; next }
        !body && $1 == "run" { split($2, a, ":"); if (a[7] == "syncjob") running[job("sync", dec(a[8]))] = 1; next }
        !body { next }
        /^UPID:/ {
            split($1, a, ":"); t = a[7]; id = dec(a[8]); lines++
            if ($2 !~ /^[0-9A-Fa-f]+$/) next
            end = hex($2); if (!first) first = end
            st = $3; for (i = 4; i <= NF; i++) st = st " " $i
            gsub(/[|]/, "/", st); gsub(/[[:cntrl:]]/, " ", st)
            store = id; sub(/:.*/, "", store)
            if (t == "backup")                                   { c = "backup"; what = id; key = c id }
            else if (t == "garbage_collection")                  { c = "garbage collection"; what = store; key = c store }
            else if (t == "verificationjob" || t == "verify")    { c = "verify"; what = store; key = c store }
            else if (t == "prunejob")                            { c = "prune job"; what = store; key = c id }
            else if (t == "syncjob")                             { c = "copy job"; what = job("sync", id); store = ""; key = c what }
            else next
            if (what == "") next
            if (store != "" && !(store in have)) next
            if (!(key in kind)) order[++nk] = key
            kind[key] = c; name[key] = what; at[key] = end; stat[key] = st; ofs[key] = offname(c, store, what)
        }
        END {
            for (i = 1; i <= nk; i++) {
                k = order[i]; age = now - at[k]; if (age < 0) age = 0
                if (stat[k] ~ /^(OK|WARNINGS)/) continue
                if (age > (kind[k] == "backup" ? 7 : 35) * 86400) continue      # an old guest or an old one-off: not news any more
                gsub(/[|]/, "/", name[k])
                printf "bad|%s|%s|%d|%s|%s\n", kind[k], name[k], age, ofs[k], substr(stat[k], 1, 160)
                if (ofs[k] != "") trouble[ofs[k]] = 1
            }
            for (i = 1; i <= no; i++) {
                n = on[i]
                if (!(n in have)) { printf "bad|datastore|%s|0|%s|missing in PBS\n", n, n; continue }
                if (n in trouble) continue
                k = "copy job" n "-sync"
                if (mode[n] == "copy" && !((n "-sync") in running)) {
                    if (k in kind) { if (now - at[k] > 2 * 86400) { printf "warn|copy job|%s|%d|%s|has not run for more than 2 days\n", n "-sync", now - at[k], n; continue } }
                    else if (now - since[n] > 2 * 86400 && (lines < 3000 || now - first > 2 * 86400)) { printf "warn|copy job|%s|%d|%s|has not run for more than 2 days\n", n "-sync", now - since[n], n; continue }
                    else continue
                }
                if (mode[n] != "copy" || (k in kind)) printf "ok|copy|%s|0|%s|OK\n", n, n
            }
        }'
}

jobs_panel_lines() {   # one red (or yellow) line per job that did not go well; counts into PROBLEMS / WARNINGS
    local lv kind what age_s _off st n=0
    while IFS='|' read -r lv kind what age_s _off st; do
        case "$lv" in bad|warn) ;; *) continue ;; esac
        n=$(( n + 1 ))
        if [ "$n" -gt 5 ]; then      # still counted, but not all printed
            if [ "$lv" = bad ]; then PROBLEMS=$(( PROBLEMS + 1 )); else WARNINGS=$(( WARNINGS + 1 )); fi
            continue
        fi
        if [ "$lv" = warn ]; then st_warn "Not running" "${kind} ${what} ${DIM}·${NC} ${YELLOW}${st}"
        elif [ "$kind" = datastore ]; then st_bad "Offsite copy" "datastore ${what} is ${st}"
        else st_bad "Failed" "${kind} ${what}${NC}  ${DIM}$(age "$age_s") · $(trunc "$st" 44)${NC}"; fi
    done < <(jobs_check)
    [ "$n" -gt 5 ] && kv "" "${RED}and $(( n - 5 )) more${NC}"
    [ "$n" -gt 0 ] && kv "" "${DIM}PBS web UI › Administration › Tasks. Clears when the next run is OK.${NC}"
    return 0
}

panel_datastore() {
    local line name path n=0 types
    local -a ds=()
    mapfile -t ds < <(list_datastores)
    echo
    panel_top "Backups"
    if [ "${#ds[@]}" -eq 0 ]; then
        kv "Datastore" "${DIM}none yet${NC}"
    else
        for line in "${ds[@]}"; do
            name="${line%%|*}"; path="${line#*|}"
            kv "Datastore" "${WHITE}${name}${NC}  ${DIM}${path}${NC}"
        done
    fi
    # services
    local p1 p2
    p1=$(timeout 5 systemctl is-active proxmox-backup 2>/dev/null)
    p2=$(timeout 5 systemctl is-active proxmox-backup-proxy 2>/dev/null)
    if [ "$p1" = "active" ] && [ "$p2" = "active" ]; then
        st_good "PBS services" "running ${DIM}· web UI https://${IP:-<server-ip>}:8007${NC}"
    else
        st_bad "PBS services" "not running (api: ${p1:-?}, proxy: ${p2:-?})   ${DIM}pbs-menu › Services${NC}"
    fi
    # running tasks
    if [ -r "$TASK_DIR/active" ]; then
        n=$(grep -c '^UPID:' "$TASK_DIR/active" 2>/dev/null || true)
        if [ "${n:-0}" -gt 0 ]; then
            types=$(grep '^UPID:' "$TASK_DIR/active" | awk -F: '{print $7}' | sort | uniq -c | awk '{printf "%s%s×%s", (NR>1?", ":""), $1, $2}')
            st_info "Running now" "${CYAN}${n} task(s)${NC} ${DIM}${types}${NC}"
        fi
    fi
    # last finished tasks (best effort: format "UPID:...:type:id:user: ENDTIME-HEX STATUS")
    if [ -r "$TASK_DIR/archive" ]; then
        local cat hex status end now col
        now=$(date +%s)
        while IFS='|' read -r cat hex status; do
            [ -z "$cat" ] && continue
            case "$hex" in ''|*[!0-9A-Fa-f]*) continue ;; esac
            end=$(( 16#$hex ))
            case "$status" in
                OK*)       col="$GREEN" ;;
                WARNINGS*) col="$YELLOW" ;;
                *)         col="$RED" ;;
            esac
            kv "Last ${cat}" "${col}$(trunc "$status" 36)${NC} ${DIM}· $(age $(( now - end )))${NC}"
        done < <(tail -n 800 "$TASK_DIR/archive" 2>/dev/null | awk '
            {
                n = split($1, a, ":"); t = a[7]; c = ""
                if (t == "backup") c = "backup"
                else if (t == "garbage_collection") c = "GC"
                else if (t ~ /^verif/) c = "verify"
                else if (t ~ /^prune/) c = "prune"
                else if (t ~ /^sync|^pull|^push/) c = "sync"
                if (c == "") next
                st = $3; for (i = 4; i <= NF; i++) st = st " " $i
                last[c] = c "|" $2 "|" st
            }
            END {
                split("backup,GC,verify,prune,sync", o, ",")
                for (i = 1; i <= 5; i++) if (o[i] in last) print last[o[i]]
            }')
        jobs_panel_lines
    fi
    panel_bottom
}

panel_keys() {
    echo
    panel_top "Quick keys" "$CYAN"
    panel_line "${CYAN}pbs-menu${NC}  menu     ${CYAN}pbs-help${NC}  key commands     ${CYAN}pbs-motd --watch${NC}  live view"
    if [ -x "$INSTALLER" ]; then
        panel_line "${CYAN}pbs-post-install.sh --status${NC}  full health check     ${CYAN}--fix-login${NC}  CHAP login"
    fi
    panel_bottom
}

# ---------------------------------------------------------------- dashboard
banner() {
    local pill="$1" i host ver
    local -a art=(
        "██████╗ ██████╗ ███████╗"
        "██╔══██╗██╔══██╗██╔════╝"
        "██████╔╝██████╔╝███████╗"
        "██╔═══╝ ██╔══██╗╚════██║"
        "██║     ██████╔╝███████║"
        "╚═╝     ╚═════╝ ╚══════╝"
    )
    host=$(hostname -s 2>/dev/null || hostname)
    ver=$(dpkg-query -W -f='${Version}' proxmox-backup-server 2>/dev/null)
    local -a side=(
        ""
        "${WHITE}${host}${NC}  ${DIM}${IP}${NC}"
        "${CYAN}Proxmox Backup Server${NC}  ${DIM}${ver%%-*}${NC}"
        "${DIM}iSCSI storage on Synology${NC}"
        "$pill"
        "${DIM}pbs-motd v${PBS_MOTD_VERSION:-?} · by MorphyDK${NC}"
    )
    echo
    if [ "${SLIM:-0}" = "1" ]; then
        printf '  %s%s%s  %s%s%s  %s  %s\n' "$WHITE" "$host" "$NC" "$DIM" "$IP" "$NC" "$pill" "${DIM}v${PBS_MOTD_VERSION:-?}${NC}"
    elif [ "$COLS" -ge 76 ]; then
        for (( i = 0; i < 6; i++ )); do
            printf '   %s%s%s   %s\n' "${GRAD[i]}" "${art[i]}" "$NC" "${side[i]}"
        done
    else
        for (( i = 1; i < 6; i++ )); do
            printf '  %s\n' "${side[i]}"
        done
    fi
    printf '  %s%s%s\n' "$CYAN" "$(printf '━%.0s' $(seq 1 $(( COLS > 66 ? 64 : COLS - 4 ))))" "$NC"
}

render_dashboard() {
    local tmp pill scripts s
    IP=$(hostname -I 2>/dev/null | awk '{print $1}')
    PROBLEMS=0; WARNINGS=0
    tmp=$(mktemp) || return 1
    gather_sessions
    {
        echo
        panel_server
        shopt -s nullglob
        scripts=(/usr/local/bin/check-iscsi-session-*.sh)
        shopt -u nullglob
        if [ "${#scripts[@]}" -eq 0 ]; then
            echo
            panel_top "iSCSI storage" "$YELLOW"
            panel_line "${YELLOW}No iSCSI installation found.${NC} Run pbs-post-install.sh to set one up."
            panel_bottom
        else
            for s in "${scripts[@]}"; do panel_iscsi "$s"; done
        fi
        panel_datastore
    } > "$tmp"
    if [ "$PROBLEMS" -gt 0 ]; then
        pill="${RED}✘ ${PROBLEMS} PROBLEM(S) - needs attention${NC}"
    elif [ "$WARNINGS" -gt 0 ]; then
        pill="${YELLOW}⚠ working, ${WARNINGS} warning(s)${NC}"
    else
        pill="${GREEN}● ALL SYSTEMS HEALTHY${NC}"
    fi
    banner "$pill"
    cat "$tmp"
    rm -f "$tmp"
}

# ---------------------------------------------------------------- help
render_help() {
    local mnt
    mnt=$(sed -n 's/^MOUNT_PATH=//p' /usr/local/bin/check-iscsi-session-*.sh 2>/dev/null | head -n 1 | tr -d "'\"\\\\")
    mnt="${mnt:-/mnt/pbs}"
    echo
    echo "  ${WHITE}Key commands${NC}  ${DIM}copy, paste, press Enter${NC}"
    echo
    panel_top "This login screen"
    kv "Menu" "pbs-menu"
    kv "Dashboard" "pbs-motd"
    kv "Live view" "pbs-motd --watch   ${DIM}(refreshes every 3 seconds, q quits)${NC}"
    kv "This page" "pbs-help"
    kv "Control panel" "pbs-post-install.sh --panel   ${DIM}(or p in the menu)${NC}"
    kv "Web guide" "pbs-post-install.sh --web-add   ${DIM}(or w in the menu)${NC}"
    kv "Offsite copy" "pbs-post-install.sh --offsite   ${DIM}(or o in the menu)${NC}"
    panel_bottom
    echo
    panel_top "Connection to the Synology"
    kv "Session" "iscsiadm -m session -P 1"
    kv "Health check" "pbs-post-install.sh --status"
    kv "CHAP login" "pbs-post-install.sh --fix-login"
    kv "Monitor log" "tail -f /var/log/iscsi-monitor.log"
    kv "Kernel log" "journalctl -u iscsid -n 50"
    panel_bottom
    echo
    panel_top "Storage"
    kv "Space" "df -h ${mnt}"
    kv "Mount" "findmnt ${mnt}"
    kv "Disks" "lsblk -f"
    kv "TRIM" "fstrim -v ${mnt}"
    panel_bottom
    echo
    panel_top "Proxmox Backup Server"
    kv "Datastores" "proxmox-backup-manager datastore list"
    kv "Tasks" "proxmox-backup-manager task list"
    kv "Services" "systemctl status proxmox-backup-proxy"
    kv "Logs" "journalctl -u proxmox-backup-proxy -n 50"
    kv "Versions" "proxmox-backup-manager versions"
    kv "Update" "apt update && apt full-upgrade"
    panel_bottom
    echo
    echo "  ${DIM}Web UI: https://$(hostname -I 2>/dev/null | awk '{print $1}'):8007${NC}"
    echo
}

# ---------------------------------------------------------------- input
KEY=""
read_key() {
    local k="" rest=""
    IFS= read -rsn1 k || true
    if [ "$k" = $'\e' ]; then
        IFS= read -rsn2 -t 0.05 rest || true
        k+="$rest"
    fi
    case "$k" in
        $'\e[A'|$'\eOA'|k|K) KEY="up" ;;
        $'\e[B'|$'\eOB'|j|J) KEY="down" ;;
        "")                  KEY="enter" ;;
        q|Q|$'\e')           KEY="quit" ;;
        [0-9])               KEY="num$k" ;;
        *)                   KEY="other" ;;
    esac
}

press_key() {
    printf '\n  %sPress any key to go back…%s' "$DIM" "$NC"
    IFS= read -rsn1 _ || true
}

ask_yn() {   # ask_yn "Question"  -> 0 = yes (default no)
    local k
    printf '\n  %s %s[y/N]%s ' "$1" "$DIM" "$NC"
    IFS= read -rsn1 k || true
    echo
    [ "$k" = "y" ] || [ "$k" = "Y" ]
}

# menu_select VAR default "Label|hint" ...  ->  index, or -1 when q / Esc
menu_select() {
    local __var="$1" sel="$2" item n i first=1 d
    shift 2
    local -a labels=() hints=()
    for item in "$@"; do
        labels+=("${item%%|*}")
        case "$item" in *"|"*) hints+=("${item#*|}") ;; *) hints+=("") ;; esac
    done
    n=${#labels[@]}
    echo
    printf '  %s↑/↓ choose · Enter select · 1-9 jump · q back%s\n' "$DIM" "$NC"
    printf '\e[?25l'
    while true; do
        [ "$first" -eq 0 ] && printf '\e[%dA' $(( n + 1 ))
        first=0
        for (( i = 0; i < n; i++ )); do
            if [ "$i" -eq "$sel" ]; then
                printf '\r\e[K  %s❯ %d%s  %s%s%s\n' "$CYAN" $(( i + 1 )) "$NC" "$WHITE" "${labels[i]}" "$NC"
            else
                printf '\r\e[K    %s%d%s  %s\n' "$DIM" $(( i + 1 )) "$NC" "${labels[i]}"
            fi
        done
        printf '\r\e[K       %s%s%s\n' "$DIM" "$(trunc "${hints[sel]}" $(( COLS - 9 )))" "$NC"
        read_key
        case "$KEY" in
            up)    sel=$(( (sel - 1 + n) % n )) ;;
            down)  sel=$(( (sel + 1) % n )) ;;
            enter) break ;;
            quit)  sel=-1; break ;;
            num*)  d=${KEY#num}
                   if [ "$d" -ge 1 ] && [ "$d" -le "$n" ]; then sel=$(( d - 1 )); fi ;;
        esac
    done
    printf '\e[?25h'
    printf -v "$__var" '%s' "$sel"
}

# ---------------------------------------------------------------- screens
need_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "  ${YELLOW}This needs root - run:  sudo $0${NC}" >&2
        return 1
    fi
}

mon_scripts() {
    local f
    for f in /usr/local/bin/check-iscsi-session-*.sh; do
        [ -f "$f" ] && echo "$f"
    done
}

screen_watch() {
    local out k
    frame_close
    printf '\e[?25l\e[2J'
    trap 'printf "\e[?25h"; exit 0' INT TERM
    while true; do
        sample_io
        out=$(render_dashboard 2>&1)
        # shellcheck disable=SC2001
        printf '\e[H%s\n' "$(sed 's/$/\x1b[K/' <<< "$out")"
        printf '\n  %sLive view · refreshes every 3 seconds · %s · q to quit%s\e[K\n\e[J' "$DIM" "$(date '+%H:%M:%S')" "$NC"
        k=""
        IFS= read -rsn1 -t 3 k
        case "$k" in q|Q|$'\e') break ;; esac
    done
    printf '\e[?25h\n'
    trap - INT TERM
}

screen_lun() {
    local s TARGET PORTAL MOUNT_PATH iqn rt st auth user sid line
    iqn=$(awk -F= '/^InitiatorName=/ {print $2}' /etc/iscsi/initiatorname.iscsi 2>/dev/null)
    gather_sessions
    while read -r -u 3 s; do
        [ -z "$s" ] && continue
        TARGET=""; PORTAL=""; MOUNT_PATH=""
        # shellcheck disable=SC1090
        source <(grep -E '^(TARGET|PORTAL|MOUNT_PATH)=' "$s")
        echo
        panel_top "Drive details · ${MOUNT_PATH}"
        kv "Target" "${TARGET}"
        kv "Synology" "${PORTAL}"
        kv "This server" "${iqn:-unknown}"
        rt=$(iscsiadm -m node -T "$TARGET" -p "$PORTAL" 2>/dev/null | awk -F' = ' '$1=="node.session.timeo.replacement_timeout"{print $2}')
        st=$(iscsiadm -m node -T "$TARGET" -p "$PORTAL" 2>/dev/null | awk -F' = ' '$1=="node.startup"{print $2}')
        auth=$(iscsiadm -m node -T "$TARGET" -p "$PORTAL" 2>/dev/null | awk -F' = ' '$1=="node.session.auth.authmethod"{print $2}')
        user=$(iscsiadm -m node -T "$TARGET" -p "$PORTAL" 2>/dev/null | awk -F' = ' '$1=="node.session.auth.username"{print $2}')
        kv "Login" "${auth:-none}${user:+ · user ${user}} ${DIM}(password hidden)${NC}"
        kv "Starts at boot" "${st:-?}"
        kv "Reconnect wait" "${rt:-?} s"
        sid=$(awk -v t="$TARGET" '$4 == t { gsub(/\[|\]/, "", $2); print $2; exit }' <<< "$SESS1")
        if [ -n "$sid" ]; then kv "Session" "id ${sid}"; else kv "Session" "${RED}none${NC}"; fi
        panel_bottom
        echo
        panel_top "Session details (iscsiadm)"
        timeout 10 iscsiadm -m session -P 1 2>/dev/null | awk -v t="$TARGET" '
            /^Target:/ { in_t = ($2 == t) }
            in_t && NF { print }' | while IFS= read -r line; do panel_line "${DIM}${line}${NC}"; done
        panel_bottom
    done 3< <(mon_scripts)
    echo
    panel_top "Disks"
    lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT,TRAN 2>/dev/null | while IFS= read -r line; do panel_line "$line"; done
    panel_bottom
}

screen_drives() {   # the Drives submenu: details, add, CHAP login, remove
    local c n
    need_root || return 0
    while true; do
        clear_body
        n=$(mon_scripts | wc -l)
        echo
        panel_top "Drives menu"
        panel_line "${n} drive(s) set up on this server. ${DIM}Remove and Uninstall never erase data on the Synology.${NC}"
        panel_bottom
        menu_select c 0 \
            "Drive details|Target, login, session details and disks of every drive (read-only)" \
            "Add a drive|Connect another Synology LUN and create or re-attach its datastore" \
            "Change the CHAP login|Type the username/password again (Synology log: CHAP required but absent)" \
            "Remove a drive|Disconnect a LUN from this server and remove its datastore from PBS" \
            "Update the drive monitors|Give existing drives the monitor script of this version (only that file changes)" \
            "Uninstall everything|Remove all drives, the login screen and the installer (backups on the Synology stay)" \
            "Back"
        case "$c" in
            0) page_run screen_lun; press_key ;;
            1) drive_tool --add-drive; return 0 ;;
            2) drive_tool --fix-login; return 0 ;;
            3) drive_tool --remove-drive; return 0 ;;
            4) drive_tool --refresh-monitor; return 0 ;;
            5) drive_tool --uninstall; return 0 ;;
            *) return 0 ;;
        esac
    done
}

drive_tool() {   # runs the installer full-screen (it draws its own screens), then the menu comes back
    term_reset
    printf '\e[2J\e[H'
    if [ -x "$INSTALLER" ]; then
        # the browser tools run until you close them. Ctrl+C must stop only them, not this menu
        case "$1" in --panel|--web-add) trap ':' INT ;; esac
        "$INSTALLER" "$1" || true
        trap 'term_reset; exit 0' INT
    else
        echo "  ${YELLOW}The installer copy (${INSTALLER}) was not found - run: pbs-motd --update-installer${NC}"
    fi
    press_key
    # an uninstall removes this menu too - leave instead of coming back to a menu that is gone
    if [ "$1" = "--uninstall" ] && [ ! -e /usr/local/sbin/pbs-motd ]; then exit 0; fi
}

screen_storage() {
    local s MOUNT_PATH line
    echo
    if jobs_check | grep -q '^\(bad\|warn\)|'; then
        panel_top "Jobs that need a look" "$RED"
        jobs_panel_lines
        panel_bottom
        echo
    fi
    panel_top "Space"
    while read -r -u 3 s; do
        [ -z "$s" ] && continue
        MOUNT_PATH=""
        # shellcheck disable=SC1090
        source <(grep -E '^MOUNT_PATH=' "$s")
        timeout 5 df -hT "$MOUNT_PATH" 2>/dev/null | while IFS= read -r line; do panel_line "$line"; done
    done 3< <(mon_scripts)
    panel_bottom
    echo
    panel_top "Datastores (proxmox-backup-manager)"
    timeout 15 proxmox-backup-manager datastore list 2>/dev/null | while IFS= read -r line; do panel_line "$line"; done
    panel_bottom
    echo
    panel_top "Open tasks"
    timeout 15 proxmox-backup-manager task list 2>/dev/null | head -n 12 | while IFS= read -r line; do panel_line "$(trunc "$line" $(( COLS - 6 )))"; done
    panel_bottom
}

screen_health() {
    if [ -x "$INSTALLER" ]; then
        if command -v script >/dev/null 2>&1; then
            # a pseudo terminal, so the colours survive when the output is captured for paging
            script -qec "$INSTALLER --status" /dev/null | tr -d '\r'
        else
            "$INSTALLER" --status
        fi
    else
        echo "  ${YELLOW}The installer copy (${INSTALLER}) was not found, so the full health check is not available.${NC}"
        echo "  ${DIM}Run the installer again, or use the dashboard.${NC}"
    fi
}

screen_repair() {
    local s STATE_FILE
    echo
    panel_top "Check & repair now"
    panel_line "Runs the monitor once, right now. If the connection or mount is broken it"
    panel_line "repairs it: unmount › logout › login › mount › restart PBS."
    panel_line "${DIM}A healthy system is left alone. Nothing is formatted or erased.${NC}"
    panel_bottom
    ask_yn "Run the monitor now?" || return 0
    echo
    while read -r -u 3 s; do
        [ -z "$s" ] && continue
        STATE_FILE=""
        # shellcheck disable=SC1090
        source <(grep -E '^STATE_FILE=' "$s")
        rm -f "${STATE_FILE}.repair" "${STATE_FILE}.authfail"
        echo "  ${CYAN}►${NC} $(basename "$s")"
        timeout 400 "$s" </dev/null
    done 3< <(mon_scripts)
    echo
    echo "  ${GREEN}Done.${NC} ${DIM}Last lines of the monitor log:${NC}"
    screen_log 8
}

screen_log() {
    local n="${1:-30}" line
    [ -r "$MON_LOG" ] || { echo "  ${DIM}No monitor log yet - nothing has gone wrong.${NC}"; return 0; }
    echo
    panel_top "Monitor log · last ${n} lines"
    tail -n "$n" "$MON_LOG" | while IFS= read -r line; do
        case "$line" in
            *REJECTED*|*Failed*|*failed*|*read-only*|*"no answer"*) panel_line "${RED}$(trunc "$line" $(( COLS - 6 )))${NC}" ;;
            *Success*|*succeeded*|*healthy*)                      panel_line "${GREEN}$(trunc "$line" $(( COLS - 6 )))${NC}" ;;
            *)                                                    panel_line "${DIM}$(trunc "$line" $(( COLS - 6 )))${NC}" ;;
        esac
    done
    panel_bottom
}

screen_services() {
    local u st c
    while true; do
        clear_body
        echo
        panel_top "Services"
        for u in proxmox-backup proxmox-backup-proxy iscsid cron fstrim.timer; do
            st=$(timeout 5 systemctl is-active "$u" 2>/dev/null)
            case "$st" in active) c="$GREEN" ;; *) c="$RED" ;; esac
            kv "$u" "${c}${st:-unknown}${NC}"
        done
        panel_bottom
        menu_select c 0 \
            "Restart the PBS services|Restarts proxmox-backup and proxmox-backup-proxy - running backups are interrupted" \
            "Back"
        case "$c" in
            0)
                if ask_yn "Restart the PBS services now? Running backups will stop."; then
                    timeout 90 systemctl restart proxmox-backup proxmox-backup-proxy \
                        && echo "  ${GREEN}✔ Restarted${NC}" || echo "  ${RED}✘ Restart failed - see journalctl -u proxmox-backup-proxy${NC}"
                    sleep 2
                fi
                ;;
            *) return 0 ;;
        esac
    done
}

running_tasks() {
    local n
    n=$(grep -c '^UPID:' "$TASK_DIR/active" 2>/dev/null)
    echo "${n:-0}"
}

do_reboot() {
    local n
    n=$(running_tasks)
    echo
    if [ "$n" -gt 0 ]; then
        echo "  ${RED}⚠ ${n} backup task(s) are running - a reboot will interrupt them.${NC}"
    fi
    if ask_yn "Reboot the server now?"; then
        echo "  ${CYAN}Rebooting…${NC}"
        systemctl reboot
        sleep 5
    fi
}

# Check, show and (after a yes) install the available updates
do_update() {
    local raw n tasks line
    need_root || return 1
    echo
    printf '  %sChecking for updates…%s' "$DIM" "$NC"
    if ! timeout 180 apt-get -q update >/dev/null 2>&1; then
        printf '\r\e[K'
        echo "  ${YELLOW}⚠ apt update reported problems (a repository may be unreachable).${NC}"
        echo "  ${DIM}Run apt update to see the details.${NC}"
    else
        printf '\r\e[K'
    fi
    refresh_updates
    load_updates
    if [ -z "$UPD_N" ] || [ "$UPD_N" -eq 0 ]; then
        echo "  ${GREEN}✔ The system is up to date.${NC}"
        return 0
    fi
    raw=$(timeout 30 apt-get -s dist-upgrade 2>/dev/null | awk '/^Inst /{print $2 " " $3 " -> " $4}' | tr -d '[]()')
    echo
    panel_top "${UPD_N} update(s) available" "$YELLOW"
    n=0
    while IFS= read -r line; do
        n=$(( n + 1 ))
        [ "$n" -gt 15 ] && { panel_line "${DIM}… and $(( UPD_N - 15 )) more${NC}"; break; }
        panel_line "$(trunc "$line" $(( COLS - 6 )))"
    done <<< "$raw"
    panel_bottom
    if [ "$UPD_IMP" = "1" ]; then
        echo
        panel_top "Kernel or core update" "$RED"
        panel_line "${ALERT} ⚠ A REBOOT IS NEEDED AFTERWARDS ${NC}"
        panel_line "The new kernel only runs after a reboot. Plan it for a quiet moment."
        panel_bottom
    fi
    tasks=$(running_tasks)
    if [ "$tasks" -gt 0 ]; then
        echo "  ${RED}⚠ ${tasks} backup task(s) are running - the PBS services restart during an upgrade and may interrupt them.${NC}"
    fi
    ask_yn "Install the ${UPD_N} update(s) now?" || { echo "  ${DIM}Nothing was installed.${NC}"; return 0; }
    echo
    if DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a APT_LISTCHANGES_FRONTEND=none \
        apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold full-upgrade; then
        echo
        echo "  ${GREEN}✔ Updates installed.${NC}"
    else
        echo
        echo "  ${RED}✘ The upgrade reported errors - see the output above.${NC}"
    fi
    refresh_updates
    load_updates
    reboot_info
    if [ "$REBOOT_NEEDED" -eq 1 ] || [ "$UPD_IMP" = "1" ]; then
        echo
        panel_top "Reboot" "$RED"
        panel_line "${ALERT} ⚠ REBOOT STRONGLY RECOMMENDED ${NC}"
        panel_line "Running kernel ${RUNNING_K}, installed ${INSTALLED_K}."
        panel_line "${DIM}The iSCSI disk reconnects by itself after the reboot.${NC}"
        panel_bottom
        do_reboot
    fi
    return 0
}

snoozed() {
    local until
    until=$(cat "$SNOOZE_FILE" 2>/dev/null || echo 0)
    [ "$(date +%s)" -lt "${until:-0}" ]
}

save_conf() {
    need_root || return 0
    printf 'MODE=%s\nPROMPT_SECS=%s\nUPDATE_PROMPT=%s\nUPDATE_CHECK=%s\nAUTO_UPDATE=%s\nREFRESH_SECS=%s\n' \
        "$MODE" "$PROMPT_SECS" "$UPDATE_PROMPT" "$UPDATE_CHECK" "$AUTO_UPDATE" "$REFRESH_SECS" > "$CONF"
    chmod 644 "$CONF"
}

screen_settings() {
    local c cur
    need_root || return 0
    while true; do
        clear_body
        echo
        panel_top "Settings"
        kv "Login screen" "${MODE}$( [ "$MODE" = "live" ] && echo " ${DIM}(stays open until q)${NC}" )"
        kv "Update question" "$( [ "$UPDATE_PROMPT" = "1" ] && echo 'on - asks at login when updates are available' || echo 'off - the dashboard only shows them' )"
        kv "Installer check" "$( [ "$UPDATE_CHECK" = "1" ] && echo 'on - looks once a day on GitHub for a newer version' || echo 'off - never contacts GitHub' )"
        kv "Auto-install" "$( [ "$AUTO_UPDATE" = "1" ] && echo "${YELLOW}on - installs a newer installer by itself${NC}" || echo 'off - you decide (press i)' )"
        kv "Live refresh" "every ${REFRESH_SECS} seconds"
        panel_blank
        panel_line "${DIM}Applies from the next login.${NC}"
        panel_bottom
        menu_select c 0 \
            "Change the login screen|Dashboard only, dashboard + menu prompt, live dashboard, or off" \
            "Turn the update question $( [ "$UPDATE_PROMPT" = "1" ] && echo off || echo on )|At login: offer to install available updates (u = install, s = snooze 24 h)" \
            "Turn the installer check $( [ "$UPDATE_CHECK" = "1" ] && echo off || echo on )|One request a day to api.github.com to see if a newer version exists" \
            "Turn auto-install $( [ "$AUTO_UPDATE" = "1" ] && echo off || echo on )|A newer installer is installed without asking (checked, saved and rolled back if it fails)" \
            "Live refresh: ${REFRESH_SECS}s|Change how often the live dashboard redraws (2, 3, 5 or 10 seconds)" \
            "Back"
        case "$c" in
            0)
                cur=1
                case "$MODE" in off) cur=3 ;; dashboard) cur=0 ;; live) cur=2 ;; esac
                menu_select c "$cur" \
                    "Dashboard only|Shows the dashboard at login, then your shell" \
                    "Dashboard + menu prompt|After the dashboard: press m for the menu, h for help (${PROMPT_SECS}s, then the shell)" \
                    "Live dashboard|Stays open and refreshes until you press q - with a key bar for menu, log, repair and updates" \
                    "Off|No login screen - pbs-menu still works"
                case "$c" in
                    0) MODE=dashboard ;;
                    1) MODE=prompt ;;
                    2) MODE=live ;;
                    3) MODE=off ;;
                esac
                save_conf
                ;;
            1) if [ "$UPDATE_PROMPT" = "1" ]; then UPDATE_PROMPT=0; else UPDATE_PROMPT=1; fi; save_conf ;;
            2) if [ "$UPDATE_CHECK" = "1" ]; then UPDATE_CHECK=0; else UPDATE_CHECK=1; fi; save_conf ;;
            3) if [ "$AUTO_UPDATE" = "1" ]; then AUTO_UPDATE=0; else
                   AUTO_UPDATE=1; UPDATE_CHECK=1
               fi
               save_conf ;;
            4) menu_select c 1 "2 seconds|Fast, a little more load" "3 seconds|Default" "5 seconds|Calmer" "10 seconds|Very calm"
               case "$c" in 0) REFRESH_SECS=2 ;; 1) REFRESH_SECS=3 ;; 2) REFRESH_SECS=5 ;; 3) REFRESH_SECS=10 ;; esac
               save_conf ;;
            *) return 0 ;;
        esac
    done
}

# ---------------------------------------------------------------- frozen header + drive cards (menus)
# In the menus the logo and the status pill stay at the top; the menu and every screen scroll in
# the part below (a terminal scroll region). On a small terminal a slim 3-line header is used.
FRAME=0; HDR_H=0
term_reset() { printf '\e[r\e[?25h'; }

DRV_NAME=(); DRV_STATE=(); DRV_FS=(); DRV_PCT=(); DRV_AVAIL=(); DRV_SIZE=(); DRV_PROV=()
MENU_PROB=0; MENU_PILL=""; SVC_OK=1
menu_collect() {   # the state of every drive + services: feeds the header pill, the cards and the badges
    local s TARGET MOUNT_PATH src up fs size used avail pct dd opts prov ro i=0
    DRV_NAME=(); DRV_STATE=(); DRV_FS=(); DRV_PCT=(); DRV_AVAIL=(); DRV_SIZE=(); DRV_PROV=()
    IP=$(hostname -I 2>/dev/null | awk '{print $1}')
    MENU_PROB=0; SVC_OK=1; JOB_PROB=0; JOB_WARN=0
    gather_sessions
    while read -r -u 3 s; do
        [ -z "$s" ] && continue
        TARGET=""; MOUNT_PATH=""
        # shellcheck disable=SC1090
        source <(grep -E '^(TARGET|MOUNT_PATH)=' "$s")
        up=0
        grep -qF "$TARGET" <<< "$SESS1" && up=1
        src=$(findmnt -rn -M "$MOUNT_PATH" -o SOURCE 2>/dev/null)
        fs=""; pct=0; avail=0; size=0; used=0; prov=""; ro=0
        if [ -n "$src" ]; then
            fs=$(findmnt -rn -M "$MOUNT_PATH" -o FSTYPE 2>/dev/null)
            opts=$(findmnt -rn -M "$MOUNT_PATH" -o OPTIONS 2>/dev/null)
            case ",${opts}," in *,ro,*) ro=1 ;; esac
            read -r size used avail < <(timeout 3 df -B1 --output=size,used,avail "$MOUNT_PATH" 2>/dev/null | tail -n 1)
            case "${size:-x}" in ''|*[!0-9]*) size=0; used=0; avail=0 ;; esac
            [ "$size" -gt 0 ] && pct=$(( used * 100 / size ))
            if dd=$(mount_disk "$MOUNT_PATH"); then prov=$(lun_provisioning "$dd"); fi
        fi
        DRV_NAME[i]=$(basename "$MOUNT_PATH")
        if [ "$up" -eq 0 ] || [ -z "$src" ]; then
            DRV_STATE[i]=0; MENU_PROB=$(( MENU_PROB + 1 ))
        elif [ "$ro" -eq 1 ]; then
            DRV_STATE[i]=2; MENU_PROB=$(( MENU_PROB + 1 ))
        else
            DRV_STATE[i]=1
        fi
        DRV_FS[i]="$fs"; DRV_PCT[i]="$pct"; DRV_AVAIL[i]="$avail"; DRV_SIZE[i]="$size"; DRV_PROV[i]="$prov"
        i=$(( i + 1 ))
    done 3< <(mon_scripts)
    if ! timeout 5 systemctl is-active --quiet proxmox-backup-proxy 2>/dev/null; then
        SVC_OK=0; MENU_PROB=$(( MENU_PROB + 1 ))
    fi
    read -r JOB_PROB JOB_WARN < <(jobs_check | awk -F'|' '$1=="bad"{b++} $1=="warn"{w++} END{print b+0, w+0}')
    if [ $(( MENU_PROB + JOB_PROB )) -gt 0 ]; then
        MENU_PILL="${RED}✘ $(( MENU_PROB + JOB_PROB )) PROBLEM(S) - needs attention${NC}"
    elif [ "$JOB_WARN" -gt 0 ]; then
        MENU_PILL="${YELLOW}⚠ working, ${JOB_WARN} warning(s)${NC}"
    else
        MENU_PILL="${GREEN}● ALL SYSTEMS HEALTHY${NC}"
    fi
    load_updates; reboot_info; load_release
    return 0
}

frame_open() {   # collect, draw the header at the top, keep it there
    local hdr rows
    rows=$(tput lines 2>/dev/null || echo 24)
    case "$rows" in ''|*[!0-9]*) rows=24 ;; esac
    COLS=$(term_cols)
    menu_collect
    if [ "$rows" -lt 16 ]; then          # too small for a frozen header: plain screens
        FRAME=0; HDR_H=0
        printf '\e[r\e[2J\e[H'
        return 0
    fi
    SLIM=0
    [ "$rows" -lt 34 ] && SLIM=1
    hdr=$(banner "$MENU_PILL")
    HDR_H=$(wc -l <<< "$hdr")
    printf '\e[r\e[?25l\e[H\e[J%s\n' "$hdr"
    printf '\e[%d;%dr\e[%d;1H\e[?25h' $(( HDR_H + 1 )) "$rows" $(( HDR_H + 1 ))
    FRAME=1
}

clear_body() {   # clear everything below the frozen header (or the whole screen when there is none)
    if [ "$FRAME" -eq 1 ]; then
        printf '\e[%d;1H\e[J' $(( HDR_H + 1 ))
    else
        printf '\e[2J\e[H'
    fi
}

frame_close() {
    if [ "$FRAME" -eq 1 ]; then printf '\e[r'; fi
    FRAME=0
}

# A screen that is taller than the space below the frozen header is shown page by page
# (lines that scroll off the top of a scroll region are gone, so nothing may scroll off).
page_file() {   # page_file FILE
    local f="$1" total per rows k rest i=0 end
    rows=$(tput lines 2>/dev/null || echo 24)
    case "$rows" in ''|*[!0-9]*) rows=24 ;; esac
    per=$(( rows - HDR_H - 4 ))
    [ "$per" -lt 6 ] && per=6
    total=$(wc -l < "$f")
    if [ "$total" -le "$per" ]; then
        cat "$f"
        return 0
    fi
    printf '\e[?25l'
    while true; do
        clear_body
        end=$(( i + per ))
        [ "$end" -gt "$total" ] && end=$total
        [ $(( total - end )) -le 2 ] && end=$total        # no page of one or two stray lines
        sed -n "$(( i + 1 )),${end}p" "$f"
        printf '\n  %s── lines %d-%d of %d · space/↓ next · b/↑ back · q done ──%s' "$DIM" $(( i + 1 )) "$end" "$total" "$NC"
        IFS= read -rsn1 k || break
        if [ "$k" = $'\e' ]; then
            rest=""
            IFS= read -rsn2 -t 0.05 rest || true
            case "$rest" in
                '[B'|'OB') k=" " ;;
                '[A'|'OA') k="b" ;;
                '[6')      k=" "; IFS= read -rsn1 -t 0.05 _ || true ;;
                '[5')      k="b"; IFS= read -rsn1 -t 0.05 _ || true ;;
                *)         k="q" ;;
            esac
        fi
        case "$k" in
            q|Q) break ;;
            b|B|k) i=$(( i - per )); [ "$i" -lt 0 ] && i=0 ;;
            *)  if [ "$end" -ge "$total" ]; then break; fi      # space / Enter / n / j: next page, past the end = done
                i=$(( i + per )) ;;
        esac
    done
    printf '\r\e[K\e[?25h\n'
}

page_run() {   # page_run COMMAND [ARGS] - run it, show the output (paged when it is long)
    local tmp
    tmp=$(mktemp) || { "$@"; return 0; }
    printf '  %sCollecting…%s' "$DIM" "$NC"
    "$@" > "$tmp" 2>&1
    printf '\r\e[K'
    page_file "$tmp"
    rm -f "$tmp"
}

menu_cards() {   # one small drive icon + status per LUN
    local i n=${#DRV_NAME[@]} col status info prov
    if [ "$n" -eq 0 ]; then
        echo "  ${YELLOW}No iSCSI drive set up yet.${NC} ${DIM}Run pbs-post-install.sh${NC}"
        return 0
    fi
    for (( i = 0; i < n; i++ )); do
        case "${DRV_STATE[i]}" in
            1) col="$GREEN"; status="${GREEN}● connected${NC}" ;;
            2) col="$RED";   status="${RED}● READ-ONLY${NC}" ;;
            *) col="$RED";   status="${RED}● not connected${NC}" ;;
        esac
        case "${DRV_PROV[i]}" in thin|thin-off) prov="thin" ;; thick) prov="thick" ;; *) prov="" ;; esac
        info="${DRV_FS[i]:-no filesystem mounted}"
        [ -n "$prov" ] && info="${prov} · ${info}"
        [ "${DRV_SIZE[i]}" -gt 0 ] && info="${info} · $(hb "${DRV_SIZE[i]}")"
        printf '  %s▄▄▄%s  %s%s%s  %s%s%s   %s\n' "$WHITE" "$NC" "$WHITE" "${DRV_NAME[i]}" "$NC" "$DIM" "$info" "$NC" "$status"
        if [ "${DRV_STATE[i]}" -eq 0 ]; then
            printf '  %s█%s●%s█%s  %swaiting for the NAS - the monitor reconnects by itself%s\n' "$WHITE" "$col" "$WHITE" "$NC" "$DIM" "$NC"
        else
            printf '  %s█%s●%s█%s  %s  %s%s%s free\n' "$WHITE" "$col" "$WHITE" "$NC" "$(bar "${DRV_PCT[i]}" 28)" "$WHITE" "$(hb "${DRV_AVAIL[i]}")" "$NC"
        fi
    done
}

# menu_grid: five groups (rows) of three items. Arrows move, Enter chooses, a number or letter is a
# shortcut, q / Esc leaves. Result: the item number 0-14 in GRID_SEL.
GRID_SEL=0
menu_grid() {
    local sel="$1" r c i w k rest rc cols_w0=0 cols_w1=0 cols_w2=0 gl gap=2 cell txt pad
    local -a keys=(1 2 3 4 5 6 7 8 9 p w o 0 s q)
    local -a labels=("Live view" "Drives menu" "Storage" "Health check" "Check & repair" "Monitor log" \
                     "Services" "System updates" "Installer" "Control panel" "Web guide" "Offsite copy" "Help" "Settings" "Back to shell")
    local -a hints=(
        "The dashboard, refreshing every ${REFRESH_SECS} seconds"
        "Drive details, add a drive, CHAP login, remove a drive"
        "Free space, datastores, open tasks"
        "Full check including a test write (pbs-post-install.sh --status)"
        "Runs the monitor once - repairs a lost connection"
        "The last events from the iSCSI monitor"
        "Status of PBS, iSCSI and cron - restart PBS"
        "Check for updates and install them - advises a reboot after kernel updates"
        "Newer version of this installer / login screen on GitHub"
        "Live overview in your browser, with safe buttons - shows a link to open (closes itself when idle)"
        "Connect one more drive in your browser, step by step"
        "A second copy of your backups in Backblaze B2 - set up, check, copy now, alerts, remove"
        "The commands you will need"
        "Login style, update question, installer check, auto-install"
        "Leave the menu"
    )
    local -a badge=() bcol=() groups=("WATCH" "CHECK" "SYSTEM" "TOOLS" "OTHER")
    for (( i = 0; i < 15; i++ )); do badge[i]=""; bcol[i]=""; done
    if [ "${MENU_PROB:-0}" -gt 0 ]; then badge[1]="[!]"; bcol[1]="$RED"; badge[4]="[!]"; bcol[4]="$RED"; fi
    if [ $(( ${JOB_PROB:-0} + ${JOB_WARN:-0} )) -gt 0 ]; then badge[2]="[!]"; bcol[2]="$RED"; hints[2]="A PBS job did not go well - see which one here"; fi
    if [ "$SVC_OK" -eq 0 ]; then badge[6]="[!]"; bcol[6]="$RED"; fi
    if [ "${UPD_N:-0}" -gt 0 ]; then badge[7]="[${UPD_N}]"; bcol[7]="$ALERT"
    elif [ "$REBOOT_NEEDED" -eq 1 ]; then badge[7]="[reboot]"; bcol[7]="$ALERT"; fi
    if [ "$REL_NEW" -eq 1 ]; then badge[8]="[NEW]"; bcol[8]="$ALERT"; hints[8]="v${REL_LATEST} is available - install it here"; fi

    # column widths from the widest cell (label + badge), so the arrows line up
    for (( i = 0; i < 15; i++ )); do
        w=$(( ${#keys[i]} + 1 + ${#labels[i]} + ${#badge[i]} + ( ${#badge[i]} > 0 ? 1 : 0 ) + 2 ))
        case $(( i % 3 )) in
            0) [ "$w" -gt "$cols_w0" ] && cols_w0=$w ;;
            1) [ "$w" -gt "$cols_w1" ] && cols_w1=$w ;;
            2) [ "$w" -gt "$cols_w2" ] && cols_w2=$w ;;
        esac
    done
    gl=9
    [ $(( gl + cols_w0 + cols_w1 + cols_w2 + 3 * gap + 2 )) -gt "$COLS" ] && gl=0

    echo
    printf '  %s←↑↓→ move · Enter choose · or press the number / letter · q leaves%s\n' "$DIM" "$NC"
    printf '\e[?25l'
    local first=1
    while true; do
        [ "$first" -eq 0 ] && printf '\e[7A'
        first=0
        for (( r = 0; r < 5; r++ )); do
            printf '\r\e[K  '
            [ "$gl" -gt 0 ] && printf '%s%-*s%s' "$DIM" "$gl" "${groups[r]}" "$NC"
            for (( c = 0; c < 3; c++ )); do
                i=$(( r * 3 + c ))
                txt="${keys[i]} ${labels[i]}"
                [ -n "${badge[i]}" ] && txt="${txt} ${badge[i]}"
                case "$c" in 0) w=$cols_w0 ;; 1) w=$cols_w1 ;; *) w=$cols_w2 ;; esac
                pad=$(( w - ${#txt} - 2 ))
                if [ "$i" -eq "$sel" ]; then
                    printf '\e[1;97;44m %s%*s \e[0m' "$txt" "$pad" ""
                else
                    cell=" ${CYAN}${keys[i]}${NC} ${labels[i]}"
                    [ -n "${badge[i]}" ] && cell="${cell} ${bcol[i]}${badge[i]}${NC}"
                    printf '%s%*s ' "$cell" "$pad" ""
                fi
                printf '%*s' "$gap" ""
            done
            printf '\n'
        done
        printf '\r\e[K\n\r\e[K  %s%s%s\n' "$DIM" "$(trunc "${hints[sel]}" $(( COLS - 4 )))" "$NC"
        k=""
        IFS= read -rsn1 k
        rc=$?
        [ "$rc" -ne 0 ] && { sel=14; break; }
        if [ "$k" = $'\e' ]; then
            rest=""
            IFS= read -rsn2 -t 0.05 rest || true
            case "$rest" in
                '[A'|'OA') sel=$(( (sel + 12) % 15 )) ;;
                '[B'|'OB') sel=$(( (sel + 3) % 15 )) ;;
                '[C'|'OC') sel=$(( sel / 3 * 3 + (sel % 3 + 1) % 3 )) ;;
                '[D'|'OD') sel=$(( sel / 3 * 3 + (sel % 3 + 2) % 3 )) ;;
                '')        sel=14; break ;;
            esac
            continue
        fi
        if [ -z "$k" ]; then break; fi                       # Enter
        for (( i = 0; i < 15; i++ )); do
            if [ "${k,,}" = "${keys[i]}" ]; then sel=$i; break 2; fi
        done
    done
    printf '\e[?25h'
    GRID_SEL=$sel
}

menu_main() {
    local c=0
    need_root || exit 1
    trap term_reset EXIT
    trap 'term_reset; exit 0' INT TERM
    while true; do
        frame_open
        menu_cards
        menu_grid "$c"
        c=$GRID_SEL
        clear_body
        case "$c" in
            0) screen_watch; continue ;;
            1) screen_drives; continue ;;
            2) page_run screen_storage ;;
            3) page_run screen_health ;;
            4) screen_repair ;;
            5) page_run screen_log 40 ;;
            6) screen_services; continue ;;
            7) do_update ;;
            8) installer_update
               if [ "$UPDATED" -eq 1 ]; then press_key; exec /usr/local/sbin/pbs-motd --menu; fi ;;
            9) drive_tool --panel; continue ;;
            10) drive_tool --web-add; continue ;;
            11) drive_tool --offsite; continue ;;
            12) page_run render_help ;;
            13) screen_settings; continue ;;
            *) break ;;
        esac
        press_key
    done
    frame_close
    printf '\e[2J\e[H'
    trap - INT TERM
}

# A small terminal (the Proxmox console is 80x25) cannot show everything at once. The panels are
# split over pages instead of cutting the picture off: n / space / → = next page, b / ← = back.
PAGE=0; PAGES=1
PAGE_OUT=""
paginate() {   # paginate "TEXT" MAXLINES -> sets PAGE_OUT (the page to draw) and PAGES; keeps PAGE in range
    local text="$1" maxl="$2" i p L cur=0 avail np=0 hdr_end=-1
    local -a lines=() pfirst=() plast=() pg_first=() pg_last=() sel=()
    mapfile -t lines <<< "$text"
    for (( i = 0; i < ${#lines[@]}; i++ )); do
        case "${lines[i]}" in
            *"╭─"*) pfirst[np]=$(( i > 0 ? i - 1 : 0 ))
                    [ "$hdr_end" -lt 0 ] && hdr_end=${pfirst[np]} ;;
            *"╰─"*) plast[np]=$i; np=$(( np + 1 )) ;;
        esac
    done
    if [ "$np" -eq 0 ] || [ "$hdr_end" -lt 0 ]; then
        PAGES=1; PAGE=0
        printf -v PAGE_OUT '%s\n' "${lines[@]:0:maxl}"
        return 0
    fi
    avail=$(( maxl - hdr_end ))
    [ "$avail" -lt 6 ] && avail=6
    PAGES=0
    for (( p = 0; p < np; p++ )); do
        L=$(( plast[p] - pfirst[p] + 1 ))
        if [ "$cur" -gt 0 ] && [ $(( cur + L )) -gt "$avail" ]; then
            pg_last[PAGES]=$(( p - 1 )); PAGES=$(( PAGES + 1 )); cur=0
        fi
        [ "$cur" -eq 0 ] && pg_first[PAGES]=$p
        cur=$(( cur + L ))
    done
    pg_last[PAGES]=$(( np - 1 )); PAGES=$(( PAGES + 1 ))
    [ "$PAGE" -ge "$PAGES" ] && PAGE=0
    [ "$PAGE" -lt 0 ] && PAGE=$(( PAGES - 1 ))
    sel=("${lines[@]:0:hdr_end}")
    for (( p = pg_first[PAGE]; p <= pg_last[PAGE]; p++ )); do
        sel+=("${lines[@]:pfirst[p]:plast[p]-pfirst[p]+1}")
    done
    printf -v PAGE_OUT '%s\n' "${sel[@]:0:maxl}"
}

# ---------------------------------------------------------------- live dashboard (login style "live")
# The dashboard stays on screen and refreshes until you press q. A key bar at the bottom shows
# what you can do; alerts (updates, reboot, new installer) appear there in sharp red.
cockpit() {
    local out k rc rest n rows maxl bar hint alerts last_rows=0
    if ! [ -t 0 ] || ! [ -t 1 ]; then
        render_dashboard; return 0
    fi
    SLIM=0
    trap term_reset EXIT
    trap 'term_reset; printf "\n"; exit 0' INT TERM
    printf '\e[?25l\e[2J'
    while true; do
        COLS=$(term_cols)
        rows=$(tput lines 2>/dev/null || echo 24)
        case "$rows" in ''|*[!0-9]*) rows=24 ;; esac
        [ "$rows" != "$last_rows" ] && { SLIM=0; last_rows=$rows; printf '\e[2J'; }
        # the state that decides the key bar (the dashboard itself is drawn in a subshell)
        load_updates; reboot_info; load_release
        sample_io
        alerts=""
        [ "${UPD_N:-0}" -gt 0 ] && alerts="${alerts} ${ALERT} u ${NC} ${WHITE}update (${UPD_N})${NC}  "
        [ "$REL_NEW" -eq 1 ] && alerts="${alerts} ${ALERT} i ${NC} ${WHITE}installer v${REL_LATEST}${NC}  "
        [ "$REBOOT_NEEDED" -eq 1 ] && alerts="${alerts} ${ALERT} r ${NC} ${WHITE}reboot${NC}"
        maxl=$(( rows - 3 ))
        [ -n "$alerts" ] && maxl=$(( maxl - 1 ))
        out=$(render_dashboard 2>&1)
        n=$(wc -l <<< "$out")
        if [ "$n" -gt "$maxl" ] && [ "$SLIM" -eq 0 ]; then
            SLIM=1
            out=$(render_dashboard 2>&1)
            n=$(wc -l <<< "$out")
        fi
        if [ "$n" -gt "$maxl" ]; then
            paginate "$out" "$maxl"
            out=${PAGE_OUT%$'\n'}
        else
            PAGES=1; PAGE=0
        fi
        bar=" ${CYAN}m${NC} menu  ${CYAN}l${NC} log  ${CYAN}c${NC} repair  ${CYAN}h${NC} help"
        [ "$PAGES" -gt 1 ] && bar="${bar}  ${CYAN}n${NC} page"
        bar="${bar}  ${CYAN}p${NC} all  ${CYAN}q${NC} shell"
        [ -n "$alerts" ] && bar="${alerts}"$'\e[K\n'"${bar}"
        hint="${DIM}live · every ${REFRESH_SECS}s · $(date '+%H:%M:%S')"
        [ "$PAGES" -gt 1 ] && hint="${hint} · page $(( PAGE + 1 ))/${PAGES}"
        # shellcheck disable=SC2001
        printf '\e[H%s\n' "$(sed 's/$/\x1b[K/' <<< "$out")"
        printf '\e[K\n%s\e[K\n  %s%s\e[K\e[J' "$bar" "$hint" "$NC"
        k=""
        IFS= read -rsn1 -t "$REFRESH_SECS" k
        rc=$?
        [ "$rc" -gt 128 ] && continue           # timeout: just redraw
        if [ "$k" = $'\e' ]; then
            rest=""
            IFS= read -rsn2 -t 0.05 rest || true
            case "$rest" in
                '[C'|'OC') k="n" ;;            # → next page
                '[D'|'OD') k="b" ;;            # ← previous page
                '')        ;;                  # a bare Esc leaves
                *)         k="arrow" ;;        # other escape sequences are ignored
            esac
        fi
        case "$k" in
            q|Q|$'\e'|"") break ;;               # q, Esc or Enter: back to the shell
            n|N|" "|$'\t') [ "$PAGES" -gt 1 ] && PAGE=$(( (PAGE + 1) % PAGES )); printf '\e[2J' ;;
            b|B) [ "$PAGES" -gt 1 ] && PAGE=$(( (PAGE + PAGES - 1) % PAGES )); printf '\e[2J' ;;
            m|M) printf '\e[?25h\e[2J\e[H'; menu_main; printf '\e[?25l\e[2J' ;;
            l|L) printf '\e[?25h\e[2J\e[H'; screen_log 40; press_key; printf '\e[?25l\e[2J' ;;
            c|C) printf '\e[?25h\e[2J\e[H'; screen_repair; press_key; printf '\e[?25l\e[2J' ;;
            h|H) printf '\e[?25h\e[2J\e[H'; render_help; press_key; printf '\e[?25l\e[2J' ;;
            p|P) printf '\e[?25h\e[2J\e[H'; SLIM=0 render_dashboard 2>&1 | less -R; printf '\e[?25l\e[2J' ;;
            u|U) if [ "${UPD_N:-0}" -gt 0 ]; then
                     printf '\e[?25h\e[2J\e[H'; do_update; press_key; printf '\e[?25l\e[2J'
                 fi ;;
            i|I) if [ "$REL_NEW" -eq 1 ]; then
                     printf '\e[?25h\e[2J\e[H'
                     installer_update
                     press_key
                     [ "$UPDATED" -eq 1 ] && exec /usr/local/sbin/pbs-motd --live
                     printf '\e[?25l\e[2J'
                 fi ;;
            r|R) if [ "$REBOOT_NEEDED" -eq 1 ]; then
                     printf '\e[?25h\e[2J\e[H'; do_reboot; press_key; printf '\e[?25l\e[2J'
                 fi ;;
        esac
    done
    printf '\e[?25h\n'
    echo "  ${DIM}Live dashboard closed.  pbs-motd --live  opens it again · pbs-menu  menu${NC}"
    echo
    trap - INT TERM EXIT
}

# ---------------------------------------------------------------- login
# Right after a boot the iSCSI link is not up yet. Wait for it (max 25 s) instead of
# showing red lines. After 6 s the monitor is started once, the same thing cron does every
# minute (it never runs twice at once and only repairs what is broken).
wait_for_storage() {
    local s i=0 ready kicked=0 sp="|/-\\" TARGET MOUNT_PATH sess shown=0
    [ "$(uptime_secs)" -ge 600 ] && return 0
    [ "$(id -u)" -eq 0 ] || return 0
    while [ "$i" -lt 25 ]; do
        ready=1
        sess=$(timeout 5 iscsiadm -m session 2>/dev/null)
        while read -r -u 3 s; do
            [ -z "$s" ] && continue
            TARGET=""; MOUNT_PATH=""
            # shellcheck disable=SC1090
            source <(grep -E '^(TARGET|MOUNT_PATH)=' "$s")
            if ! grep -qF "$TARGET" <<< "$sess" || ! findmnt -rn -M "$MOUNT_PATH" >/dev/null 2>&1; then
                ready=0
            fi
        done 3< <(mon_scripts)
        [ "$ready" -eq 1 ] && break
        shown=1
        printf '\r  %s%s Waiting for the Synology connection - the server just started…%s\e[K' "$CYAN" "${sp:$(( i % 4 )):1}" "$NC"
        if [ "$i" -eq 6 ] && [ "$kicked" -eq 0 ]; then
            kicked=1
            while read -r -u 3 s; do
                [ -z "$s" ] && continue
                ( timeout 90 "$s" </dev/null >/dev/null 2>&1 & )
            done 3< <(mon_scripts)
        fi
        sleep 1
        i=$(( i + 1 ))
    done
    [ "$shown" -eq 1 ] && printf '\r\e[K'
    return 0
}

do_login() {
    local k want_upd=0 want_rel=0 secs parts is_root=0
    [ "$MODE" = "off" ] && return 0
    [ "$(id -u)" -eq 0 ] && is_root=1
    wait_for_storage
    if [ "$MODE" = "live" ] && [ "$is_root" -eq 1 ] && [ -t 0 ] && [ -t 1 ]; then
        cockpit
        return 0
    fi
    render_dashboard
    panel_keys
    echo
    if [ "$is_root" -eq 1 ] && [ "$UPDATE_PROMPT" = "1" ] && ! snoozed; then
        [ "${UPD_N:-0}" -gt 0 ] && want_upd=1
        [ "$REL_NEW" -eq 1 ] && want_rel=1
    fi
    if [ "$MODE" = "prompt" ] || [ "$want_upd" -eq 1 ] || [ "$want_rel" -eq 1 ] \
        || { [ "$REBOOT_NEEDED" -eq 1 ] && [ "$is_root" -eq 1 ]; }; then
        secs="$PROMPT_SECS"
        parts=""
        if [ "$want_upd" -eq 1 ]; then
            parts="${parts}${ALERT} u ${NC} ${WHITE}install the ${UPD_N} update(s)${NC}   "
        fi
        if [ "$want_rel" -eq 1 ]; then
            parts="${parts}${ALERT} i ${NC} ${WHITE}installer v${REL_LATEST}${NC}   "
        fi
        if [ "$REBOOT_NEEDED" -eq 1 ] && [ "$is_root" -eq 1 ]; then
            parts="${parts}${ALERT} r ${NC} ${WHITE}reboot${NC}   "
        fi
        if [ -n "$parts" ]; then
            [ "$secs" -lt 10 ] && secs=10
            [ "$want_upd" -eq 1 ] || [ "$want_rel" -eq 1 ] && parts="${parts}${CYAN}s${NC} ${DIM}snooze 24h${NC}"
            echo "  ${parts}"
        fi
        printf '  %sm%s %smenu ·%s %sh%s %shelp · or wait %ss%s ' "$CYAN" "$NC" "$DIM" "$NC" "$CYAN" "$NC" "$DIM" "$secs" "$NC"
        k=""
        IFS= read -rsn1 -t "$secs" k
        printf '\r\e[K'
        case "$k" in
            u|U) [ "$want_upd" -eq 1 ] && do_update ;;
            i|I) if [ "$want_rel" -eq 1 ]; then
                     installer_update
                     [ "$UPDATED" -eq 1 ] && exec /usr/local/sbin/pbs-motd --login
                 fi ;;
            s|S) if [ "$want_upd" -eq 1 ] || [ "$want_rel" -eq 1 ]; then
                     mkdir -p "$(dirname "$SNOOZE_FILE")"
                     echo $(( $(date +%s) + 86400 )) > "$SNOOZE_FILE"
                     echo "  ${DIM}No update question for 24 hours. The dashboard still shows them.${NC}"
                 fi ;;
            r|R) [ "$REBOOT_NEEDED" -eq 1 ] && [ "$is_root" -eq 1 ] && do_reboot ;;
            m|M) [ "$is_root" -eq 1 ] && menu_main ;;
            h|H) render_help ;;
        esac
    fi
}

case "$(basename "$0")" in
    pbs-menu) set -- --menu ;;
    pbs-help) set -- --help ;;
esac

case "${1:-}" in
    "")        render_dashboard; panel_keys; echo ;;
    --login)   do_login ;;
    --live)    need_root || exit 1; cockpit ;;
    --watch)   screen_watch ;;
    --check-release) run_check_release ;;
    --update-installer) installer_update ;;
    --rollback) do_rollback ;;
    --menu)    menu_main ;;
    --help|-h) render_help ;;
    --refresh-updates) refresh_updates ;;
    --version) echo "pbs-motd v${PBS_MOTD_VERSION:-?}" ;;
    *)         echo "Usage: pbs-motd [--login|--live|--watch|--menu|--help|--update-installer|--rollback]" >&2; exit 2 ;;
esac
exit 0
MOTD_EOF
    } > "${dest}.new" && mv -f "${dest}.new" "$dest"
}

# Copies this installer to /usr/local/sbin (so --status / --fix-login work from anywhere)
install_self_copy() {
    if [[ -f "$0" ]]; then
        # copy + rename: a copy of the installer that is running right now is never rewritten in place
        if [[ "$0" -ef /usr/local/sbin/pbs-post-install.sh ]] \
            || { cp "$0" /usr/local/sbin/pbs-post-install.sh.new 2>/dev/null \
                 && mv -f /usr/local/sbin/pbs-post-install.sh.new /usr/local/sbin/pbs-post-install.sh; }; then
            chmod 755 /usr/local/sbin/pbs-post-install.sh
            return 0
        fi
    fi
    [[ -x /usr/local/sbin/pbs-post-install.sh ]]
}

motd_conf_val() {   # motd_conf_val KEY -> value from /etc/pbs-motd.conf (empty when absent)
    sed -n "s/^$1=//p" /etc/pbs-motd.conf 2>/dev/null | head -n 1
}

install_motd_files() {
    mkdir -p /var/lib/pbs-motd
    write_motd_script /usr/local/sbin/pbs-motd
    chmod 755 /usr/local/sbin/pbs-motd
    ln -sf /usr/local/sbin/pbs-motd /usr/local/bin/pbs-menu
    ln -sf /usr/local/sbin/pbs-motd /usr/local/bin/pbs-help
    ln -sf /usr/local/sbin/pbs-motd /usr/local/bin/pbs-motd
    local mode="$MOTD_MODE" m up pr chk auto ref
    up=$(motd_conf_val UPDATE_PROMPT); pr=$(motd_conf_val PROMPT_SECS)
    chk=$(motd_conf_val UPDATE_CHECK); auto=$(motd_conf_val AUTO_UPDATE); ref=$(motd_conf_val REFRESH_SECS)
    if [[ ${MOTD_KEEP_CONF:-0} -eq 1 ]]; then
        m=$(motd_conf_val MODE)
        [[ -n "$m" ]] && mode="$m"
    fi
    printf 'MODE=%s\nPROMPT_SECS=%s\nUPDATE_PROMPT=%s\nUPDATE_CHECK=%s\nAUTO_UPDATE=%s\nREFRESH_SECS=%s\n' \
        "$mode" "${pr:-5}" "${up:-1}" "${chk:-1}" "${auto:-0}" "${ref:-3}" > /etc/pbs-motd.conf
    chmod 644 /etc/pbs-motd.conf
    # Refresh the "updates available" count right after apt update / dpkg runs
    cat > /etc/apt/apt.conf.d/99pbs-motd <<'APTHOOK_EOF'
// Written by pbs-post-install: keep the login screen's update count current
DPkg::Post-Invoke { "sh -c '(sleep 3; /usr/local/sbin/pbs-motd --refresh-updates) >/dev/null 2>&1 &'"; };
APT::Update::Post-Invoke-Success { "sh -c '(sleep 3; /usr/local/sbin/pbs-motd --refresh-updates) >/dev/null 2>&1 &'"; };
APTHOOK_EOF
    cat > /etc/profile.d/pbs-motd.sh <<'PROFILE_EOF'
# Login dashboard for Proxmox Backup Server (written by pbs-post-install).
# Remove with:  pbs-post-install.sh --motd-remove     Turn off: MODE=off in /etc/pbs-motd.conf
case "$-" in *i*) ;; *) return 0 2>/dev/null ;; esac
[ -t 0 ] && [ -t 1 ] || return 0
[ "$(id -u)" = "0" ] || return 0
[ -n "${PBS_MOTD_SHOWN:-}" ] && return 0
[ -x /usr/local/sbin/pbs-motd ] || return 0
export PBS_MOTD_SHOWN=1
/usr/local/sbin/pbs-motd --login
PROFILE_EOF
    chmod 644 /etc/profile.d/pbs-motd.sh
    # The static banner would show up twice - keep a copy of it
    if [[ -s /etc/motd ]]; then
        [[ -f /etc/motd.pbs-orig ]] || cp /etc/motd /etc/motd.pbs-orig
        : > /etc/motd
    fi
    # Daily count of pending updates (read by the dashboard; no network needed)
    cat > /etc/cron.d/pbs-motd <<'CRON_EOF'
# Written by pbs-post-install: refresh the "updates available" count for the login screen
17 6 * * * root /usr/local/sbin/pbs-motd --refresh-updates >/dev/null 2>&1
# Once a day: is there a newer version of this installer on GitHub? (Settings: installer check)
@@CHECK@@ 7 * * * root /usr/local/sbin/pbs-motd --check-release >/dev/null 2>&1
CRON_EOF
    sed -i "s/@@CHECK@@/$(( RANDOM % 50 + 5 ))/" /etc/cron.d/pbs-motd
    chmod 644 /etc/cron.d/pbs-motd
    /usr/local/sbin/pbs-motd --refresh-updates >/dev/null 2>&1 || true
}

step_motd() {
    if [[ $DO_MOTD -ne 1 ]]; then
        skip_step $S_MOTD "not requested"
        return 0
    fi
    begin_step $S_MOTD
    install_motd_files
    ok "Login dashboard installed: ${WHITE}/usr/local/sbin/pbs-motd${NC}"
    ok "Commands: ${WHITE}pbs-motd${NC} (dashboard) · ${WHITE}pbs-menu${NC} (menu) · ${WHITE}pbs-help${NC} (key commands)"
    if install_self_copy; then
        SELF_CMD="pbs-post-install.sh --status"
    fi
    finish_step $S_MOTD "$( case "$MOTD_MODE" in prompt) echo 'dashboard + menu prompt' ;; live) echo 'live dashboard' ;; *) echo 'dashboard' ;; esac ) at login"
}

# --motd : install or update only the login screen
run_motd_only() {
    if [[ $EUID -ne 0 ]]; then
        echo "--motd needs root. Run:  sudo $0 --motd" >&2
        return 2
    fi
    touch "$LOG_FILE"; chmod 600 "$LOG_FILE"
    INSTALL_STARTED=1
    if [[ -t 0 && -t 1 ]]; then
        printf '\033[2J\033[H'
        render_banner
        DO_MOTD=1
        setup_motd
    else
        MOTD_KEEP_CONF=1
    fi
    install_motd_files
    install_self_copy || true
    echo
    ok "Login screen installed - it shows at the next login."
    echo "  ${DIM}Preview now: pbs-motd · menu: pbs-menu · help: pbs-help${NC}"
    echo
}

# --motd-update : silent update of the login screen + installer copy, keeps all settings.
# Used by "pbs-motd --update-installer" (the one-key update) and the optional auto-install.
run_motd_update() {
    local n
    if [[ $EUID -ne 0 ]]; then
        echo "--motd-update needs root." >&2
        return 2
    fi
    MOTD_KEEP_CONF=1
    install_motd_files
    install_self_copy
    echo "pbs-post-install v${VERSION}: login screen and installer updated."
    n=$(monitors_outdated_count)
    if [[ "$n" -gt 0 ]]; then
        echo "  Note: ${n} drive monitor(s) have older monitor text than this version. To update only the monitor script:"
        echo "        pbs-post-install.sh --refresh-monitor      (add --dry-run to just look)"
    fi
}

run_motd_remove() {
    if [[ $EUID -ne 0 ]]; then
        echo "--motd-remove needs root. Run:  sudo $0 --motd-remove" >&2
        return 2
    fi
    rm -f /etc/profile.d/pbs-motd.sh /etc/cron.d/pbs-motd /etc/pbs-motd.conf /etc/apt/apt.conf.d/99pbs-motd \
          /usr/local/bin/pbs-menu /usr/local/bin/pbs-help /usr/local/bin/pbs-motd /usr/local/sbin/pbs-motd
    rm -rf /var/lib/pbs-motd
    rm -f /var/log/pbs-motd-update.log /var/lock/pbs-motd-update.lock
    if [[ -f /etc/motd.pbs-orig ]]; then
        mv /etc/motd.pbs-orig /etc/motd
    fi
    echo "  ${GREEN}✔${NC} Login screen removed (the original /etc/motd is back)."
}

step_datastore() {
    local -a args=()
    if [[ $DO_DS -ne 1 ]]; then
        skip_step $S_DS "not requested"
        return 0
    fi
    if [[ $DS_SKIP -eq 1 ]]; then
        skip_step $S_DS "'${DS_NAME}' already exists"
        return 0
    fi
    begin_step $S_DS
    if [[ $DO_ISCSI -eq 1 ]] && ! mountpoint -q "$MOUNT_PATH"; then
        fail_step $S_DS "${MOUNT_PATH} is not mounted - skipped to protect the local disk"
        return 0
    fi
    args=(datastore create "$DS_NAME" "$DS_PATH")
    if [[ $DS_REUSE -eq 1 ]]; then
        if ! reuse_supported; then
            fail_step $S_DS "re-attach in the web UI: Datastore › Add, tick 'reuse existing datastore'"
            return 0
        fi
        args+=(--reuse-datastore true)
    fi
    run_quiet_soft "Creating datastore '${DS_NAME}' (can take a minute)" proxmox-backup-manager "${args[@]}"
    if [[ $RUN_RC -eq 0 ]]; then
        if [[ $DS_REUSE -eq 1 ]]; then
            finish_step $S_DS "re-attached '${DS_NAME}' at ${DS_PATH}"
        else
            finish_step $S_DS "'${DS_NAME}' at ${DS_PATH}"
        fi
    else
        err "Datastore creation failed (exit code ${RUN_RC}). Last log lines:"
        tail -n 8 "$LOG_FILE" | sed 's/^/    /'
        fail_step $S_DS "failed - see ${LOG_FILE}"
    fi
}

step_nag() {
    local js="/usr/share/javascript/proxmox-widget-toolkit/proxmoxlib.js"
    if [[ $DO_NAG -ne 1 ]]; then
        skip_step $S_NAG "not requested"
        return 0
    fi
    begin_step $S_NAG
    # The "NO NAG" method of the community-scripts post-pbs-install script (MIT):
    # an apt hook patches proxmoxlib.js after every package change.
    # Older versions of this installer used a different patch - remove it first
    rm -f /usr/local/bin/pbs-remove-nag.sh /etc/apt/apt.conf.d/99-pbs-no-nag
    if grep -q 'NO-NAG' "$js" 2>/dev/null; then
        run_quiet_soft "Restoring the original web interface file" \
            "${APT_ENV[@]}" apt-get "${APT_OPTS[@]}" --reinstall install proxmox-widget-toolkit
    fi
    cat > /etc/apt/apt.conf.d/no-nag-script <<'NAG_EOF'
DPkg::Post-Invoke { "if [ -s /usr/share/javascript/proxmox-widget-toolkit/proxmoxlib.js ] && ! grep -q -F 'NoMoreNagging' /usr/share/javascript/proxmox-widget-toolkit/proxmoxlib.js; then sed -i '/data\.status/{s/\!//;s/active/NoMoreNagging/}' /usr/share/javascript/proxmox-widget-toolkit/proxmoxlib.js; fi" };
NAG_EOF
    ok "Apt hook installed: ${DIM}/etc/apt/apt.conf.d/no-nag-script (re-applied after every update)${NC}"
    # Reinstalling the package runs the hook right away
    run_quiet_soft "Applying the patch (reinstalling proxmox-widget-toolkit)" \
        "${APT_ENV[@]}" apt-get "${APT_OPTS[@]}" --reinstall install proxmox-widget-toolkit
    if grep -q 'NoMoreNagging' "$js" 2>/dev/null; then
        run_quiet_soft "Restarting the web interface" systemctl restart proxmox-backup-proxy
        note "Subscription popup removed - reload the web UI with Ctrl+Shift+R (Cmd+Shift+R on Mac)"
        finish_step $S_NAG "removed · kept after updates"
    else
        warn "The popup could not be removed - this PBS version's web UI code is different"
        skip_step $S_NAG "not possible on this version"
    fi
}

step_finish() {
    local failed=0 s fp el choice
    finish_step $S_FIN "all done"
    render_screen
    for s in "${STEP_STATUS[@]}"; do
        if [[ "$s" == "failed" ]]; then
            failed=1
        fi
    done
    mono
    el=$(( MONO - INSTALL_START ))
    if [[ $failed -eq 1 ]]; then
        echo "  ${YELLOW}⚠  Finished with problems - see the red step above and ${LOG_FILE}${NC}"
    else
        echo "  ${GREEN}✔  PBS post-install completed successfully in $(( el / 60 ))m $(( el % 60 ))s!${NC}"
    fi
    echo

    if [[ $DO_ISCSI -eq 1 ]]; then
        panel_top "iSCSI"
        kv "Target" "$TARGET_IQN"
        kv "Synology" "$PORTAL_IP"
        kv "Device" "$DEVICE_PATH  (${LUN_SIZE_H}, ${FS_TYPE})"
        kv "Mount path" "$MOUNT_PATH"
        kv "fstab" "${DIM}${FSTAB_ENTRY}${NC}"
        kv "Monitor" "${CHECK_ISCSI_SCRIPT} ${DIM}(log: /var/log/iscsi-monitor.log)${NC}"
        kv "Reconnect wait" "$(( REPLACEMENT_TIMEOUT / 60 )) minutes ${DIM}(open-iscsi default is 2)${NC}"
        if [[ "$DISK_ACTION" != "mounted" ]]; then
            panel_line "${DIM}The empty mount directory is immutable; to remove it later: chattr -i ${MOUNT_PATH}${NC}"
        fi
        panel_bottom
        echo
    fi

    if [[ ${#NOTES[@]} -gt 0 ]]; then
        panel_top "Notes" "$YELLOW"
        for s in "${NOTES[@]}"; do
            panel_line "• ${s}"
        done
        panel_bottom
        echo
    fi

    fp=$(proxmox-backup-manager cert info 2>/dev/null | grep -i 'fingerprint' | head -n 1 | sed 's/^[^:]*:[[:space:]]*//' || true)
    panel_top "Next steps" "$GREEN"
    panel_line "1. Open the PBS web UI: ${WHITE}https://${HOST_IP:-<server-ip>}:8007${NC}"
    if [[ $DO_DS -eq 1 ]]; then
        panel_line "2. In Proxmox VE: Datacenter › Storage › Add › Proxmox Backup Server"
        panel_line "   Server ${WHITE}${HOST_IP:-<server-ip>}${NC} · Datastore ${WHITE}${DS_NAME}${NC}"
        if [[ -n "$fp" ]]; then
            panel_line "   Fingerprint ${DIM}${fp}${NC}"
        fi
        panel_line "3. Check the prune and garbage-collection schedule on the datastore"
    fi
    if [[ $DO_ISCSI -eq 1 ]]; then
        panel_line "Health check any time: ${WHITE}${SELF_CMD:-re-run the installer with --status}${NC}"
    fi
    if [[ $DO_MOTD -eq 1 ]]; then
        panel_line "Login screen: ${WHITE}pbs-motd${NC} shows it now · ${WHITE}pbs-menu${NC} opens the menu · ${WHITE}pbs-help${NC} lists key commands"
    fi
    panel_bottom
    echo "  ${DIM}Install log: ${LOG_FILE}${NC}"

    if [[ -f /var/run/reboot-required ]]; then
        NEED_REBOOT=1
    fi
    if [[ $NEED_REBOOT -eq 1 ]]; then
        menu_select choice 0 \
            "Reboot now (recommended)|Applies the upgraded kernel and packages" \
            "Reboot later|Remember to reboot soon"
        if [[ $choice -eq 0 ]]; then
            echo "  ${CYAN}Rebooting...${NC}"
            reboot
        else
            echo "  ${YELLOW}Reboot skipped - remember to reboot later.${NC}"
        fi
    fi
    echo
}

run_install() {
    if [[ $DRY_RUN -eq 1 ]]; then
        dry_run_plan
        return 0
    fi
    PHASE="install"
    INSTALL_STARTED=1
    mono
    INSTALL_START=$MONO
    prune_other_nodes
    echo "=== Installation started $(date '+%F %T')" >> "$LOG_FILE"

    step_repos
    step_upgrade
    if [[ $DO_ISCSI -eq 1 ]]; then
        step_connect
        step_disk
        step_mount
        step_monitor
    else
        skip_step $S_CONN "iSCSI not selected"
        skip_step $S_DISK "iSCSI not selected"
        skip_step $S_MOUNT "iSCSI not selected"
        skip_step $S_MON "iSCSI not selected"
    fi
    step_datastore
    step_nag
    step_motd
    step_finish
}

# ===========================================================================
# STATUS DASHBOARD  (--status)  - read-only health check, changes nothing
# ===========================================================================
ST_PROBLEMS=0
ST_WARNINGS=0

st_info() { kv "$1" "$2"; }
st_good() { kv "$1" "${GREEN}✔${NC} $2"; }
st_warn() { kv "$1" "${YELLOW}⚠ $2${NC}"; ST_WARNINGS=$(( ST_WARNINGS + 1 )); }
st_bad()  { kv "$1" "${RED}✘ $2${NC}"; ST_PROBLEMS=$(( ST_PROBLEMS + 1 )); }

# jobs_check: did the last run of every PBS job go well? Reads PBS' own task archive, changes nothing.
# Prints  LEVEL|KIND|WHAT|AGE_SECONDS|OFFSITE|STATUS   LEVEL: bad (failed), warn (stopped running) or ok (offsite setups only)
# Only things that still exist count (a removed datastore or job is no longer a problem), and only the newest run of each.
# (The login screen and the installer both have this function: keep the two copies identical.)
jobs_check() {
    local dir="${TASK_DIR:-/var/log/proxmox-backup/tasks}" cfg="${PBS_CFG_DIR:-/etc/proxmox-backup}"
    local off="${OFF_DIR:-/var/lib/pbs-post-install/offsite}" f k n m
    [ -r "$dir/archive" ] || return 0
    {
        for k in datastore sync; do
            sed -n "s/^[a-z][a-z0-9-]*:[[:space:]]*\([^[:space:]]*\).*/cfg $k \1/p" "$cfg/$k.cfg" 2>/dev/null
        done
        for f in "$off"/*.conf; do
            [ -r "$f" ] || continue
            n=$(sed -n "s/^NAME='*\([a-z0-9-]*\)'*\$/\1/p" "$f" | head -n 1)
            m=$(sed -n "s/^MODE='*\([a-z]*\)'*\$/\1/p" "$f" | head -n 1)
            [ -n "$n" ] && echo "off $n ${m:-copy} $(stat -c %Y "$f" 2>/dev/null || echo 0)"
        done
        sed -n 's/^UPID:/run UPID:/p' "$dir/active" 2>/dev/null
        echo "--"
        tail -n 3000 "$dir/archive"
    } | awk -v now="$(date +%s)" '
        function hex(s,   i, v) { v = 0; s = tolower(s); for (i = 1; i <= length(s); i++) v = v * 16 + index("0123456789abcdef", substr(s, i, 1)) - 1; return v }
        function dec(s,   r, i) {   # the worker id in a UPID is escaped: "-" is "/", "\x2d" is "-"
            r = ""
            while (length(s) > 0) {
                if (substr(s, 1, 2) == "\\x") { i = hex(substr(s, 3, 2)); r = r (i > 31 && i < 127 ? sprintf("%c", i) : "?"); s = substr(s, 5) }
                else { r = r (substr(s, 1, 1) == "-" ? "/" : substr(s, 1, 1)); s = substr(s, 2) }
            }
            return r
        }
        function job(kind, id,   i) {   # the configured job this task belongs to ("" = the job does not exist any more)
            for (i = 1; i <= nj[kind]; i++) if (index(":" id ":", ":" jobs[kind, i] ":")) return jobs[kind, i]
            return ""
        }
        function offname(c, store, what,   i) { for (i = 1; i <= no; i++) if (store == on[i] || (c == "copy job" && what == on[i] "-sync")) return on[i]; return "" }
        !body && $0 == "--" { body = 1; next }
        !body && $1 == "cfg" { if ($2 == "datastore") have[$3] = 1; else jobs[$2, ++nj[$2]] = $3; next }
        !body && $1 == "off" { on[++no] = $2; mode[$2] = $3; since[$2] = $4; next }
        !body && $1 == "run" { split($2, a, ":"); if (a[7] == "syncjob") running[job("sync", dec(a[8]))] = 1; next }
        !body { next }
        /^UPID:/ {
            split($1, a, ":"); t = a[7]; id = dec(a[8]); lines++
            if ($2 !~ /^[0-9A-Fa-f]+$/) next
            end = hex($2); if (!first) first = end
            st = $3; for (i = 4; i <= NF; i++) st = st " " $i
            gsub(/[|]/, "/", st); gsub(/[[:cntrl:]]/, " ", st)
            store = id; sub(/:.*/, "", store)
            if (t == "backup")                                   { c = "backup"; what = id; key = c id }
            else if (t == "garbage_collection")                  { c = "garbage collection"; what = store; key = c store }
            else if (t == "verificationjob" || t == "verify")    { c = "verify"; what = store; key = c store }
            else if (t == "prunejob")                            { c = "prune job"; what = store; key = c id }
            else if (t == "syncjob")                             { c = "copy job"; what = job("sync", id); store = ""; key = c what }
            else next
            if (what == "") next
            if (store != "" && !(store in have)) next
            if (!(key in kind)) order[++nk] = key
            kind[key] = c; name[key] = what; at[key] = end; stat[key] = st; ofs[key] = offname(c, store, what)
        }
        END {
            for (i = 1; i <= nk; i++) {
                k = order[i]; age = now - at[k]; if (age < 0) age = 0
                if (stat[k] ~ /^(OK|WARNINGS)/) continue
                if (age > (kind[k] == "backup" ? 7 : 35) * 86400) continue      # an old guest or an old one-off: not news any more
                gsub(/[|]/, "/", name[k])
                printf "bad|%s|%s|%d|%s|%s\n", kind[k], name[k], age, ofs[k], substr(stat[k], 1, 160)
                if (ofs[k] != "") trouble[ofs[k]] = 1
            }
            for (i = 1; i <= no; i++) {
                n = on[i]
                if (!(n in have)) { printf "bad|datastore|%s|0|%s|missing in PBS\n", n, n; continue }
                if (n in trouble) continue
                k = "copy job" n "-sync"
                if (mode[n] == "copy" && !((n "-sync") in running)) {
                    if (k in kind) { if (now - at[k] > 2 * 86400) { printf "warn|copy job|%s|%d|%s|has not run for more than 2 days\n", n "-sync", now - at[k], n; continue } }
                    else if (now - since[n] > 2 * 86400 && (lines < 3000 || now - first > 2 * 86400)) { printf "warn|copy job|%s|%d|%s|has not run for more than 2 days\n", n "-sync", now - since[n], n; continue }
                    else continue
                }
                if (mode[n] != "copy" || (k in kind)) printf "ok|copy|%s|0|%s|OK\n", n, n
            }
        }'
}

status_jobs() {   # part of --status: did the last run of every PBS job go well?
    local lv kind what age_s _off st n=0
    [[ -r "${TASK_DIR:-/var/log/proxmox-backup/tasks}/archive" ]] || return 0
    echo
    panel_top "PBS jobs"
    while IFS='|' read -r lv kind what age_s _off st; do
        case "$lv" in
            bad)  n=$(( n + 1 )); st_bad "Failed" "${kind} ${what}${NC}  ${DIM}$(( age_s / 3600 )) h ago · ${st:0:60}${NC}" ;;
            warn) n=$(( n + 1 )); st_warn "Not running" "${kind} ${what}: ${st}" ;;
        esac
    done < <(jobs_check || true)
    if [[ $n -eq 0 ]]; then st_good "Last runs" "backup, copy, verify, prune and garbage collection are OK"
    else kv "" "${DIM}PBS web UI › Administration › Tasks. Clears when the next run is OK.${NC}"; fi
    panel_bottom
}

# usage_bar PERCENT  ->  coloured bar + percentage (yellow from 85%, red from 95%)
usage_bar() {
    local pct="$1" width=30 filled colour="$GREEN" full empty
    if (( pct > 100 )); then pct=100; fi
    filled=$(( pct * width / 100 ))
    if (( pct >= 95 )); then
        colour="$RED"
    elif (( pct >= 85 )); then
        colour="$YELLOW"
    fi
    full=$(printf '%*s' "$filled" '' | sed 's/ /█/g')
    empty=$(printf '%*s' $(( width - filled )) '' | sed 's/ /░/g')
    printf '%s%s%s%s%s %s%d%%%s' "$colour" "$full" "$NC" "$DIM" "$empty" "$colour" "$pct" "$NC"
}

# Creates, syncs and removes a small file. 0 = ok, 2 = failed, 3 = no answer in 10s
status_write_test() {
    local f="$1/.pbs-status-test" pid i
    ( : > "$f" && sync -d "$f" && rm -f "$f" ) 2>/dev/null &
    pid=$!
    for i in $(seq 1 10); do
        if ! kill -0 "$pid" 2>/dev/null; then
            break
        fi
        sleep 1
    done
    if kill -0 "$pid" 2>/dev/null; then
        return 3
    fi
    if wait "$pid"; then
        return 0
    fi
    return 2
}

# One installation = one monitor script in /usr/local/bin (it holds target, portal, mount path)
status_one() {
    local script="$1" TARGET="" PORTAL="" MOUNT_PATH=""
    local service_name src fstype opts disk disc state sid rt live rt_show
    local size used pct used_h size_h ds rc cutoff events last_line conf mode drop sess_up auth prov

    # shellcheck disable=SC1090
    source <(grep -E '^(TARGET|PORTAL|MOUNT_PATH)=' "$script" || true)
    if [[ -z "$TARGET" || -z "$MOUNT_PATH" ]]; then
        echo
        panel_top "$(basename "$script")" "$YELLOW"
        panel_line "${YELLOW}Could not read the target and mount path from this monitor script.${NC}"
        panel_bottom
        ST_WARNINGS=$(( ST_WARNINGS + 1 ))
        return 0
    fi
    TARGET_IQN="$TARGET"
    PORTAL_IP="$PORTAL"
    service_name=$(basename "$MOUNT_PATH")
    KNOWN_NODES+=("${TARGET}|$(norm_portal "$PORTAL")")

    echo
    panel_top "iSCSI · ${MOUNT_PATH}"
    st_info "Target" "${TARGET##*:} ${DIM}(${PORTAL})${NC}"

    # --- session ---
    sess_up=0
    if session_active; then
        sess_up=1
        state=$(timeout 20 iscsiadm -m session -P 3 2>/dev/null | awk -v t="$TARGET" '
            /^[[:space:]]*Target:/ { in_t = ($2 == t) }
            in_t && /iSCSI Session State:/ { print $NF; exit }
        ' || true)
        if [[ -z "$state" || "$state" == "LOGGED_IN" ]]; then
            st_good "Session" "connected"
        else
            st_bad "Session" "${state} - the connection is down or recovering"
        fi
    else
        if [[ -f "/run/iscsi-monitor-${service_name}.state.authfail" ]]; then
            st_bad "Session" "not connected - the Synology REJECTED the login (CHAP)"
        else
            st_bad "Session" "not connected"
        fi
    fi

    # --- stored login ---
    auth=$(node_auth_state "$PORTAL" "$TARGET")
    case "$auth" in
        chap)
            st_good "Stored login" "CHAP, user $(node_field "$PORTAL" "$TARGET" node.session.auth.username)"
            ;;
        none)
            if [[ $sess_up -eq 1 ]]; then
                st_info "Stored login" "${DIM}no authentication${NC}"
            else
                st_warn "Stored login" "no CHAP login stored - if the target uses CHAP, run: $(self_name) --fix-login"
            fi
            ;;
        *)
            if [[ $sess_up -eq 1 ]]; then
                st_warn "Stored login" "CHAP login missing/incomplete - the NEXT reconnect will fail. Run: $(self_name) --fix-login"
            else
                st_bad "Stored login" "CHAP login missing/incomplete - the monitor cannot reconnect. Run: $(self_name) --fix-login"
            fi
            ;;
    esac

    # --- reconnect patience ---
    rt=$(iscsiadm -m node -T "$TARGET" -p "$PORTAL" 2>/dev/null \
        | awk -F' = ' '$1 == "node.session.timeo.replacement_timeout" { print $2 }' || true)
    sid=$(iscsiadm -m session 2>/dev/null | awk -v t="$TARGET" '$4 == t { gsub(/\[|\]/, "", $2); print $2; exit }' || true)
    live=""
    if [[ -n "$sid" ]]; then
        live=$(cat "/sys/class/iscsi_session/session${sid}/recovery_tmo" 2>/dev/null || true)
    fi
    rt_show="${live:-$rt}"
    if [[ "$rt_show" =~ ^[0-9]+$ ]] && (( rt_show >= 300 )); then
        st_good "Reconnect wait" "$(( rt_show / 60 )) minutes before I/O errors"
    elif [[ "$rt_show" =~ ^[0-9]+$ ]]; then
        st_warn "Reconnect wait" "only ${rt_show}s - a Synology restart can break the filesystem. Re-run the installer to raise it"
    else
        st_warn "Reconnect wait" "unknown"
    fi

    # --- mount ---
    src=$(findmnt -rn -M "$MOUNT_PATH" -o SOURCE 2>/dev/null || true)
    if [[ -z "$src" ]]; then
        st_bad "Mount" "not mounted"
    else
        fstype=$(findmnt -rn -M "$MOUNT_PATH" -o FSTYPE 2>/dev/null || true)
        opts=$(findmnt -rn -M "$MOUNT_PATH" -o OPTIONS 2>/dev/null || true)
        if [[ ",${opts}," == *,ro,* ]]; then
            st_bad "Mount" "READ-ONLY (${fstype}) - the filesystem hit an I/O error"
        else
            st_good "Mount" "${src} · ${fstype} · read-write"
        fi

        # --- space ---
        read -r size used _ < <(timeout 15 df -B1 --output=size,used,avail "$MOUNT_PATH" 2>/dev/null | tail -n 1) || true
        if [[ "${size:-}" =~ ^[0-9]+$ && "$size" -gt 0 ]]; then
            pct=$(( used * 100 / size ))
            used_h=$(numfmt --to=iec --suffix=B "$used" 2>/dev/null || echo "$used")
            size_h=$(numfmt --to=iec --suffix=B "$size" 2>/dev/null || echo "$size")
            kv "Space" "$(usage_bar "$pct")  ${DIM}${used_h} of ${size_h}${NC}"
            if (( pct >= 95 )); then
                ST_PROBLEMS=$(( ST_PROBLEMS + 1 ))
                kv "" "${RED}✘ almost full - backups will fail${NC}"
            elif (( pct >= 85 )); then
                ST_WARNINGS=$(( ST_WARNINGS + 1 ))
                kv "" "${YELLOW}⚠ getting full - check prune and garbage collection${NC}"
            fi
        else
            st_warn "Space" "df did not answer in time"
        fi

        # --- write test ---
        if [[ ",${opts}," != *,ro,* ]]; then
            rc=0
            status_write_test "$MOUNT_PATH" || rc=$?
            case "$rc" in
                0) st_good "Write test" "a test file was written and removed" ;;
                3) st_bad "Write test" "no answer within 10 s - the storage is not responding" ;;
                *) st_bad "Write test" "failed" ;;
            esac
        fi

        # --- TRIM ---
        disk=$(lsblk -no PKNAME "$src" 2>/dev/null | head -n 1 || true)
        if [[ -z "$disk" ]]; then
            disk=$(basename "$src")
        fi
        prov=$(lun_provisioning "$disk")
        disc=$(cat "/sys/block/${disk}/queue/discard_max_bytes" 2>/dev/null || echo 0)
        case "$prov" in
            thin)
                st_info "LUN type" "thin ${DIM}· space reclamation is on${NC}"
                if systemctl is-active --quiet fstrim.timer 2>/dev/null; then
                    st_good "TRIM" "weekly - deleted backups give space back to the Synology"
                else
                    st_warn "TRIM" "the LUN supports it, but fstrim.timer is not running"
                fi
                ;;
            thin-off)
                st_info "LUN type" "thin"
                st_warn "TRIM" "space reclamation is OFF on the Synology - deleted backups will not free space (DSM › SAN Manager › LUN › Edit)"
                ;;
            thick)
                st_info "LUN type" "thick ${DIM}· space is reserved on the NAS${NC}"
                st_info "TRIM" "${DIM}not needed on a thick LUN${NC}"
                ;;
            *)
                if [[ "$disc" =~ ^[0-9]+$ ]] && (( disc > 0 )); then
                    if systemctl is-active --quiet fstrim.timer 2>/dev/null; then
                        st_good "TRIM" "weekly ${DIM}(LUN type not reported - space only comes back on a thin LUN)${NC}"
                    else
                        st_warn "TRIM" "the LUN supports it, but fstrim.timer is not running"
                    fi
                else
                    st_info "TRIM" "${DIM}not supported by this LUN${NC}"
                fi
                ;;
        esac
    fi

    # --- datastore ---
    ds=$(awk -v p="$MOUNT_PATH" '
        /^datastore:/ { name = $2 }
        $1 == "path" && ($2 == p || index($2, p "/") == 1) { print name }
    ' "$DS_CFG" 2>/dev/null | paste -sd, - || true)
    if [[ -n "$ds" ]]; then
        if systemctl is-active --quiet proxmox-backup-proxy 2>/dev/null; then
            st_good "Datastore" "${ds} ${DIM}(PBS is running)${NC}"
        else
            st_bad "Datastore" "${ds} - but the PBS service (proxmox-backup-proxy) is not running"
        fi
    else
        st_info "Datastore" "${DIM}none on this LUN yet${NC}"
    fi

    # --- boot order ---
    drop="/etc/systemd/system/proxmox-backup-proxy.service.d/10-iscsi-${service_name}.conf"
    if [[ -f "$drop" ]]; then
        st_good "Boot order" "PBS starts after the mount"
    else
        st_warn "Boot order" "not configured - re-run the installer (v1.6+) to add it"
    fi

    # --- monitor ---
    if [[ -x "$script" ]] && crontab -l 2>/dev/null | grep -qF "$script"; then
        st_good "Monitor" "runs every minute"
    else
        st_bad "Monitor" "the cron job is missing"
    fi
    cutoff=$(date -d '24 hours ago' '+%F %T')
    events=0
    last_line=""
    if [[ -r /var/log/iscsi-monitor.log ]]; then
        events=$(awk -v c="$cutoff" 'substr($0, 1, 19) >= c' /var/log/iscsi-monitor.log \
            | grep -cE 'Failed|failed|Repairing|read-only|no answer|state is|REJECTED' || true)
        last_line=$(tail -n 1 /var/log/iscsi-monitor.log 2>/dev/null || true)
    fi
    if [[ "${events:-0}" -gt 0 ]]; then
        st_warn "Last 24 hours" "${events} problem event(s) in the monitor log"
    else
        st_good "Last 24 hours" "no problems logged"
    fi
    if [[ -n "$last_line" ]]; then
        kv "Last log line" "${DIM}$(trunc "$last_line" $(( $(term_cols) - 22 )))${NC}"
    fi

    # --- alerts ---
    conf="/etc/pbs-iscsi-monitor-${service_name}.conf"
    mode=$(sed -n "s/^NOTIFY_MODE=//p" "$conf" 2>/dev/null | head -n 1 || true)
    case "$mode" in
        url)  st_good "Alerts" "push message / webhook" ;;
        mail) st_good "Alerts" "email" ;;
        *)    st_info "Alerts" "${DIM}off - the monitor only writes to its log${NC}" ;;
    esac
    panel_bottom
}

# "pbs-post-install.sh" if the installed copy exists, otherwise how this script was started
self_name() {
    if [[ -x /usr/local/sbin/pbs-post-install.sh ]]; then
        echo "pbs-post-install.sh"
    else
        echo "$0"
    fi
}

# Panel with iSCSI records that no installation uses
status_stale_records() {
    local -a stale=()
    local rec portal iqn startup auth
    mapfile -t stale < <(find_stale_records)
    if [[ ${#stale[@]} -eq 0 ]]; then
        return 0
    fi
    echo
    panel_top "Other iSCSI records" "$YELLOW"
    for rec in "${stale[@]}"; do
        IFS='|' read -r portal iqn startup auth <<< "$rec"
        if [[ "$startup" == "automatic" && "$auth" != "chap" ]]; then
            st_warn "${iqn##*:}" "${portal} logs in at boot WITHOUT a valid CHAP login (failed logins in the Synology log)"
        else
            st_info "${iqn##*:}" "${DIM}${portal} · boot login: ${startup:-?} · CHAP: ${auth} · unused${NC}"
        fi
    done
    panel_blank
    panel_line "${DIM}Remove one:  iscsiadm -m node -T <target> -p <portal> -o delete${NC}"
    panel_bottom
}

run_status() {
    local -a scripts=()
    local s pbs_ver host_ip
    if [[ $EUID -ne 0 ]]; then
        echo "--status needs root (it talks to iscsiadm). Run:  sudo $0 --status" >&2
        return 2
    fi
    if [[ ! -t 1 ]]; then
        # Plain text when piped or run from cron
        RED=""; GREEN=""; YELLOW=""; BLUE=""; MAGENTA=""; CYAN=""; WHITE=""; DIM=""; BOLD=""; NC=""
    fi
    pbs_ver=$(proxmox-backup-manager versions 2>/dev/null | head -n 1 | awk '{print $2}' || true)
    host_ip=$(hostname -I 2>/dev/null | awk '{print $1}' || true)

    echo
    echo "  ${WHITE}PBS Post-Install${NC}  ${DIM}v${VERSION} · health check · $(date '+%F %H:%M')${NC}"
    echo "${CYAN}${RULE}${NC}"
    echo
    panel_top "This server"
    kv "Hostname" "$(hostname -f 2>/dev/null || hostname)  ${DIM}${host_ip}${NC}"
    kv "PBS" "${pbs_ver:-${YELLOW}not detected${NC}}"
    panel_bottom

    shopt -s nullglob
    scripts=(/usr/local/bin/check-iscsi-session-*.sh)
    shopt -u nullglob
    if [[ ${#scripts[@]} -eq 0 ]]; then
        echo
        panel_top "No installation found" "$YELLOW"
        panel_line "No iSCSI monitor script exists on this server."
        panel_line "Run the installer without options to set it up."
        panel_bottom
        return 2
    fi
    KNOWN_NODES=()
    for s in "${scripts[@]}"; do
        status_one "$s"
    done
    status_stale_records
    status_jobs

    echo
    if [[ $ST_PROBLEMS -gt 0 ]]; then
        echo "  ${RED}✘ ${ST_PROBLEMS} problem(s) found${NC}"
        echo "  ${DIM}Monitor log: /var/log/iscsi-monitor.log${NC}"
        echo
        return 1
    elif [[ $ST_WARNINGS -gt 0 ]]; then
        echo "  ${YELLOW}⚠ Working, but ${ST_WARNINGS} warning(s) - see above${NC}"
        echo
        return 0
    fi
    echo "  ${GREEN}✔ Everything looks healthy${NC}"
    echo
    return 0
}

# --fix-login: type the CHAP username/password again for an installed target.
# Use it when the Synology log shows "failed to login ... CHAP required but absent".
run_fix_login() {
    local -a scripts=() items=()
    local s choice=0 TARGET="" PORTAL="" MOUNT_PATH=""
    if [[ $EUID -ne 0 ]]; then
        echo "--fix-login needs root. Run:  sudo $0 --fix-login" >&2
        return 2
    fi
    if [[ ! -t 0 || ! -t 1 ]]; then
        echo "--fix-login is interactive - run it directly in a terminal." >&2
        return 2
    fi
    INSTALL_STARTED=1      # nothing to undo if this is cancelled
    touch "$LOG_FILE"
    chmod 600 "$LOG_FILE"
    INITIATOR_IQN=$(awk -F= '/^InitiatorName=/ {print $2}' /etc/iscsi/initiatorname.iscsi 2>/dev/null || true)

    shopt -s nullglob
    scripts=(/usr/local/bin/check-iscsi-session-*.sh)
    shopt -u nullglob
    if [[ ${#scripts[@]} -eq 0 ]]; then
        echo "No iSCSI installation found on this server (no monitor script in /usr/local/bin)." >&2
        return 2
    fi
    if [[ ${#scripts[@]} -gt 1 ]]; then
        for s in "${scripts[@]}"; do
            TARGET=""; PORTAL=""; MOUNT_PATH=""
            # shellcheck disable=SC1090
            source <(grep -E '^(TARGET|PORTAL|MOUNT_PATH)=' "$s" || true)
            items+=("${MOUNT_PATH}|${TARGET}")
        done
        TARGET=""; PORTAL=""; MOUNT_PATH=""
        echo
        echo "  ${WHITE}Which installation should be fixed?${NC}"
        menu_select choice 0 "${items[@]}"
    fi
    # shellcheck disable=SC1090
    source <(grep -E '^(TARGET|PORTAL|MOUNT_PATH)=' "${scripts[choice]}" || true)
    if [[ -z "$TARGET" || -z "$PORTAL" ]]; then
        echo "Could not read the target and portal from ${scripts[choice]}." >&2
        return 2
    fi
    TARGET_IQN="$TARGET"
    PORTAL_IP="$PORTAL"

    printf '\033[2J\033[H'
    render_banner
    echo
    panel_top "Fix the iSCSI login"
    kv "Target" "${TARGET}"
    kv "Synology" "${PORTAL}"
    kv "This server" "${INITIATOR_IQN:-unknown}"
    panel_blank
    panel_line "Type the CHAP username and password as set on the Synology:"
    panel_line "${DIM}SAN Manager › iSCSI › Target › Edit › Authentication (password: 12-16 characters)${NC}"
    panel_bottom

    ensure_iscsi_service
    create_node_record
    while true; do
        CHAP_MODE=1
        CHAP_KEEP=0
        echo
        ask_required CHAP_USER "CHAP username"
        ask_secret CHAP_PASS "CHAP password"
        apply_auth
        node_update node.startup automatic
        node_update node.session.timeo.replacement_timeout "$REPLACEMENT_TIMEOUT"
        ok "The CHAP login is saved"
        log_msg "fix-login: CHAP login re-entered for ${TARGET}"

        if session_active; then
            ok "The connection is already up - the new login is used at the next reconnect"
            rm -f /run/iscsi-monitor-*.state.authfail
            return 0
        fi
        echo
        run_quiet_soft "Logging in to ${TARGET_IQN##*:}" \
            timeout 30 iscsiadm -m node -T "$TARGET_IQN" -p "$PORTAL_IP" --login
        LOGIN_RC=$RUN_RC
        if [[ $LOGIN_RC -eq 0 || $LOGIN_RC -eq 15 ]]; then
            ok "Connected - the CHAP login works"
            rm -f /run/iscsi-monitor-*.state.authfail
            if [[ -n "$MOUNT_PATH" ]] && ! findmnt -rn -M "$MOUNT_PATH" >/dev/null 2>&1; then
                sleep 3
                run_quiet_soft "Mounting ${MOUNT_PATH}" timeout 60 mount "$MOUNT_PATH"
                if [[ $RUN_RC -ne 0 ]]; then
                    warn "Could not mount ${MOUNT_PATH} yet - the monitor retries every minute."
                fi
            fi
            echo
            echo "  ${DIM}Check everything with: $(self_name) --status${NC}"
            return 0
        fi
        show_login_error
        menu_select choice 0 "Enter the login again" "Quit|The login stays as typed; nothing else was changed"
        if [[ $choice -ne 0 ]]; then
            return 1
        fi
    done
}

# ===========================================================================
# DRIVE MANAGEMENT  (--add-drive / --remove-drive)
# ===========================================================================
# --add-drive: the normal setup, shortened to the drive: no repository, upgrade, popup or
# login-screen questions. Suggests a free mount path and datastore name for the next drive.
prepare_add_drive() {
    local n=2 cand
    DO_REPO=0; DO_UPGRADE=0; DO_NAG=0; DO_MOTD=0; DO_ISCSI=1; DO_DS=1
    # the plain /mnt/synology and 'synology-backup' first, when they are free (for example after a drive was removed)
    cand="/mnt/synology"
    if [[ ! -e "/usr/local/bin/check-iscsi-session-synology.sh" && ! -e "$cand" ]] \
        && ! awk -v p="$cand" '!/^[[:space:]]*#/ && $2 == p { f = 1 } END { exit !f }' /etc/fstab \
        && ! ds_exists "synology-backup"; then
        MOUNT_PATH="$cand"
        DS_NAME="synology-backup"
        return 0
    fi
    while true; do
        cand="/mnt/synology${n}"
        if [[ ! -e "/usr/local/bin/check-iscsi-session-synology${n}.sh" && ! -e "$cand" ]] \
            && ! awk -v p="$cand" '!/^[[:space:]]*#/ && $2 == p { f = 1 } END { exit !f }' /etc/fstab; then
            break
        fi
        n=$(( n + 1 ))
    done
    MOUNT_PATH="$cand"
    DS_NAME="synology-backup-${n}"
}

# Datastores whose path is the mount point or a folder below it
datastores_on() {
    awk -v p="$1" '
        /^datastore:/ { name = $2 }
        $1 == "path" && ($2 == p || index($2, p "/") == 1) { print name }
    ' "$DS_CFG" 2>/dev/null || true
}

# Number of PBS tasks that are running right now and mention "$1" (a datastore). "?" = cannot tell.
running_tasks_for() {
    local out
    if ! out=$(timeout 20 proxmox-backup-manager task list --output-format json 2>/dev/null); then
        echo "?"
        return 0
    fi
    grep -oF "$1" <<< "$out" | wc -l || true
}

# --remove-drive: takes one drive away again, step by step, in the safe order.
# It NEVER erases data on the LUN and never touches anything on the Synology.
run_remove_drive() {
    local -a scripts=() items=()
    local f s TARGET PORTAL MOUNT_PATH name script choice ds_list ds busy shared=0 tmp
    local pbs_stopped=0 confirm users failed=0

    if [[ $EUID -ne 0 ]]; then
        echo "--remove-drive needs root. Run:  sudo $0 --remove-drive" >&2
        return 2
    fi
    if [[ ! -t 0 || ! -t 1 ]]; then
        echo "--remove-drive is interactive - run it in a terminal." >&2
        return 2
    fi
    touch "$LOG_FILE"; chmod 600 "$LOG_FILE"
    INSTALL_STARTED=1
    echo "=== remove-drive v${VERSION} started $(date '+%F %T')" >> "$LOG_FILE"

    for f in /usr/local/bin/check-iscsi-session-*.sh; do
        if [[ -f "$f" ]]; then scripts+=("$f"); fi
    done
    printf '\033[2J\033[H'
    CURRENT_TASK="Remove a drive"
    render_banner
    echo
    if [[ ${#scripts[@]} -eq 0 ]]; then
        info "No drive set up by this installer was found - nothing to remove."
        return 0
    fi

    # ---- which drive?
    for s in "${scripts[@]}"; do
        TARGET=""; PORTAL=""; MOUNT_PATH=""
        # shellcheck disable=SC1090
        source <(grep -E '^(TARGET|PORTAL|MOUNT_PATH)=' "$s")
        ds_list=$(datastores_on "$MOUNT_PATH" | paste -sd, - || true)
        items+=("${TARGET##*:} · ${ds_list:-no datastore} · ${MOUNT_PATH}|Removed from this server only - the LUN and its data on the Synology stay")
    done
    items+=("Cancel|Nothing is changed")
    echo "  ${WHITE}Which drive do you want to remove?${NC}  ${DIM}(target · datastore · mount path)${NC}"
    menu_select choice 0 "${items[@]}"
    if [[ $choice -ge ${#scripts[@]} ]]; then
        echo "  ${YELLOW}Cancelled - nothing was changed.${NC}"
        return 0
    fi
    script="${scripts[choice]}"
    TARGET=""; PORTAL=""; MOUNT_PATH=""
    # shellcheck disable=SC1090
    source <(grep -E '^(TARGET|PORTAL|MOUNT_PATH)=' "$script")
    if [[ -z "$TARGET" || -z "$PORTAL" || -z "$MOUNT_PATH" ]]; then
        err "Could not read the drive details from ${script} - nothing was changed."
        return 1
    fi
    name=$(basename "$MOUNT_PATH")
    ds_list=$(datastores_on "$MOUNT_PATH" | paste -sd' ' - || true)
    for f in "${scripts[@]}"; do
        if [[ "$f" != "$script" ]] && grep -qF "TARGET=$(printf '%q' "$TARGET")" "$f"; then
            shared=1
        fi
    done

    # ---- is it safe right now?
    for ds in $ds_list; do
        busy=$(running_tasks_for "$ds")
        if [[ "$busy" == "?" ]]; then
            warn "Could not ask PBS whether a backup is running on '${ds}'. Check the web UI (Administration › Tasks) before you continue."
        elif [[ "$busy" -gt 0 ]]; then
            err "A task is running on datastore '${ds}' (backup, verify, garbage collection or sync). Wait for it to finish, then run this again. Nothing was changed."
            return 1
        fi
    done

    # ---- the plan
    echo
    panel_top "Remove drive · ${name}" "$YELLOW"
    kv "Mount path" "$MOUNT_PATH"
    kv "Target" "$TARGET"
    kv "Synology" "$PORTAL"
    kv "PBS datastore" "${ds_list:-${DIM}none on this drive${NC}}"
    panel_blank
    panel_line "${WHITE}This will:${NC}"
    if [[ -n "$ds_list" ]]; then
        panel_line "  1. remove the datastore from PBS ${DIM}(the backup files stay on the LUN)${NC}"
    else
        panel_line "  1. ${DIM}(no PBS datastore on this drive)${NC}"
    fi
    panel_line "  2. stop the monitor and its cron job"
    panel_line "  3. unmount ${MOUNT_PATH} and remove its /etc/fstab line ${DIM}(a copy is kept)${NC}"
    panel_line "  4. remove the boot-order file for PBS"
    if [[ $shared -eq 1 ]]; then
        panel_line "  5. ${YELLOW}keep the iSCSI login${NC} ${DIM}- another drive uses the same target${NC}"
    else
        panel_line "  5. log out of the target and delete its saved settings on this server"
    fi
    panel_blank
    panel_line "${WHITE}It will NOT:${NC} erase anything on the LUN, or change anything on the Synology."
    panel_blank
    panel_line "${DIM}Afterwards you remove the storage entry in Proxmox VE and, if you want the${NC}"
    panel_line "${DIM}space back, the LUN on the Synology. You get a reminder at the end.${NC}"
    panel_bottom
    echo
    if [[ $DRY_RUN -eq 1 ]]; then
        echo "  ${CYAN}Dry run finished. Nothing was changed.${NC}  Run  ${WHITE}$0 --remove-drive${NC}  to do it for real."
        echo
        return 0
    fi
    echo "  ${RED}⚠  Backups on this datastore will no longer be reachable from PBS.${NC}"
    ask_input confirm "Type the drive name (${name}) to continue, or press Enter to cancel"
    if [[ "$confirm" != "$name" ]]; then
        echo "  ${YELLOW}Cancelled - nothing was changed.${NC}"
        return 0
    fi
    echo

    # ---- 1. PBS datastore (the files stay: no --destroy-data)
    for ds in $ds_list; do
        run_quiet_soft "Removing datastore '${ds}' from PBS" proxmox-backup-manager datastore remove "$ds"
        if [[ $RUN_RC -ne 0 ]]; then
            err "PBS could not remove '${ds}' (exit code ${RUN_RC}). Nothing else was changed. Log: ${LOG_FILE}"
            return 1
        fi
        ok "Datastore '${ds}' removed from PBS ${DIM}(files kept on the LUN)${NC}"
    done

    # ---- 2. monitor: cron first, so it cannot "repair" the drive we are taking away
    tmp=$(mktemp)
    cron_without_monitor "$name" > "$tmp"
    crontab_set "$tmp"
    rm -f "$tmp"
    flock -w 30 "/run/lock/iscsi-monitor-${name}.lock" true 2>/dev/null || true
    ok "Monitor stopped (cron job removed)"

    # ---- 3. unmount
    if mountpoint -q "$MOUNT_PATH"; then
        sync
        if ! umount "$MOUNT_PATH" >> "$LOG_FILE" 2>&1; then
            warn "${MOUNT_PATH} is busy - something still uses it:"
            users=$(fuser -vm "$MOUNT_PATH" 2>&1 | head -n 8 || true)
            if [[ -n "$users" ]]; then
                while IFS= read -r f; do echo "    ${DIM}${f}${NC}"; done <<< "$users"
            fi
            menu_select choice 0 \
                "Stop PBS for a moment and try again|PBS is started again afterwards" \
                "Leave the drive mounted|Stop here - you can run Remove again later"
            if [[ $choice -eq 0 ]]; then
                systemctl stop proxmox-backup-proxy proxmox-backup >> "$LOG_FILE" 2>&1 || true
                pbs_stopped=1
                sleep 2
                umount "$MOUNT_PATH" >> "$LOG_FILE" 2>&1 || true
            fi
        fi
        if mountpoint -q "$MOUNT_PATH"; then
            if [[ $pbs_stopped -eq 1 ]]; then
                systemctl start proxmox-backup proxmox-backup-proxy >> "$LOG_FILE" 2>&1 || true
            fi
            tmp=$(mktemp)
            { cron_without_monitor "$name"; echo "*/1 * * * * ${script} # iSCSI monitor for ${name}"; } > "$tmp"
            crontab_set "$tmp"
            rm -f "$tmp"
            echo
            err "${MOUNT_PATH} is still mounted. Stopped here:"
            echo "    ${DIM}• the datastore is removed from PBS${NC}"
            echo "    ${DIM}• the mount, fstab line and iSCSI login are untouched, and the monitor runs again${NC}"
            echo "    ${DIM}Close whatever uses the drive, then run Remove again (Drives › Remove a drive).${NC}"
            return 1
        fi
    fi
    ok "Unmounted ${MOUNT_PATH}"

    # ---- fstab (a copy is kept)
    if awk -v p="$MOUNT_PATH" '!/^[[:space:]]*#/ && $2 == p { f = 1 } END { exit !f }' /etc/fstab; then
        cp /etc/fstab "/etc/fstab.backup.$(date +%Y%m%d-%H%M%S)"
        tmp=$(mktemp)
        awk -v p="$MOUNT_PATH" '/^[[:space:]]*#/ || $2 != p' /etc/fstab > "$tmp"
        cat "$tmp" > /etc/fstab
        rm -f "$tmp"
        ok "Removed the /etc/fstab line ${DIM}(copy: /etc/fstab.backup.*)${NC}"
    fi

    # ---- the empty mount directory (made immutable by the installer)
    if [[ -d "$MOUNT_PATH" ]]; then
        chattr -i "$MOUNT_PATH" 2>/dev/null || true
        if [[ -z "$(ls -A "$MOUNT_PATH" 2>/dev/null)" ]]; then
            rmdir "$MOUNT_PATH" 2>/dev/null && ok "Removed the empty directory ${MOUNT_PATH}"
        else
            warn "${MOUNT_PATH} is not empty (files on the local disk) - left in place"
        fi
    fi

    # ---- boot order, monitor files
    for f in proxmox-backup proxmox-backup-proxy; do
        rm -f "/etc/systemd/system/${f}.service.d/10-iscsi-${name}.conf"
        rmdir "/etc/systemd/system/${f}.service.d" 2>/dev/null || true
    done
    systemctl daemon-reload
    rm -f "$script" "$script".bak-* "/etc/pbs-iscsi-monitor-${name}.conf" "/run/lock/iscsi-monitor-${name}.lock" \
          "/run/iscsi-monitor-${name}.state" "/run/iscsi-monitor-${name}.state."*
    ok "Monitor files and boot-order file removed"

    # ---- iSCSI login: only when no other drive uses the same target
    if [[ $shared -eq 1 ]]; then
        info "The iSCSI login is kept - another drive uses the same target."
    else
        run_quiet_soft "Logging out of the target" timeout 60 iscsiadm -m node -T "$TARGET" -p "$PORTAL" --logout
        if [[ $RUN_RC -ne 0 && $RUN_RC -ne 21 ]]; then
            warn "Logout did not finish cleanly (exit code ${RUN_RC}) - see ${LOG_FILE}"
            failed=1
        fi
        if iscsiadm -m node -T "$TARGET" -p "$PORTAL" -o delete >> "$LOG_FILE" 2>&1; then
            ok "iSCSI settings for the target deleted on this server"
        else
            warn "Could not delete the saved iSCSI settings - remove them with: iscsiadm -m node -T ${TARGET} -p ${PORTAL} -o delete"
            failed=1
        fi
    fi

    if [[ $pbs_stopped -eq 1 ]]; then
        systemctl start proxmox-backup proxmox-backup-proxy >> "$LOG_FILE" 2>&1 || true
        ok "PBS started again"
    fi
    echo "OK    drive ${name} removed" >> "$LOG_FILE"

    echo
    if [[ $failed -eq 0 ]]; then
        echo "  ${GREEN}✔  Drive '${name}' is removed from this server.${NC}"
    else
        echo "  ${YELLOW}⚠  Drive '${name}' is removed, with the notes above.${NC}"
    fi
    echo
    panel_top "Still to do by hand" "$GREEN"
    panel_line "${WHITE}Proxmox VE${NC}   Datacenter › Storage: remove the storage entry that pointed to"
    panel_line "              ${ds_list:-this datastore}, and check your backup jobs."
    panel_line "${WHITE}Synology${NC}     Only if you want the space back: SAN Manager › LUN › delete the LUN"
    panel_line "              (this deletes the backups on it for good), then the target if it is unused."
    panel_line "${DIM}Until you delete the LUN on the Synology, the backups are still on it.${NC}"
    panel_bottom
    echo
}

# ---- dry run of the installer: the plan, built from your answers --------------------------
P() { DRY_N=$(( DRY_N + 1 )); printf '  %s[dry-run]%s %2d. would %s\n' "$CYAN" "$NC" "$DRY_N" "$*"; }

dry_run_plan() {
    render_setup 7
    echo "  ${CYAN}━━━ DRY RUN: what the installer would do, in this order. Nothing is changed. ━━━${NC}"
    echo
    dry_plan_steps
    if [[ $DRY_N -eq 0 ]]; then
        echo "  Nothing would be done with these answers."
    fi
    echo
    echo "  ${DIM}This plan follows your answers. The real run checks every step as it goes and stops if something is wrong.${NC}"
    if [[ $DRY_OFFLINE -eq 1 ]]; then
        echo "  ${DIM}Offline dry run: the Synology was not contacted and the LUN is what you described. The real run tests the connection and looks at the LUN first.${NC}"
    else
        echo "  ${DIM}The connection test above logged in to the Synology briefly and logged out again; anything created for it is removed when this ends.${NC}"
    fi
    echo "  ${CYAN}Dry run finished. Nothing was changed.${NC}  Run  ${WHITE}$0${NC}  to do it for real."
    echo
}

# The numbered steps of the plan, built from the answers (also used by the web guide)
dry_plan_steps() {
    local name trim_txt="" ds_txt
    DRY_N=0
    name=$(basename "${MOUNT_PATH:-drive}")
    if [[ $DRY_OFFLINE -eq 1 ]]; then
        P "install open-iscsi, parted and xfsprogs, load the iSCSI kernel modules and start the iSCSI service (this happens first, before the questions of the real run)"
    fi
    if [[ $DO_REPO -eq 1 ]]; then
        P "switch to the no-subscription repository (enterprise repository off, writes /etc/apt/sources.list.d/pbs-no-subscription.sources)"
    fi
    if [[ $DO_UPGRADE -eq 1 ]]; then
        P "run apt full-upgrade (can take a few minutes; a reboot may be advised afterwards)"
    fi
    if [[ $DO_ISCSI -eq 1 ]]; then
        if ! command -v crontab >/dev/null 2>&1; then
            P "install cron (this server has none, and the monitor runs from cron)"
        fi
        P "set only this target to log in automatically at boot and wait up to $(( REPLACEMENT_TIMEOUT / 60 )) min for the NAS to come back"
        if [[ $CHAP_MODE -eq 1 ]]; then
            if [[ ${CHAP_KEEP:-0} -eq 1 ]]; then
                P "keep the CHAP login already stored for ${TARGET_IQN##*:}"
            else
                P "save the CHAP login for ${TARGET_IQN##*:} (user ${CHAP_USER}) in the root-only iSCSI node record; the password is never logged"
            fi
        fi
        P "log in to ${TARGET_IQN##*:} at ${PORTAL_IP}"
        case "$DISK_ACTION" in
            new)     P "create a GPT partition table and one partition on the new LUN, then format it as ${FS_TYPE}" ;;
            format)  P "${RED}ERASE the LUN${NC}: remove old signatures, create a new GPT partition, format it as ${FS_TYPE}" ;;
            keep)    P "keep the existing ${FS_TYPE:-filesystem} on the LUN - ${GREEN}no data is touched${NC}" ;;
            mounted) P "leave the disk alone (it is already mounted)" ;;
        esac
        P "save a copy of /etc/fstab and add one line for ${MOUNT_PATH} (by UUID, _netdev,nofail)"
        P "lock the empty folder ${MOUNT_PATH} (chattr +i) so nothing can write to the local disk if the mount is missing, then mount it"
        if [[ $LUN_DISCARD -eq 1 ]]; then trim_txt=" and a weekly TRIM"; fi
        P "install the monitor /usr/local/bin/check-iscsi-session-${name}.sh with a cron job every minute (health check, test write, auto-repair${trim_txt})"
        P "make PBS start after the mount (systemd drop-ins 10-iscsi-${name}.conf) and add a logrotate rule for the monitor log"
        case "$NOTIFY_MODE" in
            url)  P "send a test alert to your push/webhook address" ;;
            mail) P "send a test alert to ${NOTIFY_MAIL}" ;;
        esac
    fi
    if [[ $DO_DS -eq 1 ]]; then
        if [[ $DS_SKIP -eq 1 ]]; then
            ds_txt="leave datastore '${DS_NAME}' as it is (it already exists)"
        elif [[ $DS_REUSE -eq 1 ]]; then
            ds_txt="re-attach datastore '${DS_NAME}' at ${DS_PATH} (your existing backups are kept)"
        else
            ds_txt="create datastore '${DS_NAME}' at ${DS_PATH}"
        fi
        P "$ds_txt"
    fi
    if [[ $DO_NAG -eq 1 ]]; then
        P "remove the subscription popup (apt hook /etc/apt/apt.conf.d/no-nag-script, patches the web interface file, restarts the web interface)"
    fi
    if [[ $DO_MOTD -eq 1 ]]; then
        P "install the login dashboard and menu (pbs-motd, pbs-menu, pbs-help, /etc/profile.d/pbs-motd.sh, mode: ${MOTD_MODE}) and a copy of this installer in /usr/local/sbin"
    fi
}

# ===========================================================================
# UNINSTALL  (--uninstall, optionally with --dry-run)
# ===========================================================================
# Takes everything this installer added off the server. All or nothing.
# It NEVER erases backups: datastores are only removed from PBS's list (no --destroy-data)
# and nothing is changed on the Synology. --dry-run prints each step and changes nothing.
U_RC=0

# U "what it does" command args...  - the one place where uninstall changes anything.
# In dry-run it only says what it would do. Sets U_RC (never stops the script on failure).
U() {
    local desc="$1"
    shift
    U_RC=0
    if [[ $DRY_RUN -eq 1 ]]; then
        echo "  ${CYAN}[dry-run]${NC} would: ${desc}"
        return 0
    fi
    "$@" >> "$LOG_FILE" 2>&1 || U_RC=$?
    if [[ $U_RC -eq 0 ]]; then
        ok "$desc"
    else
        warn "${desc} - did not work (exit code ${U_RC}), see ${LOG_FILE}"
    fi
    return 0
}

u_cron_drop() {   # u_cron_drop NAME - remove the monitor's cron line
    local tmp
    tmp=$(mktemp)
    cron_without_monitor "$1" > "$tmp"
    crontab_set "$tmp"
    rm -f "$tmp"
}

u_cron_back() {   # u_cron_back NAME SCRIPT - put the monitor's cron line back
    local tmp
    tmp=$(mktemp)
    { cron_without_monitor "$1"; echo "*/1 * * * * ${2} # iSCSI monitor for ${1}"; } > "$tmp"
    crontab_set "$tmp"
    rm -f "$tmp"
}

u_fstab_drop() {  # u_fstab_drop MOUNT_PATH - remove its /etc/fstab line (a copy is kept)
    local tmp
    cp /etc/fstab "/etc/fstab.backup.$(date +%Y%m%d-%H%M%S)"
    tmp=$(mktemp)
    awk -v p="$1" '/^[[:space:]]*#/ || $2 != p' /etc/fstab > "$tmp"
    cat "$tmp" > /etc/fstab
    rm -f "$tmp"
}

u_mountdir_drop() {  # u_mountdir_drop MOUNT_PATH - the installer made it immutable; remove it when empty
    chattr -i "$1" 2>/dev/null || true
    if [[ -z "$(ls -A "$1" 2>/dev/null)" ]]; then
        rmdir "$1"
    else
        echo "$1 is not empty (files on the local disk) - left in place"
        return 1
    fi
}

u_monitor_files_drop() {  # u_monitor_files_drop NAME SCRIPT
    local f
    for f in proxmox-backup proxmox-backup-proxy; do
        rm -f "/etc/systemd/system/${f}.service.d/10-iscsi-${1}.conf"
        rmdir "/etc/systemd/system/${f}.service.d" 2>/dev/null || true
    done
    rm -f "$2" "$2".bak-* "/etc/pbs-iscsi-monitor-${1}.conf" "/run/lock/iscsi-monitor-${1}.lock" \
          "/run/iscsi-monitor-${1}.state" "/run/iscsi-monitor-${1}.state."*
}

u_iscsi_drop() {  # u_iscsi_drop TARGET PORTAL
    local rc=0
    timeout 60 iscsiadm -m node -T "$1" -p "$2" --logout || rc=$?
    if [[ $rc -ne 0 && $rc -ne 21 ]]; then
        echo "logout returned exit code ${rc}"
    fi
    iscsiadm -m node -T "$1" -p "$2" -o delete
}

u_login_screen_drop() {
    rm -f "$OFF_CRON" "${OFF_DIR}/alerts.settings" "${OFF_DIR}/alerts.state"     # the offsite alerts need the installer copy
    rm -f /etc/profile.d/pbs-motd.sh /etc/cron.d/pbs-motd /etc/pbs-motd.conf /etc/apt/apt.conf.d/99pbs-motd \
          /usr/local/bin/pbs-menu /usr/local/bin/pbs-help /usr/local/bin/pbs-motd /usr/local/sbin/pbs-motd
    rm -rf /var/lib/pbs-motd
    rm -f /var/log/pbs-motd-update.log /var/lock/pbs-motd-update.lock
    if [[ -f /etc/motd.pbs-orig ]]; then
        mv /etc/motd.pbs-orig /etc/motd
    fi
}

u_popup_back() {  # take the popup hook away and restore the original web interface file
    local js="/usr/share/javascript/proxmox-widget-toolkit/proxmoxlib.js"
    rm -f /etc/apt/apt.conf.d/no-nag-script /etc/apt/apt.conf.d/99-pbs-no-nag /usr/local/bin/pbs-remove-nag.sh
    if grep -qE 'NoMoreNagging|NO-NAG' "$js" 2>/dev/null; then
        "${APT_ENV[@]}" apt-get "${APT_OPTS[@]}" --reinstall install proxmox-widget-toolkit
        systemctl restart proxmox-backup-proxy
    fi
}

run_uninstall() {
    local -a scripts=() names=() mounts=() targets=() portals=() all_ds=()
    local f s TARGET PORTAL MOUNT_PATH name ds_list ds busy n i confirm users tmp
    local has_login=0 has_popup=0 has_installer=0 pbs_stopped=0 failed=0 stuck=0 BLINK="" tp seen=" "

    if [[ $EUID -ne 0 ]]; then
        echo "--uninstall needs root. Run:  sudo $0 --uninstall" >&2
        return 2
    fi
    if [[ ! -t 0 || ! -t 1 ]]; then
        echo "--uninstall is interactive - run it in a terminal." >&2
        return 2
    fi
    touch "$LOG_FILE"; chmod 600 "$LOG_FILE"
    INSTALL_STARTED=1
    echo "=== uninstall v${VERSION} started $(date '+%F %T') dry_run=${DRY_RUN}" >> "$LOG_FILE"

    # ---- what is there?
    for f in /usr/local/bin/check-iscsi-session-*.sh; do
        if [[ -f "$f" ]]; then scripts+=("$f"); fi
    done
    for f in "${scripts[@]}"; do
        TARGET=""; PORTAL=""; MOUNT_PATH=""
        # shellcheck disable=SC1090
        source <(grep -E '^(TARGET|PORTAL|MOUNT_PATH)=' "$f")
        if [[ -z "$TARGET" || -z "$PORTAL" || -z "$MOUNT_PATH" ]]; then
            warn "Could not read the drive details from ${f} - that drive is skipped."
            continue
        fi
        names+=("$(basename "$MOUNT_PATH")"); mounts+=("$MOUNT_PATH"); targets+=("$TARGET"); portals+=("$PORTAL")
    done
    [[ -e /usr/local/sbin/pbs-motd || -e /etc/profile.d/pbs-motd.sh ]] && has_login=1
    [[ -e /etc/apt/apt.conf.d/no-nag-script || -e /etc/apt/apt.conf.d/99-pbs-no-nag ]] && has_popup=1
    [[ -e /usr/local/sbin/pbs-post-install.sh ]] && has_installer=1

    printf '\033[2J\033[H'
    if [[ ${#names[@]} -eq 0 && $has_login -eq 0 && $has_popup -eq 0 ]]; then
        CURRENT_TASK="Uninstall"
        render_banner
        echo
        info "Nothing set up by this installer was found - nothing to uninstall."
        return 0
    fi
    if [[ -t 1 ]]; then BLINK=$'\033[5;1m'; fi

    # ---- the red warning
    echo
    echo "  ${RED}${BLINK}█████  ⚠  W A R N I N G  ⚠  █████${NC}"
    echo "  ${RED}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    if [[ $DRY_RUN -eq 1 ]]; then
        echo "  ${CYAN}DRY RUN: nothing will be changed. This only shows what an uninstall would do.${NC}"
    else
        echo "  ${RED}${BLINK}THIS REMOVES EVERYTHING THE INSTALLER SET UP ON THIS SERVER${NC}"
    fi
    echo "  ${RED}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo
    echo "  ${WHITE}Your backups are NOT erased.${NC} They stay on the Synology LUN, and the LUN, the"
    echo "  target and everything else on the Synology are not touched. The datastores are only"
    echo "  taken off this Proxmox Backup Server's list, so PBS can no longer reach the backups"
    echo "  until you set the drive up again."
    echo

    # ---- step by step
    panel_top "What the uninstaller will do, in this order" "$RED"
    n=1
    for i in "${!names[@]}"; do
        ds_list=$(datastores_on "${mounts[i]}" | paste -sd' ' - || true)
        panel_line "${WHITE}Drive ${names[i]}${NC}  ${DIM}${mounts[i]} · ${targets[i]##*:}${NC}"
        panel_line "  ${n}. remove the PBS datastore: ${ds_list:-${DIM}none${NC}} ${DIM}(backup files stay on the LUN)${NC}"
        panel_line "  $(( n + 1 )). stop its monitor (cron job) and unmount ${mounts[i]}"
        panel_line "  $(( n + 2 )). remove its /etc/fstab line ${DIM}(a copy is kept)${NC}, the empty mount folder and the boot-order file"
        panel_line "  $(( n + 3 )). log out of the Synology target and delete its saved login on this server"
        n=$(( n + 4 ))
    done
    if [[ $has_popup -eq 1 ]]; then
        panel_line "${WHITE}Subscription popup${NC}"
        panel_line "  ${n}. remove the popup hook and restore the original web interface file"
        n=$(( n + 1 ))
    fi
    if [[ $has_login -eq 1 ]]; then
        panel_line "${WHITE}Login screen${NC}"
        panel_line "  ${n}. remove the dashboard and menu (pbs-motd, pbs-menu) and put the original /etc/motd back"
        n=$(( n + 1 ))
    fi
    if [[ $has_installer -eq 1 ]]; then
        panel_line "${WHITE}Installer${NC}"
        panel_line "  ${n}. remove the installer copy /usr/local/sbin/pbs-post-install.sh ${DIM}(the log file stays)${NC}"
    fi
    panel_blank
    panel_line "${WHITE}It will NOT:${NC} erase backups, change anything on the Synology, or remove the packages"
    panel_line "(open-iscsi) and the PBS repository setting - other things on this server may use them."
    panel_bottom
    echo

    # ---- safe right now?
    for i in "${!names[@]}"; do
        for ds in $(datastores_on "${mounts[i]}"); do
            all_ds+=("$ds")
            busy=$(running_tasks_for "$ds")
            if [[ "$busy" == "?" ]]; then
                warn "Could not ask PBS whether a backup is running on '${ds}'. Check the web UI (Administration › Tasks) first."
            elif [[ "$busy" -gt 0 ]]; then
                err "A task is running on datastore '${ds}' (backup, verify, garbage collection or sync). Wait for it to finish, then run this again. Nothing was changed."
                return 1
            fi
        done
    done

    if [[ $DRY_RUN -eq 0 ]]; then
        echo "  ${RED}${BLINK}⚠  After this, PBS cannot reach the backups on the Synology.${NC}"
        ask_input confirm "Type UNINSTALL (capitals) to continue, or press Enter to cancel"
        if [[ "$confirm" != "UNINSTALL" ]]; then
            echo "  ${YELLOW}Cancelled - nothing was changed.${NC}"
            return 0
        fi
    fi
    echo

    # ---- the drives
    for i in "${!names[@]}"; do
        name="${names[i]}"; MOUNT_PATH="${mounts[i]}"; TARGET="${targets[i]}"; PORTAL="${portals[i]}"
        f="/usr/local/bin/check-iscsi-session-${name}.sh"
        echo "  ${WHITE}Drive ${name}${NC}"
        stuck=0
        for ds in $(datastores_on "$MOUNT_PATH"); do
            U "remove datastore '${ds}' from PBS (files stay on the LUN)" proxmox-backup-manager datastore remove "$ds"
            if [[ $U_RC -ne 0 ]]; then
                err "PBS could not remove '${ds}'. Stopped here - nothing else was changed for this drive. Log: ${LOG_FILE}"
                stuck=1; failed=1
            fi
        done
        if [[ $stuck -eq 1 ]]; then continue; fi
        U "stop the monitor for ${name} (remove its cron job)" u_cron_drop "$name"
        if [[ $DRY_RUN -eq 0 ]]; then
            flock -w 30 "/run/lock/iscsi-monitor-${name}.lock" true 2>/dev/null || true
        fi
        if [[ $DRY_RUN -eq 1 ]]; then
            U "unmount ${MOUNT_PATH}" true
        elif mountpoint -q "$MOUNT_PATH"; then
            sync
            if ! umount "$MOUNT_PATH" >> "$LOG_FILE" 2>&1; then
                warn "${MOUNT_PATH} is busy - something still uses it:"
                users=$(fuser -vm "$MOUNT_PATH" 2>&1 | head -n 8 || true)
                if [[ -n "$users" ]]; then
                    while IFS= read -r tmp; do echo "    ${DIM}${tmp}${NC}"; done <<< "$users"
                fi
                info "Stopping PBS for a moment and trying again (it is started again at the end)."
                systemctl stop proxmox-backup-proxy proxmox-backup >> "$LOG_FILE" 2>&1 || true
                pbs_stopped=1
                sleep 2
                umount "$MOUNT_PATH" >> "$LOG_FILE" 2>&1 || true
            fi
            if mountpoint -q "$MOUNT_PATH"; then
                u_cron_back "$name" "$f"
                err "${MOUNT_PATH} is still mounted. This drive's mount, fstab line and iSCSI login are left as they are and its monitor runs again."
                failed=1
                continue
            fi
            ok "unmounted ${MOUNT_PATH}"
        else
            ok "${MOUNT_PATH} was not mounted"
        fi
        if awk -v p="$MOUNT_PATH" '!/^[[:space:]]*#/ && $2 == p { f = 1 } END { exit !f }' /etc/fstab; then
            U "remove the /etc/fstab line for ${MOUNT_PATH} (copy: /etc/fstab.backup.*)" u_fstab_drop "$MOUNT_PATH"
        fi
        if [[ -d "$MOUNT_PATH" ]]; then
            U "remove the empty mount folder ${MOUNT_PATH}" u_mountdir_drop "$MOUNT_PATH"
        fi
        U "remove the monitor files and the PBS boot-order file for ${name}" u_monitor_files_drop "$name" "$f"
        tp="${TARGET}|${PORTAL}"
        if [[ "$seen" != *" ${tp} "* ]]; then
            seen+="${tp} "
            U "log out of ${TARGET##*:} and delete its saved login on this server" u_iscsi_drop "$TARGET" "$PORTAL"
            if [[ $U_RC -ne 0 ]]; then failed=1; fi
        fi
        echo
    done
    if [[ $DRY_RUN -eq 0 && ${#names[@]} -gt 0 ]]; then
        systemctl daemon-reload >> "$LOG_FILE" 2>&1 || true
    fi

    # ---- popup, login screen, installer
    if [[ $has_popup -eq 1 ]]; then
        echo "  ${WHITE}Subscription popup${NC}"
        U "remove the popup hook and restore the original web interface file" u_popup_back
        if [[ $U_RC -ne 0 ]]; then failed=1; fi
        echo
    fi
    if [[ $has_login -eq 1 ]]; then
        echo "  ${WHITE}Login screen${NC}"
        U "remove the dashboard and menu and put the original /etc/motd back" u_login_screen_drop
        echo
    fi
    if [[ $pbs_stopped -eq 1 ]]; then
        systemctl start proxmox-backup proxmox-backup-proxy >> "$LOG_FILE" 2>&1 || true
        ok "PBS started again"
    fi
    if [[ $has_installer -eq 1 ]]; then
        echo "  ${WHITE}Installer${NC}"
        U "remove the installer copy /usr/local/sbin/pbs-post-install.sh" rm -f /usr/local/sbin/pbs-post-install.sh
        echo
    fi
    echo "OK    uninstall finished dry_run=${DRY_RUN} failed=${failed}" >> "$LOG_FILE"

    # ---- result
    if [[ $DRY_RUN -eq 1 ]]; then
        echo "  ${CYAN}Dry run finished. Nothing was changed.${NC}  Run  ${WHITE}$0 --uninstall${NC}  to do it for real."
        echo
        return 0
    fi
    if [[ $failed -eq 0 ]]; then
        echo "  ${GREEN}✔  Everything the installer set up is removed from this server.${NC}"
    else
        echo "  ${YELLOW}⚠  Uninstall finished, with the notes above. Run it again after you have fixed them.${NC}"
    fi
    echo
    panel_top "Still to do by hand" "$GREEN"
    panel_line "${WHITE}Proxmox VE${NC}   Datacenter › Storage: remove the storage entry that pointed to"
    panel_line "              ${all_ds[*]:-this datastore}, and check your backup jobs."
    panel_line "${WHITE}Synology${NC}     Nothing was changed there. Your backups are still on the LUN."
    panel_line "              Only if you want the space back: SAN Manager › LUN › delete the LUN"
    panel_line "              (this deletes the backups on it for good), then the target if it is unused."
    panel_line "${DIM}To use the drive again later: run the installer again and choose to keep your data.${NC}"
    panel_bottom
    echo
}

# ===========================================================================
# REFRESH MONITOR  (--refresh-monitor)
# Rewrites ONLY the monitor script of drives that are already set up, so they get the monitor
# text of this version. The datastore, mount, fstab line, cron line and iSCSI login are not touched.
# ===========================================================================

# refresh_field FILE KEY: prints the value of a TARGET= / PORTAL= / MOUNT_PATH= line of a monitor
# script. The installer wrote these lines with printf %q; anything that is not a plain value is
# refused, and nothing from the file is ever executed.
refresh_field() {
    local line val re='^[-A-Za-z0-9._:/@+,=\\]+$'
    line=$(grep -m1 -E "^$2=" "$1" 2>/dev/null) || return 1
    val=${line#*=}
    [[ "$val" =~ $re ]] || return 1
    printf '%s' "${val//\\/}"
}

# The installer version that wrote a monitor script (from its second line), or "older"
refresh_script_version() {
    local v
    v=$(sed -n '2,3p' "$1" 2>/dev/null | grep -o 'pbs-post-install v[0-9][0-9.]*' | head -n 1 | sed 's/^pbs-post-install v//' || true)
    echo "${v:-older}"
}

# How many monitor scripts differ from the text this version would write (the version number in
# the second line does not count). Scripts that cannot be read safely are not counted.
monitors_outdated_count() {
    local f n=0 T P M tmp
    tmp=$(mktemp)
    for f in /usr/local/bin/check-iscsi-session-*.sh; do
        [[ -f "$f" ]] || continue
        T=$(refresh_field "$f" TARGET) || continue
        P=$(refresh_field "$f" PORTAL) || continue
        M=$(refresh_field "$f" MOUNT_PATH) || continue
        TARGET_IQN="$T"; PORTAL_IP="$P"; MOUNT_PATH="$M"
        write_monitor_script "$tmp"
        if ! cmp -s <(sed '2d' "$f") <(sed '2d' "$tmp"); then n=$(( n + 1 )); fi
    done
    rm -f "$tmp"
    echo "$n"
}

run_refresh_monitor() {
    local -a scripts=() todo_f=() todo_t=() todo_p=() todo_m=()
    local f name conf oldv T P M new bak rc i tmp before newlog line
    local n_same=0 n_skip=0 n_fail=0 n_done=0 stamp

    if [[ $EUID -ne 0 ]]; then
        echo "--refresh-monitor needs root. Run:  sudo $0 --refresh-monitor" >&2
        return 2
    fi
    if [[ $DRY_RUN -eq 0 && ${PANEL_YES:-0} -ne 1 && ( ! -t 0 || ! -t 1 ) ]]; then
        echo "--refresh-monitor asks a question - run it in a terminal (or add --dry-run to only look)." >&2
        return 2
    fi
    touch "$LOG_FILE"; chmod 600 "$LOG_FILE"
    INSTALL_STARTED=1
    echo "=== refresh-monitor v${VERSION} started $(date '+%F %T')" >> "$LOG_FILE"

    for f in /usr/local/bin/check-iscsi-session-*.sh; do
        if [[ -f "$f" ]]; then scripts+=("$f"); fi
    done
    if [[ -t 1 ]]; then printf '\033[2J\033[H'; fi
    CURRENT_TASK="Update the drive monitors"
    if [[ ${PANEL_YES:-0} -ne 1 ]]; then render_banner; fi
    echo
    if [[ ${#scripts[@]} -eq 0 ]]; then
        info "No drive set up by this installer was found - nothing to update."
        return 0
    fi
    echo "  ${WHITE}Drive monitors${NC}  ${DIM}(this installer is v${VERSION})${NC}"
    echo

    tmp=$(mktemp)
    for f in "${scripts[@]}"; do
        name=$(basename "$f" .sh); name=${name#check-iscsi-session-}
        conf="/etc/pbs-iscsi-monitor-${name}.conf"
        oldv=$(refresh_script_version "$f")
        T=$(refresh_field "$f" TARGET) || T=""
        P=$(refresh_field "$f" PORTAL) || P=""
        M=$(refresh_field "$f" MOUNT_PATH) || M=""
        if [[ ! "$T" =~ ^(iqn\.[0-9]{4}-[0-9]{2}\.[^[:space:]]+|eui\.[0-9A-Fa-f]+|naa\.[0-9A-Fa-f]+)$ || -z "$P" || "$M" != /* || "$(basename "$M")" != "$name" ]]; then
            echo "  ${YELLOW}⚠${NC} ${name}  ${DIM}v${oldv}${NC}  skipped - the target, portal or mount path in the script could not be read safely"
            n_skip=$(( n_skip + 1 ))
            continue
        fi
        if [[ ! -f "$conf" ]] && grep -E '^NOTIFY_(URL|MAIL)=' "$f" | grep -qvE '=""$'; then
            echo "  ${YELLOW}⚠${NC} ${name}  ${DIM}v${oldv}${NC}  skipped - its alert settings are stored inside the old script; set the drive up again to keep them"
            n_skip=$(( n_skip + 1 ))
            continue
        fi
        TARGET_IQN="$T"; PORTAL_IP="$P"; MOUNT_PATH="$M"
        write_monitor_script "$tmp"
        if cmp -s <(sed '2d' "$f") <(sed '2d' "$tmp"); then
            echo "  ${GREEN}✔${NC} ${name}  ${DIM}v${oldv}${NC}  already has the current text"
            n_same=$(( n_same + 1 ))
            continue
        fi
        echo "  ${CYAN}➜${NC} ${name}  ${DIM}v${oldv} → v${VERSION}${NC}  will be updated  ${DIM}(${T##*:} · ${M})${NC}"
        todo_f+=("$f"); todo_t+=("$T"); todo_p+=("$P"); todo_m+=("$M")
    done
    rm -f "$tmp"
    echo

    if [[ ${#todo_f[@]} -eq 0 ]]; then
        if [[ $n_skip -gt 0 ]]; then
            warn "Nothing was changed. ${n_skip} drive(s) were skipped - see above."
            return 1
        fi
        ok "All drive monitors are up to date. Nothing was changed."
        return 0
    fi

    if [[ $DRY_RUN -eq 1 ]]; then
        DRY_N=0
        for f in "${todo_f[@]}"; do
            P "keep a copy of ${f} as ${f}.bak-<date>, write the new monitor next to it, check it with bash -n, then swap it in"
            P "run the monitor once and show its result"
        done
        echo "  ${DIM}Not changed: datastore, mount, fstab, cron line, iSCSI login, the Synology.${NC}"
        echo
        echo "  ${CYAN}Dry run finished. Nothing was changed.${NC}  Run  ${WHITE}$0 --refresh-monitor${NC}  to do it for real."
        return 0
    fi

    echo "  ${DIM}Only the monitor script is replaced (the old one is kept as a .bak-<date> copy next to it).${NC}"
    echo "  ${DIM}The datastore, mount, fstab line, cron line, iSCSI login and the Synology are not touched.${NC}"
    echo
    if [[ ${PANEL_YES:-0} -ne 1 ]] && ! ask_yn "Update ${#todo_f[@]} monitor script(s) now?"; then
        echo "  ${YELLOW}Cancelled - nothing was changed.${NC}"
        return 0
    fi
    echo

    stamp=$(date +%Y%m%d-%H%M%S)
    for i in "${!todo_f[@]}"; do
        f="${todo_f[i]}"
        TARGET_IQN="${todo_t[i]}"; PORTAL_IP="${todo_p[i]}"; MOUNT_PATH="${todo_m[i]}"
        name=$(basename "$MOUNT_PATH")
        new="${f}.new.$$"
        bak="${f}.bak-${stamp}"
        write_monitor_script "$new"
        chmod 755 "$new"
        if ! bash -n "$new" || ! grep -q 'session_logged_in' "$new"; then
            rm -f "$new"
            err "${name}: the new monitor script did not pass the syntax check - the old one was left in place"
            n_fail=$(( n_fail + 1 ))
            continue
        fi
        if ! cp -p "$f" "$bak"; then
            rm -f "$new"
            err "${name}: could not keep a copy of the old script - nothing was changed for this drive"
            n_fail=$(( n_fail + 1 ))
            continue
        fi
        mv -f "$new" "$f"
        ok "${name}: monitor updated to v${VERSION}  ${DIM}(old copy: ${bak})${NC}"
        # The monitor's exit code is not a health signal (it is a cron job); its log is. So run it
        # once and show what it wrote. A healthy drive writes nothing.
        before=0
        if [[ -f /var/log/iscsi-monitor.log ]]; then before=$(wc -l < /var/log/iscsi-monitor.log); fi
        rc=0
        timeout 90 "$f" || rc=$?
        if [[ $rc -ne 0 ]]; then
            warn "${name}: the test run did not finish normally (exit code ${rc}) - check: $(self_name) --status"
        fi
        newlog=""
        if [[ -f /var/log/iscsi-monitor.log ]]; then newlog=$(tail -n +"$((before + 1))" /var/log/iscsi-monitor.log | tail -n 5); fi
        if [[ -z "$newlog" ]]; then
            ok "${name}: test run finished - the monitor wrote nothing to its log (a healthy drive logs nothing)"
        else
            warn "${name}: test run finished - the monitor logged this (the drive is not healthy right now):"
            while IFS= read -r line; do echo "      ${DIM}${line}${NC}"; done <<< "$newlog"
        fi
        n_done=$(( n_done + 1 ))
    done
    echo
    echo "  ${WHITE}Updated ${n_done}${NC} · already current ${n_same} · skipped ${n_skip} · failed ${n_fail}"
    echo "  ${DIM}To go back: copy the .bak-<date> file over the script (cron picks it up on the next minute).${NC}"
    if [[ $n_fail -gt 0 ]]; then return 1; fi
    return 0
}

# ===========================================================================
# WEB GUIDE  (--web)  - a browser guide in front of the same engine
# ===========================================================================
# --web starts a small TEMPORARY web page on this server (Python 3, standard library only) and
# prints a link with a one-time secret. The page asks the same questions as the terminal. Every
# check and the plan come from THIS script (--web-api below), so there is one set of rules.
# The guide asks the questions and shows the plan (nothing changes), then runs the installation in
# 4 parts. A part keeps running on the server even if the page or this terminal is closed.

# The Python server (written out from here, never saved to disk)
web_guide_py() {
    cat <<'WEB_GUIDE_PY_EOF'
# PBS Post-Install web guide - temporary page served by the installer (standard library only).
# Started by:  pbs-post-install.sh --web      Every check and the plan come from the script itself
# (pbs-post-install.sh --web-api ...), so the terminal and the browser use the same rules.
import hmac
import html
import json
import os
import re
import secrets
import socket
import ssl
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SCRIPT, IP, VERSION, PORT0 = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
CERT, KEY = "/etc/proxmox-backup/proxy.pem", "/etc/proxmox-backup/proxy.key"
IDLE_SECONDS = 30 * 60        # the guide closes itself after 30 minutes without use
MAX_SECONDS = 3 * 60 * 60     # ... and after 3 hours at the latest
MAX_BODY = 16 * 1024
TOKEN = secrets.token_urlsafe(24)
START = time.time()
STATE = {"last": time.time(), "bad": 0, "secure": False, "changed": ""}
ENGINE_LOCK = threading.Lock()

BOOL = r"^[01]$"
PRINT = r"^[\x21-\x7e]*$"
LINE = r"^[\x20-\x7e]*$"
SPEC = {
    "do_repo": BOOL, "do_upgrade": BOOL, "do_iscsi": BOOL, "do_ds": BOOL, "do_nag": BOOL,
    "do_motd": BOOL, "ds_path_confirm": BOOL, "ds_skip": BOOL,
    "chap_mode": r"^[012]$",
    "portal": r"^[A-Za-z0-9._:\[\]-]{0,255}$",
    "iqn": PRINT, "chap_user": PRINT, "ds_name": PRINT, "notify_url": PRINT, "notify_mail": PRINT,
    "mount_path": LINE, "ds_path": LINE,
    "disk_action": r"^(new|keep|format|mounted)$", "fs": r"^(ext2|ext3|ext4|xfs)$",
    "lun_prov": r"^(thin|thick|thin-off|unknown)$",
    "notify_mode": r"^(none|url|mail)$", "motd_mode": r"^(prompt|dashboard|live)$",
    # what the guide found out about the LUN (display and plan only - the real run looks again)
    "lun_known": BOOL, "lun_empty": BOOL, "probe_pbs": BOOL, "lun_discard": BOOL,
    "lun_size_h": r"^[A-Za-z0-9.,]{0,16}$", "lun_num": r"^[0-9]{0,6}$", "lun_count": r"^[0-9]{1,3}$",
    "probe_files": r"^[0-9]{1,5}$", "probe_groups": r"^[0-9]{1,6}$", "probe_sub": LINE, "mounted_at": LINE,
    "lun_bytes": r"^[0-9]{0,16}$", "erase": r"^[A-Za-z]{0,8}$", "lun_wwn": r"^[0-9A-Za-z._:-]{0,80}$", "lun_serial": r"^[0-9A-Za-z._:-]{0,80}$",
}
SECRETS = {"chap_pass": r"^[\x21-\x7e]{0,128}$"}   # only accepted by the connection test, never logged or kept
FIELDS = {"portal", "iqn", "chap_user", "mount_path", "ds_name", "ds_path", "notify_url", "notify_mail"}


class EngineError(Exception):
    pass


def clean_answers(raw, allow_secret=False):
    """Only known keys, only plain values - anything else is refused."""
    if not isinstance(raw, dict):
        raise ValueError("answers must be an object")
    out = {}
    for k, v in raw.items():
        spec = SPEC.get(k) or (SECRETS.get(k) if allow_secret else None)
        if spec is None:
            raise ValueError("unknown answer: %s" % k)
        v = str(v)
        if len(v) > 600 or not re.match(spec, v):
            raise ValueError("not an allowed value for %s" % k)
        out[k] = v
    return out


def engine(action, answers=None, field=None):
    env = dict(os.environ)
    env["LC_ALL"] = "C.UTF-8"
    for k, v in (answers or {}).items():
        env["WA_" + k.upper()] = v
    if field:
        env["WA_FIELD"] = field
    with ENGINE_LOCK:
        try:
            r = subprocess.run(["/bin/bash", SCRIPT, "--web-api", action], env=env,
                               capture_output=True, text=True, timeout=120, stdin=subprocess.DEVNULL)
        except subprocess.TimeoutExpired:
            raise EngineError("The installer took too long to answer.")
    if r.returncode != 0:
        raise EngineError("The installer could not answer (%s)." % (r.stderr.strip().splitlines() or ["error"])[-1][:200])
    return r.stdout


def parse_tsv(text):
    rows = []
    for line in text.splitlines():
        if line:
            rows.append(line.split("\t"))
    return rows


def api_info():
    d = {}
    for r in parse_tsv(engine("info")):
        if len(r) >= 2:
            d[r[0]] = r[1]
    d["python"] = "%d.%d.%d" % sys.version_info[:3]
    d["secure"] = STATE["secure"]
    return d


def api_check(answers, field):
    if field not in FIELDS:
        raise ValueError("unknown field")
    d = {"ok": False, "error": "", "hint": "", "warn": "", "norm": ""}
    for r in parse_tsv(engine("check", answers, field)):
        if len(r) >= 2:
            if r[0] == "ok":
                d["ok"] = r[1] == "1"
            elif r[0] in d:
                d[r[0]] = r[1]
    return d


def api_plan(answers):
    d = {"ok": False, "errors": [], "warns": [], "rows": [], "steps": []}
    for r in parse_tsv(engine("plan", answers)):
        k = r[0]
        if k == "ok" and len(r) > 1:
            d["ok"] = r[1] == "1"
        elif k == "err" and len(r) > 2:
            d["errors"].append({"field": r[1], "error": r[2], "hint": r[3] if len(r) > 3 else ""})
        elif k == "warn" and len(r) > 2:
            d["warns"].append({"field": r[1], "warn": r[2]})
        elif k == "row" and len(r) > 2:
            d["rows"].append([r[1], r[2]])
        elif k == "step" and len(r) > 2:
            d["steps"].append(r[2])
    return d


def kv_fields(parts):
    d = {}
    for f in parts:
        if "=" in f:
            k, v = f.split("=", 1)
            d[k] = v.replace("\x1e", "\n")
    return d


def api_discover(answers):
    d = {"ok": False, "tools_missing": False, "targets": [], "fail": None}
    for r in parse_tsv(engine("discover", answers)):
        if r[0] == "tools":
            d["tools_missing"] = True
        elif r[0] == "fail" and len(r) > 2:
            d["fail"] = {"kind": r[1], "title": r[2], "detail": r[3] if len(r) > 3 else ""}
        elif r[0] == "target":
            d["targets"].append(kv_fields(r[1:]))
        elif r[0] == "ok":
            d["ok"] = True
    return d


def api_probe(answers):
    d = {"ok": False, "tools_missing": False, "fail": None, "info": "", "luns": [], "sel": None}
    for r in parse_tsv(engine("probe", answers)):
        if r[0] == "tools":
            d["tools_missing"] = True
        elif r[0] == "fail" and len(r) > 2:
            d["fail"] = {"kind": r[1], "title": r[2], "detail": r[3] if len(r) > 3 else ""}
        elif r[0] == "info" and len(r) > 2:
            d["info"] = r[2]
        elif r[0] == "lun":
            d["luns"].append(kv_fields(r[1:]))
        elif r[0] == "sel":
            d["sel"] = kv_fields(r[1:])
        elif r[0] == "ok":
            d["ok"] = True
    return d


# ---- background jobs (a step that really runs; the page polls for its output) ----------------
JOBS = {"install_tools": "job_install_tools"}      # only these can be started, nothing else
JOB = {"name": "", "state": "idle", "rc": None, "lines": [], "proc": None}
JOB_LOCK = threading.Lock()
MAX_JOB_LINES = 4000


def job_running():
    return JOB["state"] == "running"


def _job_reader(proc):
    try:
        for line in proc.stdout:
            line = line.rstrip("\n")
            with JOB_LOCK:
                if len(JOB["lines"]) < MAX_JOB_LINES:
                    JOB["lines"].append(line[:600])
    finally:
        rc = proc.wait()
        with JOB_LOCK:
            JOB["rc"] = rc
            JOB["state"] = "done"
            JOB["proc"] = None


def job_start(name):
    if name not in JOBS:
        raise ValueError("unknown job")
    with JOB_LOCK:
        if job_running():
            raise ValueError("A job is already running.")
        JOB.update(name=name, state="running", rc=None, lines=[])
        STATE["changed"] = STATE["changed"] or "tools"
    env = dict(os.environ)
    env["LC_ALL"] = "C.UTF-8"
    # its own session: Ctrl+C in the terminal must not cut apt/dpkg in half
    proc = subprocess.Popen(["/bin/bash", SCRIPT, "--web-api", JOBS[name]], env=env, stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1,
                            start_new_session=True)
    JOB["proc"] = proc
    threading.Thread(target=_job_reader, args=(proc,), daemon=True).start()
    return {"ok": True}


def job_status(since):
    with JOB_LOCK:
        lines = JOB["lines"][since:]
        return {"name": JOB["name"], "state": JOB["state"], "rc": JOB["rc"], "lines": lines, "next": since + len(lines)}


# ---- the real installation, in parts: runs detached from this page and from the terminal -------
ADD_MODE = os.environ.get("PBS_WEB_ADD") == "1"      # --web-add: connect one more drive (started from the panel)
RUN_DIR = "/var/lib/pbs-post-install/web-add" if ADD_MODE else "/var/lib/pbs-post-install/web"
PARTS = (1, 2, 3, 4)                                   # parts that exist in this version
FILTER = (r"sed -u -e 's/\r/\n/g' -e 's/\x08/\n/g' -e 's/\x1b\[[0-9;?]*[a-zA-Z]//g' "
          r"| sed -u -E '/^(plan|step|done|log)\t/!{s/[^[:print:]]//g;/^[[:space:]]*$/d;s/^/log\t/}'")
WRAPPER = ('echo $$ > "$1"; bash "$2" --web-run "$3" 2>&1 | ' + FILTER + ' >> "$4"; '
           'rc=${PIPESTATUS[0]}; printf "exit\\t%s\\n" "$rc" >> "$4"')


def _part_files(part):
    return ("%s/part%d.log" % (RUN_DIR, part), "%s/part%d.pid" % (RUN_DIR, part))


def _read_log(part):
    try:
        with open(_part_files(part)[0], "r", errors="replace") as f:
            return [l for l in f.read().split("\n") if l]
    except OSError:
        return None


def _pid_alive(part):
    try:
        pid = int(open(_part_files(part)[1]).read().strip())
        os.kill(pid, 0)
        return True
    except (OSError, ValueError):
        return False


def part_state(part):
    lines = _read_log(part)
    if lines is None:
        return "idle"
    for l in lines:
        if l.startswith("done\tok"):
            return "ok"
    for l in lines:
        if l.startswith("done\tfail") or l.startswith("exit\t"):
            return "fail"
    return "running" if _pid_alive(part) else "interrupted"


def run_active():
    return any(part_state(p) == "running" for p in PARTS)


def run_start(part, answers, secret=""):
    if part not in PARTS:
        raise ValueError("That part does not exist in this version.")
    for q in PARTS:
        if part_state(q) == "running":
            raise ValueError("A part is already running.")
    if part_state(part) == "ok":
        raise ValueError("This part is already finished.")
    for q in PARTS:
        if q < part and part_state(q) != "ok":
            raise ValueError("The earlier part must be finished first.")
    os.makedirs(RUN_DIR, mode=0o700, exist_ok=True)
    os.chmod(RUN_DIR, 0o700)
    log, pid = _part_files(part)
    if os.path.exists(log):
        os.replace(log, log + ".old")
    open(log, "w").close()
    os.chmod(log, 0o600)
    with open(RUN_DIR + "/answers.json", "w") as f:       # the answers, never a password
        json.dump(answers, f)
    os.chmod(RUN_DIR + "/answers.json", 0o600)
    env = dict(os.environ)
    env["LC_ALL"] = "C.UTF-8"
    for k, v in answers.items():
        env["WA_" + k.upper()] = v
    proc = subprocess.Popen(["/bin/bash", "-c", WRAPPER, "runner", pid, SCRIPT, str(part), log], env=env,
                            stdin=subprocess.PIPE if secret else subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    if secret:                                   # the password goes through a pipe only: not a file, not the environment
        try:
            proc.stdin.write((secret + "\n").encode())
            proc.stdin.close()
        except OSError:
            pass
    STATE["changed"] = "install"
    return {"ok": True}


def run_status(part, since):
    if part not in PARTS:
        raise ValueError("That part does not exist in this version.")
    lines = _read_log(part) or []
    chunk = lines[since:]
    return {"part": part, "state": part_state(part), "lines": chunk, "next": since + len(chunk)}


def any_part_started():
    return any(part_state(p) != "idle" for p in PARTS)


def changed_now():      # what this guide, or an earlier one, did to the server
    return "install" if (STATE["changed"] == "install" or any_part_started()) else STATE["changed"]


def run_overview():
    out = {"parts": {str(p): part_state(p) for p in PARTS}, "answers": None}
    if any(v != "idle" for v in out["parts"].values()):
        try:
            with open(RUN_DIR + "/answers.json") as f:
                out["answers"] = json.load(f)
        except (OSError, ValueError):
            pass
    return out


class Handler(BaseHTTPRequestHandler):
    server_version = "pbs-guide"
    sys_version = ""

    def log_message(self, *a):
        pass

    def _send(self, code, body, ctype="application/json", extra=None):
        data = body if isinstance(body, bytes) else body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def _json(self, code, obj):
        self._send(code, json.dumps(obj))

    def _not_found(self):
        STATE["bad"] += 1
        self._send(404, "not found", "text/plain")
        if STATE["bad"] >= 25:
            threading.Thread(target=self.server.shutdown, daemon=True).start()

    def _route(self, method):
        host = (self.headers.get("Host") or "").split(":")[0].strip("[]")
        if host not in (IP, "127.0.0.1", "localhost", ""):
            return self._not_found()
        path = self.path.split("?", 1)[0]
        parts = path.split("/")          # ['', TOKEN, ...]
        if len(parts) < 2 or not hmac.compare_digest(parts[1].encode(), TOKEN.encode()):
            return self._not_found()
        STATE["last"] = time.time()
        rest = "/".join(parts[2:])
        if method == "GET":
            if rest == "":
                nonce = secrets.token_urlsafe(12)
                csp = ("default-src 'none'; style-src 'nonce-%s'; script-src 'nonce-%s'; "
                       "connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'" % (nonce, nonce))
                page = PAGE.replace("__NONCE__", nonce).replace("__VERSION__", html.escape(VERSION))
                return self._send(200, page, "text/html; charset=utf-8", {"Content-Security-Policy": csp})
            return self._not_found()
        # POST: a custom header keeps other websites from sending requests to this page
        if self.headers.get("X-PBS-Guide") != "1":
            return self._json(400, {"error": "bad request"})
        try:
            n = int(self.headers.get("Content-Length") or 0)
            if n > MAX_BODY:
                return self._json(413, {"error": "too large"})
            body = json.loads(self.rfile.read(n) or b"{}")
            if rest == "api/info":
                return self._json(200, api_info())
            if rest == "api/check":
                return self._json(200, api_check(clean_answers(body.get("answers", {})), str(body.get("field", ""))))
            if rest == "api/plan":
                return self._json(200, api_plan(clean_answers(body.get("answers", {}))))
            if rest == "api/discover":
                return self._json(200, api_discover(clean_answers(body.get("answers", {}))))
            if rest == "api/probe":
                a = clean_answers(body.get("answers", {}), allow_secret=True)
                # a typed password only travels over an encrypted connection (or on this machine itself)
                if a.get("chap_pass") and not (STATE["secure"] or IP in ("", "127.0.0.1")):
                    return self._json(400, {"error": "The CHAP password is only accepted over HTTPS. This server has no HTTPS certificate, so use the terminal installer."})
                return self._json(200, api_probe(a))
            if rest == "api/job_start":
                return self._json(200, job_start(str(body.get("name", ""))))
            if rest == "api/job_status":
                since = int(body.get("since", 0))
                if since < 0 or since > 10 ** 6:
                    raise ValueError("bad position")
                return self._json(200, job_status(since))
            if rest == "api/add_another":
                return self._json(200, add_another())
            if rest == "api/run_overview":
                return self._json(200, run_overview())
            if rest == "api/run_start":
                sec = clean_answers({"chap_pass": body.get("secret", "")}, allow_secret=True)["chap_pass"] if body.get("secret") else ""
                if sec and not (STATE["secure"] or IP in ("", "127.0.0.1")):
                    return self._json(400, {"error": "The CHAP password is only accepted over HTTPS. This server has no HTTPS certificate, so use the terminal installer."})
                return self._json(200, run_start(int(body.get("part", 0)), clean_answers(body.get("answers", {})), sec))
            if rest == "api/run_status":
                since = int(body.get("since", 0))
                if since < 0 or since > 10 ** 6:
                    raise ValueError("bad position")
                return self._json(200, run_status(int(body.get("part", 0)), since))
            if rest == "api/quit":
                self._json(200, {"ok": True, "changed": changed_now()})
                threading.Thread(target=self.server.shutdown, daemon=True).start()
                return
        except (ValueError, json.JSONDecodeError) as e:
            return self._json(400, {"error": str(e)})
        except EngineError as e:
            return self._json(500, {"error": str(e)})
        return self._not_found()

    def do_GET(self):
        self._route("GET")

    def do_POST(self):
        self._route("POST")


def pick_server():
    ip = IP or "127.0.0.1"
    last = None
    for port in [PORT0] + list(range(PORT0 + 1, PORT0 + 20)):
        try:
            return ThreadingHTTPServer((ip, port), Handler), ip, port
        except OSError as e:
            last = e
    raise SystemExit("No free port found (%s)." % last)


def fresh_add_state():
    """--web-add: every add-drive run starts clean (the earlier run's parts must not count)."""
    if not ADD_MODE:
        return
    for part in PARTS:
        if part_state(part) == "running":
            return
    for name in os.listdir(RUN_DIR) if os.path.isdir(RUN_DIR) else []:
        if re.fullmatch(r"part[1-4]\.(log|pid|old)|answers\.json", name):
            try:
                os.remove(os.path.join(RUN_DIR, name))
            except OSError:
                pass


def add_another():
    """The finished guide starts over for one more drive (no repo, upgrade, popup or login screen)."""
    global ADD_MODE, RUN_DIR
    if any(part_state(p) == "running" for p in PARTS):
        raise ValueError("A part is still running.")
    if not all(part_state(p) == "ok" for p in PARTS):
        raise ValueError("Finish all four parts first.")
    ADD_MODE = True
    os.environ["PBS_WEB_ADD"] = "1"
    RUN_DIR = "/var/lib/pbs-post-install/web-add"
    fresh_add_state()
    return {"ok": True}


def main():
    fresh_add_state()
    c = {"b": "\033[1m", "c": "\033[1;36m", "g": "\033[1;32m", "y": "\033[1;33m", "d": "\033[2m", "n": "\033[0m"}
    httpd, ip, port = pick_server()
    scheme = "http"
    if os.path.isfile(CERT) and os.path.isfile(KEY):
        try:
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.minimum_version = ssl.TLSVersion.TLSv1_2
            ctx.load_cert_chain(CERT, KEY)
            httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
            scheme = "https"
            STATE["secure"] = True
        except (ssl.SSLError, OSError):
            pass
    print()
    print("  %sPBS Post-Install%s  web guide  %sv%s%s" % (c["b"], c["n"], c["d"], VERSION, c["n"]))
    print("  %sThe guide asks the questions, shows the plan and then installs in 4 parts, with a button%s" % (c["y"], c["n"]))
    print("  %sbetween them. Nothing changes until you press a Start button on the page.%s" % (c["y"], c["n"]))
    print("  %sTo look at your LUN it can log in to the Synology for a moment (read-only) and logs out again.%s" % (c["d"], c["n"]))
    print()
    print("  Open this link in your browser. It only works with the secret code in it:")
    print()
    print("      %s%s://%s:%d/%s/%s" % (c["c"], scheme, ip, port, TOKEN, c["n"]))
    print()
    if scheme == "https":
        print("  %sYour browser will warn about the certificate - it is this server's own PBS certificate,%s" % (c["d"], c["n"]))
        print("  %sthe same one the Proxmox Backup web interface uses. The connection is encrypted.%s" % (c["d"], c["n"]))
    else:
        print("  %sNo HTTPS certificate was found, so this page is plain HTTP on your local network.%s" % (c["y"], c["n"]))
    if ip == "127.0.0.1":
        print("  %sThis server's IP address was not found; the page only listens on this machine itself.%s" % (c["y"], c["n"]))
    print("  %sIt closes itself after 30 minutes without use. Press Ctrl+C here to close it now.%s" % (c["d"], c["n"]))
    print()

    def watchdog():
        while True:
            time.sleep(5)
            now = time.time()
            if job_running() or run_active():
                continue
            if now - STATE["last"] > IDLE_SECONDS or now - START > MAX_SECONDS:
                print("\n  Closing the guide (not used for a while).")
                httpd.shutdown()
                return
    threading.Thread(target=watchdog, daemon=True).start()
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    if job_running():
        print("\n  %sAn installation step is still running - waiting for it to finish (do not switch the server off).%s" % (c["y"], c["n"]))
        while job_running():
            time.sleep(1)
    httpd.server_close()
    if run_active():
        print("\n  %sThe installation keeps running in the background. Start the guide again to follow it:  pbs-post-install.sh --web%s" % (c["y"], c["n"]))
    if changed_now() == "install":
        print("\n  %sWeb guide closed. The installation made changes on this server - details: /var/log/pbs-post-install.log%s\n" % (c["g"], c["n"]))
    elif STATE["changed"]:
        print("\n  %sWeb guide closed. Only the iSCSI tools were installed; nothing else was changed.%s\n" % (c["g"], c["n"]))
    else:
        print("\n  %sWeb guide closed. Nothing was changed on this server.%s\n" % (c["g"], c["n"]))


PAGE = r'''<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="robots" content="noindex">
<title>Proxmox Backup Server · Post-Install with iSCSI setup</title>
<style nonce="__NONCE__">
:root{--bg:#000;--panel:#0b0f14;--line:#1f2a37;--fg:#d6deeb;--dim:#7a8699;--cy:#4dd0e1;--gr:#5af78e;--ye:#f3d65c;--re:#ff5c57;--bl:#57a6ff;--ma:#c792ea}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--fg);font:15px/1.5 ui-sans-serif,system-ui,-apple-system,"Segoe UI",sans-serif}
code,.mono,h1,h2,.step,.btn{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace}
.wrap{max-width:860px;margin:0 auto;padding:18px 16px 60px}
.banner{background:#2a2200;border:1px solid #6b5600;color:var(--ye);padding:8px 12px;border-radius:6px;font-size:13px;margin-bottom:14px}
header{display:flex;align-items:baseline;gap:12px;flex-wrap:wrap;margin-bottom:6px}
h1{font-size:20px;margin:0;color:#fff}
.ver{color:var(--dim);font-size:13px}
.dots{display:flex;gap:6px;align-items:center;margin:10px 0 4px;flex-wrap:wrap}
.dot{font-size:12px;color:var(--dim);display:flex;align-items:center;gap:6px}
.dot i{width:10px;height:10px;border-radius:50%;border:1px solid var(--dim);display:inline-block}
.dot.done i{background:var(--gr);border-color:var(--gr)} .dot.cur i{background:var(--cy);border-color:var(--cy)} .dot.cur{color:var(--cy)}
.dot+.dot:before{content:"─";color:var(--line);margin-right:2px}
h2{font-size:18px;color:var(--cy);margin:16px 0 8px}
.card{background:var(--panel);border:1px solid var(--line);border-radius:8px;padding:14px 16px;margin:12px 0}
.card h3{margin:0 0 8px;font-size:14px;color:#fff;font-family:ui-monospace,Menlo,Consolas,monospace}
.kv{display:grid;grid-template-columns:130px 1fr;gap:3px 12px;font-size:14px}.kv .k{color:var(--dim)}
.opt{display:flex;gap:10px;align-items:flex-start;padding:7px 0;border-top:1px solid var(--line)}.opt:first-of-type{border-top:0}
.opt label{cursor:pointer;display:block}.opt .t{color:#fff}.opt .h{color:var(--dim);font-size:13px}
.field{margin:12px 0}.field>label{display:block;color:#fff;margin-bottom:2px;font-weight:600}
.field>label.hint{display:block;font-weight:400;color:var(--dim);margin-top:6px}
.help{color:var(--dim);font-size:13px;margin:0 0 5px}
input[type=text],input[type=password]{width:100%;background:#000;border:1px solid #2b3a4d;color:var(--fg);border-radius:6px;padding:9px 10px;font:14px ui-monospace,Menlo,Consolas,monospace}
input[type=text]:focus,input[type=password]:focus{outline:2px solid var(--cy);border-color:var(--cy)}
input[type=checkbox],input[type=radio]{accent-color:var(--cy);width:17px;height:17px;margin-top:3px}
.err{color:var(--re);font-size:13px;margin-top:4px}.warn{color:var(--ye);font-size:13px;margin-top:4px}.hint{color:var(--dim);font-size:12.5px}
.choice{display:flex;gap:10px;padding:9px 10px;border:1px solid var(--line);border-radius:6px;margin:6px 0;cursor:pointer;background:#000}
.choice.on{border-color:var(--cy);background:#04141a}.choice .t{color:#fff}.choice .h{color:var(--dim);font-size:13px}
.choice.danger.on{border-color:var(--re);background:#1a0606}
.nav{display:flex;gap:10px;margin-top:18px;flex-wrap:wrap}
.btn{background:var(--cy);color:#000;border:0;border-radius:6px;padding:10px 18px;font-weight:700;cursor:pointer;font-size:14px}
.btn.sec{background:transparent;color:var(--fg);border:1px solid #2b3a4d}.btn:disabled{opacity:.5;cursor:wait}
.plan{counter-reset:s;list-style:none;padding:0;margin:0}
.plan li{counter-increment:s;padding:7px 0 7px 34px;position:relative;border-top:1px solid var(--line);font-size:14px}
.plan li:first-child{border-top:0}
.plan li:before{content:counter(s);position:absolute;left:0;top:7px;width:24px;text-align:right;color:var(--cy);font-family:ui-monospace,Menlo,Consolas,monospace}
.lunbad{color:var(--re);font-weight:700;animation:lunpulse 1.4s ease-in-out infinite}@keyframes lunpulse{0%,100%{opacity:1}50%{opacity:.45}}
.cR{color:var(--re);font-weight:700}.cG{color:var(--gr)}.cY{color:var(--ye)}.cB{color:var(--bl)}.cM{color:var(--ma)}.cC{color:var(--cy)}.cW{color:#fff;font-weight:600}.cD{color:var(--dim)}
.foot{color:var(--dim);font-size:12.5px;margin-top:22px}
details{margin:8px 0}summary{cursor:pointer;color:var(--cy)}
.big{font-size:17px;color:var(--gr)}
.card.bad{border-color:#6b1d1d;background:#120505}
.lay{background:#000;border:1px solid var(--line);border-radius:6px;padding:8px 10px;color:var(--dim);font:12.5px ui-monospace,Menlo,Consolas,monospace;overflow:auto;margin:8px 0 0}
p{margin:6px 0}

/* ---- look & motion ---- */
body{background:radial-gradient(1200px 500px at 15% -10%,#0a2a33 0%,transparent 60%),radial-gradient(900px 500px at 100% 0%,#1a1033 0%,transparent 55%),#000;background-attachment:fixed}
h1{background:linear-gradient(90deg,#fff,var(--cy) 60%,var(--ma));-webkit-background-clip:text;background-clip:text;color:transparent}
.logo{display:inline-block;width:34px;height:34px;border-radius:9px;background:linear-gradient(135deg,var(--cy),var(--ma));position:relative;margin-right:2px;box-shadow:0 0 18px #4dd0e155;align-self:center}
.logo:before,.logo:after{content:"";position:absolute;left:7px;right:7px;height:5px;border-radius:2px;background:#001018}
.logo:before{top:8px}.logo:after{top:19px}
.pbar{height:5px;border-radius:4px;background:#0f1822;overflow:hidden;margin:10px 0 2px;position:relative}
.pbar>div{height:100%;width:0;border-radius:4px;background:linear-gradient(90deg,var(--cy),var(--gr));transition:width .6s cubic-bezier(.2,.8,.2,1);box-shadow:0 0 12px #4dd0e199;position:relative;overflow:hidden}
.pbar>div:after{content:"";position:absolute;inset:0;background:linear-gradient(90deg,transparent,#ffffff55,transparent);transform:translateX(-100%);animation:sheen 2.4s infinite}
@keyframes sheen{to{transform:translateX(100%)}}
.dot i{width:16px;height:16px;display:inline-flex;align-items:center;justify-content:center;font-size:10px;font-style:normal;color:#000;transition:all .3s}
.dot.done i:after{content:"✓";font-weight:700}
.dot.cur i{animation:pulse 1.8s infinite}
@keyframes pulse{0%{box-shadow:0 0 0 0 #4dd0e199}70%{box-shadow:0 0 0 9px #4dd0e100}100%{box-shadow:0 0 0 0 #4dd0e100}}
.card{transition:border-color .25s,box-shadow .25s}
.card:hover{border-color:#2b4358}
.enter .card,.enter h2{animation:rise .5s cubic-bezier(.2,.8,.2,1) both}
.enter .card:nth-of-type(2){animation-delay:.06s}.enter .card:nth-of-type(3){animation-delay:.12s}.enter .card:nth-of-type(4){animation-delay:.18s}.enter .card:nth-of-type(n+5){animation-delay:.24s}
@keyframes rise{from{opacity:0;transform:translateY(14px)}to{opacity:1;transform:none}}
.choice{transition:border-color .2s,background .2s,transform .15s,box-shadow .2s}
.choice:hover{border-color:#2b6a78;transform:translateX(3px)}
.choice.on{box-shadow:0 0 0 1px #4dd0e155,0 0 18px #4dd0e11f}
.choice.danger.on{box-shadow:0 0 0 1px #ff5c5755,0 0 18px #ff5c571f}
.btn{transition:transform .15s,box-shadow .2s,filter .2s}
.btn:not(:disabled):hover{transform:translateY(-2px);box-shadow:0 6px 20px #4dd0e14d;filter:brightness(1.08)}
.btn.sec:not(:disabled):hover{box-shadow:0 6px 20px #00000088;border-color:var(--cy)}
.btn:not(:disabled):active{transform:translateY(0)}
.sp{display:inline-block;width:13px;height:13px;border:2px solid #00000033;border-top-color:currentColor;border-radius:50%;animation:spin .8s linear infinite;vertical-align:-2px;margin-right:8px}
@keyframes spin{to{transform:rotate(360deg)}}
.busy{display:flex;align-items:center;gap:14px}
.busy .ring{flex:none;width:34px;height:34px;border-radius:50%;border:3px solid #1f2a37;border-top-color:var(--cy);border-right-color:var(--ma);animation:spin 1s linear infinite}
.ind{height:4px;border-radius:3px;background:#0f1822;overflow:hidden;margin:10px 0 2px;position:relative}
.ind:after{content:"";position:absolute;top:0;bottom:0;width:35%;border-radius:3px;background:linear-gradient(90deg,transparent,var(--cy),transparent);animation:slide 1.3s ease-in-out infinite}
@keyframes slide{from{left:-35%}to{left:100%}}
.plan li{opacity:0;animation:rise .4s ease both}
.plan li:nth-child(1){animation-delay:.05s}.plan li:nth-child(2){animation-delay:.12s}.plan li:nth-child(3){animation-delay:.19s}.plan li:nth-child(4){animation-delay:.26s}.plan li:nth-child(5){animation-delay:.33s}.plan li:nth-child(6){animation-delay:.40s}.plan li:nth-child(7){animation-delay:.47s}.plan li:nth-child(8){animation-delay:.54s}.plan li:nth-child(n+9){animation-delay:.6s}
.done-ok{display:flex;align-items:center;gap:14px}
.chk{flex:none;width:46px;height:46px}
.chk circle{fill:none;stroke:var(--gr);stroke-width:3;stroke-dasharray:140;stroke-dashoffset:140;animation:draw .7s .1s ease forwards}
.chk path{fill:none;stroke:var(--gr);stroke-width:4;stroke-linecap:round;stroke-linejoin:round;stroke-dasharray:40;stroke-dashoffset:40;animation:draw .5s .7s ease forwards}
@keyframes draw{to{stroke-dashoffset:0}}
.jbar{height:8px;border-radius:5px;background:#0f1822;overflow:hidden;margin:6px 0 10px}
.jfill{height:100%;width:0;border-radius:5px;background:linear-gradient(90deg,var(--cy),var(--gr));transition:width .5s cubic-bezier(.2,.8,.2,1);box-shadow:0 0 10px #4dd0e180}
.jsteps{list-style:none;margin:0 0 8px;padding:0}.jsteps li{padding:4px 0;color:var(--dim);display:flex;gap:10px;align-items:center}
.jsteps .ji{width:18px;text-align:center;flex:none}
.js-run{color:#fff!important}.js-ok{color:var(--fg)!important}.js-ok .ji{color:var(--gr)}.js-warn .ji{color:var(--ye)}.js-warn{color:var(--ye)!important}.js-fail{color:var(--re)!important}.js-skip{color:var(--dim)}
.jlog{background:#000;border:1px solid var(--line);border-radius:6px;padding:8px 10px;color:#9fb3c8;font:12px/1.45 ui-monospace,Menlo,Consolas,monospace;max-height:240px;overflow:auto;margin:8px 0 0;white-space:pre-wrap;word-break:break-all}
html,body{overflow-x:hidden}
.out-l{animation:outl .42s cubic-bezier(.5,0,.8,.4) both}.out-r{animation:outr .42s cubic-bezier(.5,0,.8,.4) both}
@keyframes outl{to{opacity:0;transform:translateX(-70px)}}@keyframes outr{to{opacity:0;transform:translateX(70px)}}
.in-r{animation:inr .7s cubic-bezier(.2,.8,.2,1) both}.in-l{animation:inl .7s cubic-bezier(.2,.8,.2,1) both}
@keyframes inr{from{opacity:0;transform:translateX(90px)}to{opacity:1;transform:none}}@keyframes inl{from{opacity:0;transform:translateX(-90px)}to{opacity:1;transform:none}}

/* ---- hero ---- */
.hero{display:flex;align-items:center;justify-content:space-between;gap:18px;flex-wrap:wrap;padding:18px 20px;border:1px solid var(--line);border-radius:14px;margin:4px 0 8px;background:linear-gradient(135deg,#0b1a22cc,#150f26cc);position:relative;overflow:hidden}
.hero:before{content:"";position:absolute;inset:-40% -10% auto auto;width:360px;height:360px;background:radial-gradient(circle,#c792ea22,transparent 65%);pointer-events:none}
.herotxt{flex:1 1 320px;min-width:260px;position:relative}
.eyebrow{font:700 11.5px ui-monospace,Menlo,Consolas,monospace;letter-spacing:.2em;color:var(--cy);margin-bottom:6px}
.hero h1{font-size:26px;line-height:1.15;margin:0 0 6px}
.sub{color:var(--dim);margin:0 0 8px;font-size:14px}
.by{font-size:13.5px;color:var(--fg)}.by b{background:linear-gradient(90deg,var(--cy),var(--ma));-webkit-background-clip:text;background-clip:text;color:transparent}
.chips{display:flex;gap:6px;flex-wrap:wrap;margin-top:12px}
.chips span{font:12px ui-monospace,Menlo,Consolas,monospace;padding:3px 9px;border-radius:999px;border:1px solid #23485a;color:#9fdbe6;background:#06161c}
.art{flex:0 1 330px;width:330px;max-width:100%;height:auto;position:relative}
.art .led{fill:var(--gr);animation:blink 2.6s infinite}.art .l2{animation-delay:.5s;fill:var(--cy)}.art .l3{animation-delay:1.1s}.art .l4{animation-delay:1.7s;fill:var(--ma)}
@keyframes blink{0%,100%{opacity:1}45%{opacity:.25}60%{opacity:1}}
.art .flow{animation:dash 1.2s linear infinite}@keyframes dash{to{stroke-dashoffset:-20}}
.art .glow{animation:breathe 4s ease-in-out infinite;transform-origin:190px 76px}@keyframes breathe{50%{opacity:.55;transform:scale(1.08)}}
.art .pt{font:700 13px ui-monospace,Menlo,Consolas,monospace;fill:#fff;letter-spacing:.06em}
.art .cap{font:10.5px ui-monospace,Menlo,Consolas,monospace;fill:var(--dim)}
.art .pill{animation:pillpulse 3s ease-in-out infinite;transform-origin:190px 76px}@keyframes pillpulse{50%{transform:scale(1.04)}}
.foot a{color:var(--cy)}
.art .led{animation:none!important;transition:opacity .09s}
.art .pkt2{display:none}
.hero.busy .art .pkt2{display:inline}.hero.busy .art .led{animation-duration:.55s}.hero.busy .art .flow{animation-duration:.3s}.hero.busy .art .glow{animation-duration:1.4s}.hero.busy .art .pill{animation-duration:1s}
.hero.bad .art .led{fill:var(--re);animation-duration:1.2s}.hero.bad .art .flow,.hero.bad .art .pkt,.hero.bad .art .pkt2{display:none}.hero.bad .art .glow{fill:#ff5c57;opacity:.4}
.hero.good .art .glow{animation-duration:2s}

/* ---- fixed top, scrolling questions, fixed button bar ---- */
html,body{height:100%}
.wrap{height:100vh;height:100dvh;display:flex;flex-direction:column;padding-bottom:0;overflow:hidden;overflow:clip}
html,body{overflow:hidden}
.top{flex:none;padding-bottom:10px;background:#000;position:relative;z-index:2}
#scroll{flex:1 1 auto;min-height:0;overflow-y:auto;overflow-x:hidden;padding:0 8px 24px 2px;scrollbar-width:thin;scrollbar-color:#2b4358 transparent}
#scroll::-webkit-scrollbar{width:8px}#scroll::-webkit-scrollbar-thumb{background:#2b4358;border-radius:6px}
#navbar{flex:none;padding:10px 0 14px;border-top:1px solid var(--line);background:linear-gradient(0deg,#000 60%,#000000cc);position:relative}
#navbar:before{content:"";position:absolute;left:0;right:8px;top:-24px;height:24px;background:linear-gradient(0deg,#000000cc,transparent);pointer-events:none}
#navbar .nav{margin-top:0}
.banner{margin-bottom:8px}
@media (max-height:860px){
  .banner{font-size:12px;padding:5px 10px;margin-bottom:6px}
  .hero{padding:10px 16px;margin:2px 0 4px}.hero h1{font-size:21px;margin-bottom:3px}
  .sub,.chips{display:none}.eyebrow{margin-bottom:2px;font-size:10.5px}.art{flex-basis:230px;width:230px}
  .pbar{margin:6px 0 2px}.dots{margin:6px 0 2px}
}
@media (max-height:640px){.art{display:none}.banner{display:none}}
@media (max-width:640px){.art{display:none}.sub,.chips{display:none}}
.parts{list-style:none;margin:0;padding:0;counter-reset:p}.parts li{padding:9px 0 9px 12px;border-left:3px solid var(--line);margin:6px 0}.parts li.now{border-left-color:var(--cy);background:#04141a55}
.parts .ph{display:flex;gap:10px;align-items:center;flex-wrap:wrap}.parts .pt2{color:var(--dim);font-size:13px;margin-top:2px}
.chip{font:12px ui-monospace,Menlo,Consolas,monospace;padding:2px 9px;border-radius:999px;border:1px solid var(--line);color:var(--dim)}
.chip.run{color:var(--cy);border-color:#23485a}.chip.ok{color:var(--gr);border-color:#1f5a35}.chip.bad{color:var(--re);border-color:#6b1d1d}.chip.soon{color:var(--dim);border-style:dashed}
@media (prefers-reduced-motion:reduce){*,*:before,*:after{animation:none!important;transition:none!important}.plan li{opacity:1}}
</style></head><body><div class="wrap">
<div class="top">
<header class="hero">
<div class="herotxt">
<div class="eyebrow">PROXMOX BACKUP SERVER</div>
<h1>Post-Install with iSCSI setup</h1>
<p class="sub">Connect a Synology LUN, mount it safely, keep it healthy and create the datastore.</p>
<div class="by">by <b>MorphyDK</b> <span class="ver">· web guide v__VERSION__</span></div>
<div class="chips"><span>iSCSI</span><span>CHAP</span><span>ext4 / XFS</span><span>TRIM</span><span>Auto-repair monitor</span></div>
</div>
<svg class="art" viewBox="0 0 380 150" role="img" aria-label="A backup server connected over iSCSI to a NAS">
<defs>
<linearGradient id="gBox" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#17222e"/><stop offset="1" stop-color="#0b1219"/></linearGradient>
<linearGradient id="gLine" x1="0" y1="0" x2="1" y2="0"><stop offset="0" stop-color="#4dd0e1"/><stop offset="1" stop-color="#c792ea"/></linearGradient>
<radialGradient id="gGlow" cx=".5" cy=".5" r=".5"><stop offset="0" stop-color="#4dd0e1" stop-opacity=".35"/><stop offset="1" stop-color="#4dd0e1" stop-opacity="0"/></radialGradient>
<path id="cable" d="M112 76 C 160 76, 160 76, 190 76 S 220 76, 268 76"/>
</defs>
<circle cx="190" cy="76" r="62" fill="url(#gGlow)" class="glow"/>
<g class="srv">
<rect x="14" y="22" width="98" height="108" rx="10" fill="url(#gBox)" stroke="#2b4358"/>
<rect x="24" y="32" width="78" height="26" rx="5" fill="#0b1219" stroke="#1f2a37"/><circle cx="35" cy="45" r="3.2" class="led l1"/><rect x="46" y="41" width="40" height="3" rx="1.5" fill="#1f3140"/><rect x="46" y="47" width="28" height="3" rx="1.5" fill="#1f3140"/>
<rect x="24" y="62" width="78" height="26" rx="5" fill="#0b1219" stroke="#1f2a37"/><circle cx="35" cy="75" r="3.2" class="led l2"/><rect x="46" y="71" width="40" height="3" rx="1.5" fill="#1f3140"/><rect x="46" y="77" width="28" height="3" rx="1.5" fill="#1f3140"/>
<rect x="24" y="92" width="78" height="26" rx="5" fill="#0b1219" stroke="#1f2a37"/><circle cx="35" cy="105" r="3.2" class="led l3"/><rect x="46" y="101" width="40" height="3" rx="1.5" fill="#1f3140"/><rect x="46" y="107" width="28" height="3" rx="1.5" fill="#1f3140"/>
</g>
<use href="#cable" fill="none" stroke="#1f3140" stroke-width="6" stroke-linecap="round"/>
<use href="#cable" fill="none" stroke="url(#gLine)" stroke-width="2" stroke-dasharray="3 7" stroke-linecap="round" class="flow"/>
<circle r="3.6" fill="#5af78e" class="pkt"><animateMotion dur="2.2s" repeatCount="indefinite"><mpath href="#cable"/></animateMotion></circle>
<circle r="3.6" fill="#4dd0e1" class="pkt"><animateMotion dur="2.2s" begin="-0.75s" repeatCount="indefinite"><mpath href="#cable"/></animateMotion></circle>
<circle r="3.6" fill="#c792ea" class="pkt"><animateMotion dur="2.2s" begin="-1.5s" repeatCount="indefinite"><mpath href="#cable"/></animateMotion></circle>
<circle r="3" fill="#ffffff" class="pkt2"><animateMotion dur="0.9s" repeatCount="indefinite"><mpath href="#cable"/></animateMotion></circle>
<circle r="3" fill="#5af78e" class="pkt2"><animateMotion dur="0.9s" begin="-0.3s" repeatCount="indefinite"><mpath href="#cable"/></animateMotion></circle>
<circle r="3" fill="#4dd0e1" class="pkt2"><animateMotion dur="0.9s" begin="-0.6s" repeatCount="indefinite"><mpath href="#cable"/></animateMotion></circle>
<g class="pill"><rect x="150" y="62" width="80" height="28" rx="14" fill="#0b1219" stroke="url(#gLine)"/><text x="190" y="81" text-anchor="middle" class="pt">iSCSI</text></g>
<g class="nas">
<rect x="268" y="14" width="98" height="124" rx="10" fill="url(#gBox)" stroke="#2b4358"/>
<rect x="278" y="26" width="16" height="84" rx="3" fill="#0b1219" stroke="#1f2a37"/><rect x="298" y="26" width="16" height="84" rx="3" fill="#0b1219" stroke="#1f2a37"/><rect x="318" y="26" width="16" height="84" rx="3" fill="#0b1219" stroke="#1f2a37"/><rect x="338" y="26" width="16" height="84" rx="3" fill="#0b1219" stroke="#1f2a37"/>
<circle cx="286" cy="120" r="3" class="led l1"/><circle cx="306" cy="120" r="3" class="led l2"/><circle cx="326" cy="120" r="3" class="led l3"/><circle cx="346" cy="120" r="3" class="led l4"/>
<rect x="281" y="34" width="10" height="3" rx="1.5" fill="#1f3140"/><rect x="301" y="34" width="10" height="3" rx="1.5" fill="#1f3140"/><rect x="321" y="34" width="10" height="3" rx="1.5" fill="#1f3140"/><rect x="341" y="34" width="10" height="3" rx="1.5" fill="#1f3140"/>
</g>
<text x="63" y="145" text-anchor="middle" class="cap">PBS server</text><text x="317" y="150" text-anchor="middle" class="cap">NAS / LUN</text>
</svg>
</header>
<div class="pbar"><div id="pfill"></div></div>
<div class="dots" id="dots"></div>
</div>
<div id="scroll"><div id="main"></div>
<div class="foot" id="foot"></div>
<div class="foot">Proxmox Backup Server post-install with iSCSI setup by MorphyDK · MIT licence</div></div>
<div id="navbar"></div>
</div>
<script nonce="__NONCE__">
"use strict";
const BASE = location.pathname.replace(/\/?$/, "/");
const A = {do_repo:1,do_upgrade:1,do_iscsi:1,do_ds:1,do_nag:0,do_motd:1,portal:"",iqn:"",chap_mode:1,chap_user:"",
  disk_action:"new",fs:"ext4",lun_prov:"thin",mount_path:"",ds_name:"",ds_path:"",ds_path_confirm:0,ds_skip:0,
  notify_mode:"none",notify_url:"",notify_mail:"",motd_mode:"prompt",
  lun_known:0,erase:"",lun_bytes:"",lun_empty:0,probe_pbs:0,lun_discard:0,lun_size_h:"",lun_num:"",lun_count:1,probe_files:0,probe_groups:0,
  probe_sub:"",mounted_at:"",lun_wwn:"",lun_serial:""};
let INFO = {}, cur = 0, ERR = {}, WARN = {}, PLAN = null, closed = false;
let lastStep = null, DSP_OPEN = false, TRANS = 0;
let RUNS = {1:"idle", 2:"idle", 3:"idle", 4:"idle"}, RUN_ACK = false;
const PART_INFO = {
  1: {title:"Prepare the server", text:"Switch to the no-subscription repository, upgrade the packages, install the iSCSI tools and cron. No disk is touched.", built:true},
  2: {title:"Connect to the Synology", text:"Save the CHAP login, log in to the target and check that it is the same LUN you looked at. The disk itself is not changed.", built:true},
  3: {title:"Prepare the disk and mount it", text:"Partition and format if you chose that (you must type ERASE first), add it to fstab and mount it.", built:true},
  4: {title:"Monitor, datastore and login screen", text:"Install the auto-repair monitor and boot order, create or re-attach the datastore, add the login dashboard.", built:true}
};
let JOB = {name:"", status:"idle", plan:[], steps:{}, log:[], next:0, msg:"", ok:null, timer:null, open:false};
let ERASE_TXT = "";
let PW = "";                                   // the CHAP password: only in this page, only sent to the connection test
let MANUAL = false, MANUAL_IQN = false;        // describe the target and LUN by hand instead of looking at the Synology
let DISC = {status:"idle", targets:[], fail:null, tools_missing:false};
let PROBE = {status:"idle", fail:null, luns:[], sel:null, info:""};
let PICK = "";                                 // wwn/serial/num of the LUN chosen in the list
const $ = (s) => document.querySelector(s);
const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]));
function fmt(s){ // colour markers from the installer -> spans
  let open = 0;
  const parts = esc(s).split(/\u0001/);
  let out = parts[0];
  for (const part of parts.slice(1)) {
    if (!part) continue;
    const m = part[0], rest = part.slice(1);
    if (m === "N") { out += "</span>".repeat(open); open = 0; out += rest; }
    else if ("RGYBMCWD".includes(m)) { out += '<span class="c' + m + '">' + rest; open++; }
    else out += part;
  }
  return out + "</span>".repeat(open);
}
async function call(name, body){
  const r = await fetch(BASE + "api/" + name, {method:"POST", headers:{"Content-Type":"application/json","X-PBS-Guide":"1"}, body:JSON.stringify(body || {})});
  const j = await r.json().catch(() => ({error:"bad answer"}));
  if (!r.ok) throw new Error(j.error || ("error " + r.status));
  return j;
}
function steps(){
  const s = ["start"];
  if (+A.do_iscsi) s.push("synology", "lun");
  if (+A.do_iscsi || +A.do_ds || +A.do_motd) s.push("extras");
  s.push("review", "install");
  return s;
}
const NAMES = {start:"Start", synology:"Synology", lun:"LUN & filesystem", extras:"Mount, datastore, extras", review:"Review", install:"Install"};
const STEP_FIELDS = {synology:["portal","iqn","chap_user"], lun:[], extras:["mount_path","ds_name","ds_path","notify_url","notify_mail"], start:[], review:[], install:[]};
function fieldsFor(st){
  return (STEP_FIELDS[st] || []).filter((f) => {
    if (f === "chap_user") return MANUAL ? +A.chap_mode === 1 : false;
    if (f === "iqn") return MANUAL || MANUAL_IQN || !!A.iqn;
    if (f === "mount_path") return +A.do_iscsi === 1 && A.disk_action !== "mounted";
    if (f === "ds_name") return +A.do_ds === 1;
    if (f === "ds_path") return +A.do_ds === 1 && !reuseDs() && (!+A.do_iscsi || DSP_OPEN || !!A.ds_path);
    if (f === "notify_url") return +A.do_iscsi === 1 && A.notify_mode === "url";
    if (f === "notify_mail") return +A.do_iscsi === 1 && A.notify_mode === "mail";
    return true;
  });
}
function reuseDs(){ return +A.do_iscsi === 1 && +A.probe_pbs === 1 && (A.disk_action === "keep" || A.disk_action === "mounted"); }
function dots(){
  const s = steps();
  $("#pfill").style.width = Math.max(6, Math.round((cur / Math.max(1, s.length - 1)) * 100)) + "%";
  $("#dots").innerHTML = s.map((x, i) => '<span class="dot ' + (i < cur ? "done" : i === cur ? "cur" : "") + '"><i></i>' + esc(NAMES[x]) + "</span>").join("");
}
function msgHtml(key){
  let h = "";
  if (ERR[key]) h += '<div class="err">✘ ' + esc(ERR[key].error) + (ERR[key].hint ? ' <span class="hint">' + esc(ERR[key].hint) + "</span>" : "") + "</div>";
  else if (WARN[key]) h += '<div class="warn">⚠ ' + esc(WARN[key]) + "</div>";
  return h;
}
function fieldHtml(key, label, help, ph, extra, type){
  const val = key === "chap_pass" ? PW : A[key];
  return '<div class="field"><label for="f_' + key + '">' + esc(label) + '</label>' + (help ? '<p class="help">' + help + '</p>' : "") +
    '<input type="' + (type || "text") + '" id="f_' + key + '" data-k="' + key + '" value="' + esc(val) + '" placeholder="' + esc(ph || "") + '" autocomplete="' + (type === "password" ? "new-password" : "off") + '" spellcheck="false">' +
    '<div id="e_' + key + '">' + msgHtml(key) + '</div>' + (extra || "") + '</div>';
}
function choiceHtml(key, val, title, hint, cls){
  const on = String(A[key]) === String(val);
  return '<label class="choice ' + (cls || "") + (on ? " on" : "") + '"><input type="radio" name="' + key + '" data-k="' + key + '" value="' + esc(val) + '"' + (on ? " checked" : "") + '><span><span class="t">' + title + '</span><br><span class="h">' + hint + "</span></span></label>";
}
function optHtml(key, title, hint){
  return '<div class="opt"><input type="checkbox" id="o_' + key + '" data-k="' + key + '" data-bool="1"' + (+A[key] ? " checked" : "") + '><label for="o_' + key + '"><span class="t">' + title + '</span><br><span class="h">' + hint + "</span></label></div>";
}
function failHtml(f){
  return '<div class="card bad"><h3 class="cR">' + esc(f.title) + "</h3>" + (f.detail ? "<p>" + esc(f.detail) + "</p>" : "") + "</div>";
}
function tgtShort(iqn){ const i = iqn.lastIndexOf(":"); return i >= 0 ? iqn.slice(i + 1) : iqn; }
function selTarget(){ return DISC.targets.find((t) => t.iqn === A.iqn) || null; }

// ---- the Synology page ------------------------------------------------------------------
function synologyHtml(){
  let h = '<h2>Synology connection</h2>';
  h += '<details class="card"><summary>How to prepare the Synology (LUN, target, CHAP)</summary>' +
    '<p><b>1 · Create the LUN</b> <span class="cD">DSM › SAN Manager › LUN › Create</span><br>Name e.g. PBS-Backup · pick the volume · plan room for many versions · Allocation: Thin or Thick.</p>' +
    '<p><b>Thin</b> saves space; with Space reclamation on, pruned backups give space back (this installer enables weekly TRIM). <b>Thick</b> reserves the space: fastest and predictable, no reclamation. Not sure? Thin + Space reclamation if the volume is shared, Thick if it is dedicated to backups.</p>' +
    '<p><b>2 · Create the iSCSI target</b> and map the LUN to it. Enable <b>CHAP</b> with a username + password (Synology: 12-16 characters).</p>' +
    '<p><b>3 · Allow only this PBS server.</b> Give this initiator access to the target/LUN: <code>' + esc(INFO.initiator || "(shown after the iSCSI tools are installed)") + '</code>. Keep <i>Allow multiple sessions</i> disabled.</p>' +
    '<p class="cR">Never connect the same LUN to two servers at the same time. ext4 and XFS are not cluster filesystems - the data WILL be corrupted.</p></details>';
  if (MANUAL) return h + manualSynologyHtml();
  h += '<div class="card"><h3>1 · Find the Synology</h3>' +
    fieldHtml("portal", "Synology IP address", "The NAS address on your iSCSI network, e.g. 192.168.2.100", "192.168.2.100") +
    '<button class="btn sec" id="find"' + (DISC.status === "busy" ? " disabled" : "") + ">" + (DISC.status === "busy" ? '<span class="sp"></span>Looking...' : "Find targets") + "</button>";
  if (DISC.status === "busy") h += '<div class="ind"></div>';
  if (DISC.tools_missing) h += '<div class="warn">⚠ The iSCSI tools (open-iscsi) are not installed on this server yet, so the guide cannot look at your Synology.</div>' +
    '<p class="help">The guide can install them for you: <code>open-iscsi</code>, <code>parted</code> and <code>xfsprogs</code>. This does not touch any disk and does not connect to anything.</p>' +
    '<p><button class="btn" id="instl"' + (JOB.status === "running" ? " disabled" : "") + '>Install the iSCSI tools</button> <button class="btn sec" id="manual">Type the details myself instead</button></p>';
  else if (DISC.fail) h += failHtml(DISC.fail);
  h += '<div id="jobbox"></div></div>';
  if (DISC.status === "ok") {
    h += '<div class="card"><h3>2 · Which target holds the backup LUN?</h3>';
    for (const t of DISC.targets) {
      const badges = (t.connected === "1" ? ' <span class="cG">(connected)</span>' : "") + (t.connected !== "1" && t.stored !== "missing" ? ' <span class="cY">(saved record on this server)</span>' : "");
      h += '<label class="choice ' + (A.iqn === t.iqn && !MANUAL_IQN ? "on" : "") + '"><input type="radio" name="tgt" data-tgt="' + esc(t.iqn) + '"' + (A.iqn === t.iqn && !MANUAL_IQN ? " checked" : "") + '><span><span class="t">' + esc(tgtShort(t.iqn)) + badges + '</span><br><span class="h">' + esc(t.iqn) + "</span></span></label>";
    }
    h += '<label class="choice ' + (MANUAL_IQN ? "on" : "") + '"><input type="radio" name="tgt" data-tgt="__manual"' + (MANUAL_IQN ? " checked" : "") + '><span><span class="t">Enter an IQN manually</span><br><span class="h">If your target is not in the list</span></span></label>';
    if (MANUAL_IQN) h += fieldHtml("iqn", "Target IQN", "e.g. <code>iqn.2000-01.com.synology:DS923.Target-1.2c0d1f17e14</code>", "iqn.2000-01.com.synology:...");
    h += "</div>";
    if (A.iqn) h += authHtml();
  }
  return h;
}
function lunNote(l){
  if (l.in_use_name) return '<span class="lunbad">⚠ Already a drive on this server: ' + esc(l.in_use_name) + " · " + esc(l.in_use_mount) + " - do not choose this one</span>";
  const st = String(l.state || "");
  if (/^mounted at/.test(st)) return '<span class="cB">Already mounted on this server (' + esc(st) + ")</span>";
  if (/^empty/.test(st)) return '<span class="cG">Free to use</span>';
  return '<span class="cY">Contains data - look at it before you choose it</span>';
}
function authHtml(){
  const t = selTarget();
  let h = '<div class="card"><h3>3 · Authentication</h3>';
  if (t && t.connected === "1") {
    if (PROBE.status !== "ok") h += '<p class="cG">✔ Already connected. The guide looks at the LUN for you - press the button to look again.</p>';
  } else if (t && t.stored === "chap") {
    h += '<p class="cG">✔ A CHAP login is already saved on this server for that target (user <b>' + esc(t.user || "?") + '</b>). It is used, and nothing is typed.</p>' +
      '<p class="hint">The guide does not overwrite a saved login. To type a new login, remove the old record first: <code>iscsiadm -m node -T ' + esc(A.iqn) + ' -p ' + esc(A.portal) + ' -o delete</code>, then find the targets again.</p>';
  } else if (t && t.stored === "none") {
    h += '<p>A record without authentication is saved on this server for that target. It is used as it is.</p>';
  } else if (t && t.stored === "incomplete") {
    h += '<p class="cR">✘ A record with an incomplete CHAP login is saved on this server for that target.</p>' +
      '<p class="hint">The guide does not overwrite a saved login. Remove the old record, then find the targets again: <code>iscsiadm -m node -T ' + esc(A.iqn) + ' -p ' + esc(A.portal) + ' -o delete</code></p>';
  } else {
    h += choiceHtml("chap_mode", 1, "CHAP - username + password (recommended)", "As set on the Synology: Target › Edit › Authentication") +
      choiceHtml("chap_mode", 0, "No authentication", "Only if CHAP is disabled on the target");
    if (+A.chap_mode === 1) {
      h += fieldHtml("chap_user", "CHAP username", "", "") + fieldHtml("chap_pass", "CHAP password", "Only used for this test. It is sent over the encrypted connection to the installer, never saved and never logged.", "", "", "password");
    }
  }
  const blocked = t && t.connected !== "1" && t.stored === "incomplete";
  h += '<p><button class="btn" id="test"' + (PROBE.status === "busy" || blocked ? " disabled" : "") + ">" + (PROBE.status === "busy" ? '<span class="sp"></span>Logging in and looking at the LUN...' : "Test the connection and look at the LUN") + "</button></p>";
  h += '<div id="probe_res">';
  if (PROBE.status === "busy") h += '<div class="ind"></div>';
  if (PROBE.status === "ok" && PROBE.info) h += '<p class="cG">✔ ' + esc(PROBE.info) + "</p>";
  if (PROBE.status === "ok" && !PROBE.info) h += '<p class="cG">✔ Connected, looked at the LUN and logged out again. Nothing was changed.</p>';
  if (PROBE.fail) h += failHtml(PROBE.fail);
  h += "</div>";
  return h + "</div>";
}
function manualSynologyHtml(){
  let h = '<div class="card">' +
    fieldHtml("portal", "Synology IP address", "The NAS address on your iSCSI network, e.g. 192.168.2.100", "192.168.2.100") +
    fieldHtml("iqn", "Target IQN", "DSM › SAN Manager › iSCSI › Target, e.g. <code>iqn.2000-01.com.synology:DS923.Target-1.2c0d1f17e14</code>", "iqn.2000-01.com.synology:...") +
    '<div class="field"><label>Authentication</label>' +
    choiceHtml("chap_mode", 1, "CHAP - username + password (recommended)", "As set on the Synology: Target › Edit › Authentication") +
    choiceHtml("chap_mode", 0, "No authentication", "Only if CHAP is disabled on the target") + "</div>";
  if (+A.chap_mode === 1) h += fieldHtml("chap_user", "CHAP username", "As set on the Synology (the password is not needed in this mode)", "") + '<p class="hint">The password is asked later, when you start part 2 of the installation.</p>';
  h += '</div><p class="hint">In this mode the guide does not contact the Synology: you type the details and describe the LUN on the next page.</p>';
  if (!DISC.tools_missing) h += '<p><button class="btn sec" id="auto">← Look at my Synology instead</button></p>';
  return h;
}

// ---- the LUN page -----------------------------------------------------------------------
function lunTypeText(sel){
  if (sel.prov === "thin") return '<span class="cG">thin</span> <span class="cD">· space reclamation is on - weekly TRIM gives space back</span>';
  if (sel.prov === "thin-off") return '<span class="cY">thin, space reclamation is OFF</span> <span class="cD">· deleted backups will not free space. DSM › SAN Manager › LUN › Edit</span>';
  if (sel.prov === "thick") return '<span class="cC">thick</span> <span class="cD">· space is reserved on the NAS, TRIM is not needed</span>';
  return '<span class="cD">not reported · ' + (sel.discard === "1" ? "accepts TRIM" : "no TRIM") + "</span>";
}
function lunReportHtml(sel){
  let rows = [["Device", esc(sel.dev) + ' <span class="cD">' + esc(sel.model || "") + "</span>"], ["Size", '<span class="cW">' + esc(sel.size_h) + "</span>"], ["LUN type", lunTypeText(sel)]];
  if (sel.empty === "1") rows.push(["Contents", '<span class="cG">empty - ready to be prepared</span>']);
  else {
    if (sel.mounted_at) rows.push(["Status", '<span class="cC">already mounted on this server at ' + esc(sel.mounted_at) + "</span>"]);
    if (sel.pbs === "1") {
      rows.push(["Contents", '<span class="cY">existing PBS datastore</span> <span class="cD">(' + esc(sel.pbs_sub || "/") + " on the LUN)</span>"], ["Backup groups", esc(sel.groups)]);
      if (sel.latest) rows.push(["Latest backup", esc(sel.latest)]);
      rows.push(["Used space", esc(sel.used)]);
    } else if (sel.node && sel.inspected === "1") {
      rows.push(["Contents", (+sel.files > 0) ? '<span class="cY">' + esc(sel.fs) + " filesystem with data</span> <span class=\"cD\">(" + esc(sel.used) + " used)</span>" : '<span class="cG">empty ' + esc(sel.fs) + " filesystem</span>"]);
    } else if (sel.node) rows.push(["Contents", '<span class="cY">' + esc(sel.fs) + " filesystem (could not be opened read-only)</span>"]);
    if ((sel.other || "").includes("LVM2_member")) rows.push(["Warning", '<span class="cR">LVM found - this LUN may belong to a Proxmox VE or other server!</span>']);
    else if (sel.other) rows.push(["Other", '<span class="cY">unsupported content: ' + esc(sel.other) + "</span>"]);
    else if (!sel.node) rows.push(["Contents", '<span class="cY">partition table without a usable filesystem</span>']);
  }
  let h = '<div class="card"><h3>LUN on ' + esc(tgtShort(A.iqn)) + '</h3><div class="kv">' + rows.map((r) => '<span class="k">' + r[0] + "</span><span>" + r[1] + "</span>").join("") + "</div>";
  if (sel.layout && sel.empty !== "1") h += '<pre class="lay">' + esc(sel.layout) + "</pre>";
  return h + "</div>";
}
function applySel(sel){   // what the guide found -> the answers (the same decisions as the terminal)
  A.lun_known = 1; A.lun_bytes = sel.bytes || ""; A.lun_size_h = sel.size_h || ""; A.lun_num = sel.num || ""; A.lun_count = PROBE.luns.length || 1;
  A.lun_prov = sel.prov || "unknown"; A.lun_discard = +sel.discard ? 1 : 0; A.lun_empty = +sel.empty ? 1 : 0;
  A.probe_pbs = +sel.pbs ? 1 : 0; A.probe_files = +sel.files || 0; A.probe_groups = +sel.groups || 0; A.probe_sub = sel.pbs_sub || "";
  A.mounted_at = sel.mounted_at || ""; A.lun_wwn = sel.wwn || ""; A.lun_serial = sel.serial || "";
  if (sel.mounted_at) { A.disk_action = "mounted"; A.fs = sel.fs || "ext4"; }
  else if (sel.empty === "1") { A.disk_action = "new"; A.fs = (+sel.bytes >= 4398046511104) ? "xfs" : "ext4"; }
  else if (sel.node) { A.disk_action = "keep"; A.fs = sel.fs || "ext4"; }
  else { A.disk_action = "format"; A.fs = (+sel.bytes >= 4398046511104) ? "xfs" : "ext4"; }
}
function fsChoiceHtml(sel){
  const big = sel && +sel.bytes >= 4398046511104, rec = big ? "XFS" : "ext4";
  return '<div class="card"><h3>Choose a filesystem for the backups</h3><p class="help">Both are fully supported for PBS datastores. PBS stores backups as many small &quot;chunk&quot; files - XFS handles that best on large LUNs. ' + (sel ? "Recommended for this " + esc(sel.size_h) + " LUN: <b>" + rec + "</b>." : "") + "</p>" +
    choiceHtml("fs", "ext4", "ext4", "The proven Linux default · easy to repair · can be grown · created with 0% reserved blocks") +
    choiceHtml("fs", "xfs", "XFS", "Built for big volumes and millions of files · very fast to format and check · can be grown, never shrunk · best for LUNs of 4 TB and larger") + "</div>";
}
function lunHtml(){
  if (MANUAL) return manualLunHtml();
  let h = '<h2>LUN &amp; filesystem</h2>';
  if (PROBE.status === "busy") return h + '<div class="card"><div class="busy"><div class="ring"></div><div><b>Looking at the LUN...</b><br><span class="hint">Logging in, reading the LUN read-only, logging out again.</span></div></div><div class="ind"></div></div>';
  if (PROBE.luns.length > 1) {
    const ord = PROBE.luns.slice().sort((a, b) => (+b.free) - (+a.free));
    h += '<div class="card"><h3>This target holds ' + ord.length + ' LUNs</h3><p class="help">Pick the one that should store the backups. LUNs that are free come first. The Synology does not send the LUN name to this server, so size and LUN number identify it. The other LUNs are not touched.</p>';
    for (const l of ord) {
      const key = l.wwn || l.serial || l.num, on = PICK === key;
      h += '<label class="choice ' + (on ? "on" : "") + '"><input type="radio" name="lun" data-lun="' + esc(key) + '"' + (on ? " checked" : "") + '><span><span class="t">' + esc(l.dev) + "  " + esc(l.size_h) + "  (LUN " + esc(l.num || "?") + ")  ·  " + (l.in_use_name ? "in use" : esc(l.state)) + '</span><br><span class="h">' +
        lunNote(l) + " · " + esc(l.model || "?") + " · ID …" + esc((l.wwn || "").slice(-8)) + "</span></span></label>";
    }
    h += "</div>";
  }
  const sel = PROBE.sel;
  if (!sel) return h + (PROBE.luns.length > 1 ? "" : '<div class="card cY">Go back and test the connection first.</div>');
  h += lunReportHtml(sel);
  if (sel.mounted_at) {
    h += '<div class="card"><p class="cG">✔ This LUN is already set up on this server - it will be kept exactly as it is.</p></div>';
  } else if (sel.empty === "1") {
    h += fsChoiceHtml(sel);
  } else {
    h += '<div class="card"><h3>What should happen with it?</h3>';
    if (sel.node) {
      h += '<p class="cY">⚠ ' + (sel.pbs === "1" ? "This LUN already contains backups." : "This LUN is not empty.") + "</p>" +
        choiceHtml("disk_action", "keep", sel.pbs === "1" ? "Keep it and re-attach the existing PBS datastore (recommended)" : "Keep the existing " + esc(sel.fs) + " filesystem and its data", "Nothing on the LUN is erased") +
        choiceHtml("disk_action", "format", '<span class="cR">Format the LUN - erase everything</span>', "Creates a new partition + filesystem", "danger");
    } else {
      h += '<p class="cY">⚠ This LUN contains something this installer cannot use.</p>' +
        choiceHtml("disk_action", "format", '<span class="cR">Format the LUN - erase everything</span>', "Only if you are sure nothing else uses this LUN", "danger") +
        '<p class="hint">Or go back and choose another LUN.</p>';
    }
    if (A.disk_action === "format") h += '<p class="cR">⚠ Formatting permanently deletes EVERYTHING on this ' + esc(sel.size_h) + " LUN." + (sel.pbs === "1" ? " That includes the PBS datastore with " + esc(sel.groups) + " backup group(s)." : "") + '</p><p class="hint">In part 3 you must type ERASE to confirm.</p>';
    h += "</div>";
    if (A.disk_action === "format") h += fsChoiceHtml(sel);
  }
  return h;
}
function manualLunHtml(){
  let h = '<h2>LUN &amp; filesystem</h2><div class="card"><h3>What is the LUN like?</h3>' +
    choiceHtml("disk_action", "new", "A new, empty LUN", "The installer creates a partition and a filesystem") +
    choiceHtml("disk_action", "keep", "A LUN that already holds my PBS backups", "Keep everything and re-attach the datastore") +
    choiceHtml("disk_action", "format", "A LUN I want erased and formatted", "Everything on it is lost", "danger") + "</div>";
  h += '<div class="card"><h3>' + (A.disk_action === "keep" ? "Which filesystem does it have?" : "Choose a filesystem for the backups") + "</h3>" +
    choiceHtml("fs", "ext4", "ext4", A.disk_action === "keep" ? "The existing filesystem is ext4" : "The proven Linux default · easy to repair · can be grown · created with 0% reserved blocks") +
    choiceHtml("fs", "xfs", "XFS", A.disk_action === "keep" ? "The existing filesystem is XFS" : "Built for big volumes and millions of files · very fast to format and check · can be grown, never shrunk · best for LUNs of 4 TB and larger") + "</div>";
  h += '<div class="card"><h3>Provisioning on the Synology</h3>' +
    choiceHtml("lun_prov", "thin", "Thin", "Allocation on the Synology, with space reclamation (weekly TRIM)") +
    choiceHtml("lun_prov", "thick", "Thick", "Space reserved on the Synology, no TRIM needed") + "</div>";
  return h;
}

// ---- the other pages --------------------------------------------------------------------
function render(){
  const st = steps()[cur];
  dots();
  let h = "";
  if (st === "start") {
    h += '<h2>Welcome</h2><div class="card"><h3>This server</h3><div class="kv">' +
      '<span class="k">Hostname</span><span>' + esc(INFO.host || "?") + '</span>' +
      '<span class="k">IP address</span><span>' + esc(INFO.ip || "unknown") + '</span>' +
      '<span class="k">PBS version</span><span>' + (INFO.pbs ? esc(INFO.pbs) : '<span class="cY">not detected - this does not look like a Proxmox Backup Server</span>') + '</span>' +
      '<span class="k">OS</span><span>' + esc(INFO.os || "?") + '</span>' +
      '<span class="k">Installer</span><span>v' + esc(INFO.version || "?") + '</span>' +
      (INFO.drives ? '<span class="k">Drives set up</span><span>' + esc(INFO.drives) + '</span>' : "") +
      (INFO.datastores ? '<span class="k">Datastores</span><span>' + esc(INFO.datastores) + '</span>' : "") +
      '</div></div>';
    h += '<div class="card"><h3>Choose what the installer should do</h3>' +
      (INFO.add === "1" ? "" : optHtml("do_repo", "Switch to the no-subscription repository", "Disables the enterprise repo (needs a paid subscription) and enables the free repo") +
      optHtml("do_upgrade", "Upgrade all packages (apt full-upgrade)", "Recommended on a fresh install - can take a few minutes")) +
      optHtml("do_iscsi", "Connect a Synology iSCSI LUN", "Installs open-iscsi, connects, inspects and mounts the LUN") +
      optHtml("do_ds", "Create a PBS datastore", "Registers the storage in PBS so backups can be stored there") +
      (INFO.add === "1" ? "" : optHtml("do_nag", "Remove the subscription popup", "Optional, off by default: hides the &quot;No valid subscription&quot; message - please consider a subscription") +
      optHtml("do_motd", "Login screen (MOTD dashboard + menu)", "Shown in the terminal when you log in with SSH or the console: live status plus a menu. It does not change the PBS web interface")) +
      '</div><div id="e_start"></div>';
    if (INFO.add === "1") h = '<h2>Add another drive</h2><div class="card bad"><h3>Before you start</h3><p>This connects <b>one more</b> Synology LUN to this server. Choose the LUN with care: if you pick a LUN that already holds data and then choose to format it, that data is erased. Formatting needs you to type <code>ERASE</code>, and the guide checks the size and identity of the LUN first. You can also keep a filesystem that is already there.</p></div>' + h.replace("<h2>Welcome</h2>", "");
  } else if (st === "synology") {
    h += synologyHtml();
  } else if (st === "lun") {
    h += lunHtml();
  } else if (st === "extras") {
    h += '<h2>Mount, datastore, extras</h2>';
    if (+A.do_iscsi && A.disk_action !== "mounted") h += '<div class="card"><h3>Mount path</h3>' +
      fieldHtml("mount_path", "Mount path", "Where the LUN is mounted on this server", INFO.mount_default || "/mnt/synology") + "</div>";
    if (+A.do_iscsi && A.disk_action === "mounted") h += '<div class="card"><h3>Mount path</h3><p>The LUN stays mounted at <code>' + esc(A.mounted_at) + "</code>.</p></div>";
    if (+A.do_ds) {
      const reuse = reuseDs();
      h += '<div class="card"><h3>PBS datastore</h3>' +
        (reuse ? '<p><span class="cG">The existing datastore will be re-attached</span> - all backups stay. Path: <code>' + esc((A.mounted_at || A.mount_path || "(the mount path)") + (A.probe_sub || "")) + "</code></p>" : "") +
        fieldHtml("ds_name", "Datastore name", "3-32 characters: letters, digits, . _ -", INFO.ds_default || "synology-backup",
          '<label class="hint"><input type="checkbox" data-k="ds_skip" data-bool="1"' + (+A.ds_skip ? " checked" : "") + '> If a datastore with this name already exists: keep it and skip this step</label>');
      if (!reuse && +A.do_iscsi && !DSP_OPEN && !A.ds_path) {
        h += '<div class="field"><label>Where the backups are stored</label><p class="help">Directly on the LUN: <code>' + esc((A.mounted_at || A.mount_path || "/mnt/synology") + (A.lun_known && !A.lun_empty && !+A.probe_pbs && A.disk_action === "keep" ? "/pbs-datastore" : "")) + '</code>. That is the mount path above - the same folder, so there is nothing more to fill in.</p>' +
          '<button class="btn sec" id="dspopen">Use a sub-folder instead</button></div>';
      } else if (!reuse) h += fieldHtml("ds_path", "Datastore path (a folder on the LUN)", +A.do_iscsi ? "Must be the mount path or a folder below it, e.g. /mnt/synology/pbs. Clear the field to use the whole LUN again." : "An existing directory - ideally a mounted disk, e.g. /mnt/datastore/backup",
        +A.do_iscsi ? (A.mount_path || "/mnt/synology") + "/pbs" : "/mnt/datastore/backup", +A.do_iscsi ? "" : '<label class="hint"><input type="checkbox" data-k="ds_path_confirm" data-bool="1"' + (+A.ds_path_confirm ? " checked" : "") + '> Use it even if it is not a mount point</label>');
      h += "</div>";
    }
    if (+A.do_iscsi) {
      h += '<div class="card"><h3>Alerts from the monitor</h3><p class="help">The monitor repairs a lost iSCSI connection by itself. It can also tell you when something is wrong - and when it is fixed.</p>' +
        choiceHtml("notify_mode", "none", "No alerts", "The monitor only writes to /var/log/iscsi-monitor.log") +
        choiceHtml("notify_mode", "url", "Push message / webhook", "ntfy.sh, or any URL that accepts a plain POST request") +
        choiceHtml("notify_mode", "mail", "Email", "Sent with this server's sendmail / postfix");
      if (A.notify_mode === "url") h += fieldHtml("notify_url", "Alert URL", "e.g. https://ntfy.sh/my-secret-topic (keep the topic name secret)", "https://");
      if (A.notify_mode === "mail") h += fieldHtml("notify_mail", "Email address", "Where the alerts are sent", "you@example.com");
      h += "</div>";
    }
    if (+A.do_motd) h += '<div class="card"><h3>Login screen</h3><p class="help"><b>Shown in the terminal</b> when you log in as root with SSH or in the VM console - not in the PBS web interface. A live dashboard: server health, the Synology connection, free space and the latest backups. Press <code>m</code> for a menu. It does not affect scp, rsync or scripts.</p>' +
      choiceHtml("motd_mode", "prompt", "Dashboard + menu prompt", "After the dashboard press m for the menu - it waits 5 seconds, then your shell") +
      choiceHtml("motd_mode", "dashboard", "Dashboard only", "Shows the dashboard and your shell right away - the menu is still there as: pbs-menu") +
      choiceHtml("motd_mode", "live", "Live dashboard", "Stays open and refreshes every 3 seconds until you press q") + "</div>";
  } else if (st === "review") {
    h += '<h2>Review</h2><div id="plan"><div class="card">Asking the installer for the plan...</div></div>';
  } else if (st === "install") {
    if (!String(JOB.name).startsWith("part")) JOB = {name:"", status:"idle", plan:[], steps:{}, log:[], next:0, msg:"", ok:null, timer:null, open:false};
    h += installHtml();
  }
  const first = cur === 0, last = st === "review";
  let nav;
  if (st === "install") nav = '<div class="nav"><button class="btn sec" id="quit">Close the guide</button></div>';
  else if (last) nav = '<div class="nav"><button class="btn sec" id="back">← Back</button><button class="btn" id="startinst"' + (PLAN && PLAN.ok ? "" : " disabled") + '>Start the installation →</button><button class="btn sec" id="quit">Close the guide</button></div>';
  else nav = '<div class="nav">' + (first ? "" : '<button class="btn sec" id="back">← Back</button>') + '<button class="btn" id="next">' + (st === "extras" ? "Show the plan →" : "Next →") + "</button></div>";
  const y = $("#scroll").scrollTop;
  $("#main").className = (st !== lastStep) ? ("enter" + (TRANS > 0 ? " in-r" : TRANS < 0 ? " in-l" : "")) : "";
  TRANS = 0;
  lastStep = st;
  $("#main").innerHTML = h;
  $("#navbar").innerHTML = nav;
  $("#scroll").scrollTop = y;
  $("#foot").textContent = "Closing this page or pressing Ctrl+C in the terminal ends the guide. An installation that was started keeps running on the server.";
  bind();
  paintJob();
  heroState();
  if (last) showPlan();
}
// ---- jobs: steps that really run, shown live (also used for the real installation later) ------
function jobIcon(st){ return st === "ok" ? "✔" : st === "fail" ? "✘" : st === "warn" ? "⚠" : st === "skip" ? "–" : st === "run" ? '<span class="sp"></span>' : "○"; }
let PAINTED = {id: null}, JOBSEQ = 0;
function paintJob(){
  heroState();
  const box = $("#jobbox"); if (!box) return;
  if (JOB.status === "idle") { box.innerHTML = ""; PAINTED = {id: null}; return; }
  const total = JOB.plan.length || 1;
  const done = JOB.plan.filter((p) => ["ok","warn","skip"].includes(JOB.steps[p.id])).length;
  const pct = JOB.status === "done" && JOB.ok ? 100 : Math.round((done / total) * 100);
  const steps = JOB.plan.map((p) => { const st = JOB.steps[p.id] || "wait"; return '<li class="js-' + st + '"><span class="ji">' + jobIcon(st) + "</span>" + esc(p.label) + "</li>"; }).join("");
  const msg = JOB.status === "done" ? '<span class="' + (JOB.ok ? "cG" : "cR") + '">' + (JOB.ok ? "✔ " : "✘ ") + esc(JOB.msg) + "</span>" : "";
  const title = (JOB.status === "running" ? '<span class="sp"></span>' : "") + esc(JOB.title || "Working...");
  if (PAINTED.id !== JOB.uid || !box.querySelector("#jlog")) {          // first paint of this job: build the card once
    box.innerHTML = '<div class="card job"><h3 id="jtitle"></h3><div class="jbar"><div class="jfill" id="jfill"></div></div><ul class="jsteps" id="jsteps"></ul>' +
      '<p id="jmsg"></p><details id="jlogbox"' + (JOB.open ? " open" : "") + '><summary>Show details</summary><pre class="jlog" id="jlog"></pre></details></div>';
    PAINTED = {id: JOB.uid, shown: 0};
    const d = $("#jlogbox"); d.addEventListener("toggle", () => { JOB.open = d.open; });
  }
  const card = box.querySelector(".job");
  card.classList.toggle("bad", JOB.status === "done" && !JOB.ok);
  $("#jtitle").innerHTML = title;
  $("#jfill").style.width = pct + "%";
  if ($("#jsteps").innerHTML !== steps) $("#jsteps").innerHTML = steps;
  $("#jmsg").innerHTML = msg;
  const lg = $("#jlog");
  const follow = lg.scrollTop + lg.clientHeight >= lg.scrollHeight - 24;   // only follow the end if the reader is at the end
  const fresh = JOB.log.slice(PAINTED.shown);
  if (fresh.length) { lg.appendChild(document.createTextNode(fresh.join("\n") + "\n")); PAINTED.shown = JOB.log.length; }
  if (follow) lg.scrollTop = lg.scrollHeight;
}
async function runJob(name, title, onDone){
  JOB = {uid:++JOBSEQ, name:name, status:"running", plan:[], steps:{}, log:[], next:0, msg:"", ok:null, timer:null, open:false, title:title};
  paintJob();
  try { await call("job_start", {name:name}); }
  catch (e) { JOB.status = "done"; JOB.ok = false; JOB.msg = e.message; paintJob(); return; }
  while (true) {
    await new Promise((r) => setTimeout(r, 700));
    let r;
    try { r = await call("job_status", {since:JOB.next}); } catch (e) { continue; }
    JOB.next = r.next;
    for (const line of r.lines) {
      const f = line.split("\t");
      if (f[0] === "plan") JOB.plan.push({id:f[1], label:f[2]});
      else if (f[0] === "step") JOB.steps[f[1]] = f[3];
      else if (f[0] === "log") JOB.log.push(f.slice(1).join(" "));
      else if (f[0] === "done") { JOB.ok = f[1] === "ok"; JOB.msg = f.slice(2).join(" "); }
      else if (line) JOB.log.push(line);
    }
    if (r.state === "done") {
      JOB.status = "done";
      if (JOB.ok === null) { JOB.ok = false; JOB.msg = "The step ended unexpectedly. See /var/log/pbs-post-install.log"; }
      paintJob();
      if (onDone) await onDone(JOB.ok);
      return;
    }
    paintJob();
  }
}
async function installTools(){
  if (JOB.status === "running") return;
  document.querySelectorAll("#instl, #manual").forEach((b) => { b.disabled = true; });
  await runJob("install_tools", "Installing the iSCSI tools", async (ok) => {
    if (!ok) return;
    try { INFO = await call("info", {}); } catch (e) {}
    DISC = {status:"idle", targets:[], fail:null, tools_missing:false};
    await findTargets(true);
  });
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function goStep(d){   // slide the current page out, the next one in (direction follows forward / back)
  const m = $("#main");
  if (!window.matchMedia("(prefers-reduced-motion: reduce)").matches) {
    m.classList.add(d > 0 ? "out-l" : "out-r");
    await sleep(420);
  }
  cur += d; TRANS = d; render(); $("#scroll").scrollTop = 0;
}
// the lamps flicker at random, faster while the guide is working, steady red after an error
function ledLoop(el){
  const tick = () => {
    const hero = document.querySelector(".hero");
    if (hero && hero.classList.contains("bad")) { el.style.opacity = "1"; setTimeout(tick, 900); return; }
    const busy = !!(hero && hero.classList.contains("busy"));
    const on = el.style.opacity === "" || el.style.opacity === "1";
    el.style.opacity = on ? String(0.12 + Math.random() * 0.25) : "1";
    const wait = on ? (busy ? 40 + Math.random() * 110 : 70 + Math.random() * 200)
                    : (busy ? 50 + Math.random() * 260 : 150 + Math.random() * 1200);
    setTimeout(tick, wait);
  };
  setTimeout(tick, Math.random() * 1500);
}

function heroState(){
  const h = document.querySelector(".hero"); if (!h) return;
  const busy = JOB.status === "running" || DISC.status === "busy" || PROBE.status === "busy";
  const bad = !busy && ((JOB.status === "done" && JOB.ok === false) || DISC.status === "fail" || !!PROBE.fail);
  h.classList.toggle("busy", busy); h.classList.toggle("bad", bad);
}
// ---- the installation page: parts, one button between them -------------------------------------
function curPart(){ for (let n = 1; n <= 4; n++) { if (RUNS[n] !== "ok") return n; } return 5; }
function partChip(st, built){
  if (!built && st === "idle") return '<span class="chip soon">not built yet</span>';
  return {idle:'<span class="chip wait">waiting</span>', running:'<span class="chip run"><span class="sp"></span>running</span>', ok:'<span class="chip ok">✔ done</span>', fail:'<span class="chip bad">✘ failed</span>', interrupted:'<span class="chip bad">✘ interrupted</span>'}[st] || "";
}
function part4Text(){
  const l = ["installs the monitor (a cron job that repairs the connection by itself) and makes PBS start after the disk is mounted"];
  if (+A.do_ds) l.push(A.ds_skip ? "keeps the existing datastore" : "creates the datastore '" + esc(A.ds_name) + "'");
  if (+A.do_nag) l.push("removes the subscription popup");
  if (+A.do_motd) l.push("adds the login screen (" + ({prompt:"dashboard + menu prompt", dashboard:"dashboard only", live:"live dashboard"}[A.motd_mode] || A.motd_mode) + ")");
  return "Part 4 " + l.join(", ") + ".";
}
function diskPlanText(){   // plain words: what part 3 will do to the disk
  const sz = esc(A.lun_size_h || "the");
  if (A.disk_action === "format") return '<span class="cR">ERASE everything on the ' + sz + " LUN</span>, create a new partition and format it as " + esc(A.fs) + ", then add it to fstab and mount it at " + esc(A.mount_path) + ".";
  if (A.disk_action === "new") return "The " + sz + " LUN is empty: create a partition, format it as " + esc(A.fs) + ", add it to fstab and mount it at " + esc(A.mount_path) + ".";
  if (A.disk_action === "mounted") return "The LUN is already mounted. Nothing is formatted; the fstab line is checked.";
  return "Keep the existing filesystem and its data. Nothing is erased; it is added to fstab and mounted at " + esc(A.mount_path) + ".";
}
function okStartNow(cp){ return RUN_ACK && (cp !== 2 || +A.chap_mode !== 1 || !!PW) && (cp !== 3 || A.disk_action !== "format" || ERASE_TXT === "ERASE"); }
function installHtml(){
  const cp = curPart();
  let h = '<h2>Installation</h2><div class="card"><h3>How this works</h3><p class="help">The installation runs in 4 parts. After each part you decide when to continue. It runs on the server itself, so it keeps going if you close this page or the terminal - start the guide again to follow it.</p></div>';
  h += '<div class="card"><h3>The parts</h3><ol class="parts">';
  for (let n = 1; n <= 4; n++) {
    const pi = PART_INFO[n];
    h += '<li class="' + (n === cp ? "now" : "") + '"><div class="ph"><b>Part ' + n + " · " + esc(pi.title) + "</b> " + partChip(RUNS[n], pi.built) + '</div><div class="pt2">' + esc(pi.text) + "</div></li>";
  }
  h += "</ol></div>";
  h += '<div id="jobbox"></div>';
  if (cp <= 4) {
    const pi = PART_INFO[cp], st = RUNS[cp];
    if (!pi.built) {
      h += '<div class="card"><h3>Part ' + cp + " is not available in this version</h3><p>" + (cp === 3 ? "Parts 1 and 2 are finished and the Synology LUN is connected." : "The earlier parts are finished.") + " You can close the guide now - nothing else will happen.</p></div>";
    } else if (st === "idle" || st === "fail" || st === "interrupted") {
      h += '<div class="card"><h3>' + (st === "idle" ? "Start part " + cp : "Run part " + cp + " again") + "</h3>" +
        '<div class="opt"><input type="checkbox" id="runack"' + (RUN_ACK ? " checked" : "") + '><label for="runack"><span class="t">I understand that this changes the server</span><br><span class="h">' + (cp === 4 ? part4Text() : cp === 3 ? diskPlanText() : cp === 2 ? "Part 2 saves the CHAP login on this server and logs in to the Synology. The disk itself is not changed yet." : "Part 1 changes the repository settings and installs and upgrades packages. It cannot simply be undone.") + '</span></label></div>' +
        (cp === 2 && +A.chap_mode === 1 ? '<div class="field"><label for="runpw">CHAP password for ' + esc(A.chap_user || "the user") + '</label><input type="password" id="runpw" autocomplete="off" value="' + esc(PW) + '"><p class="help">Sent over the encrypted connection straight to the installer. It is never saved to disk and never logged.</p></div>' : "") +
        (cp === 3 && A.disk_action === "format" ? '<div class="field"><label for="runerase">Type <b class="cR">ERASE</b> to confirm that everything on the LUN is deleted</label><input type="text" id="runerase" autocomplete="off" spellcheck="false" value="' + esc(ERASE_TXT) + '"><p class="help">Part 3 only starts when this says exactly ERASE.</p></div>' : "") +
        '<p><button class="btn" id="runstart"' + (okStartNow(cp) ? "" : " disabled") + ">" + (st === "idle" ? "Start part " + cp : "Run part " + cp + " again") + " →</button></p></div>";
    } else if (st === "running") {
      h += '<div class="card"><p class="hint">Part ' + cp + " is running on the server. You can close this page - the installation continues.</p></div>";
    }
  } else {
    h += '<div class="card"><h3>✔ The installation is complete</h3><p>Open the Proxmox Backup web interface at <b>https://' + esc(location.hostname) + ':8007</b>' + (+A.do_ds && A.ds_name ? ". In Proxmox VE add it as storage: Datacenter › Storage › Add › Proxmox Backup Server, datastore <b>" + esc(A.ds_name) + "</b>. The fingerprint is in the log of part 4 (Show details)." : ".") + " A reboot is advised if part 1 upgraded system packages. You can close the guide now.</p><p><button class=\'btn\' id=\'addanother\'>Add another drive</button></p></div>";
  }
  const nx = cp > 4 ? 0 : cp + 1;
  if (cp <= 4 && RUNS[cp] === "ok" && cp < 4) { /* the next part is shown above as the current one */ }
  return h;
}
function applyLines(lines){
  for (const line of lines) {
    const f = line.split("\t");
    if (f[0] === "plan") JOB.plan.push({id:f[1], label:f[2]});
    else if (f[0] === "step") { if (!JOB.plan.find((x) => x.id === f[1])) JOB.plan.push({id:f[1], label:f[2]}); JOB.steps[f[1]] = f[3]; }
    else if (f[0] === "log") JOB.log.push(f.slice(1).join(" "));
    else if (f[0] === "done") { JOB.ok = f[1] === "ok"; JOB.msg = f.slice(2).join(" "); if (!JOB.ok) for (const k of Object.keys(JOB.steps)) if (JOB.steps[k] === "run") JOB.steps[k] = "fail"; }
    else if (f[0] === "exit") { if (JOB.ok === null) { JOB.ok = false; JOB.msg = "The installer process ended (exit code " + f[1] + ") without finishing the part. See /var/log/pbs-post-install.log"; } }
    else if (line) JOB.log.push(line);
  }
}
async function followPart(n, startNow){
  JOB = {uid:++JOBSEQ, name:"part" + n, status:"running", plan:[], steps:{}, log:[], next:0, msg:"", ok:null, timer:null, open:false, title:"Part " + n + " · " + PART_INFO[n].title};
  if (startNow) {
    try { await call("run_start", {part:n, answers:Object.assign({}, A, {erase: n === 3 ? ERASE_TXT : ""}), secret:(n === 2 && +A.chap_mode === 1) ? PW : ""}); }
    catch (e) { JOB.status = "done"; JOB.ok = false; JOB.msg = e.message; RUNS[n] = "fail"; render(); return; }
  }
  RUNS[n] = "running"; render();
  while (true) {
    let r;
    try { r = await call("run_status", {part:n, since:JOB.next}); } catch (e) { await sleep(1500); continue; }
    JOB.next = r.next; applyLines(r.lines);
    if (r.state !== "running") {
      JOB.status = "done";
      if (r.state === "interrupted" && JOB.ok === null) { JOB.ok = false; JOB.msg = "The installation was interrupted before it finished (the server may have been restarted). Run the part again."; }
      if (JOB.ok === null) JOB.ok = r.state === "ok";
      RUNS[n] = JOB.ok ? "ok" : (r.state === "interrupted" ? "interrupted" : "fail");
      render(); return;
    }
    paintJob();
    await sleep(800);
  }
}

function resetProbe(){ PROBE = {status:"idle", fail:null, luns:[], sel:null, info:""}; PICK = ""; A.lun_known = 0; }
function bind(){
  document.querySelectorAll("[data-k]").forEach((el) => {
    const k = el.dataset.k;
    if (el.type === "radio") el.addEventListener("change", () => {
      A[k] = ["chap_mode"].includes(k) ? +el.value : el.value;
      if (k === "chap_mode") resetProbe();
      render();
    });
    else if (el.type === "checkbox") el.addEventListener("change", () => { A[k] = el.checked ? 1 : 0; if (el.dataset.bool && k.startsWith("do_")) dots(); if (k === "ds_skip") validate("ds_name"); if (k === "ds_path_confirm") validate("ds_path"); });
    else {
      el.addEventListener("input", () => { if (k === "chap_pass") PW = el.value; else A[k] = el.value; if (k === "portal" || k === "iqn" || k === "chap_user" || k === "chap_pass") { if (PROBE.status === "ok" || PROBE.fail) { resetProbe(); const r = $("#probe_res"); if (r) r.innerHTML = ""; } } });
      el.addEventListener("blur", () => { if (k !== "chap_pass") validate(k); });
    }
  });
  document.querySelectorAll("[data-tgt]").forEach((el) => el.addEventListener("change", () => {
    resetProbe();
    if (el.dataset.tgt === "__manual") { MANUAL_IQN = true; A.iqn = ""; A.chap_mode = 1; }
    else {
      MANUAL_IQN = false; A.iqn = el.dataset.tgt;
      const t = selTarget();
      A.chap_mode = (t && (t.connected === "1" || t.stored === "chap")) ? 2 : (t && t.stored === "none") ? 0 : 1;
      if (A.chap_mode === 2 && t && t.user) A.chap_user = t.user;
    }
    render();
    const t2 = MANUAL_IQN ? null : selTarget();
    if (t2 && t2.connected === "1") runProbe();      // already connected: look at the LUN at once (read-only, the session is kept)
  }));
  document.querySelectorAll("[data-lun]").forEach((el) => el.addEventListener("change", () => pickLun(el.dataset.lun)));
  const dso = $("#dspopen"); if (dso) dso.onclick = () => { DSP_OPEN = true; render(); };
  const ib = $("#instl"); if (ib) ib.onclick = installTools;
  const si = $("#startinst"); if (si) si.onclick = () => goStep(1);
  const okStart = () => okStartNow(curPart());
  const re = $("#runerase"); if (re) re.addEventListener("input", () => { ERASE_TXT = re.value; const b2 = $("#runstart"); if (b2) b2.disabled = !okStart(); });
  const ra = $("#runack"); if (ra) ra.onchange = () => { RUN_ACK = ra.checked; const b2 = $("#runstart"); if (b2) b2.disabled = !okStart(); };
  const rp = $("#runpw"); if (rp) rp.addEventListener("input", () => { PW = rp.value; const b2 = $("#runstart"); if (b2) b2.disabled = !okStart(); });
  const aa = $("#addanother"); if (aa) aa.onclick = async () => { aa.disabled = true; try { await call("add_another", {}); location.reload(); } catch (e) { aa.disabled = false; aa.textContent = "Could not start: " + e.message; } };
  const rs = $("#runstart"); if (rs) rs.onclick = () => { if (okStart()) { RUN_ACK = false; followPart(curPart(), true); } };
  const n = $("#next"), b = $("#back"), q = $("#quit"), f = $("#find"), t = $("#test"), m = $("#manual"), au = $("#auto");
  if (n) n.onclick = next;
  if (b) b.onclick = () => { if (cur > 0) goStep(-1); };
  if (q) q.onclick = quitGuide;
  if (f) f.onclick = findTargets;
  if (t) t.onclick = () => runProbe();
  if (m) m.onclick = () => { MANUAL = true; render(); };
  if (au) au.onclick = () => { MANUAL = false; render(); };
}
async function validate(f){
  try {
    const r = await call("check", {answers:A, field:f});
    delete ERR[f]; delete WARN[f];
    if (!r.ok) ERR[f] = {error:r.error, hint:r.hint};
    else if (r.warn) WARN[f] = r.warn;
    if (r.norm && (f === "mount_path" || f === "portal" || f === "ds_path")) {
      A[f] = r.norm; const el = $("#f_" + f); if (el) el.value = r.norm;
    }
    const e = $("#e_" + f); if (e) e.innerHTML = msgHtml(f);
    return r.ok;
  } catch (e) { const el = $("#e_" + f); if (el) el.innerHTML = '<div class="err">✘ ' + esc(e.message) + "</div>"; return false; }
}
async function findTargets(auto){
  if (!(await validate("portal"))) return;
  DISC = {status:"busy", targets:[], fail:null, tools_missing:false}; resetProbe(); A.iqn = ""; MANUAL_IQN = false; render();
  try {
    const r = await call("discover", {answers:A});
    DISC = {status: r.ok ? "ok" : "fail", targets:r.targets || [], fail:r.fail, tools_missing:!!r.tools_missing};
    if (r.ok && DISC.targets.length === 1) { MANUAL_IQN = false; A.iqn = DISC.targets[0].iqn; const t = selTarget(); A.chap_mode = (t.connected === "1" || t.stored === "chap") ? 2 : (t.stored === "none") ? 0 : 1; if (A.chap_mode === 2 && t.user) A.chap_user = t.user; }
  } catch (e) { DISC = {status:"fail", targets:[], fail:{title:"Could not ask the installer", detail:e.message}, tools_missing:false}; }
  render();
  const t3 = A.iqn ? selTarget() : null;
  if (t3 && t3.connected === "1") runProbe();
}
function probeAnswers(){ const a = Object.assign({}, A); if (+A.chap_mode === 1 && PW) a.chap_pass = PW; if (PICK) { const l = PROBE.luns.find((x) => (x.wwn || x.serial || x.num) === PICK); if (l) { a.lun_wwn = l.wwn || ""; a.lun_serial = l.serial || ""; a.lun_num = l.num || ""; } } return a; }
async function runProbe(){
  if (+A.chap_mode === 1) { const ok = await validate("chap_user"); if (!ok) return; }
  const body = probeAnswers();   // built first: it needs the LUN list of the previous probe
  const keep = PICK;
  PROBE = {status:"busy", fail:null, luns:[], sel:null, info:""}; render();
  PICK = keep;
  try {
    const r = await call("probe", {answers:body});
    PROBE = {status: r.ok ? "ok" : "fail", fail:r.fail, luns:r.luns || [], sel:r.sel, info:r.info || ""};
    if (r.tools_missing) { DISC.tools_missing = true; PROBE.fail = {title:"The iSCSI tools are not installed", detail:"Type the details yourself instead."}; }
    if (PROBE.sel) { PICK = PROBE.sel.wwn || PROBE.sel.serial || PROBE.sel.num; applySel(PROBE.sel); }
  } catch (e) { PROBE = {status:"fail", fail:{title:"Could not ask the installer", detail:e.message}, luns:[], sel:null, info:""}; }
  render();
}
async function pickLun(key){
  PICK = key; PROBE.sel = null; A.lun_known = 0; render();
  await runProbe();
}
async function next(){
  const btn = $("#next"); if (btn) btn.disabled = true;
  const st = steps()[cur];
  let ok = true;
  for (const f of fieldsFor(st)) { if (!(await validate(f))) ok = false; }
  if (btn) btn.disabled = false;
  if (!ok) { const bad = document.querySelector(".err"); if (bad) bad.scrollIntoView({block:"center"}); return; }
  if (st === "start" && !(+A.do_repo || +A.do_upgrade || +A.do_iscsi || +A.do_ds || +A.do_nag || +A.do_motd)) {
    $("#e_start").innerHTML = '<div class="err">✘ Nothing selected - pick at least one option.</div>'; return;
  }
  if (st === "synology" && !MANUAL && PROBE.status !== "ok") {
    PROBE.fail = {title:"Test the connection first", detail:"Press \"Test the connection and look at the LUN\" so the guide can see the LUN. Or choose to type the details yourself."};
    render(); return;
  }
  if (st === "lun" && !MANUAL && !PROBE.sel) { return; }
  await goStep(1);
}
async function showPlan(){
  try {
    const p = await call("plan", {answers:A});
    PLAN = p;
    let h = "";
    if (!p.ok) {
      h = '<div class="card"><h3 class="cR">Something needs another look</h3>' + p.errors.map((e) => '<div class="err">✘ ' + esc(e.field) + ": " + esc(e.error) + (e.hint ? ' <span class="hint">' + esc(e.hint) + "</span>" : "") + "</div>").join("") +
        '<p class="hint">Use Back to change it.</p></div>';
    } else {
      h = '<div class="card"><h3>Your plan</h3><div class="kv">' + p.rows.map((r) => '<span class="k">' + esc(r[0]) + "</span><span>" + fmt(r[1]) + "</span>").join("") + "</div>" +
        p.warns.map((w) => '<div class="warn">⚠ ' + esc(w.warn) + "</div>").join("") + "</div>" +
        '<div class="card"><h3>What the installer would do, in this order</h3><ol class="plan">' + p.steps.map((s) => "<li>" + fmt("would " + s) + "</li>").join("") + "</ol>" +
        (p.steps.length ? "" : "<p>Nothing would be done with these answers.</p>") + "</div>" +
        '<p class="hint">This plan follows your answers. The real run checks every step as it goes and stops if something is wrong.' +
        (A.lun_known ? " The Synology was looked at and logged out of again; nothing was changed." : " The Synology was not contacted and the LUN is what you described; the real run tests the connection and looks at the LUN first.") +
        (INFO.tools_missing ? " The iSCSI tools are not installed on this server yet (" + esc(INFO.tools_missing) + "): the real run installs them first." : "") + "</p>" +
        '<div class="card done-ok"><svg class="chk" viewBox="0 0 48 48"><circle cx="24" cy="24" r="22"></circle><path d="M14 25l7 7 13-15"></path></svg><div><p class="big">The plan is ready. Nothing has been changed yet.</p><p class="hint">Press Start the installation to begin. It runs in 4 parts, with a button between them.</p></div></div>';
    }
    $("#plan").innerHTML = h;
    const sb = $("#startinst"); if (sb) sb.disabled = !p.ok;
  } catch (e) { $("#plan").innerHTML = '<div class="card err">✘ ' + esc(e.message) + "</div>"; }
}
async function quitGuide(){
  PW = "";
  let changed = "";
  try { const q = await call("quit", {}); changed = q.changed || ""; } catch (e) {}
  closed = true;
  $("#main").innerHTML = '<div class="card"><h3>Guide closed</h3><p class="big">✔ ' + (changed === "install" ? "The guide is closed. Parts of the installation have been run on this server; one that is still running keeps going - start the guide again to follow it." : changed ? "Only the iSCSI tools were installed. Nothing else was changed." : "Nothing was changed on this server.") + '</p><p>You can close this tab. To run the real installer, use the terminal: <code>pbs-post-install.sh</code></p></div>';
  $("#dots").innerHTML = ""; $("#foot").textContent = "";
}
(async function init(){
  const wrapEl = document.querySelector(".wrap");   // safety net: nothing may scroll the header out of view
  wrapEl.addEventListener("scroll", () => { wrapEl.scrollTop = 0; });
  window.addEventListener("scroll", () => { window.scrollTo(0, 0); });
  if (window.matchMedia("(prefers-reduced-motion: reduce)").matches) document.querySelectorAll(".art animateMotion").forEach((e) => e.remove());
  else document.querySelectorAll(".art .led").forEach(ledLoop);
  try { INFO = await call("info", {}); } catch (e) { $("#main").innerHTML = '<div class="card err">✘ ' + esc(e.message) + "</div>"; return; }
  let ov = null;
  try { ov = await call("run_overview", {}); } catch (e) {}
  if (INFO.add === "1") { A.do_repo = 0; A.do_upgrade = 0; A.do_nag = 0; A.do_motd = 0; }
  A.mount_path = INFO.mount_default || "/mnt/synology";
  A.ds_name = INFO.ds_default || "synology-backup";
  if (["prompt","dashboard","live"].includes(INFO.motd_mode)) A.motd_mode = INFO.motd_mode;
  if (ov && ov.answers && Object.values(ov.parts).some((v) => v !== "idle")) {   // an installation was started earlier: follow it
    Object.assign(A, ov.answers);
    for (const k of Object.keys(ov.parts)) RUNS[k] = ov.parts[k];
    cur = steps().indexOf("install"); lastStep = "install";
    render();
    const n = Object.keys(ov.parts).map(Number).filter((k) => ov.parts[k] !== "idle").pop();
    if (n) followPart(n, false);
    return;
  }
  render();
})();
</script></body></html>'''


if __name__ == "__main__":
    main()
WEB_GUIDE_PY_EOF
}

# The control panel's Python server (read-only live overview, phase 1)
web_panel_py() {
    cat <<'WEB_PANEL_PY_EOF'
# PBS Post-Install control panel - a read-only live overview in the browser (standard library only).
# Started by:  pbs-post-install.sh --panel
# Phase 1 looks. Phase 2 adds a few safe buttons (check and repair, restart PBS, TRIM). Every button asks first,
# runs one fixed command (never anything typed in the page) and shows the result.
import glob
import hmac
import html
import json
import os
import re
import secrets
import shlex
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SCRIPT, IP, VERSION, PORT0 = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
CERT, KEY = "/etc/proxmox-backup/proxy.pem", "/etc/proxmox-backup/proxy.key"
IDLE_SECONDS = 30 * 60        # closes itself after 30 minutes without a visible page
MAX_SECONDS = 3 * 60 * 60     # ... and after 3 hours at the latest
TOKEN = secrets.token_urlsafe(24)
START = time.time()
STATE = {"last": time.time(), "bad": 0, "secure": False}
MON_LOG = "/var/log/iscsi-monitor.log"
SERVICES = ["proxmox-backup", "proxmox-backup-proxy", "iscsid", "cron", "fstrim.timer"]
OFF_DIR, PBM, DS_CFG = "/var/lib/pbs-post-install/offsite", "proxmox-backup-manager", "/etc/proxmox-backup/datastore.cfg"
if os.environ.get("PBS_PANEL_TEST"):          # the tests point these at fake folders
    OFF_DIR, PBM, DS_CFG = os.environ["PBS_PANEL_TEST_OFF"], os.environ["PBS_PANEL_TEST_PBM"], os.environ["PBS_PANEL_TEST_DS"]
APT_SRC = ["/etc/apt/sources.list", "/etc/apt/sources.list.d"]
if os.environ.get("PBS_PANEL_TEST"):
    APT_SRC = [x for x in os.environ.get("PBS_PANEL_TEST_APT", "").split(":") if x]
PROBLEM_RE = re.compile(r"Failed|failed|Repairing|read-only|no answer|state is|REJECTED")


def sh(*args, timeout=6):
    """Run one fixed command (never through a shell). Returns (rc, stdout)."""
    try:
        r = subprocess.run(list(args), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, timeout=timeout, text=True, errors="replace")
        return r.returncode, r.stdout
    except (OSError, subprocess.SubprocessError):
        return 127, ""


def read(path, default=""):
    try:
        with open(path, errors="replace") as f:
            return f.read()
    except OSError:
        return default


def assign(text, name):
    m = re.search(r"^%s=(.*)$" % re.escape(name), text, re.M)
    if not m:
        return ""
    try:
        parts = shlex.split(m.group(1))
        return parts[0] if parts else ""
    except ValueError:
        return m.group(1).strip("'\"")


def host_info():
    up = float(read("/proc/uptime", "0 0").split()[0] or 0)
    load = read("/proc/loadavg", "0 0 0").split()[:3]
    mem = {}
    for line in read("/proc/meminfo").splitlines():
        k, _, v = line.partition(":")
        mem[k] = int(v.split()[0]) * 1024 if v.split() else 0
    total, avail = mem.get("MemTotal", 0), mem.get("MemAvailable", 0)
    try:
        du = shutil.disk_usage("/")
        sysdisk = {"total": du.total, "used": du.used}
    except OSError:
        sysdisk = {"total": 0, "used": 0}
    os_name = ""
    for line in read("/etc/os-release").splitlines():
        if line.startswith("PRETTY_NAME="):
            os_name = line.split("=", 1)[1].strip('"')
    _, pbs = sh("dpkg-query", "-W", "-f=${Version}", "proxmox-backup-server")
    return {"hostname": socket.gethostname(), "ip": IP, "uptime": up, "load": load, "cores": os.cpu_count() or 1,
            "mem_total": total, "mem_used": max(total - avail, 0), "sysdisk": sysdisk,
            "kernel": os.uname().release, "os": os_name, "pbs": pbs.strip(), "installer": VERSION}


def sessions():
    """iscsiadm -m session -P 3 -> {target: {state, disks}}"""
    out = {}
    rc, txt = sh("iscsiadm", "-m", "session", "-P", "3", timeout=8)
    if rc != 0:
        return out
    cur = None
    for line in txt.splitlines():
        s = line.strip()
        if s.startswith("Target:"):
            cur = s.split()[1]
            out[cur] = {"state": "", "disks": []}
        elif cur and s.startswith("iSCSI Session State:"):
            out[cur]["state"] = s.split(":", 1)[1].strip()
        elif cur and s.startswith("Attached scsi disk"):
            m = re.match(r"Attached scsi disk (\S+)", s)
            if m:
                out[cur]["disks"].append(m.group(1))
    return out


PREV = {}
RATES = {}
IO_LOCK = threading.Lock()


def io_rates(disk):
    """Throughput and average latency from /sys/block/<disk>/stat, since the last time we looked."""
    f = read("/sys/block/%s/stat" % disk).split()
    if len(f) < 8:
        return None
    rd_io, rd_sec, rd_ms, wr_io, wr_sec, wr_ms = int(f[0]), int(f[2]), int(f[3]), int(f[4]), int(f[6]), int(f[7])
    now = time.time()
    with IO_LOCK:
        p = PREV.get(disk)
        if p and now - p[0] < 1.0:
            return RATES.get(disk)
        PREV[disk] = (now, rd_io, rd_sec, rd_ms, wr_io, wr_sec, wr_ms)
        if not p:
            return None
        dt = max(now - p[0], 0.001)
        dr_io, dw_io = rd_io - p[1], wr_io - p[4]
        r = {"read": max(rd_sec - p[2], 0) * 512 / dt, "write": max(wr_sec - p[5], 0) * 512 / dt,
             "rlat": (rd_ms - p[3]) / dr_io if dr_io > 0 else 0.0,
             "wlat": (wr_ms - p[6]) / dw_io if dw_io > 0 else 0.0}
        RATES[disk] = r
        return r


def lun_type(disk):
    """Same rule as lun_provisioning() in the script: thick | thin | thin-off | unknown."""
    vpd = b""
    try:
        with open("/sys/block/%s/device/vpd_pgb2" % disk, "rb") as f:
            vpd = f.read(8)
    except OSError:
        pass
    kind = (vpd[6] & 7) if len(vpd) > 6 else 0     # 1 = thick (resource provisioned), 2 = thin
    mode = ""
    for p in glob.glob("/sys/block/%s/device/scsi_disk/*/provisioning_mode" % disk):
        mode = read(p).strip()
        break
    if kind == 1:
        return "thick"
    if mode == "unmap":
        return "thin"
    if kind == 2:
        return "thin-off"
    return "thick" if mode else "unknown"


def cron_has(script):
    rc, txt = sh("crontab", "-l")
    return rc == 0 and script in txt


LAST_TYPE = {}


def drives():
    sess = sessions()
    out = []
    cutoff = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(time.time() - 86400))
    log_lines = read(MON_LOG).splitlines()
    recent = [l for l in log_lines if l[:19] >= cutoff]
    for script in sorted(glob.glob("/usr/local/bin/check-iscsi-session-*.sh")):
        txt = read(script)
        target, portal, mnt = assign(txt, "TARGET"), assign(txt, "PORTAL"), assign(txt, "MOUNT_PATH")
        state_file = assign(txt, "STATE_FILE")
        name = os.path.basename(script)[len("check-iscsi-session-"):-3]
        d = {"name": name, "target": target, "portal": portal, "mount": mnt, "session": "", "mounted": False,
             "device": "", "fstype": "", "rw": None, "total": 0, "used": 0, "type": "unknown",
             "io": None, "cron": cron_has(script), "last_check": None}
        s = sess.get(target)
        d["session"] = s["state"] if s else "NO SESSION"
        rc, fm = sh("findmnt", "-nro", "SOURCE,FSTYPE,OPTIONS", "-M", mnt)
        if rc == 0 and fm.strip():
            src, fst, opts = (fm.split() + ["", "", ""])[:3]
            d.update(mounted=True, device=src, fstype=fst, rw="rw" in opts.split(","))
            try:
                du = shutil.disk_usage(mnt)
                d["total"], d["used"] = du.total, du.used
            except OSError:
                pass
            rc2, pk = sh("lsblk", "-no", "PKNAME", src)
            disk = (pk.split() or [os.path.basename(src)])[0] if rc2 == 0 else os.path.basename(src)
            d["type"] = lun_type(disk)
            LAST_TYPE[name] = d["type"]
            d["io"] = io_rates(disk)
        elif name in LAST_TYPE:
            d["type"] = LAST_TYPE[name]
        if state_file and os.path.exists(state_file):
            d["last_check"] = max(time.time() - os.stat(state_file).st_mtime, 0)
        out.append(d)
    return out, len(recent), sum(1 for l in recent if PROBLEM_RE.search(l)), log_lines[-14:]


def datastores(drv=()):
    rc, txt = sh("proxmox-backup-manager", "datastore", "list", "--output-format", "json", timeout=10)
    res = []
    if rc != 0:
        return res
    try:
        for ds in json.loads(txt):
            path = ds.get("path", "")
            e = {"name": ds.get("name", "?"), "path": path, "total": 0, "used": 0, "missing": False}
            if any(not d["mounted"] and d["mount"] and (path == d["mount"] or path.startswith(d["mount"].rstrip("/") + "/")) for d in drv):
                e["missing"] = True            # the drive is gone: do not show the system disk's numbers instead
                res.append(e)
                continue
            try:
                du = shutil.disk_usage(path)
                e["total"], e["used"] = du.total, du.used
            except OSError:
                pass
            res.append(e)
    except (ValueError, AttributeError):
        pass
    return res


def services():
    return [{"name": n, "active": sh("systemctl", "is-active", n)[1].strip() == "active"} for n in SERVICES]


OFFC = {"t": 0.0, "data": [], "busy": False, "cache": {}}
OFF_LOCK = threading.Lock()


def offsite_refresh():
    try:
        r = subprocess.run(["bash", SCRIPT, "--web-offsite-status"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, timeout=40, text=True)
        data = json.loads(r.stdout or "[]")
        if not isinstance(data, list):
            data = []
    except (OSError, subprocess.SubprocessError, ValueError):
        data = []
    cache = {}
    try:
        r = subprocess.run(["bash", SCRIPT, "--web-offsite-cache"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, timeout=20, text=True)
        c = json.loads(r.stdout or "{}")
        if isinstance(c, dict):
            cache = c
    except (OSError, subprocess.SubprocessError, ValueError):
        cache = {}
    with OFF_LOCK:
        OFFC.update(t=time.time(), data=data, busy=False, cache=cache)


TASK_LOG = os.path.join(os.environ.get("TASK_DIR", "/var/log/proxmox-backup/tasks"), "archive")
JOBSC = {"t": 0.0, "log": False, "jobs": [], "alerts": {"mode": "none", "where": ""}}


def jobs_get():
    """The jobs that did not go well, from the same check as the login screen (read again at most every 15 seconds)."""
    if time.time() - JOBSC["t"] > 15:
        jobs, al = [], {"mode": "none", "where": ""}
        for ln in sh("bash", SCRIPT, "--web-jobs", timeout=15)[1].splitlines():
            f = ln.split("|", 5)
            if f[0] == "alerts" and len(f) >= 3:
                al = {"mode": f[1], "where": f[2]}
            elif f[0] in ("bad", "warn") and len(f) == 6 and f[3].isdigit():
                jobs.append({"level": f[0], "kind": f[1], "what": f[2], "age": int(f[3]), "offsite": f[4], "status": f[5]})
        JOBSC.update(t=time.time(), log=os.access(TASK_LOG, os.R_OK), jobs=jobs, alerts=al)
    return JOBSC["jobs"]


def job_text(j):
    what = ("offsite copy %s: " % j["offsite"] if j["offsite"] else "") + "%s %s" % (j["kind"], j["what"])
    if j["level"] == "warn" or j["kind"] == "datastore":
        return "%s %s" % (what, ("is " if j["kind"] == "datastore" else "") + j["status"])
    h = j["age"] // 3600
    return "%s failed %s (%s)" % (what, "less than an hour ago" if h < 1 else "%d h ago" % h if h < 48 else "%d days ago" % (h // 24), j["status"][:80])


def offsite_get():
    """The offsite copies and their state. Refreshed in the background at most every 30 seconds, so the page never waits for PBS."""
    with OFF_LOCK:
        if not OFFC["busy"] and time.time() - OFFC["t"] > 30:
            OFFC["busy"] = True
            threading.Thread(target=offsite_refresh, daemon=True).start()
        return list(OFFC["data"])


def offsite_cache_get():
    with OFF_LOCK:
        return dict(OFFC["cache"])


def apt_sources_state():
    """Which Proxmox package sources for PBS are switched on: (free, enterprise). Reads the APT files only."""
    texts = []
    for base in APT_SRC:
        if os.path.isdir(base):
            for fn in sorted(os.listdir(base)):
                if fn.endswith((".list", ".sources")):
                    texts.append(read(os.path.join(base, fn)))
        else:
            texts.append(read(base))
    free = ent = False
    for t in texts:
        for st in re.split(r"\n\s*\n", t):
            if re.search(r"^Enabled:\s*(no|false)\s*$", st, re.M | re.I):
                continue
            uris = " ".join(re.findall(r"^URIs:\s*(.*)$", st, re.M) + re.findall(r"^deb\s+(.*)$", st, re.M))
            free = free or "download.proxmox.com/debian/pbs" in uris
            ent = ent or "enterprise.proxmox.com/debian/pbs" in uris
    return free, ent


def local_stores():
    """Names of the datastores that are not S3 (only those can be copied)."""
    names, cur, s3 = [], None, set()
    try:
        for ln in open(DS_CFG):
            m = re.match(r"datastore:\s*(\S+)", ln)
            if m:
                cur = m.group(1)
                names.append(cur)
            elif cur and re.match(r"\s+backend\s", ln):
                s3.add(cur)
    except OSError:
        pass
    return [n for n in names if n not in s3]


OFF_RE = {
    "name": (r"[a-z][a-z0-9-]{3,19}", "The name must be 4-20 characters: lowercase letters, digits and -, starting with a letter."),
    "bucket": (r"[a-z0-9][a-z0-9-]{4,48}[a-z0-9]", "The bucket name is not accepted: use only small letters (a-z), digits and -, 6-50 characters (PBS refuses capital letters)."),
    "host": (r"s3\.[a-z0-9-]+\.backblazeb2\.com", "The endpoint must look like s3.eu-central-003.backblazeb2.com."),
    "keyid": (r"[A-Za-z0-9]{8,40}", "The key ID looks wrong (letters and digits only)."),
    "appkey": (r"[A-Za-z0-9/+=_.-]{16,80}", "The application key looks wrong."),
    "source": (r"[A-Za-z0-9_][A-Za-z0-9._-]{2,63}", "Pick the datastore to copy."),
    "cache": (r"/[A-Za-z0-9._/-]{1,200}", "The cache folder must be a plain absolute path."),
    "schedule": (r"(?:[01]?[0-9]|2[0-3]):[0-5][0-9]|hourly|[0-9]{1,2}/[0-9]{1,2}:[0-5][0-9]", "The copy time must look like 02:30, or be hourly, or 0/2:00 (every 2 hours)."),
    "gc": (r"[A-Za-z0-9*:/,. -]{1,60}", "The clean-up schedule has characters that are not allowed."),
    "keep": (r"[0-9]{1,3}", "The keep numbers must be whole numbers of 1 or more."),
}


def check_offsite(f):
    """Validates the setup form. Returns the cleaned dict, or raises ValueError with a plain reason."""
    if not isinstance(f, dict):
        raise ValueError("No form was sent.")
    out = {}
    for key, fld in (("name", "name"), ("bucket", "bucket"), ("host", "host"), ("keyid", "keyid"), ("appkey", "appkey"),
                     ("cache", "cache"), ("schedule", "schedule"), ("gc", "gc")):
        v = str(f.get(key, ""))
        if not re.fullmatch(OFF_RE[fld][0], v) or (key == "cache" and ".." in v):
            raise ValueError(OFF_RE[fld][1])
        out[key] = v
    if re.fullmatch(r"[0-9]:[0-5][0-9]", out["schedule"]):
        out["schedule"] = "0" + out["schedule"]
    cm = str(f.get("cache_max", ""))
    if cm and (not re.fullmatch(r"[0-9]{1,3}", cm) or int(cm) < 1):
        raise ValueError("The cache size limit must be a whole number of GiB (like 20).")
    out["cache_max"] = cm
    if out["bucket"].startswith("b2-"):
        raise ValueError(OFF_RE["bucket"][1])
    out["mode"] = str(f.get("mode", ""))
    if out["mode"] not in ("copy", "direct"):
        raise ValueError("Choose copy or direct.")
    out["source"] = str(f.get("source", ""))
    if out["mode"] == "copy" and (not re.fullmatch(OFF_RE["source"][0], out["source"]) or out["source"] not in local_stores()):
        raise ValueError("Pick the datastore to copy.")
    for k in ("keep_daily", "keep_weekly", "keep_monthly"):
        v = str(f.get(k, ""))
        if not re.fullmatch(OFF_RE["keep"][0], v) or int(v) < 1:
            raise ValueError(OFF_RE["keep"][1])
        out[k] = v
    out["verify"] = str(f.get("verify", "monthly"))
    if out["verify"] not in ("monthly", "weekly", "off"):
        raise ValueError("Choose monthly, weekly or off for the check of the copy.")
    out["start"] = "1" if (f.get("start") is True and out["mode"] == "copy") else "0"      # only a copy has a first copy to start
    return out


def check_offsite_settings(name, f, mode):
    """Validates the 'change settings' form. Returns the cleaned dict, or raises ValueError with a plain reason."""
    if not isinstance(f, dict):
        raise ValueError("No form was sent.")
    out = {"name": name}
    for k in ("keep_daily", "keep_weekly", "keep_monthly"):
        v = str(f.get(k, ""))
        if not re.fullmatch(OFF_RE["keep"][0], v) or int(v) < 1:
            raise ValueError(OFF_RE["keep"][1])
        out[k] = v
    gc = str(f.get("gc", ""))
    if not re.fullmatch(OFF_RE["gc"][0], gc):
        raise ValueError(OFF_RE["gc"][1])
    out["gc"] = gc
    out["verify"] = str(f.get("verify", ""))
    if out["verify"] not in ("monthly", "weekly", "off"):
        raise ValueError("Choose monthly, weekly or off for the verify.")
    sch = str(f.get("schedule", ""))
    if mode == "copy":
        if not re.fullmatch(OFF_RE["schedule"][0], sch):
            raise ValueError(OFF_RE["schedule"][1])
        if re.fullmatch(r"[0-9]:[0-5][0-9]", sch):
            sch = "0" + sch
        out["schedule"] = sch
    return out


def check_offsite_alerts(f):
    """Validates the alerts form. Returns the cleaned dict, or raises ValueError with a plain reason."""
    if not isinstance(f, dict):
        raise ValueError("No form was sent.")
    mode, url, mail = str(f.get("mode", "")), "", ""
    if mode not in ("none", "url", "mail"):
        raise ValueError("Choose no alerts, push message or email.")
    if mode == "url":
        url = str(f.get("url", ""))
        if not re.fullmatch(r"https?://[!-~]{3,490}", url):
            raise ValueError("The address must start with http:// or https:// and contain no spaces.")
    if mode == "mail":
        mail = str(f.get("mail", ""))
        if not re.fullmatch(r"[!-?A-~]{1,100}@[!-?A-~]{1,99}", mail):
            raise ValueError("That does not look like an email address.")
    return {"mode": mode, "url": url, "mail": mail}


def offsite_names():
    return [o["name"] for o in offsite_get()]


ADD = {"proc": None, "url": "", "file": ""}
ADD_LOCK = threading.Lock()


def add_guide():
    """Start the add-drive guide (the web guide in add mode) and return its link. One at a time."""
    with ADD_LOCK:
        pr = ADD["proc"]
        if pr is not None and pr.poll() is None and ADD["url"]:
            return ADD["url"]
        fd, path = tempfile.mkstemp(prefix="pbs-panel-add-", suffix=".log", dir="/run")
        os.chmod(path, 0o600)
        out = os.fdopen(fd, "w")
        ADD["proc"] = subprocess.Popen(["bash", SCRIPT, "--web-add"], stdin=subprocess.DEVNULL, stdout=out,
                                       stderr=subprocess.STDOUT, start_new_session=True)
        out.close()
        url = ""
        for _ in range(40):
            time.sleep(0.25)
            m = re.search(r"https?://\S+", re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", read(path)))
            if m:
                url = m.group(0)
                break
            if ADD["proc"].poll() is not None:
                break
        try:
            os.remove(path)
        except OSError:
            pass
        ADD["url"] = url
        if not url:
            raise ValueError("The add-drive guide did not start. Run it in a terminal instead: bash %s --web-add" % SCRIPT)
        return url


JOB = {"id": 0, "label": "", "running": False, "rc": None, "out": "", "started": 0.0, "ended": 0.0}
JOB_LOCK = threading.Lock()


def drive_by_name(name):
    for d in drives()[0]:
        if d["name"] == name:
            return d
    return None


def clear_log_job():
    """Saves a copy of the monitor log next to it, then empties it. Nothing else is touched."""
    if not os.path.isfile(MON_LOG):
        return 0, "The log is already empty."
    dest = "%s.cleared-%s" % (MON_LOG, time.strftime("%Y%m%d-%H%M%S"))
    try:
        shutil.copy2(MON_LOG, dest)
        os.chmod(dest, 0o600)
        with open(MON_LOG, "w"):
            pass
    except OSError as e:
        return 1, "Could not clear the log: %s" % e
    return 0, "A copy was saved as %s. The log is now empty." % dest


def plan_action(action, drive, confirm_name=""):
    """Returns (label, [argv...]) for a known action, or raises ValueError with a plain reason."""
    if action == "clear_log":
        return "Clear the monitor log", [clear_log_job]
    if action == "restart_pbs":
        return "Restart the PBS services", [["systemctl", "restart", "proxmox-backup", "proxmox-backup-proxy"]]
    if action == "refresh_monitors":
        return "Update the drive monitors", [["bash", SCRIPT, "--web-refresh-monitor"]]
    if action in ("offsite_sync", "offsite_remove", "offsite_verify", "offsite_settings"):
        if not re.fullmatch(r"[a-z][a-z0-9-]{3,19}", drive or "") or drive not in offsite_names():
            raise ValueError("Unknown offsite copy.")
        if action == "offsite_sync":
            return "Offsite copy: copy %s now" % drive, [["bash", SCRIPT, "--web-offsite-sync", drive]]
        if action == "offsite_verify":
            return "Offsite copy: verify %s now" % drive, [["bash", SCRIPT, "--web-offsite-verify", drive]]
        if action == "offsite_settings":
            return "Change the settings of %s" % drive, [["bash", SCRIPT, "--web-offsite-settings"]]
        if confirm_name != drive:
            raise ValueError("The name was not typed correctly.")
        return "Remove the offsite copy %s" % drive, [["bash", SCRIPT, "--web-offsite-remove", drive, "delcache"]]
    if action == "offsite_alerts":
        return "Change the offsite alerts", [["bash", SCRIPT, "--web-offsite-alerts"]]
    if action == "offsite_setup":
        return "Set up the offsite copy", [["bash", SCRIPT, "--web-offsite-setup"]]
    d = drive_by_name(drive)
    if d is None:
        raise ValueError("Unknown drive.")
    script = "/usr/local/bin/check-iscsi-session-%s.sh" % d["name"]
    if not re.fullmatch(r"[A-Za-z0-9_.-]+", d["name"]) or not os.path.isfile(script):
        raise ValueError("The monitor script for this drive was not found.")
    if action == "remove":
        if confirm_name != d["name"]:
            raise ValueError("The drive name was not typed correctly.")
        return "Remove drive %s from this server" % d["name"], [["bash", SCRIPT, "--web-remove-drive", d["name"]]]
    if action == "chap":
        return "Change the CHAP login for %s" % d["name"], [["bash", SCRIPT, "--web-fix-login", d["name"]]]
    if action == "repair":
        return "Check and repair %s now" % d["name"], [["bash", script]]
    if action == "trim":
        if d["type"] not in ("thin",):
            raise ValueError("TRIM is only for thin LUNs with space reclaim on. This drive is: %s." % d["type"])
        if not d["mounted"] or not d["rw"]:
            raise ValueError("The drive is not mounted read-write.")
        return "TRIM %s" % d["mount"], [["fstrim", "-v", d["mount"]]]
    raise ValueError("Unknown action.")


def run_job(label, cmds, stdin_text=None, hide=()):
    out, rc = [], 0
    for argv in cmds:
        if callable(argv):
            rc, text = argv()
            out.append(text)
            if rc != 0:
                break
            continue
        try:
            kw = {"input": stdin_text} if stdin_text is not None else {"stdin": subprocess.DEVNULL}
            r = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               timeout=900, text=True, errors="replace", **kw)
            text = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", r.stdout).strip()
            for secret in hide:                      # a secret must never reach the page, even by accident
                if secret:
                    text = text.replace(secret, "***")
            out.append(text)
            rc = r.returncode
        except subprocess.TimeoutExpired:
            out.append("Timed out after 15 minutes.")
            rc = 124
        except OSError as e:
            out.append("Could not run: %s" % e)
            rc = 127
        if rc != 0:
            break
    with JOB_LOCK:
        JOB.update(running=False, rc=rc, out="\n".join(x for x in out if x)[-4000:], ended=time.time())
    with CACHE_LOCK:
        CACHE["t"] = 0.0
    with OFF_LOCK:
        JOBSC["t"] = 0.0
        OFFC["t"] = 0.0                  # an offsite action may have changed things: look again soon


def check_login(user, password):
    for what, s, mx in (("username", user, 64), ("password", password, 128)):
        if not s:
            raise ValueError("The CHAP %s is empty." % what)
        if len(s) > mx:
            raise ValueError("The CHAP %s is too long." % what)
        if any(ord(ch) < 33 or ord(ch) > 126 for ch in s):
            raise ValueError("The CHAP %s may only contain letters, digits and symbols - no spaces." % what)


def start_action(action, drive, confirm_name="", user="", password="", form=None):
    label, cmds = plan_action(action, drive, confirm_name)
    stdin_text, hide = None, ()
    if action == "offsite_setup":
        f = check_offsite(form)
        if f["name"] in offsite_names():
            raise ValueError("An offsite copy with this name is already set up.")
        stdin_text = "".join("%s=%s\n" % (k.upper(), v) for k, v in f.items()) + "END=1\n"     # to the runner on stdin only
        hide = (f["appkey"], f["keyid"])
    if action == "offsite_alerts":
        f = check_offsite_alerts(form)
        if f["mode"] != "none" and not offsite_names():
            raise ValueError("Set up an offsite copy first.")
        stdin_text = "".join("%s=%s\n" % (k.upper(), v) for k, v in f.items()) + "END=1\n"
        hide = (f["url"],)               # the topic in a push address works like a password
    if action == "offsite_settings":
        mode = ""
        for o in offsite_get():
            if o.get("name") == drive:
                mode = o.get("mode", "")
        f = check_offsite_settings(drive, form, mode)
        stdin_text = "".join("%s=%s\n" % (k.upper(), v) for k, v in f.items()) + "END=1\n"
    if action == "chap":
        check_login(user, password)
        stdin_text = user + "\n" + password + "\n"     # to the runner on stdin only
        hide = (password,) if len(password) >= 4 else ()
    with JOB_LOCK:
        if JOB["running"]:
            raise ValueError("Another action is still running.")
        JOB.update(id=JOB["id"] + 1, label=label, running=True, rc=None, out="", started=time.time(), ended=0.0)
    threading.Thread(target=run_job, args=(label, cmds, stdin_text, hide), daemon=True).start()
    return label


CACHE = {"t": 0.0, "data": None}
CACHE_LOCK = threading.Lock()


def collect():
    with CACHE_LOCK:
        if CACHE["data"] and time.time() - CACHE["t"] < 1.0:
            return CACHE["data"]
        dr, events_n, problems_n, tail = drives()
        data = {"time": time.time(), "host": host_info(), "drives": dr, "datastores": datastores(dr),
                "services": services(), "events": problems_n, "log_tail": tail,
                "offsite": offsite_get(), "offsite_cache": offsite_cache_get(), "local_stores": local_stores()}
        bad, warn = [], []
        for d in dr:
            if d["session"] != "LOGGED_IN":
                bad.append("%s: iSCSI session is %s" % (d["name"], d["session"] or "missing"))
            if not d["mounted"]:
                bad.append("%s: not mounted" % d["name"])
            elif d["rw"] is False:
                bad.append("%s: mounted read-only" % d["name"])
            if not d["cron"]:
                bad.append("%s: the monitor's cron job is missing" % d["name"])
            if d["total"] and d["used"] / d["total"] >= 0.85:
                warn.append("%s: %d%% full" % (d["name"], round(100 * d["used"] / d["total"])))
        thin = any(d["type"] == "thin" for d in dr)
        for sv in data["services"]:
            sv["needed"] = sv["name"] != "fstrim.timer" or thin      # weekly TRIM only matters on a thin LUN
            if sv["name"] in ("proxmox-backup", "proxmox-backup-proxy") and not sv["active"]:
                bad.append("%s is not running" % sv["name"])
            if sv["name"] == "fstrim.timer" and thin and not sv["active"]:
                warn.append("the weekly TRIM timer is off - deleted backups will not be given back to the Synology")
        jobs = jobs_get()
        data["alerts"] = JOBSC["alerts"]
        for o in data["offsite"]:        # a second look through PBS itself, in case the task log could not be read
            if any(j["offsite"] == o["name"] for j in jobs):
                continue
            lt = o.get("last", {})
            if not o.get("datastore_present", True):
                bad.append("offsite copy %s: its datastore is missing in PBS" % o["name"])
            elif lt.get("state") == "failed" and time.time() - (lt.get("ended") or 0) < 35 * 86400 and not JOBSC["log"]:
                bad.append("offsite copy %s: the last %s failed (%s)" % (o["name"], o.get("last_what", "copy"), (lt.get("status") or "")[:80]))
        for lst, lv in ((bad, "bad"), (warn, "warn")):
            txt = [job_text(j) for j in jobs if j["level"] == lv]
            lst.extend(txt[:8])
            if len(txt) > 8:
                lst.append("... and %d more job(s), see Administration > Tasks in the PBS web interface" % (len(txt) - 8))
        free_src, ent_src = apt_sources_state()
        if not free_src and not ent_src:
            warn.append("no Proxmox update source is switched on, so PBS cannot be updated - run the installer's \"Prepare the server\" step (no-subscription repository)")
        if problems_n:
            warn.append("%d problem event(s) in the monitor log, last 24 hours" % problems_n)
        data["health"] = {"level": "bad" if bad else ("warn" if warn else "good"), "bad": bad, "warn": warn}
        CACHE["t"], CACHE["data"] = time.time(), data
        return data


class Handler(BaseHTTPRequestHandler):
    server_version = "pbs-panel"
    sys_version = ""

    def log_message(self, *a):
        pass

    def _send(self, code, body, ctype="application/json", extra=None):
        data = body if isinstance(body, bytes) else body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def _not_found(self):
        STATE["bad"] += 1
        self._send(404, "not found", "text/plain")
        if STATE["bad"] >= 25:
            threading.Thread(target=self.server.shutdown, daemon=True).start()

    def _route(self, method):
        host = (self.headers.get("Host") or "").split(":")[0].strip("[]")
        if host not in (IP, "127.0.0.1", "localhost", ""):
            return self._not_found()
        parts = self.path.split("?", 1)[0].split("/")
        if len(parts) < 2 or not hmac.compare_digest(parts[1].encode(), TOKEN.encode()):
            return self._not_found()
        rest = "/".join(parts[2:])
        if method == "GET":
            if rest == "":
                STATE["last"] = time.time()
                nonce = secrets.token_urlsafe(12)
                csp = ("default-src 'none'; style-src 'nonce-%s'; script-src 'nonce-%s'; "
                       "connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'" % (nonce, nonce))
                page = PAGE.replace("__NONCE__", nonce).replace("__VERSION__", html.escape(VERSION))
                return self._send(200, page, "text/html; charset=utf-8", {"Content-Security-Policy": csp})
            return self._not_found()
        if self.headers.get("X-PBS-Panel") != "1":       # keeps other websites from sending requests here
            return self._send(400, json.dumps({"error": "bad request"}))
        try:
            n = int(self.headers.get("Content-Length") or 0)
            if n > 2048:
                return self._send(413, json.dumps({"error": "too large"}))
            body = json.loads(self.rfile.read(n) or b"{}")
            if rest == "api/status":
                if body.get("visible"):                   # only a page that is on screen keeps the panel open
                    STATE["last"] = time.time()
                data = dict(collect())
                with JOB_LOCK:
                    data["job"] = dict(JOB)
                pr = ADD["proc"]
                data["add"] = {"running": bool(pr is not None and pr.poll() is None)}
                return self._send(200, json.dumps(data))
            if rest == "api/add_guide":
                if body.get("confirm") is not True:
                    return self._send(400, json.dumps({"error": "Not confirmed."}))
                try:
                    return self._send(200, json.dumps({"url": add_guide()}))
                except ValueError as e:
                    return self._send(409, json.dumps({"error": str(e)}))
            if rest == "api/action":
                if body.get("confirm") is not True:
                    return self._send(400, json.dumps({"error": "Not confirmed."}))
                if str(body.get("action", "")) in ("chap", "offsite_setup", "offsite_alerts") and not STATE.get("secure") and self.client_address[0] != "127.0.0.1":
                    return self._send(409, json.dumps({"error": "A password or key is only accepted over HTTPS. This page is plain HTTP."}))
                try:
                    label = start_action(str(body.get("action", ""))[:20], str(body.get("drive", ""))[:60], str(body.get("name", ""))[:60],
                                         str(body.get("user", ""))[:200], str(body.get("password", ""))[:200], body.get("form"))
                except ValueError as e:
                    return self._send(409, json.dumps({"error": str(e)}))
                STATE["last"] = time.time()
                return self._send(200, json.dumps({"ok": True, "label": label}))
            if rest == "api/quit":
                self._send(200, json.dumps({"ok": True}))
                threading.Thread(target=self.server.shutdown, daemon=True).start()
                return
        except (ValueError, json.JSONDecodeError) as e:
            return self._send(400, json.dumps({"error": str(e)}))
        return self._not_found()

    def do_GET(self):
        self._route("GET")

    def do_POST(self):
        self._route("POST")


def main():
    c = {"b": "\033[1m", "c": "\033[1;36m", "y": "\033[1;33m", "d": "\033[2m", "g": "\033[1;32m", "n": "\033[0m"}
    ip, httpd, port = IP or "127.0.0.1", None, 0
    for port in [PORT0] + list(range(PORT0 + 1, PORT0 + 20)):
        try:
            httpd = ThreadingHTTPServer((ip, port), Handler)
            break
        except OSError:
            continue
    if httpd is None:
        raise SystemExit("No free port found.")
    scheme = "http"
    if os.path.isfile(CERT) and os.path.isfile(KEY):
        try:
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.minimum_version = ssl.TLSVersion.TLSv1_2
            ctx.load_cert_chain(CERT, KEY)
            httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
            scheme, STATE["secure"] = "https", True
        except (ssl.SSLError, OSError):
            pass
    print()
    print("  %sPBS Post-Install%s  control panel  %sv%s%s" % (c["b"], c["n"], c["d"], VERSION, c["n"]))
    print("  %sA live overview of this server and its iSCSI drives, with a few safe buttons that always ask first.%s" % (c["y"], c["n"]))
    print()
    print("  Open this link in your browser. It only works with the secret code in it:")
    print()
    print("      %s%s://%s:%d/%s/%s" % (c["c"], scheme, ip, port, TOKEN, c["n"]))
    print()
    if scheme == "https":
        print("  %sYour browser will warn about the certificate - it is this server's own PBS certificate.%s" % (c["d"], c["n"]))
    else:
        print("  %sNo HTTPS certificate was found, so this page is plain HTTP on your local network.%s" % (c["y"], c["n"]))
    if ip == "127.0.0.1":
        print("  %sThis server's IP address was not found; the page only listens on this machine itself.%s" % (c["y"], c["n"]))
    print("  %sIt closes after 30 minutes without a visible page, or after 3 hours. Ctrl+C closes it now.%s" % (c["d"], c["n"]))
    print()

    def watchdog():
        while True:
            time.sleep(5)
            now = time.time()
            if now - STATE["last"] > IDLE_SECONDS or now - START > MAX_SECONDS:
                print("\n  Closing the panel (not used for a while).")
                httpd.shutdown()
                return
    threading.Thread(target=watchdog, daemon=True).start()
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    httpd.server_close()
    print("\n  %sControl panel closed.%s\n" % (c["g"], c["n"]))


PAGE = r'''<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="robots" content="noindex">
<title>Control panel for iSCSI LUN connections</title>
<style nonce="__NONCE__">
:root{--bg:#05080c;--panel:#0b1118;--panel2:#0f1822;--line:#1c2836;--fg:#d6deeb;--dim:#7a8699;--cy:#4dd0e1;--gr:#5af78e;--ye:#f3d65c;--re:#ff5c57;--bl:#57a6ff;--ma:#c792ea}
*{box-sizing:border-box}
html,body{margin:0;background:radial-gradient(1200px 600px at 10% -10%,#0d2230 0,transparent 60%),radial-gradient(900px 500px at 100% 0,#1c1230 0,transparent 55%),var(--bg);color:var(--fg);min-height:100%;
font:15px/1.5 ui-sans-serif,system-ui,-apple-system,"Segoe UI",sans-serif}
code,.mono,h1,h2,h3,.big{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace}
.wrap{max-width:1180px;margin:0 auto;padding:18px 18px 50px}
header{display:flex;align-items:center;gap:16px;flex-wrap:wrap;margin-bottom:16px}
.logo{width:46px;height:46px;border-radius:12px;background:linear-gradient(135deg,#0f2b3a,#251a45);border:1px solid var(--line);display:grid;place-items:center}
.titles{flex:1;min-width:240px}
.kicker{font:600 11px ui-monospace,Menlo,monospace;letter-spacing:.22em;color:var(--cy)}
h1{margin:2px 0 0;font-size:21px;color:#fff}
.sub{color:var(--dim);font-size:13px}
.pill{display:inline-flex;align-items:center;gap:8px;padding:7px 14px;border-radius:999px;border:1px solid var(--line);background:var(--panel);font:600 13px ui-monospace,Menlo,monospace}
.pill i{width:10px;height:10px;border-radius:50%;background:var(--dim);display:inline-block}
.pill.good{border-color:#1d5a35;color:var(--gr)} .pill.good i{background:var(--gr);box-shadow:0 0 10px var(--gr)}
.pill.warn{border-color:#6b5600;color:var(--ye)} .pill.warn i{background:var(--ye);box-shadow:0 0 10px var(--ye)}
.pill.bad{border-color:#7a2a28;color:var(--re)} .pill.bad i{background:var(--re);box-shadow:0 0 10px var(--re)}
.btn{font:600 13px ui-monospace,Menlo,monospace;background:transparent;color:var(--fg);border:1px solid var(--line);padding:8px 14px;border-radius:8px;cursor:pointer}
.btn:hover{border-color:var(--cy);color:var(--cy)}
.notes{margin:0 0 14px;padding:0;list-style:none}
.notes li{padding:8px 12px;border-radius:8px;margin-bottom:6px;font-size:14px}
.notes .bad{background:#2a1010;border:1px solid #7a2a28;color:#ffb3b0}
.notes .warn{background:#2a2200;border:1px solid #6b5600;color:#f3d65c}
.grid{display:grid;grid-template-columns:repeat(12,1fr);gap:14px}
.card{background:linear-gradient(180deg,var(--panel2),var(--panel));border:1px solid var(--line);border-radius:14px;padding:16px 18px}
.c12{grid-column:span 12}.c8{grid-column:span 8}.c6{grid-column:span 6}.c4{grid-column:span 4}
@media(max-width:900px){.c8,.c6,.c4{grid-column:span 12}}
h2{font-size:12px;letter-spacing:.16em;text-transform:uppercase;color:var(--cy);margin:0 0 12px}
h3{font-size:16px;margin:0;color:#fff}
.kv{display:grid;grid-template-columns:120px 1fr;gap:5px 12px;font-size:14px}
.kv dt{color:var(--dim)} .kv dd{margin:0;word-break:break-word}
.bar{height:8px;border-radius:99px;background:#16212d;overflow:hidden;margin:3px 0 1px}
.bar b{display:block;height:100%;border-radius:99px;background:var(--gr);transition:width .6s ease}
.bar.warn b{background:var(--ye)} .bar.bad b{background:var(--re)}
.barline{display:flex;justify-content:space-between;font-size:13px;color:var(--dim)}
.chips{display:flex;gap:7px;flex-wrap:wrap;margin:8px 0 2px}
.chip{font:600 12px ui-monospace,Menlo,monospace;padding:3px 10px;border-radius:99px;border:1px solid var(--line);color:var(--dim)}
.chip.good{color:var(--gr);border-color:#1d5a35}.chip.bad{color:var(--re);border-color:#7a2a28}.chip.warn{color:var(--ye);border-color:#6b5600}.chip.info{color:var(--cy);border-color:#17505a}
.drive{display:grid;grid-template-columns:170px 1fr;gap:18px;align-items:center}
@media(max-width:700px){.drive{grid-template-columns:1fr}}
.ring{position:relative;width:160px;height:160px}
.ring svg{transform:rotate(-90deg)}
.ring .mid{position:absolute;inset:0;display:grid;place-items:center;text-align:center}
.big{font-size:30px;color:#fff;line-height:1}
.small{font-size:12px;color:var(--dim)}
.charts{display:grid;grid-template-columns:1fr 1fr;gap:14px;margin-top:12px}
@media(max-width:700px){.charts{grid-template-columns:1fr}}
.chart{background:#070c11;border:1px solid var(--line);border-radius:10px;padding:8px 10px}
.chart .top{display:flex;justify-content:space-between;font-size:12px;color:var(--dim);margin-bottom:2px}
.chart svg{width:100%;height:60px;display:block}
.legend b{font-weight:600}
.rd{color:var(--bl)}.wr{color:var(--ma)}.la{color:var(--ye)}
.ds{margin-bottom:12px}.ds:last-child{margin-bottom:0}
.svc{display:flex;gap:8px;flex-wrap:wrap}
.log{font:12px/1.55 ui-monospace,Menlo,monospace;color:#9fb0c3;white-space:pre-wrap;word-break:break-all;margin:0;max-height:260px;overflow:auto}
.acts{display:flex;gap:8px;flex-wrap:wrap;margin-top:14px}
.btn.warnb:hover{border-color:var(--ye);color:var(--ye)}
.btn[disabled]{opacity:.4;cursor:not-allowed}
.ask{background:#0a1a24;border:1px solid var(--cy);border-radius:12px;padding:14px 16px;margin-bottom:14px}
.ask p{margin:0 0 10px}
.mrow{display:block;width:100%;text-align:left;margin:0 0 8px;white-space:normal}
.mrow .small{display:block;margin-top:3px;font-weight:400}
.ask select.typed{width:min(520px,100%)}
.ask details{margin:8px 0 12px;border:1px solid var(--line);border-radius:8px;padding:8px 12px}
.ask summary{cursor:pointer;color:var(--cy);font-weight:600}
.ask .lbl{display:block;margin:8px 0 3px;font-size:13px;color:var(--dim)}
.ask .typed.wide{width:min(520px,100%)}
.ask.danger{border:2px solid var(--re);background:#1a0b0b;animation:dangerline 1.4s ease-in-out infinite}
@keyframes dangerline{0%,100%{box-shadow:0 0 0 0 rgba(255,92,87,0);border-color:#ff5c57}50%{box-shadow:0 0 22px 2px rgba(255,92,87,.55);border-color:#7a2a28}}
.ask .warnline{color:#ff8a86;font-weight:600;border-left:3px solid var(--re);padding-left:10px}
.ask [hidden]{display:none !important}
.ask .noteline{color:var(--ye);font-weight:600;border-left:3px solid var(--ye);padding-left:10px}
.ask .chk{display:block;margin-top:12px}
.ask .pick{margin:0 6px 8px 0}
.ask .row{display:flex;gap:8px;flex-wrap:wrap}
.btn.go{border-color:var(--gr);color:var(--gr)}
.typed{background:#05080c;color:var(--fg);border:1px solid var(--line);border-radius:8px;padding:8px 10px;font:14px ui-monospace,Menlo,monospace;margin:0 0 10px;width:min(360px,100%)}
.typed:focus{outline:none;border-color:var(--cy)}
.job{background:#0a1118;border:1px solid var(--line);border-radius:12px;padding:12px 16px;margin-bottom:14px}
.job.ok{border-color:#1d5a35}.job.fail{border-color:#7a2a28}.job.run{border-color:var(--cy)}
.job pre{margin:8px 0 0;font:12px/1.5 ui-monospace,Menlo,monospace;color:#9fb0c3;white-space:pre-wrap;word-break:break-all;max-height:200px;overflow:auto}
.foot{margin-top:18px;color:var(--dim);font-size:12px;text-align:center}
.lost{display:none;background:#2a1010;border:1px solid #7a2a28;color:#ffb3b0;padding:8px 12px;border-radius:8px;margin-bottom:12px}
.lost.on{display:block}
.led{animation:blink 2.4s infinite}
.chip.bad,.notes .bad,.pill.bad{animation:alarm 1.6s ease-in-out infinite}
@keyframes alarm{0%,100%{opacity:1;box-shadow:0 0 0 0 rgba(255,92,87,0)}50%{opacity:.55;box-shadow:0 0 14px 1px rgba(255,92,87,.6)}}
.job.ok.flash{animation:okflash 6s ease-out forwards}
@keyframes okflash{0%{box-shadow:0 0 0 0 rgba(90,247,142,0);background:#0a1118}6%{box-shadow:0 0 28px 4px rgba(90,247,142,.7);background:#0f3320;color:#5af78e}30%{box-shadow:0 0 14px 2px rgba(90,247,142,.35);background:#0c2418}75%{opacity:1}100%{opacity:0;box-shadow:none}}
.job.ok.flash .jt{color:var(--gr);font-weight:600}
.job .x{float:right;margin-left:12px}
#job,#note{position:sticky;top:8px;z-index:30}
#ask:empty,#res:empty{display:none}
#ask,#res{position:fixed;inset:0;z-index:100;display:grid;place-items:center;background:rgba(2,5,9,.78);padding:16px;overflow:auto}
#ask>*,#res>*{width:min(720px,100%);max-height:92vh;overflow:auto;margin:0}
#res .job pre{max-height:55vh}
html.lock,html.lock body{overflow:hidden}
.job a{color:var(--cy);word-break:break-all;display:block;margin:6px 0}
@keyframes blink{0%,100%{opacity:1}50%{opacity:.35}}
@media(prefers-reduced-motion:reduce){.led{animation:none}.bar b{transition:none}}
</style></head><body>
<div class="wrap">
<header>
 <div class="logo"><svg width="28" height="28" viewBox="0 0 28 28"><rect x="3" y="4" width="14" height="20" rx="3" fill="none" stroke="#4dd0e1" stroke-width="1.6"/><circle class="led" cx="7" cy="9" r="1.4" fill="#5af78e"/><circle class="led" cx="7" cy="14" r="1.4" fill="#5af78e"/><path d="M17 14h4" stroke="#c792ea" stroke-width="1.6"/><rect x="21" y="7" width="5" height="14" rx="1.5" fill="none" stroke="#c792ea" stroke-width="1.6"/></svg></div>
 <div class="titles"><div class="kicker">PROXMOX BACKUP SERVER</div><h1>Control panel for iSCSI LUN connections</h1><div class="sub" id="hostline">&nbsp;</div></div>
 <span class="pill" id="pill"><i></i><span id="pilltxt">Looking...</span></span>
 <button class="btn" id="quit">Close the panel</button>
</header>
<div class="lost" id="lost">The connection to the server was lost. Trying again...</div>
<div id="ask"></div>
<div id="res"></div>
<div id="job"></div>
<div id="note"></div>
<ul class="notes" id="notes"></ul>
<div class="grid" id="grid"></div>
<div class="foot">Updates every 3 seconds while this tab is visible · buttons always ask first · pbs-post-install __VERSION__ · by MorphyDK</div>
</div>
<script nonce="__NONCE__">
"use strict";
const $ = (s) => document.querySelector(s);
const BASE = location.pathname.replace(/\/+$/, "");
const HIST = {};            // drive name -> {r:[], w:[], l:[]}
const MAXPTS = 100;
let FAILS = 0, TIMER = null, ADDBASE = null, NDRIVES = 0, LASTDRIVES = [], LASTDATA = null;

function h(tag, cls, text) { const e = document.createElement(tag); if (cls) e.className = cls; if (text !== undefined) e.textContent = text; return e; }
function svg(tag, attrs) { const e = document.createElementNS("http://www.w3.org/2000/svg", tag); for (const k in attrs) e.setAttribute(k, attrs[k]); return e; }
function bytes(n) { const u = ["B", "KB", "MB", "GB", "TB", "PB"]; let i = 0; n = +n || 0; while (n >= 1024 && i < u.length - 1) { n /= 1024; i++; } return (n >= 100 || i === 0 ? Math.round(n) : n.toFixed(1)) + " " + u[i]; }
function rate(n) { return bytes(n) + "/s"; }
function dur(s) { s = Math.floor(s); const d = Math.floor(s / 86400), hh = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60); return (d ? d + "d " : "") + (d || hh ? hh + "h " : "") + m + "m"; }
function ago(s) { s = Math.floor(s); return s < 90 ? s + "s ago" : Math.floor(s / 60) + " min ago"; }
function agoLong(s) { s = Math.floor(s); return s < 90 ? s + " s ago" : s < 5400 ? Math.round(s / 60) + " min ago" : s < 172800 ? Math.round(s / 3600) + " h ago" : Math.round(s / 86400) + " days ago"; }
function pct(a, b) { return b > 0 ? Math.round(100 * a / b) : 0; }
function level(p) { return p >= 92 ? "bad" : p >= 85 ? "warn" : ""; }
function meter(label, used, total, text) {
  const p = pct(used, total), box = h("div"), top = h("div", "barline"), bar = h("div", "bar " + level(p)), fill = h("b");
  top.append(h("span", "", label), h("span", "", text || (bytes(used) + " of " + bytes(total) + " · " + p + "%")));
  fill.style.width = p + "%"; bar.append(fill); box.append(top, bar); return box;
}
function kv(rows) { const dl = h("dl", "kv"); for (const [k, v] of rows) { dl.append(h("dt", "", k)); const dd = h("dd"); if (v instanceof Node) dd.append(v); else dd.textContent = v; dl.append(dd); } return dl; }
function chip(text, cls) { return h("span", "chip " + (cls || ""), text); }
function card(span, title) { const c = h("section", "card " + span); if (title) c.append(h("h2", "", title)); return c; }

function ring(p, big, small, cls) {
  const R = 64, C = 2 * Math.PI * R, box = h("div", "ring");
  const s = svg("svg", {width: 160, height: 160, viewBox: "0 0 160 160"});
  s.append(svg("circle", {cx: 80, cy: 80, r: R, fill: "none", stroke: "#16212d", "stroke-width": 12}));
  const col = cls === "bad" ? "#ff5c57" : cls === "warn" ? "#f3d65c" : "#5af78e";
  s.append(svg("circle", {cx: 80, cy: 80, r: R, fill: "none", stroke: col, "stroke-width": 12, "stroke-linecap": "round", "stroke-dasharray": (C * Math.min(p, 100) / 100) + " " + C}));
  const mid = h("div", "mid"), inner = h("div"); inner.append(h("div", "big", big), h("div", "small", small)); mid.append(inner);
  box.append(s, mid); return box;
}

function spark(series, colors, floor) {
  const W = 300, H = 60, s = svg("svg", {viewBox: "0 0 " + W + " " + H, preserveAspectRatio: "none"});
  let max = floor; series.forEach((a) => a.forEach((v) => { if (v > max) max = v; }));
  s.append(svg("line", {x1: 0, y1: H - 0.5, x2: W, y2: H - 0.5, stroke: "#1c2836", "stroke-width": 1}));
  series.forEach((a, i) => {
    if (a.length < 2) return;
    const pts = a.map((v, j) => [((j + (MAXPTS - a.length)) / (MAXPTS - 1)) * W, H - 3 - (v / max) * (H - 8)]);
    const line = pts.map((p, j) => (j ? "L" : "M") + p[0].toFixed(1) + " " + p[1].toFixed(1)).join(" ");
    if (i === 0) s.append(svg("path", {d: line + " L" + pts[pts.length - 1][0].toFixed(1) + " " + H + " L" + pts[0][0].toFixed(1) + " " + H + " Z", fill: colors[i], opacity: 0.12}));
    s.append(svg("path", {d: line, fill: "none", stroke: colors[i], "stroke-width": 1.6, "stroke-linejoin": "round"}));
  });
  return s;
}

function chart(title, rightHtml, series, colors, floor) {
  const c = h("div", "chart"), top = h("div", "top");
  top.append(h("span", "", title)); top.append(rightHtml);
  c.append(top, spark(series, colors, floor)); return c;
}

function drive(d) {
  const c = card("c12"), head = h("div"); head.style.display = "flex"; head.style.justifyContent = "space-between"; head.style.alignItems = "baseline"; head.style.flexWrap = "wrap"; head.style.gap = "8px";
  head.append(h("h3", "", "iSCSI drive · " + d.name), h("span", "small mono", d.mount));
  c.append(head);
  const p = pct(d.used, d.total), lv = level(p), row = h("div", "drive");
  row.style.marginTop = "12px";
  row.append(ring(p, d.total ? p + "%" : "–", d.total ? bytes(d.total - d.used) + " free" : "not mounted", lv));
  const right = h("div"), chips = h("div", "chips");
  chips.append(chip(d.session === "LOGGED_IN" ? "session connected" : "session " + (d.session || "missing").toLowerCase(), d.session === "LOGGED_IN" ? "good" : "bad"));
  chips.append(d.mounted ? chip((d.rw ? "read-write" : "READ-ONLY") + " · " + d.fstype, d.rw ? "good" : "bad") : chip("not mounted", "bad"));
  chips.append(chip(d.type === "thick" ? "thick LUN" : d.type === "thin" ? "thin LUN · weekly TRIM" : d.type === "thin-off" ? "thin LUN · space reclaim off on the NAS" : "LUN type unknown", d.type === "thin-off" ? "warn" : "info"));
  chips.append(d.cron ? chip("monitor on" + (d.last_check !== null ? " · checked " + ago(d.last_check) : ""), "good") : chip("monitor cron missing", "bad"));
  right.append(chips);
  right.append(kv([["Synology", d.portal], ["Target", d.target], ["Device", d.device || "–"], ["Used", d.total ? bytes(d.used) + " of " + bytes(d.total) : "–"]]));
  row.append(right); c.append(row);
  const H_ = HIST[d.name] || {r: [], w: [], l: []};
  const cur = d.io, charts = h("div", "charts");
  const legend = h("span", "legend");
  const rr = h("b", "rd", "read " + rate(cur ? cur.read : 0)), ww = h("b", "wr", "write " + rate(cur ? cur.write : 0));
  legend.append(rr, document.createTextNode("  "), ww);
  charts.append(chart("Throughput · last 5 min", legend, [H_.r, H_.w], ["#57a6ff", "#c792ea"], 1048576));
  const lat = h("span", "legend"); lat.append(h("b", "la", "read " + (cur ? cur.rlat.toFixed(0) : 0) + " ms · write " + (cur ? cur.wlat.toFixed(0) : 0) + " ms"));
  charts.append(chart("Latency per request", lat, [H_.l], ["#f3d65c"], 10));
  c.append(charts);
  const acts = h("div", "acts");
  const b1 = h("button", "btn", "Check and repair now");
  b1.onclick = () => ask("repair", d.name, "Check and repair " + d.name, "Runs the same check as the monitor does every minute. If the session or the mount is broken it is repaired. A healthy drive is left alone.");
  acts.append(b1);
  const b3 = h("button", "btn warnb", "Remove drive...");
  b3.onclick = () => askRemove(d);
  acts.append(b3);
  if (d.type === "thin") {
    const b2 = h("button", "btn", "TRIM now");
    b2.onclick = () => ask("trim", d.name, "TRIM " + d.mount, "Tells the Synology which blocks are free so it can give the space back. Safe while PBS is running, but it can make the drive slower for a while.");
    acts.append(b2);
  }
  c.append(acts);
  return c;
}

function askRemove(d) {
  ask("remove", d.name, "Remove the drive " + d.name + " from this server", "This removes the PBS datastore from PBS (the backup files stay on the LUN), stops the monitor, unmounts " + d.mount + ", removes the fstab line and the saved iSCSI login. It never erases anything on the LUN or changes anything on the Synology. It stops if a backup or other task is running on the datastore, or if something still uses the drive. MANUAL STEP afterwards, on your Proxmox VE host (not on PBS): remove the storage entry for this datastore under Datacenter > Storage. This tool does NOT touch your Proxmox VE host.", d.name, "WARNING: after this, PBS can no longer use the backups on this drive, and the drive is disconnected from this server. The backup files stay on the Synology, but nothing here can reach them until you add the drive again. Do not continue if you are not sure.");
}

function dlg() { const box = $("#ask"); box.replaceChildren(); return box; }
function closeBtn(label, fn) { const b = h("button", "btn", label); b.onclick = fn; return b; }

function askMenu() {
  const box = dlg(), a = h("div", "ask");
  a.append(h("p", "", "Drives menu"));
  a.append(h("p", "small", LASTDRIVES.length + " drive(s) set up on this server. Remove never erases anything on the Synology."));
  const items = [
    ["Drive details", "Target, login, session and space of every drive (read-only)", () => askDetails()],
    ["Add a drive", "Connect another Synology LUN and create or re-attach its datastore", () => askAdd()],
    ["Change the CHAP login", "Type the username and password again, as set on the Synology", () => askChap()],
    ["Remove a drive", "Disconnect a LUN from this server and remove its datastore from PBS", () => askRemovePick()],
    ["Update the drive monitors", "Give the drives the monitor script of this version (only that file changes)", () => ask("refresh_monitors", "", "Update the drive monitors", "Gives every drive the monitor script of this version. Only the monitor script is replaced (the old one is kept as a .bak copy next to it). The datastore, mount, fstab line, cron line, iSCSI login and the Synology are not touched. A drive that is already up to date is left alone.")],
  ];
  for (const [t1, t2, fn] of items) {
    const b = h("button", "btn mrow"); b.append(h("b", "", t1), h("span", "small", t2)); b.onclick = fn; a.append(b);
  }
  a.append(h("p", "small", "Uninstall everything is not offered here on purpose. To remove all drives, the login screen and the installer, use pbs-menu in the shell: Drives > Uninstall everything. The backups on the Synology stay."));
  const row = h("div", "row"); row.append(closeBtn("Close", () => box.replaceChildren())); a.append(row);
  box.append(a); row.firstChild.focus();
}

function askDetails() {
  const box = dlg(), a = h("div", "ask");
  a.append(h("p", "", "Drive details"));
  if (!LASTDRIVES.length) a.append(h("p", "small", "No drive is set up by this installer."));
  LASTDRIVES.forEach((d) => {
    a.append(h("p", "", d.name + " · " + d.mount));
    a.append(kv([["Synology", d.portal], ["Target", d.target], ["Session", d.session === "LOGGED_IN" ? "connected" : (d.session || "missing").toLowerCase()],
      ["Mount", d.mounted ? (d.rw ? "read-write" : "READ-ONLY") + " · " + d.fstype : "not mounted"], ["Device", d.device || "–"],
      ["LUN type", d.type], ["Space", d.total ? bytes(d.used) + " of " + bytes(d.total) : "–"],
      ["Monitor", d.cron ? "on" + (d.last_check !== null ? " · checked " + ago(d.last_check) : "") : "cron job missing"]]));
  });
  const row = h("div", "row"); row.append(closeBtn("Back", askMenu), closeBtn("Close", () => box.replaceChildren())); a.append(row);
  box.append(a);
}

function askRemovePick() {
  const box = dlg(), a = h("div", "ask");
  a.append(h("p", "", "Remove which drive?"));
  if (!LASTDRIVES.length) a.append(h("p", "small", "No drive is set up by this installer."));
  LASTDRIVES.forEach((d) => {
    const b = h("button", "btn mrow"); b.append(h("b", "", d.name), h("span", "small", d.mount + " · " + d.target)); b.onclick = () => askRemove(d); a.append(b);
  });
  const row = h("div", "row"); row.append(closeBtn("Back", askMenu)); a.append(row);
  box.append(a);
}

function askChap() {
  const box = dlg(), a = h("div", "ask");
  a.append(h("p", "", "Change the CHAP login"));
  if (!LASTDRIVES.length) {
    a.append(h("p", "small", "No drive is set up by this installer."));
    const r0 = h("div", "row"); r0.append(closeBtn("Back", askMenu)); a.append(r0); box.append(a); return;
  }
  const secure = location.protocol === "https:" || location.hostname === "127.0.0.1";
  if (!secure) a.append(h("p", "warnline", "⚠ This page is plain HTTP, so a password is not accepted here."));
  a.append(h("p", "small", "First change the username and password on the Synology (DSM > SAN Manager > iSCSI > Target > Edit > Authentication; the password must be 12-16 characters). Then type the same login here. It is saved in this server's iSCSI settings, like at the installation, and this panel does not show or log it. If the drive is connected right now, the new login is used at the next reconnect; if not, the panel logs in to test it."));
  const sel = h("select", "typed");
  LASTDRIVES.forEach((d) => { const o = h("option", "", d.name + " · " + d.target); o.value = d.name; sel.append(o); });
  const shared = h("p", "small");
  const upd = () => {
    const d = LASTDRIVES.find((x) => x.name === sel.value), o = LASTDRIVES.filter((x) => d && x.target === d.target && x.name !== d.name).map((x) => x.name);
    shared.textContent = o.length ? "The login belongs to the target, so it also changes for: " + o.join(", ") + "." : "";
  };
  sel.onchange = upd; upd();
  const mk = (type, ph) => { const i = h("input", "typed"); i.type = type; i.placeholder = ph; i.autocomplete = type === "password" ? "new-password" : "off"; i.spellcheck = false; return i; };
  const u = mk("text", "CHAP username"), p1 = mk("password", "CHAP password"), p2 = mk("password", "CHAP password again");
  const hint = h("p", "small");
  const row = h("div", "row"), yes = h("button", "btn go", "Save the login"), no = closeBtn("Back", askMenu);
  yes.disabled = true;
  const chk = () => {
    yes.disabled = !secure || !u.value || !p1.value || p1.value !== p2.value;
    hint.textContent = p2.value && p1.value !== p2.value ? "The two passwords are not the same."
      : (p1.value && (p1.value.length < 12 || p1.value.length > 16) ? "The Synology expects 12-16 characters." : "");
  };
  u.oninput = p1.oninput = p2.oninput = chk;
  yes.onclick = async () => {
    yes.disabled = true;
    const body = JSON.stringify({action: "chap", drive: sel.value, confirm: true, user: u.value, password: p1.value});
    u.value = p1.value = p2.value = "";
    try {
      const r = await fetch(BASE + "/api/action", {method: "POST", headers: {"X-PBS-Panel": "1", "Content-Type": "application/json"}, body: body});
      const j = await r.json();
      box.replaceChildren();
      if (!r.ok) { const e = h("div", "job fail"); e.append(h("div", "", "Not done: " + (j.error || r.status))); box.append(e); }
      else tick();
    } catch (e) { box.replaceChildren(); }
  };
  a.append(sel, shared, u, p1, p2, hint);
  row.append(yes, no); a.append(row); box.append(a); u.focus();
}


const OFF_RE = {bucket: /^[a-z0-9][a-z0-9-]{4,48}[a-z0-9]$/, host: /^s3\.[a-z0-9-]+\.backblazeb2\.com$/, keyid: /^[A-Za-z0-9]{8,40}$/, appkey: /^[A-Za-z0-9\/+=_.-]{16,80}$/};
function offOk(v) { return v.bucket && OFF_RE.bucket.test(v.bucket) && v.bucket.indexOf("b2-") !== 0 && OFF_RE.host.test(v.host) && OFF_RE.keyid.test(v.keyid) && OFF_RE.appkey.test(v.appkey); }
function askOffsite(tries) {
  tries = typeof tries === "number" ? tries : 0;
  const loaded = data0().offsite_cache && typeof data0().offsite_cache.default_free === "number";
  if (!loaded && tries < 10) {    // the disk space of this server has not arrived yet: wait a moment, so the cache advice is right from the start
    const w = dlg(), wa = h("div", "ask"); wa.append(h("p", "small", "Reading the disk space on this server...")); w.append(wa);
    setTimeout(() => { if ($("#ask").firstChild === wa) askOffsite(tries + 1); }, 700);
    return;
  }
  const box = dlg(), a = h("div", "ask");
  const secure = location.protocol === "https:" || location.hostname === "127.0.0.1";
  a.append(h("p", "", "Set up an offsite copy (Backblaze B2)"));
  if (!secure) a.append(h("p", "warnline", "⚠ This page is plain HTTP, so a key is not accepted here."));
  const oc = data0().offsite_cache || {};
  const pbsv = ((data0().host || {}).pbs || "").match(/^(\d+)\.(\d+)/);
  if (oc.pbs_old === true || (pbsv && (+pbsv[1] < 4 || (+pbsv[1] === 4 && +pbsv[2] < 2)))) a.append(h("p", "noteline", "This server runs PBS " + (oc.pbs || (data0().host || {}).pbs || "") + ". S3 storage is officially supported from PBS 4.2; in older versions it is only a technology preview. Updating PBS first is recommended."));
  a.append(h("p", "small", "In Backblaze first (one time): 1. make a private bucket (B2 Cloud Storage > Buckets). 2. In the bucket's Lifecycle Settings choose Keep only the last version (newer screens: Keep only the latest version of each object); otherwise deleted data stays hidden in the bucket and keeps costing storage. 3. Make an Application Key (Application Keys > Add) with Read and Write for this one bucket only, and tick Allow List All Bucket Names (Backblaze says S3 needs it for listing; the setup worked with it ticked in our test). Write down the keyID, the applicationKey (shown once) and the bucket's Endpoint."));
  a.append(h("p", "small", "Free disk space on this server: PBS needs a temporary working area (the cache) on this server's disk and recommends " + (oc.rec || 64) + "-128 GiB free for it, on top of the system. Rule of thumb for the PBS VM: a system disk of 100-150 GB, or a second disk for the cache. The setup also limits the cache to half of the free space (at most 128 GiB), so it can never fill the disk."));
  const lowDisk = typeof oc.default_free === "number" && oc.default_free < (oc.rec || 64);
  if (lowDisk) a.append(h("p", oc.default_free < (oc.min || 16) ? "warnline" : "noteline", "Only " + oc.default_free + " GiB is free on the disk of this server for the cache (PBS recommends " + (oc.rec || 64) + "-128 GiB). Open Advanced to choose another disk, or enlarge the VM disk first."));
  const mk = (type, ph, cls) => { const i = h("input", "typed " + (cls || "")); i.type = type; i.placeholder = ph; i.autocomplete = type === "password" ? "new-password" : "off"; i.spellcheck = false; return i; };
  const lab = (t) => h("span", "lbl", t);
  const bucket = mk("text", "my-pbs-offsite"), host = mk("text", "s3.eu-central-003.backblazeb2.com", "wide"), keyid = mk("text", "keyID"), appkey = mk("password", "applicationKey", "wide");
  a.append(lab("Bucket name"), bucket, lab("Endpoint (copy it from the bucket details)"), host, lab("keyID"), keyid, lab("applicationKey (hidden, never shown or logged)"), appkey);
  const dt = h("details"); dt.append(h("summary", "", "Advanced (the defaults are fine for most)"));
  const sel = (opts) => { const e = h("select", "typed"); opts.forEach(([v, t]) => { const o = h("option", "", t); o.value = v; e.append(o); }); return e; };
  const stores = data0().local_stores || [];
  const mode = sel([["copy", "Keep a backup of an existing datastore in the cloud (recommended)"], ["direct", "Create an offsite datastore in Backblaze"]]);
  const source = sel(stores.map((n) => [n, n]));
  const usedNames = (data0().offsite || []).map((o) => o.name);
  const autoName = () => { if (!usedNames.includes("b2-offsite")) return "b2-offsite"; const b = ("b2-" + (mode.value === "copy" ? (source.value || "offsite") : "offsite")).toLowerCase().replace(/[^a-z0-9-]+/g, "-").replace(/-+$/, "").slice(0, 17); let n = b, i = 1; while (usedNames.includes(n) && i < 50) { i += 1; n = b + "-" + i; } return n; };
  let nameEdited = false;
  const name = mk("text", "b2-offsite"); name.value = autoName();
  const cache = mk("text", "/var/lib/pbs-s3-cache/b2-offsite", "wide"); cache.value = "/var/lib/pbs-s3-cache/b2-offsite";
  let cbase = "/var/lib/pbs-s3-cache/", cfree = typeof oc.default_free === "number" ? oc.default_free : null;
  cache.value = cbase + name.value;
  const chint = h("p", "small"), picks = h("div");
  const cmax = mk("text", "automatic"); let cmaxEdited = false;
  const cmaxHint = h("p", "small");
  (oc.choices || []).forEach((c) => {
    const b = h("button", "btn pick", "Use " + c.path.replace(/[^/]+$/, "") + " (" + c.free + " GiB free)");
    b.type = "button";
    b.onclick = () => { cbase = c.path.replace(/[^/]+$/, ""); cfree = c.free; cache.value = cbase + name.value; upd(); };
    picks.append(b);
  });
  const sched = sel([["night", "Every night at the time below"], ["0/2:00", "Every 2 hours"], ["hourly", "Every hour"]]);
  const timeIn = mk("text", "02:00"); timeIn.value = "02:00";
  const timeOk = () => sched.value !== "night" || /^([01]?[0-9]|2[0-3]):[0-5][0-9]$/.test(timeIn.value.trim());
  const copyTime = () => { if (sched.value !== "night") return sched.value; const t = timeIn.value.trim(); return /^[0-9]:/.test(t) ? "0" + t : t; };
  const ver = sel([["monthly", "Monthly (free: inside Backblaze's free download)"], ["weekly", "Weekly (about 4x the copy downloaded per month)"], ["off", "Never (not recommended)"]]);
  const vhint = h("p", "small");
  const kd = mk("text", "14"), kw = mk("text", "8"), km = mk("text", "6"); kd.value = "14"; kw.value = "8"; km.value = "6";
  const gc = mk("text", "sat 05:00"); gc.value = "sat 05:00";
  const start = h("input"); start.type = "checkbox";
  const startl = h("label", "small chk"); startl.append(start, document.createTextNode(" Start the first copy right now (otherwise at the schedule)"));
  const lsrc = lab("Datastore to copy"), lsch = lab("When should the copy run? (time like 02:30)");
  dt.append(lab("Copy or direct"), mode, lsrc, source, lab("Name"), name, lab("Cache folder (needs 64+ GiB free, not inside a datastore)"), cache, chint, picks,
            lab("Largest size of the cache in GiB (PBS removes the oldest cached data when it is full)"), cmax, cmaxHint,
            lsch, sched, timeIn, lab("Check of the copy in the bucket"), ver, vhint, lab("Keep daily / weekly / monthly"), kd, kw, km, lab("Clean-up (garbage collection) schedule"), gc, startl);
  if (lowDisk) dt.open = true;
  a.append(dt);
  const hint = h("p", "small"), sumline = h("p", "small");
  const row = h("div", "row"), yes = h("button", "btn go", "Set up"), no = closeBtn("Back", askMenuOff);
  const upd = () => {
    const direct = mode.value === "direct";
    const bk = bucket.value.trim() || "your bucket";
    sumline.textContent = direct ? "What will happen: a new datastore " + name.value + " is created in " + bk + ". Proxmox VE can then back up to it directly (you add it as a storage in Proxmox VE yourself). Your other datastores are not touched."
      : "What will happen: " + (sched.value === "night" ? "every night at " + copyTime() : sched.value === "hourly" ? "every hour" : "every 2 hours") + ", new backups from " + (source.value || "your datastore") + " are sent to " + bk + ". Nothing on " + (source.value || "your datastore") + " is changed.";
    source.disabled = direct; sched.disabled = direct; timeIn.disabled = direct;
    startl.hidden = direct; if (direct) start.checked = false;   // only a copy has a first copy to start
    lsrc.hidden = direct; source.hidden = direct; lsch.hidden = direct; sched.hidden = direct; timeIn.hidden = direct || sched.value !== "night";   // direct mode has no copy job
    const ds = (data0().datastores || []).find((x) => x.name === source.value);
    const gb = ds ? ds.used / 1e9 : 0;
    vhint.textContent = ver.value === "weekly" ? "A weekly check downloads about 4 times the copy per month. Backblaze gives 3 times free, so you pay roughly " + (gb ? ("USD " + (gb * 0.01).toFixed(1) + " extra per month for " + Math.round(gb) + " GB") : "0.01 USD per extra GB") + ". Monthly stays inside the free part."
      : ver.value === "off" ? "No automatic check. An unchecked copy is only a hope - test a restore now and then." : "A monthly check downloads about the size of the copy once a month, which is inside the free download.";
    const v = {bucket: bucket.value.trim(), host: host.value.trim().replace(/^https:\/\//, "").replace(/\/+$/, ""), keyid: keyid.value.trim(), appkey: appkey.value.trim()};
    const onDefault = cache.value.indexOf("/var/lib/pbs-s3-cache/") === 0;
    const cf = onDefault ? (typeof oc.default_free === "number" ? oc.default_free : null) : cfree;
    const tooSmall = cf !== null && cf < (oc.min || 16);
    const cfk = cache.value.indexOf(cbase) === 0 ? cf : null;   // free space is only known for the default folder or a disk picked above
    if (!cmaxEdited) cmax.value = cfk !== null ? String(Math.min(128, Math.max(4, Math.floor(cfk / 2)))) : "";   // unknown free space: empty = chosen by the script
    const cmv = cmax.value.trim(), cmNum = /^[0-9]{1,3}$/.test(cmv) && +cmv >= 1, cmOk = cmv === "" || (cmNum && (cfk === null || tooSmall || +cmv <= cfk));
    cmaxHint.textContent = cmv === "" ? "Left empty: chosen for you when you press Set up, half of the free space where the cache goes (4-128 GiB). The cache never grows beyond it, so it cannot fill the disk of this server."
      : !cmNum ? "The cache size limit must be a whole number of GiB (like 20), or empty for automatic." : (cfk !== null && !tooSmall && +cmv > cfk) ? "That is more than the " + cfk + " GiB free there. Choose a smaller limit."
      : "The cache never grows beyond this, so it cannot fill the disk of this server. Chosen for you: half of the free space (4-128 GiB).";
    chint.textContent = cf === null ? "" : (cf + " GiB free there. " + (cf < (oc.min || 16) ? "At least " + (oc.min || 16) + " GiB is needed - choose another disk or enlarge the VM disk." : cf < (oc.rec || 64) ? "PBS recommends " + (oc.rec || 64) + "-128 GiB; with less, more data is fetched from Backblaze again, which can cost download volume." : "That is enough."));
    yes.disabled = !secure || !offOk(v) || tooSmall || !cmOk || (mode.value === "copy" && !source.value) || (!direct && !timeOk());
    hint.textContent = bucket.value && (!OFF_RE.bucket.test(bucket.value.trim()) || bucket.value.trim().indexOf("b2-") === 0) ? "The bucket name must use only small letters (a-z), digits and -, 6-50 characters, not starting with b2-."
      : host.value && !OFF_RE.host.test(v.host) ? "The endpoint should look like s3.eu-central-003.backblazeb2.com."
      : appkey.value && !OFF_RE.appkey.test(v.appkey) ? "The application key looks wrong."
      : (!direct && !timeOk()) ? "The time must look like 02:30 (hours:minutes, 00:00 to 23:59)." : (mode.value === "copy" && !source.value ? "This server has no local datastore to copy. Choose Direct under Advanced." : "");
  };
  name.oninput = () => { nameEdited = true; cache.value = cbase + name.value; upd(); };
  const reName = () => { if (!nameEdited) { name.value = autoName(); cache.value = cbase + name.value; } };
  source.addEventListener("change", reName); mode.addEventListener("change", reName);
  cache.oninput = upd;
  [bucket, host, keyid, appkey, mode, source, ver, sched, timeIn].forEach((e) => { e.oninput = upd; e.onchange = upd; });
  cmax.oninput = () => { cmaxEdited = true; upd(); };
  upd();
  yes.onclick = async () => {
    yes.disabled = true;
    const form = {name: name.value.trim(), mode: mode.value, bucket: bucket.value.trim(), host: host.value.trim().replace(/^https:\/\//, "").replace(/\/+$/, ""), keyid: keyid.value.trim(), appkey: appkey.value.trim(),
      source: source.value, cache: cache.value.trim(), cache_max: cmax.value.trim(), schedule: mode.value === "direct" ? "02:00" : copyTime(), gc: gc.value.trim(), verify: ver.value, keep_daily: kd.value.trim(), keep_weekly: kw.value.trim(), keep_monthly: km.value.trim(), start: mode.value === "copy" && start.checked};
    const body = JSON.stringify({action: "offsite_setup", drive: "", confirm: true, form: form});
    appkey.value = keyid.value = "";
    try {
      const r = await fetch(BASE + "/api/action", {method: "POST", headers: {"X-PBS-Panel": "1", "Content-Type": "application/json"}, body: body});
      const j = await r.json();
      box.replaceChildren();
      if (!r.ok) { const e = h("div", "job fail"); e.append(h("div", "", "Not done: " + (j.error || r.status))); box.append(e); }
      else tick();
    } catch (e) { box.replaceChildren(); }
  };
  row.append(yes, no); a.append(sumline, hint, row); box.append(a); bucket.focus(); upd();
}
function askSettings(o) {
  const box = dlg(), a = h("div", "ask");
  a.append(h("p", "", "Change the settings of " + o.name));
  a.append(h("p", "small", "Prune decides how long backups are kept in the bucket. The cache folder, its size limit, the bucket and the key stay as they are."));
  const mk = (ph) => { const i = h("input", "typed"); i.type = "text"; i.placeholder = ph; i.autocomplete = "off"; i.spellcheck = false; return i; };
  const lab = (t) => h("span", "lbl", t);
  const sel = (opts) => { const e = h("select", "typed"); opts.forEach(([v, t]) => { const x = h("option", "", t); x.value = v; e.append(x); }); return e; };
  const k = (o.keep || "14/8/6").split("/");
  const kd = mk("14"), kw = mk("8"), km = mk("6"); kd.value = k[0] || "14"; kw.value = k[1] || "8"; km.value = k[2] || "6";
  const gc = mk("sat 05:00"); gc.value = o.gc || "sat 05:00";
  const ver = sel([["monthly", "Monthly (free: inside Backblaze's free download)"], ["weekly", "Weekly (about 4x the copy downloaded per month)"], ["off", "Never (not recommended)"]]);
  ver.value = o.verify || "monthly";
  const sched = sel([["night", "Every night at the time below"], ["0/2:00", "Every 2 hours"], ["hourly", "Every hour"]]);
  const timeIn = mk("02:00");
  const cur = o.schedule || "02:00";
  if (cur === "hourly" || cur === "0/2:00") sched.value = cur; else { sched.value = "night"; timeIn.value = cur; }
  if (!timeIn.value) timeIn.value = "02:00";
  const isCopy = o.mode === "copy";
  const timeOk = () => !isCopy || sched.value !== "night" || /^([01]?[0-9]|2[0-3]):[0-5][0-9]$/.test(timeIn.value.trim());
  const copyTime = () => { if (sched.value !== "night") return sched.value; const t = timeIn.value.trim(); return /^[0-9]:/.test(t) ? "0" + t : t; };
  a.append(lab("Prune: keep daily / weekly / monthly backups"), kd, kw, km);
  if (isCopy) a.append(lab("When should the copy run?"), sched, timeIn);
  a.append(lab("Garbage collection schedule"), gc, lab("Verify"), ver);
  const hint = h("p", "small");
  const row = h("div", "row"), yes = h("button", "btn go", "Save changes"), no = closeBtn("Cancel", askMenuOff);
  const num = (e) => /^[0-9]{1,3}$/.test(e.value.trim()) && +e.value.trim() >= 1;
  const upd = () => {
    timeIn.hidden = !isCopy || sched.value !== "night";
    const bad = !num(kd) || !num(kw) || !num(km) ? "The keep numbers must be whole numbers of 1 or more." : !/^[A-Za-z0-9*:\/,. -]{1,60}$/.test(gc.value.trim()) ? "The garbage collection schedule has characters that are not allowed." : !timeOk() ? "The time must look like 02:30 (hours:minutes, 00:00 to 23:59)." : "";
    hint.textContent = bad || (ver.value === "off" ? "No automatic verify. An unchecked copy is only a hope - test a restore now and then." : "");
    yes.disabled = bad !== "";
  };
  [kd, kw, km, gc, ver, sched, timeIn].forEach((e) => { e.oninput = upd; e.onchange = upd; });
  yes.onclick = async () => {
    yes.disabled = true;
    const form = {keep_daily: kd.value.trim(), keep_weekly: kw.value.trim(), keep_monthly: km.value.trim(), gc: gc.value.trim(), verify: ver.value, schedule: isCopy ? copyTime() : ""};
    try {
      const r = await fetch(BASE + "/api/action", {method: "POST", headers: {"X-PBS-Panel": "1", "Content-Type": "application/json"}, body: JSON.stringify({action: "offsite_settings", drive: o.name, confirm: true, form: form})});
      const j = await r.json();
      box.replaceChildren();
      if (!r.ok) { const e = h("div", "job fail"); e.append(h("div", "", "Not done: " + (j.error || r.status))); box.append(e); }
      else tick();
    } catch (e) { box.replaceChildren(); }
  };
  row.append(yes, no); a.append(hint, row); box.append(a); upd();
}
function askAlerts() {
  const box = dlg(), a = h("div", "ask"), al = data0().alerts || {mode: "none", where: ""};
  const secure = location.protocol === "https:" || location.hostname === "127.0.0.1";
  a.append(h("p", "", "Alerts for the offsite copy"));
  if (!secure) a.append(h("p", "warnline", "\u26A0 This page is plain HTTP, so the alerts cannot be changed here."));
  a.append(h("p", "small", "Get a message when an offsite copy fails or has not run for 2 days, once a day while it stays broken, and when it works again. A test message is sent first; the settings are only saved when it could be sent."));
  const mode = h("select", "typed");
  [["none", "No alerts"], ["url", "Push message / webhook (ntfy.sh, or any URL that accepts a POST)"], ["mail", "Email (needs a working sendmail / postfix on this server)"]].forEach(([v, t]) => { const x = h("option", "", t); x.value = v; mode.append(x); });
  mode.value = al.mode;
  const inp = (ph) => { const i = h("input", "typed wide"); i.type = "text"; i.placeholder = ph; i.autocomplete = "off"; i.spellcheck = false; return i; };
  const url = inp("https://ntfy.sh/my-secret-topic"), mail = inp("me@example.com");
  if (al.mode === "mail") mail.value = al.where;
  const hint = h("p", "small"), row = h("div", "row"), yes = h("button", "btn go", "Save"), no = closeBtn("Cancel", askMenuOff);
  const upd = () => {
    url.hidden = mode.value !== "url"; mail.hidden = mode.value !== "mail";
    const bad = mode.value === "url" ? !/^https?:\/\/[!-~]{3,490}$/.test(url.value.trim()) : mode.value === "mail" ? !/^[^\s@]+@[^\s@]+$/.test(mail.value.trim()) : false;
    yes.textContent = mode.value === "none" ? "Save" : "Send a test and save";
    hint.textContent = mode.value === "url" ? "Keep the topic name secret: anyone who knows it can read the messages." + (al.mode === "url" ? " Now set: " + al.where + " (the full address is not shown, type it again to change it)." : "") : "";
    yes.disabled = bad || !secure;
  };
  [mode, url, mail].forEach((e) => { e.oninput = upd; e.onchange = upd; });
  yes.onclick = async () => {
    yes.disabled = true;
    try {
      const r = await fetch(BASE + "/api/action", {method: "POST", headers: {"X-PBS-Panel": "1", "Content-Type": "application/json"}, body: JSON.stringify({action: "offsite_alerts", drive: "", confirm: true, form: {mode: mode.value, url: url.value.trim(), mail: mail.value.trim()}})});
      const j = await r.json();
      box.replaceChildren();
      if (!r.ok) { const e = h("div", "job fail"); e.append(h("div", "", "Not done: " + (j.error || r.status))); box.append(e); }
      else tick();
    } catch (e) { box.replaceChildren(); }
  };
  row.append(yes, no); a.append(mode, url, mail, hint, row); box.append(a); upd();
}
function askMenuOff() { $("#ask").replaceChildren(); }
function data0() { return LASTDATA || {}; }

function offsiteCard(data) {
  const c = card("c12", "Offsite copy · Backblaze B2");
  if (!data.offsite.length) {
    c.append(h("p", "small", "Keep a second copy of your backups in a Backblaze B2 bucket. Nothing in your local datastore is changed. Backblaze costs money: storage, plus download beyond a free allowance."));
    const b = h("button", "btn warnb", "Set up offsite copy..."); b.onclick = () => askOffsite();
    const r = h("div", "acts"); r.append(b); c.append(r); return c;
  }
  data.offsite.forEach((o) => {
    const l = o.last || {}, when = l.ended ? " \u00B7 " + agoLong(Math.max(0, data.time - l.ended)) : "";
    const st = l.state === "ok" ? chip("last " + o.last_what + " OK" + when, "good") : l.state === "running" ? chip("running now", "info") : l.state === "never" ? chip("no " + o.last_what + " has run yet", "warn")
      : chip("last " + o.last_what + " " + l.state + (l.status ? ": " + l.status.slice(0, 60) : ""), l.state === "failed" ? "bad" : "warn");
    const top = h("div", "ds"); top.append(h("div", "", o.name + (o.mode === "copy" ? " · copy of " + o.source : " · direct to the bucket") + " · bucket " + o.bucket));
    const chips = h("div", "chips"); chips.append(st); if (!o.datastore_present) chips.append(chip("datastore missing in PBS", "bad"));
    top.append(chips);
    top.append(kv([["Endpoint", o.host], ["Schedule", o.mode === "copy" ? o.schedule : "backups come from Proxmox VE"], ["Keeps", ((k) => k.length === 3 ? k[0] + " daily / " + k[1] + " weekly / " + k[2] + " monthly" : "?")((o.keep || "").split("/"))],
      ["Check of the copy", o.verify || "?"], ["Cache", o.cache + (o.cache_free_gib !== null ? " · " + o.cache_free_gib + " GiB free" + (o.cache_free_gib < 64 ? " (PBS recommends 64-128 GiB)" : "") : "") + (o.cache_max_gib ? " \u00B7 limit " + o.cache_max_gib + " GiB" : "")]]));
    c.append(top);
    const r = h("div", "acts");
    if (o.mode === "copy") { const b = h("button", "btn warnb", "Copy now..."); b.onclick = () => ask("offsite_sync", o.name, "Copy " + o.name + " now", "Starts the copy job right now. It keeps running inside PBS even if you close this page; the first full copy can take many hours and uses your upload line. Follow it under Administration > Tasks in the PBS web interface."); r.append(b); }
    const vb = h("button", "btn warnb", "Verify now..."); vb.onclick = () => ask("offsite_verify", o.name, "Verify " + o.name + " now", "PBS reads every backup in the bucket back and checks it. This downloads about the size of the whole copy (free up to 3 times what is stored per month at Backblaze, then 0.01 USD per GB). A big copy takes a long time; it keeps running inside PBS if you close this page. Follow it under Administration > Tasks in the PBS web interface."); r.append(vb);
    const sb = h("button", "btn", "Change settings..."); sb.onclick = () => askSettings(o); r.append(sb);
    const rm = h("button", "btn warnb", "Remove..."); rm.onclick = () => ask("offsite_remove", o.name, "Remove the offsite copy " + o.name, "Removes the copy job, the prune and verify jobs, the datastore entry and the endpoint from this server. Your backups in the Backblaze bucket are NOT deleted (they keep costing storage until you delete them in Backblaze). Your local datastore is not touched. The local cache folder (only temporary copies; " + o.cache + ") is deleted too. If Proxmox VE uses this datastore as a storage, remove that entry yourself.", o.name, "WARNING: this server stops copying to Backblaze until you set it up again.");
    r.append(rm); c.append(r);
  });
  const al = data.alerts || {mode: "none", where: ""};
  c.append(h("p", "small", "Alerts: " + (al.mode === "url" ? "push message to " + al.where : al.mode === "mail" ? "email to " + al.where : "off - you get no message when a copy fails")));
  const more = h("div", "acts"), mb = h("button", "btn", "Set up another offsite copy..."), ab = h("button", "btn", "Alerts...");
  ab.onclick = () => askAlerts(); mb.onclick = () => askOffsite(); more.append(ab, mb); c.append(more);
  return c;
}

function ask(action, drive, title, text, typeName, danger) {
  const box = $("#ask"); box.replaceChildren();
  const a = h("div", "ask" + (danger ? " danger" : "")); a.append(h("p", "", title + "?"));
  if (danger) a.append(h("p", "warnline", "\u26A0 " + danger));
  a.append(h("p", "small", text));
  const row = h("div", "row"), yes = h("button", "btn go", "Yes, do it"), no = h("button", "btn", "Cancel");
  no.onclick = () => box.replaceChildren();
  let inp = null;
  if (typeName) {
    a.append(h("p", "small", (action.indexOf("offsite") === 0 ? "Type the name (" : "Type the drive name (") + typeName + ") to continue:"));
    inp = h("input", "typed"); inp.type = "text"; inp.autocomplete = "off"; inp.spellcheck = false;
    yes.disabled = true;
    inp.oninput = () => { yes.disabled = inp.value !== typeName; };
    a.append(inp);
  }
  yes.onclick = async () => {
    yes.disabled = true;
    try {
      const r = await fetch(BASE + "/api/action", {method: "POST", headers: {"X-PBS-Panel": "1", "Content-Type": "application/json"}, body: JSON.stringify({action: action, drive: drive, confirm: true, name: inp ? inp.value : ""})});
      const j = await r.json();
      box.replaceChildren();
      if (!r.ok) { const e = h("div", "job fail"); e.append(h("div", "", "Not done: " + (j.error || r.status))); box.append(e); }
      else tick();
    } catch (e) { box.replaceChildren(); }
  };
  row.append(yes, no); a.append(row); box.append(a); (typeof inp !== "undefined" && inp ? inp : no).focus();
}

const SEEN = {};     // job id -> true once it has been shown to the end
let SHOWN = 0;
function jobText(j) {
  if (j.rc !== 0) return "Failed (code " + j.rc + "): " + j.label;
  if (j.label.indexOf("Check and repair") === 0) return "\u2714 Checked " + j.label.slice(17, -4) + (j.out ? " - the monitor did this:" : " - session and mount are OK, nothing needed repair");
  if (j.label.indexOf("Clear the monitor log") === 0) return "\u2714 Log cleared - a copy was saved";
  if (j.label.indexOf("Remove drive") === 0) return "\u2714 Drive removed from this server - details below";
  if (j.label.indexOf("Change the CHAP login") === 0) return "\u2714 CHAP login saved - details below";
  if (j.label.indexOf("Update the drive monitors") === 0) return "\u2714 Drive monitors checked - details below";
  if (j.label.indexOf("Set up the offsite copy") === 0) return "\u2714 Offsite copy set up - details below";
  if (j.label.indexOf("Offsite copy: copy") === 0) return "\u2714 Copy job started - details below";
  if (j.label.indexOf("Remove the offsite copy") === 0) return "\u2714 Offsite copy removed - details below";
  if (j.label.indexOf("Change the offsite alerts") === 0) return "\u2714 Alerts saved - details below";
  if (j.label.indexOf("Restart the PBS") === 0) return "\u2714 PBS services restarted";
  return "\u2714 Done: " + j.label;
}
function askAdd() {
  const box = $("#ask"); box.replaceChildren();
  const a = h("div", "ask danger");
  a.append(h("p", "", "Add another drive?"));
  a.append(h("p", "warnline", "\u26A0 Choose the LUN with care. If you pick a LUN that already holds data and then choose to format it, that data is erased for good."));
  a.append(h("p", "small", "The guide opens in a new tab. It shows the size and identity of the LUN before anything is formatted, and formatting only starts after you type ERASE. You can also keep a filesystem that is already on the LUN. Nothing is changed until you start an installation part in the guide."));
  const row = h("div", "row"), yes = h("button", "btn go", "Open the add-drive guide"), no = h("button", "btn", "Cancel");
  no.onclick = () => box.replaceChildren();
  yes.onclick = async () => {
    yes.disabled = true; yes.textContent = "Starting...";
    try {
      const r = await fetch(BASE + "/api/add_guide", {method: "POST", headers: {"X-PBS-Panel": "1", "Content-Type": "application/json"}, body: JSON.stringify({confirm: true})});
      const j = await r.json();
      box.replaceChildren();
      const c = h("div", "job " + (r.ok ? "ok" : "fail"));
      c.dataset.kind = "add";
      if (r.ok) {
        ADDBASE = NDRIVES;
        const l = h("a", "", j.url); l.href = j.url; l.target = "_blank"; l.rel = "noopener noreferrer";
        c.append(h("div", "jt", "\u2714 The add-drive guide is running. Open it here (new tab):"), l);
        c.append(h("p", "small", "Your browser warns about the certificate - it is this server's own. The guide closes itself after 30 minutes without use, or with its own Close button."));
        const cl = h("button", "btn", "Close"); cl.onclick = () => box.replaceChildren(); c.append(cl);
      } else c.append(h("div", "", "Not started: " + (j.error || r.status)));
      box.append(c);
    } catch (e) { box.replaceChildren(); }
  };
  row.append(yes, no); a.append(row); box.append(a); (typeof inp !== "undefined" && inp ? inp : no).focus();
}

let SHOWN_STATE = "";
function paintJob(j, now) {
  const box = $("#job"), res = $("#res");
  if (!j || !j.id || SEEN[j.id]) { box.replaceChildren(); return; }
  if (!j.running && now - j.ended > 6 && SHOWN !== j.id) { SEEN[j.id] = true; box.replaceChildren(); return; }   // an old result from before this page was opened
  const done = !j.running, ok = done && j.rc === 0, big = done && (!!j.out || !ok);
  const key = j.running ? "run" : big ? "big" : "ok";
  if (SHOWN === j.id && SHOWN_STATE === key) return;
  SHOWN = j.id; SHOWN_STATE = key;
  if (j.running) {
    const c = h("div", "job run"); c.append(h("div", "jt", "Running: " + j.label + " ..."));
    box.replaceChildren(c); res.replaceChildren(); return;
  }
  box.replaceChildren();
  if (big) {      // a result with a log (or a failure) is a dialog in the middle of the screen
    const c = h("div", "job " + (ok ? "ok" : "fail")), t = h("div", "jt", jobText(j));
    const x = h("button", "btn x", "Close"); x.onclick = () => { SEEN[j.id] = true; res.replaceChildren(); };
    t.prepend(x); c.append(t);
    if (j.out) c.append(h("pre", "", j.out));
    res.replaceChildren(c); x.focus();
    return;
  }
  const f = h("div", "job ok flash"); f.append(h("div", "jt", jobText(j)));
  box.replaceChildren(f);
  setTimeout(() => { SEEN[j.id] = true; if (SHOWN === j.id) box.replaceChildren(); }, 6200);
}
function closeDialogs() {
  const ab = $("#ask"), rb = $("#res");
  if (ab.firstChild) { ab.replaceChildren(); return true; }
  if (rb.firstChild) { SEEN[SHOWN] = true; rb.replaceChildren(); return true; }
  return false;
}
document.addEventListener("keydown", (e) => { if (e.key === "Escape") closeDialogs(); });
for (const id of ["#ask", "#res"]) {
  const el = $(id);
  el.addEventListener("click", (e) => { if (e.target === el) closeDialogs(); });
  new MutationObserver(() => document.documentElement.classList.toggle("lock", !!($("#ask").firstChild || $("#res").firstChild))).observe(el, {childList: true});
}

function push(d) {
  const hi = HIST[d.name] || (HIST[d.name] = {r: [], w: [], l: []});
  if (!d.io) return;
  hi.r.push(d.io.read); hi.w.push(d.io.write); hi.l.push(Math.max(d.io.rlat, d.io.wlat));
  for (const k of ["r", "w", "l"]) while (hi[k].length > MAXPTS) hi[k].shift();
}

function render(data) {
  const g = $("#grid"), notes = $("#notes"), ho = data.host;
  $("#hostline").textContent = ho.hostname + " · " + ho.ip + " · PBS " + (ho.pbs || "?") + " · " + ho.os;
  const hl = data.health, pill = $("#pill");
  pill.className = "pill " + hl.level;
  $("#pilltxt").textContent = hl.level === "good" ? "ALL SYSTEMS HEALTHY" : hl.level === "warn" ? "NEEDS A LOOK" : "PROBLEM";
  notes.replaceChildren();
  hl.bad.forEach((t) => notes.append(h("li", "bad", t)));
  hl.warn.forEach((t) => notes.append(h("li", "warn", t)));
  paintJob(data.job, data.time);
  NDRIVES = data.drives.length; LASTDRIVES = data.drives; LASTDATA = data;
  if (ADDBASE !== null && (data.drives.length > ADDBASE || (data.add && !data.add.running))) {
    const fresh = data.drives.length > ADDBASE;
    ADDBASE = null;
    const ab = $("#ask");
    if (ab.firstChild && ab.firstChild.dataset && ab.firstChild.dataset.kind === "add") ab.replaceChildren();   // the link is no longer needed
    if (fresh) {
      const n = h("div", "job ok flash"), t = h("div", "jt", "\u2714 New drive detected - the add-drive link is closed");
      n.append(t); $("#note").replaceChildren(n); setTimeout(() => $("#note").replaceChildren(), 6200);
    }
  }
  data.drives.forEach(push);
  const frag = document.createDocumentFragment();
  const srv = card("c4", "Server");
  srv.append(kv([["Uptime", dur(ho.uptime)], ["Load", ho.load.join("  ") + "  (" + ho.cores + " cores)"], ["Kernel", ho.kernel], ["Installer", "v" + ho.installer]]));
  const m = h("div"); m.style.marginTop = "10px";
  m.append(meter("Memory", ho.mem_used, ho.mem_total), meter("System disk", ho.sysdisk.used, ho.sysdisk.total));
  srv.append(m); frag.append(srv);
  const ds = card("c8", "Backups · datastores");
  if (!data.datastores.length) ds.append(h("p", "small", "No datastore found yet."));
  data.datastores.forEach((x) => { const b = h("div", "ds"); b.append(h("div", "", x.name), x.missing ? meter(x.path, 0, 0, "drive not available") : meter(x.path, x.used, x.total)); ds.append(b); });
  const sv = h("div", "svc"); sv.style.marginTop = "14px";
  data.services.forEach((x) => sv.append(x.needed ? chip(x.name + " " + (x.active ? "active" : "inactive"), x.active ? "good" : (x.name === "fstrim.timer" ? "warn" : "bad")) : chip(x.name + (data.drives.length ? " · not needed on a thick LUN" : " · no iSCSI drive here"), "")));
  ds.append(h("h2", "", "Services")); ds.lastChild.style.marginTop = "16px"; ds.append(sv);
  const rb = h("button", "btn warnb", "Restart PBS services");
  rb.onclick = () => ask("restart_pbs", "", "Restart the PBS services", "Restarts proxmox-backup and proxmox-backup-proxy. A backup or job that is running right now will be interrupted, and the PBS web page is gone for a few seconds. Do not do this during a backup.", "", "WARNING: a backup that is running right now will be interrupted.");
  const ra = h("div", "acts"); ra.append(rb); ds.append(ra);
  frag.append(ds);
  data.drives.forEach((d) => frag.append(drive(d)));
  if (!data.drives.length) { const c = card("c12", "iSCSI"); c.append(h("p", "small", "No iSCSI drive was set up by this installer on this server.")); frag.append(c); }
  const ad = card("c12", "Drives");
  ad.append(h("p", "small", "Details, add a drive, change the CHAP login, remove a drive and update the monitors."));
  const ab = h("button", "btn warnb", "Drives menu...");
  ab.onclick = () => askMenu();
  const aa = h("div", "acts"); aa.append(ab); ad.append(aa); frag.append(ad);
  frag.append(offsiteCard(data));
  const lg = card("c12", "Monitor log · last lines" + (data.events ? " · " + data.events + " problem event(s) in 24 h" : ""));
  const pre = h("pre", "log"); pre.textContent = data.log_tail.length ? data.log_tail.join("\n") : "The log is empty."; lg.append(pre);
  const cb = h("button", "btn", "Clear the log...");
  cb.onclick = () => ask("clear_log", "", "Clear the monitor log", "A copy of the log is saved next to it (iscsi-monitor.log.cleared-<date>), then the log is emptied. The yellow warning about problem events goes away. A problem that is still there stays visible, because that comes from the current status, not from the log.");
  const ca = h("div", "acts"); ca.append(cb); lg.append(ca); frag.append(lg);
  g.replaceChildren(frag);
  const lp = g.querySelector(".log"); if (lp) lp.scrollTop = lp.scrollHeight;
}

async function tick() {
  if (document.hidden) return;
  try {
    const r = await fetch(BASE + "/api/status", {method: "POST", headers: {"X-PBS-Panel": "1", "Content-Type": "application/json"}, body: JSON.stringify({visible: true}), cache: "no-store"});
    if (!r.ok) throw new Error("http " + r.status);
    render(await r.json()); FAILS = 0; $("#lost").classList.remove("on");
  } catch (e) { if (++FAILS >= 2) $("#lost").classList.add("on"); }
}
function start() { clearInterval(TIMER); tick(); TIMER = setInterval(tick, 3000); }
document.addEventListener("visibilitychange", () => { if (!document.hidden) start(); });
$("#quit").onclick = async () => {
  try { await fetch(BASE + "/api/quit", {method: "POST", headers: {"X-PBS-Panel": "1", "Content-Type": "application/json"}, body: "{}"}); } catch (e) { /* closing */ }
  clearInterval(TIMER); document.body.replaceChildren(h("p", "", "The panel is closed. Nothing was changed on the server. You can close this tab."));
  document.body.firstChild.style.padding = "40px"; document.body.firstChild.style.textAlign = "center";
};
start();
</script></body></html>
'''


if __name__ == "__main__":
    main()
WEB_PANEL_PY_EOF
}

# What the guide needs to know about this server (fills the first page)
web_basics() {
    # shellcheck disable=SC1091
    OS_PRETTY=$(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-Debian}" || echo "unknown")
    PBS_VERSION=$(proxmox-backup-manager versions 2>/dev/null | head -n 1 | awk '{print $2}' || true)
    HOST_NAME=$(hostname -f 2>/dev/null || hostname)
    HOST_IP=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
    INITIATOR_IQN=$(awk -F= '/^InitiatorName=/ {print $2}' /etc/iscsi/initiatorname.iscsi 2>/dev/null || true)
}

web_info() {
    local f t miss="" drives="" dss="" sug
    web_basics
    for t in iscsiadm parted mkfs.xfs mkfs.ext4 sgdisk; do
        if ! command -v "$t" >/dev/null 2>&1; then miss+="${miss:+, }${t}"; fi
    done
    for f in /usr/local/bin/check-iscsi-session-*.sh; do
        if [[ -f "$f" ]]; then
            t=$(refresh_field "$f" MOUNT_PATH) || t=""
            if [[ -n "$t" ]]; then drives+="${drives:+, }${t}"; fi
        fi
    done
    dss=$(awk '/^datastore:/ { print $2 }' "$DS_CFG" 2>/dev/null | paste -sd, - | sed 's/,/, /g' || true)
    sug=$( ( prepare_add_drive; echo "${MOUNT_PATH}|${DS_NAME}" ) 2>/dev/null || true )
    if [[ -z "$drives" ]]; then sug="/mnt/synology|synology-backup"; fi
    printf 'host\t%s\nip\t%s\npbs\t%s\nos\t%s\nversion\t%s\ninitiator\t%s\n' \
        "$HOST_NAME" "${HOST_IP:-}" "${PBS_VERSION:-}" "$OS_PRETTY" "$VERSION" "${INITIATOR_IQN:-}"
    printf 'tools_missing\t%s\ndrives\t%s\ndatastores\t%s\n' "$miss" "$drives" "$dss"
    printf 'mount_default\t%s\nds_default\t%s\n' "${sug%%|*}" "${sug##*|}"
    printf 'cron\t%s\ncurl\t%s\nsendmail\t%s\n' \
        "$(command -v crontab >/dev/null 2>&1 && echo 1 || echo 0)" \
        "$(command -v curl >/dev/null 2>&1 && echo 1 || echo 0)" \
        "$(command -v sendmail >/dev/null 2>&1 && echo 1 || echo 0)"
    printf 'motd_mode\t%s\n' "$(motd_conf_val MODE 2>/dev/null || true)"
    printf 'add\t%s\n' "${PBS_WEB_ADD:-0}"
}

# The answers arrive as WA_* environment variables (the Python side has already limited them to
# plain values). They are only ever used as data and are checked again by the same rules the
# terminal uses.
web_load_answers() {
    local t i
    DO_REPO=${WA_DO_REPO:-1};       DO_UPGRADE=${WA_DO_UPGRADE:-1}
    DO_ISCSI=${WA_DO_ISCSI:-1};     DO_DS=${WA_DO_DS:-1}
    DO_NAG=${WA_DO_NAG:-0};         DO_MOTD=${WA_DO_MOTD:-1}
    if [[ "${PBS_WEB_ADD:-0}" == "1" ]]; then
        # --web-add: one more drive. No repository, upgrade, popup or login-screen changes.
        ADD_DRIVE=1; DO_REPO=0; DO_UPGRADE=0; DO_NAG=0; DO_MOTD=0
    fi
    PORTAL_IP="${WA_PORTAL:-}";     PORTAL_IP="${PORTAL_IP// /}"
    TARGET_IQN="${WA_IQN:-}"
    # chap_mode: 1 = a CHAP login typed here, 0 = no authentication, 2 = keep the login already stored
    WEB_CHAP_MODE=${WA_CHAP_MODE:-1}
    CHAP_MODE=$WEB_CHAP_MODE; CHAP_KEEP=0; CHAP_USER="${WA_CHAP_USER:-}"; CHAP_PASS=""
    if [[ $WEB_CHAP_MODE -eq 2 ]]; then CHAP_MODE=1; CHAP_KEEP=1; fi
    DISK_ACTION="${WA_DISK_ACTION:-new}"
    FS_TYPE="${WA_FS:-ext4}"
    LUN_PROV="${WA_LUN_PROV:-thin}"
    MOUNT_PATH="${WA_MOUNT_PATH:-}"
    DS_NAME="${WA_DS_NAME:-}";      DS_PATH="${WA_DS_PATH:-}"
    WEB_DS_PATH_OK=${WA_DS_PATH_CONFIRM:-0}
    WEB_DS_SKIP=${WA_DS_SKIP:-0}
    NOTIFY_MODE="${WA_NOTIFY_MODE:-none}"
    NOTIFY_URL="${WA_NOTIFY_URL:-}"; NOTIFY_MAIL="${WA_NOTIFY_MAIL:-}"
    MOTD_MODE="${WA_MOTD_MODE:-prompt}"
    # the LUN: either looked at by the guide (lun_known=1) or described by the user
    LUN_SIZE=""; LUN_SIZE_H="(size unknown)"; LUN_EMPTY=0; PROBE_PBS=0; PROBE_PBS_SUB=""; PROBE_FILES=0
    PROBE_MOUNTED_AT=""; LUN_DEVS=(); LUN_NUM=""; PROBE_GROUPS=0
    LUN_WWN="${WA_LUN_WWN:-}"; LUN_SERIAL="${WA_LUN_SERIAL:-}"
    if [[ ${WA_LUN_KNOWN:-0} -eq 1 ]]; then
        LUN_SIZE_H="${WA_LUN_SIZE_H:-?}"; LUN_NUM="${WA_LUN_NUM:-}"; LUN_EMPTY=${WA_LUN_EMPTY:-0}
        LUN_SIZE="${WA_LUN_BYTES:-}"
        PROBE_PBS=${WA_PROBE_PBS:-0}; PROBE_PBS_SUB="${WA_PROBE_SUB:-}"; PROBE_FILES=${WA_PROBE_FILES:-0}
        PROBE_MOUNTED_AT="${WA_MOUNTED_AT:-}"; PROBE_GROUPS=${WA_PROBE_GROUPS:-0}
        for (( i = 0; i < ${WA_LUN_COUNT:-1}; i++ )); do LUN_DEVS+=("lun"); done
        if [[ "$DISK_ACTION" == "mounted" ]]; then MOUNT_PATH="$PROBE_MOUNTED_AT"; fi
    elif [[ "$DISK_ACTION" == "keep" ]]; then
        PROBE_PBS=1
    fi
    case "$LUN_PROV" in
        thin) LUN_DISCARD=1 ;;
        unknown) LUN_DISCARD=${WA_LUN_DISCARD:-0} ;;
        *) LUN_DISCARD=0 ;;
    esac
    DS_REUSE=0; DS_SKIP=0
    if [[ $DO_ISCSI -eq 1 && $PROBE_PBS -eq 1 && ( "$DISK_ACTION" == "keep" || "$DISK_ACTION" == "mounted" ) ]]; then DS_REUSE=1; fi
    # same default as the terminal: a sub-folder when the LUN holds other files
    if [[ $DO_ISCSI -eq 1 && $DS_REUSE -eq 0 && -z "$DS_PATH" ]]; then
        DS_PATH="$MOUNT_PATH"
        if [[ "$DISK_ACTION" == "keep" && $PROBE_FILES -gt 0 ]]; then DS_PATH="${MOUNT_PATH}/pbs-datastore"; fi
    fi
    # tools that are not installed yet: the plan starts with installing them
    DRY_OFFLINE=0
    if [[ $DO_ISCSI -eq 1 ]]; then
        for t in iscsiadm parted mkfs.xfs sgdisk; do
            if ! command -v "$t" >/dev/null 2>&1; then DRY_OFFLINE=1; fi
        done
    fi
}

# Checks one field with the terminal's own rules. Sets WF_ERR, WF_HINT, WF_WARN and WF_NORM.
web_check_field() {
    WF_ERR=""; WF_HINT=""; WF_WARN=""; WF_NORM=""
    case "$1" in
        portal)
            if [[ -z "$PORTAL_IP" ]]; then
                WF_ERR="Enter the IP address of your Synology."
            elif ! valid_portal "$PORTAL_IP"; then
                WF_ERR="That does not look like an IP address or a host name."
            fi
            WF_NORM="$PORTAL_IP"
            ;;
        iqn)
            if [[ -z "$TARGET_IQN" ]]; then
                WF_ERR="Enter the target IQN."
            elif ! valid_iqn "$TARGET_IQN"; then
                WF_ERR="That is not an iSCSI name. It starts with iqn. followed by a year and month, like iqn.2000-01.com.synology:..."
            fi
            ;;
        chap_user)
            if [[ $WEB_CHAP_MODE -eq 1 && -z "$CHAP_USER" ]]; then WF_ERR="Enter the CHAP username."; fi
            ;;
        mount_path)
            if [[ -z "$MOUNT_PATH" ]]; then
                WF_ERR="Enter a mount path, for example /mnt/synology."
            elif check_mount_path "$MOUNT_PATH"; then
                WF_NORM="$MP_NORM"; WF_WARN="$MP_WARN"
            else
                WF_ERR="$MP_ERR"; WF_HINT="$MP_HINT"; WF_NORM="$MP_NORM"
            fi
            ;;
        ds_name)
            if ! valid_ds_name "$DS_NAME"; then
                WF_ERR="Use 3-32 characters: letters, digits, dot, underscore or dash (not starting with . or -)."
            elif ds_exists "$DS_NAME"; then
                if [[ $WEB_DS_SKIP -eq 1 ]]; then
                    WF_WARN="A datastore called '${DS_NAME}' already exists - it is kept and this step is skipped."
                else
                    WF_ERR="A datastore called '${DS_NAME}' already exists on this server."
                    WF_HINT="Choose another name, or tick the box to keep the existing datastore and skip this step."
                fi
            fi
            ;;
        ds_path)
            if [[ $DO_ISCSI -eq 1 && $DS_REUSE -eq 1 ]]; then
                WF_NORM="$MOUNT_PATH"
            elif [[ -z "$DS_PATH" ]]; then
                WF_ERR="Enter the datastore path."
            elif [[ $DO_ISCSI -eq 1 ]]; then
                if check_ds_path "$DS_PATH" iscsi; then WF_NORM="$DP_NORM"; else WF_ERR="$DP_ERR"; WF_HINT="$DP_HINT"; WF_NORM="$DP_NORM"; fi
            else
                if check_ds_path "$DS_PATH" local; then
                    WF_NORM="$DP_NORM"
                    if [[ -n "$DP_WARN" && $WEB_DS_PATH_OK -ne 1 ]]; then
                        WF_ERR="$DP_WARN"
                        WF_HINT="Tick the box to use it anyway."
                    fi
                else
                    WF_ERR="$DP_ERR"; WF_NORM="$DP_NORM"
                fi
            fi
            ;;
        notify_url)
            if [[ "$NOTIFY_MODE" == "url" ]]; then
                if [[ -z "$NOTIFY_URL" ]]; then
                    WF_ERR="Enter the alert URL."
                elif ! valid_alert_url "$NOTIFY_URL"; then
                    WF_ERR="The URL must start with http:// or https:// and contain no spaces."
                fi
            fi
            ;;
        notify_mail)
            if [[ "$NOTIFY_MODE" == "mail" ]]; then
                if ! command -v sendmail >/dev/null 2>&1; then
                    WF_ERR="sendmail was not found on this server - set up postfix first, or use a push message."
                elif [[ -z "$NOTIFY_MAIL" ]]; then
                    WF_ERR="Enter the email address."
                elif ! valid_alert_mail "$NOTIFY_MAIL"; then
                    WF_ERR="That does not look like an email address."
                fi
            fi
            ;;
        *)
            WF_ERR="unknown field"
            ;;
    esac
}

web_one_line() { local v="$*"; v="${v//$'\n'/ }"; v="${v//$'\t'/ }"; printf '%s' "$v"; }

web_plan() {
    local f nerr=0 fields=()
    if [[ $DO_ISCSI -eq 1 ]]; then
        fields+=(portal iqn chap_user)
        if [[ "$DISK_ACTION" != "mounted" ]]; then fields+=(mount_path); fi
    fi
    if [[ $DO_DS -eq 1 ]]; then fields+=(ds_name ds_path); fi
    if [[ $DO_ISCSI -eq 1 ]]; then fields+=(notify_url notify_mail); fi
    # use the cleaned-up mount path for the checks that depend on it
    if [[ $DO_ISCSI -eq 1 && "$DISK_ACTION" != "mounted" ]] && check_mount_path "$MOUNT_PATH"; then MOUNT_PATH="$MP_NORM"; fi
    for f in "${fields[@]}"; do
        web_check_field "$f"
        if [[ -n "$WF_ERR" ]]; then
            nerr=$(( nerr + 1 ))
            printf 'err\t%s\t%s\t%s\n' "$f" "$(web_one_line "$WF_ERR")" "$(web_one_line "$WF_HINT")"
        elif [[ -n "$WF_WARN" ]]; then
            printf 'warn\t%s\t%s\n' "$f" "$(web_one_line "$WF_WARN")"
        fi
        if [[ $f == mount_path && -n "$WF_NORM" ]]; then MOUNT_PATH="$WF_NORM"; fi
        if [[ $f == ds_path && -n "$WF_NORM" ]]; then DS_PATH="$WF_NORM"; fi
    done
    if [[ $nerr -gt 0 ]]; then
        printf 'ok\t0\n'
        return 0
    fi
    # same decisions as setup_datastore_questions
    if [[ $DO_DS -eq 1 ]]; then
        if [[ $WEB_DS_SKIP -eq 1 ]] && ds_exists "$DS_NAME"; then
            DS_SKIP=1
        fi
        if [[ $DS_REUSE -eq 1 ]]; then
            DS_PATH="${MOUNT_PATH}${PROBE_PBS_SUB}"
            f=$(ds_overlapping "$DS_PATH" | paste -sd' ' - || true)
            if [[ -n "$f" ]]; then
                printf 'warn\tds_path\t%s\n' "$(web_one_line "${DS_PATH} is already used by the datastore ${f} - it is left as it is and no new datastore is added.")"
                DS_SKIP=1
            fi
            if ! reuse_supported; then
                printf 'warn\tds_path\t%s\n' "This PBS version cannot re-attach from the command line (needs 3.3+). The LUN is still mounted - add it afterwards in the web UI."
            fi
        elif [[ $DO_ISCSI -eq 1 && -z "$DS_PATH" ]]; then
            DS_PATH="$MOUNT_PATH"
        fi
    fi
    printf 'ok\t1\n'
    review_table
    P() { DRY_N=$(( DRY_N + 1 )); printf 'step\t%s\t%s\n' "$DRY_N" "$(web_one_line "$*")"; }
    dry_plan_steps
}

# ---- finding the Synology's targets and looking at its LUNs (phase 1b) -------------------
# Both read-only. "discover" asks for the target list (nothing is saved). "probe" logs in, looks at
# the LUNs and logs out again, removing anything it created - the same as the terminal's test.
web_fail() { printf 'fail\t%s\t%s\t%s\n' "$1" "$(web_one_line "$2")" "$(web_one_line "${3:-}")"; }

web_kv_line() {   # web_kv_line TAG key value key value ...
    local k v out="$1"
    shift
    while [[ $# -ge 2 ]]; do
        k="$1"; v="$2"; shift 2
        v="${v//$'\t'/ }"; v="${v//$'\n'/$'\036'}"
        out+=$'\t'"${k}=${v}"
    done
    printf '%s\n' "$out"
}

web_discover() {
    local host port out rc=0 t st user conn
    web_load_answers
    if ! command -v iscsiadm >/dev/null 2>&1; then
        printf 'tools\tmissing\n'
        return 0
    fi
    web_check_field portal
    if [[ -n "$WF_ERR" ]]; then web_fail portal "$WF_ERR"; return 0; fi
    host="$PORTAL_IP"; port=3260
    if [[ "$PORTAL_IP" =~ ^(.+):([0-9]+)$ ]]; then host="${BASH_REMATCH[1]}"; port="${BASH_REMATCH[2]}"; fi
    if ! timeout 4 bash -c "exec 3<>/dev/tcp/${host}/${port}" 2>/dev/null; then
        web_fail unreachable "Cannot reach ${host} on port ${port}" "Check the IP, that iSCSI is enabled on the Synology, and your network / firewall."
        return 0
    fi
    out=$(timeout 30 iscsiadm -m discovery -t sendtargets -p "$PORTAL_IP" -o nonpersistent 2>&1) || rc=$?
    mapfile -t DISCOVERED_TARGETS < <(awk '$2 ~ /^iqn\./ { print $2 }' <<< "$out" | sort -u)
    if [[ $rc -ne 0 || ${#DISCOVERED_TARGETS[@]} -eq 0 ]]; then
        web_fail notargets "The Synology did not offer any iSCSI targets" "Create a target (see the guide) and check that it is enabled. $(head -n 2 <<< "$out" | tr '\n' ' ')"
        return 0
    fi
    for t in "${DISCOVERED_TARGETS[@]}"; do
        TARGET_IQN="$t"
        conn=0; if session_active; then conn=1; fi
        st=$(node_auth_state "$PORTAL_IP" "$t")
        user=""
        if [[ "$st" == "chap" ]]; then user=$(node_field "$PORTAL_IP" "$t" node.session.auth.username); fi
        web_kv_line target iqn "$t" connected "$conn" stored "$st" user "$user"
    done
    printf 'ok\t1\n'
}

web_probe_cleanup() {
    local n
    logout_probe
    for n in "${NODES_CREATED[@]}"; do
        iscsiadm -m node -T "${n%%|*}" -p "${n#*|}" -o delete >/dev/null 2>&1 || true
    done
    NODES_CREATED=()
}

web_login_fail() {   # same explanations as the terminal
    case "$1" in
        24) web_fail login "Login rejected by the Synology" "Usually the CHAP username or password is wrong, or this server is not allowed to use the target (permissions / masking). This server's initiator name: ${INITIATOR_IQN:-unknown}" ;;
        124|8) web_fail login "The Synology did not answer in time" "Check the network and that the target is enabled." ;;
        *) web_fail login "Login failed (exit code ${1})" "Check the target's permissions and that a LUN is mapped to it. This server's initiator name: ${INITIATOR_IQN:-unknown}" ;;
    esac
}

web_probe() {
    local out login_rc=0 devs d sel="" model num wwn sz state free_n=0 st
    web_load_answers
    CHAP_PASS="${WA_CHAP_PASS:-}"
    INSTALL_STARTED=0     # if this is cut short, the exit trap still logs out and removes what was created
    web_basics
    if ! command -v iscsiadm >/dev/null 2>&1; then printf 'tools\tmissing\n'; return 0; fi
    for st in portal iqn; do
        web_check_field "$st"
        if [[ -n "$WF_ERR" ]]; then web_fail "$st" "$WF_ERR"; return 0; fi
    done
    if session_active; then
        printf 'info\talready\tThis server is already connected to that target - its stored login is kept and nothing is changed.\n'
        PROBE_SESSION=0
    else
        st=$(node_auth_state "$PORTAL_IP" "$TARGET_IQN")
        if [[ "$st" != "missing" ]]; then
            # a saved record exists: a preview must not overwrite its login
            if [[ $WEB_CHAP_MODE -eq 2 && "$st" == "chap" ]] || [[ $WEB_CHAP_MODE -eq 0 && "$st" == "none" ]]; then
                :
            else
                web_fail record "This server already has a saved record for that target" "The guide does not overwrite a saved login. Use the stored login, or remove the old record first: iscsiadm -m node -T ${TARGET_IQN} -p ${PORTAL_IP} -o delete"
                return 0
            fi
        elif [[ $WEB_CHAP_MODE -eq 2 ]]; then
            web_fail record "There is no stored login for that target" "Choose CHAP and type the username and password."
            return 0
        fi
        if [[ $WEB_CHAP_MODE -eq 1 && ( -z "$CHAP_USER" || -z "$CHAP_PASS" ) ]]; then
            web_fail chap "Type the CHAP username and password" "Both are needed to test the login."
            return 0
        fi
        create_node_record
        apply_auth
        if [[ $NODE_PREEXISTED -eq 0 ]]; then node_update node.startup manual; fi
        out=$(timeout 30 iscsiadm -m node -T "$TARGET_IQN" -p "$PORTAL_IP" --login 2>&1) || login_rc=$?
        if [[ $login_rc -eq 0 ]]; then
            PROBE_SESSION=1
        elif [[ $login_rc -eq 15 ]]; then
            PROBE_SESSION=0
        else
            web_login_fail "$login_rc"
            web_probe_cleanup
            return 0
        fi
    fi
    devs=$(wait_for_devices) || devs=""
    if [[ -z "$devs" ]]; then
        web_fail nodisk "The login worked, but no disk appeared" "Most likely no LUN is mapped to this target on the Synology."
        web_probe_cleanup
        return 0
    fi
    mapfile -t LUN_DEVS <<< "$devs"
    for d in "${LUN_DEVS[@]}"; do
        sz=$(lun_attr "$d" SIZE)
        model=$(lsblk -dno VENDOR,MODEL "$d" 2>/dev/null | head -n 1 | xargs || true)
        num=$(lun_number "$d")
        wwn=$(lun_attr "$d" WWN)
        lun_drive_info "$d"
        if [[ -n "$LD_NAME" ]]; then
            state="in use · ${LD_DS:-no datastore}"; free_n=0
        else
            state="$(lun_summary "$d")"; free_n=1
        fi
        web_kv_line lun dev "$d" size_h "$sz" num "${num:-}" model "${model:-}" wwn "$wwn" \
            serial "$(lun_attr "$d" SERIAL)" state "$state" free "$free_n" in_use_name "${LD_NAME:-}" in_use_mount "${LD_MNT:-}" \
            bytes "$(lsblk -dnbo SIZE "$d" 2>/dev/null | tr -d ' ' || true)"
    done
    # one LUN, or the caller named one: look inside it (read-only, as the terminal does)
    LUN_NUM="${WA_LUN_NUM:-}"
    if [[ ${#LUN_DEVS[@]} -eq 1 ]]; then
        sel="${LUN_DEVS[0]}"
    elif [[ -n "$LUN_WWN$LUN_SERIAL$LUN_NUM" ]]; then
        sel=$(pick_chosen_lun "$devs") || sel=""
    fi
    if [[ -n "$sel" ]]; then
        DEVICE_PATH="$sel"
        probe_lun
        web_kv_line sel dev "$sel" size_h "$LUN_SIZE_H" bytes "${LUN_SIZE:-}" num "${LUN_NUM:-}" model "${LUN_MODEL:-}" wwn "${LUN_WWN:-}" \
            serial "${LUN_SERIAL:-}" prov "$LUN_PROV" discard "$LUN_DISCARD" empty "$LUN_EMPTY" fs "${PROBE_FS:-}" pbs "$PROBE_PBS" \
            pbs_sub "${PROBE_PBS_SUB:-}" groups "${PROBE_GROUPS:-0}" latest "${PROBE_LATEST:-}" used "${PROBE_USED:-}" \
            files "${PROBE_FILES:-0}" mounted_at "${PROBE_MOUNTED_AT:-}" other "${PROBE_OTHER:-}" node "${PROBE_NODE:-}" \
            inspected "${PROBE_INSPECTED:-0}" layout "${LUN_LAYOUT:-}"
    fi
    web_probe_cleanup
    printf 'ok\t1\n'
}

# ---- jobs: steps that really run (started by the page, shown live) -------------------------------
# Output protocol, one line each:  plan<TAB>id<TAB>label   step<TAB>id<TAB>label<TAB>run|ok|warn|fail|skip
#                                  log<TAB>text            done<TAB>ok|fail<TAB>message
web_job_run() {   # web_job_run ID "label" command...   (a failing command is reported, not fatal)
    local id="$1" label="$2" rcf rc
    shift 2
    printf 'step\t%s\t%s\trun\n' "$id" "$label"
    rcf=$(mktemp)
    {
        { echo; echo "=== $(date '+%F %T')  $label"; } >> "$LOG_FILE"
        "$@" </dev/null 2>&1 || echo $? > "$rcf"
    } | sed -u -e 's/\r/\n/g' -e 's/\x08/\n/g' -e 's/[^[:print:]\n]//g' | tee -a "$LOG_FILE" | sed -u '/^[[:space:]]*$/d; s/^/log\t/'
    rc=0
    [[ -s "$rcf" ]] && rc=$(cat "$rcf")
    rm -f "$rcf"
    WJ_RC=$rc
    return 0
}

web_job_step_end() {   # web_job_step_end ID label ok|warn|fail
    printf 'step\t%s\t%s\t%s\n' "$1" "$2" "$3"
}

web_iscsi_answers() {   # 0 = iscsid answers, 21 = it answers but no records exist yet
    local rc=0
    iscsiadm -m node || rc=$?
    [[ $rc -eq 0 || $rc -eq 21 ]]
}

job_install_tools() {
    local have=1 iq
    printf 'plan\tupdate\tUpdating package lists\n'
    printf 'plan\tinstall\tInstalling open-iscsi, parted and xfsprogs\n'
    printf 'plan\tmodules\tLoading the iSCSI kernel modules\n'
    printf 'plan\tservice\tStarting the iSCSI service\n'
    printf 'plan\tcheck\tChecking that iSCSI answers\n'
    if command -v iscsiadm >/dev/null 2>&1 && command -v parted >/dev/null 2>&1 && command -v mkfs.xfs >/dev/null 2>&1; then
        printf 'step\tupdate\tUpdating package lists\tskip\n'
        printf 'step\tinstall\tInstalling open-iscsi, parted and xfsprogs\tskip\n'
        printf 'log\tThe tools are already installed.\n'
        have=0
    fi
    if [[ $have -eq 1 ]]; then
        web_job_run update "Updating package lists" apt-get -q -o Dpkg::Progress-Fancy=0 update
        if [[ $WJ_RC -eq 0 ]]; then
            web_job_step_end update "Updating package lists" ok
        else
            printf 'log\tThe package list update reported problems (for example the Proxmox enterprise repository without a subscription). Trying the installation anyway.\n'
            web_job_step_end update "Updating package lists" warn
        fi
        web_job_run install "Installing open-iscsi, parted and xfsprogs" \
            "${APT_ENV[@]}" apt-get "${APT_OPTS[@]}" -o Dpkg::Progress-Fancy=0 install open-iscsi parted xfsprogs
        if [[ $WJ_RC -ne 0 ]]; then
            web_job_step_end install "Installing open-iscsi, parted and xfsprogs" fail
            printf 'done\tfail\tThe installation failed (apt exit code %s). See %s\n' "$WJ_RC" "$LOG_FILE"
            return 0
        fi
        web_job_step_end install "Installing open-iscsi, parted and xfsprogs" ok
    fi
    web_job_run modules "Loading the iSCSI kernel modules" bash -c 'modprobe iscsi_tcp && modprobe scsi_transport_iscsi'
    if [[ $WJ_RC -ne 0 ]]; then
        web_job_step_end modules "Loading the iSCSI kernel modules" fail
        printf 'done\tfail\tThe iSCSI kernel modules could not be loaded (exit code %s). See %s\n' "$WJ_RC" "$LOG_FILE"
        return 0
    fi
    grep -qxF "iscsi_tcp" /etc/modules 2>/dev/null || echo "iscsi_tcp" >> /etc/modules
    grep -qxF "scsi_transport_iscsi" /etc/modules 2>/dev/null || echo "scsi_transport_iscsi" >> /etc/modules
    web_job_step_end modules "Loading the iSCSI kernel modules" ok
    web_job_run service "Starting the iSCSI service" systemctl enable --now iscsid open-iscsi
    if [[ $WJ_RC -ne 0 ]]; then
        web_job_step_end service "Starting the iSCSI service" fail
        printf 'done\tfail\tThe iSCSI service did not start (exit code %s). See %s\n' "$WJ_RC" "$LOG_FILE"
        return 0
    fi
    web_job_step_end service "Starting the iSCSI service" ok
    web_job_run check "Checking that iSCSI answers" web_iscsi_answers
    if [[ $WJ_RC -ne 0 ]]; then
        web_job_step_end check "Checking that iSCSI answers" fail
        printf 'done\tfail\tiscsiadm does not answer (exit code %s). See %s\n' "$WJ_RC" "$LOG_FILE"
        return 0
    fi
    web_job_step_end check "Checking that iSCSI answers" ok
    iq=$(awk -F= '/^InitiatorName=/ {print $2}' /etc/iscsi/initiatorname.iscsi 2>/dev/null || true)
    printf 'done\tok\tThe iSCSI tools are ready. This server\x27s initiator name: %s\n' "${iq:-unknown}"
}

# ---- the real installation, in parts (runs detached from the page and from the terminal) ----------
# Started by the page through a wrapper:  pbs-post-install.sh --web-run N   Everything it prints goes to
# /var/lib/pbs-post-install/web/partN.log in the same line protocol as the jobs above.
# shellcheck disable=SC2317  # these replace the terminal versions and are called indirectly by the steps
web_run_overrides() {
    RED=""; GREEN=""; YELLOW=""; BLUE=""; MAGENTA=""; CYAN=""; WHITE=""; DIM=""; BOLD=""; NC=""
    DRY_RUN=0
    PHASE="install"
    INSTALL_STARTED=1
    begin_step()  { CURRENT_STEP=$1; STEP_STATUS[$1]="running"; CURRENT_TASK="${STEP_NAMES[$1]}"; printf 'step\ts%s\t%s\trun\n' "$1" "${STEP_NAMES[$1]}"; }
    finish_step() { STEP_STATUS[$1]="done"; STEP_DETAIL[$1]="${2:-}"; printf 'step\ts%s\t%s\tok\n' "$1" "${STEP_NAMES[$1]}"; [[ -n "${2:-}" ]] && printf 'log\t=> %s\n' "$2"; return 0; }
    skip_step()   { STEP_STATUS[$1]="skipped"; STEP_DETAIL[$1]="${2:-skipped}"; printf 'step\ts%s\t%s\tskip\n' "$1" "${STEP_NAMES[$1]}"; return 0; }
    fail_step()   { STEP_STATUS[$1]="failed"; STEP_DETAIL[$1]="${2:-}"; printf 'step\ts%s\t%s\tfail\n' "$1" "${STEP_NAMES[$1]}"; log_msg "FAIL  ${STEP_NAMES[$1]}: ${2:-}"; return 0; }
    render_screen() { :; }
    hide_cursor() { :; }
    show_cursor() { :; }
    fatal() { log_msg "FATAL $*"; WEB_RUN_DONE=1; printf 'done\tfail\t%s\n' "$(web_one_line "$*")"; exit 1; }
    run_quiet() {
        _run_with_spinner "$@"
        [[ $RUN_RC -eq 0 ]] || fatal "$1 failed (exit code ${RUN_RC}). See ${LOG_FILE}"
        return 0
    }
    _run_with_spinner() {   # no spinner here: the page shows the live output
        local desc="$1" rcf
        shift
        printf 'log\t%s ...\n' "$desc"
        rcf=$(mktemp)
        {
            { echo; echo "=== $(date '+%F %T')  $desc"; } >> "$LOG_FILE"
            "$@" </dev/null 2>&1 || echo $? > "$rcf"
        } | tee -a "$LOG_FILE"
        RUN_RC=0
        [[ -s "$rcf" ]] && RUN_RC=$(cat "$rcf")
        rm -f "$rcf"
        echo "--- exit code $RUN_RC" >> "$LOG_FILE"
        return 0
    }
}

web_run_exit() {
    local rc=$?
    if [[ -z "${WEB_RUN_DONE:-}" ]]; then
        printf 'done\tfail\tThe step stopped unexpectedly (exit code %s). See %s\n' "$rc" "$LOG_FILE"
    fi
}

web_run_part1() {   # prepare: repository, upgrade, iSCSI tools, cron  (no disk is touched)
    local have=1
    [[ $DO_REPO -eq 1 ]] && printf 'plan\ts0\tSwitch to the no-subscription repository\n'
    [[ $DO_UPGRADE -eq 1 ]] && printf 'plan\ts1\tUpgrade all packages (can take a few minutes)\n'
    if [[ $DO_ISCSI -eq 1 ]]; then
        printf 'plan\ttools\tCheck and install the iSCSI tools\n'
        printf 'plan\tcron\tMake sure cron is installed\n'
    fi
    step_repos
    step_upgrade
    if [[ $DO_ISCSI -eq 1 ]]; then
        printf 'step\ttools\tCheck and install the iSCSI tools\trun\n'
        if command -v iscsiadm >/dev/null 2>&1 && command -v parted >/dev/null 2>&1 \
            && command -v mkfs.xfs >/dev/null 2>&1 && command -v sgdisk >/dev/null 2>&1; then
            have=0
            printf 'log\tThe iSCSI tools are already installed.\n'
        fi
        if [[ $have -eq 1 ]]; then
            if [[ ${APT_UPDATED:-0} -eq 0 ]]; then apt_update; fi
            run_quiet "Installing open-iscsi, parted, gdisk and xfsprogs" \
                "${APT_ENV[@]}" apt-get "${APT_OPTS[@]}" install open-iscsi parted gdisk xfsprogs
        fi
        run_quiet "Loading the iSCSI kernel modules" bash -c 'modprobe iscsi_tcp && modprobe scsi_transport_iscsi'
        grep -qxF "iscsi_tcp" /etc/modules 2>/dev/null || echo "iscsi_tcp" >> /etc/modules
        grep -qxF "scsi_transport_iscsi" /etc/modules 2>/dev/null || echo "scsi_transport_iscsi" >> /etc/modules
        run_quiet "Starting the iSCSI service" systemctl enable --now iscsid open-iscsi
        ensure_iscsi_service
        printf 'step\ttools\tCheck and install the iSCSI tools\tok\n'
        printf 'step\tcron\tMake sure cron is installed\trun\n'
        ensure_cron
        printf 'step\tcron\tMake sure cron is installed\tok\n'
    fi
    WEB_RUN_DONE=1
    if [[ ${NEED_REBOOT:-0} -eq 1 ]]; then
        printf 'done\tok\tPart 1 is finished. The upgrade replaced system packages - a reboot is advised once the whole installation is done.\n'
    else
        printf 'done\tok\tPart 1 is finished.\n'
    fi
}

web_run_part2() {   # connect: save the CHAP login, log in, find the LUN and check it is the one that was inspected
    printf 'plan\ts%s\t%s\n' "$S_CONN" "${STEP_NAMES[$S_CONN]}"
    if [[ $DO_ISCSI -ne 1 ]]; then
        WEB_RUN_DONE=1
        printf 'done\tok\tiSCSI was not selected, so there is nothing to connect.\n'
        return 0
    fi
    if [[ -z "$PORTAL_IP" || -z "$TARGET_IQN" ]]; then
        fatal "The Synology address or the target name is missing. Go back to the Synology page."
    fi
    if [[ -z "$LUN_SIZE" ]]; then
        fatal "The guide has not looked at the LUN yet, so it cannot confirm later that it is the same disk. Go back, press Find targets and pick the LUN."
    fi
    step_connect
    WEB_RUN_DONE=1
    printf 'done\tok\tPart 2 is finished. The Synology LUN is connected as %s - nothing on it has been changed yet.\n' "$DEVICE_PATH"
}

web_run_part3() {   # disk: (format if chosen), fstab, mount
    local exp_size="$LUN_SIZE" exp_wwn="$LUN_WWN" devs dev_size dev_wwn node_label
    printf 'plan\ts%s\t%s\n' "$S_DISK" "${STEP_NAMES[$S_DISK]}"
    printf 'plan\ts%s\t%s\n' "$S_MOUNT" "${STEP_NAMES[$S_MOUNT]}"
    if [[ $DO_ISCSI -ne 1 ]]; then
        WEB_RUN_DONE=1
        printf 'done\tok\tiSCSI was not selected, so there is no disk to prepare.\n'
        return 0
    fi
    if [[ -z "$exp_size" ]]; then
        fatal "The guide has not looked at the LUN, so it cannot be sure which disk to use. Go back, press Find targets and pick the LUN."
    fi
    if [[ "$DISK_ACTION" == "format" && "${WA_ERASE:-}" != "ERASE" ]]; then
        fatal "Formatting needs the word ERASE typed on the page first. Nothing was changed."
    fi
    # the connection from part 2 should still be there; if not, log in again with the stored login
    if ! session_active; then
        printf 'log\tThe iSCSI session is gone - logging in again with the saved login ...\n'
        timeout 30 iscsiadm -m node -T "$TARGET_IQN" -p "$PORTAL_IP" --login >> "$LOG_FILE" 2>&1 \
            || fatal "The Synology session from part 2 is gone and a new login failed. Check the NAS and the network. Nothing was changed."
    fi
    devs=$(wait_for_devices) || devs=""
    DEVICE_PATH=$(pick_chosen_lun "$devs") || DEVICE_PATH=""
    [[ -n "$DEVICE_PATH" ]] || fatal "The LUN you chose is not offered by the target any more - stopping to protect your data."
    dev_size=$(lsblk -dnbo SIZE "$DEVICE_PATH" 2>/dev/null | tr -d ' ' || true)
    dev_wwn=$(lsblk -dno WWN "$DEVICE_PATH" 2>/dev/null | tr -d ' ' || true)
    if [[ "$dev_size" != "$exp_size" || ( -n "$exp_wwn" && "$dev_wwn" != "$exp_wwn" ) ]]; then
        fatal "The LUN looks different from the one you inspected - stopping to protect your data."
    fi
    printf 'log\t  ✔ LUN identity confirmed again (%s, %s)\n' "$DEVICE_PATH" "$LUN_SIZE_H"
    # the mount path is checked again BEFORE anything is formatted (it may have been taken since the page checked it)
    if [[ "$DISK_ACTION" != "mounted" ]]; then
        if ! check_mount_path "$MOUNT_PATH"; then
            if [[ "$MP_ERR" == *"already in use by ${DEVICE_PATH}"* ]]; then
                printf 'log\t  ℹ %s is already this LUN mounted by an earlier try.\n' "$MOUNT_PATH"
            else
                fatal "${MP_ERR} Nothing was formatted or changed. Go back to the Mount, datastore, extras page and choose another path."
            fi
        fi
    fi

    # look at the disk right now and compare with what the page showed when you decided
    probe_lun
    if [[ -n "$PROBE_MOUNTED_AT" && ( "$DISK_ACTION" == "new" || "$DISK_ACTION" == "format" ) ]]; then
        fatal "The LUN is mounted at ${PROBE_MOUNTED_AT}. It will not be formatted while it is in use."
    fi
    case "$DISK_ACTION" in
        new|format)
            if [[ -n "$PROBE_NODE" && $PROBE_INSPECTED -eq 1 && $PROBE_PBS -eq 0 && ${PROBE_FILES:-0} -eq 0 ]]; then
                node_label=$(blkid -p -s LABEL -o value "$PROBE_NODE" 2>/dev/null || true)
                if [[ "$node_label" == "$FS_LABEL" ]]; then
                    printf 'log\t  ℹ The disk already holds an empty %s filesystem made by an earlier try - using it as it is.\n' "$PROBE_FS"
                    DISK_ACTION="keep"
                fi
            fi
            ;;
    esac
    case "$DISK_ACTION" in
        new)
            if [[ $LUN_EMPTY -ne 1 ]]; then
                fatal "The LUN is not empty any more (it was when you looked). Go back and look at it again. Nothing was changed."
            fi
            ;;
        format)
            if [[ $PROBE_PBS -eq 1 && "${WA_PROBE_PBS:-0}" -ne 1 ]]; then
                fatal "The LUN now holds a PBS datastore that you were not shown. Go back and look at it again. Nothing was changed."
            fi
            ;;
        keep|mounted)
            if [[ -z "$PROBE_NODE" || -z "$PROBE_UUID" ]]; then
                fatal "No usable filesystem was found on the LUN, although you chose to keep it. Nothing was changed."
            fi
            if [[ "$DISK_ACTION" == "mounted" ]]; then
                MOUNT_PATH="$PROBE_MOUNTED_AT"
                [[ -n "$MOUNT_PATH" ]] || fatal "The LUN is not mounted any more. Go back and look at it again."
            fi
            ;;
    esac
    if [[ -z "$MOUNT_PATH" || "${MOUNT_PATH:0:1}" != "/" ]]; then
        fatal "The mount path is missing. Go back to the Mount, datastore, extras page."
    fi
    # the LUN is fully identified - from here the very same steps as the terminal run
    step_disk
    step_mount
    WEB_RUN_DONE=1
    printf 'done\tok\tPart 3 is finished. The disk is mounted at %s and added to /etc/fstab. Next: part 4 installs the monitor and creates the datastore in PBS.\n' "$MOUNT_PATH"
}

web_run_part4() {   # monitor + boot order, datastore, subscription popup (optional), login screen
    local fp
    if [[ $DO_ISCSI -eq 1 ]]; then printf 'plan\ts%s\t%s\n' "$S_MON" "${STEP_NAMES[$S_MON]}"; fi
    if [[ $DO_DS -eq 1 ]]; then printf 'plan\ts%s\t%s\n' "$S_DS" "${STEP_NAMES[$S_DS]}"; fi
    if [[ $DO_NAG -eq 1 ]]; then printf 'plan\ts%s\t%s\n' "$S_NAG" "${STEP_NAMES[$S_NAG]}"; fi
    if [[ $DO_MOTD -eq 1 ]]; then printf 'plan\ts%s\t%s\n' "$S_MOTD" "${STEP_NAMES[$S_MOTD]}"; fi
    if [[ $DO_ISCSI -eq 1 ]]; then
        if [[ -z "$MOUNT_PATH" || "${MOUNT_PATH:0:1}" != "/" ]]; then
            fatal "The mount path is missing. Go back to the Mount, datastore, extras page."
        fi
        if ! mountpoint -q "$MOUNT_PATH"; then
            fatal "${MOUNT_PATH} is not mounted, so nothing was installed. Run part 3 first."
        fi
        FS_TYPE=$(findmnt -nro FSTYPE "$MOUNT_PATH" 2>/dev/null | head -n 1 || true)
        [[ -n "$FS_TYPE" ]] || FS_TYPE="${WA_FS:-ext4}"
    fi
    # the datastore decisions, the same as the terminal makes them
    if [[ $DO_DS -eq 1 ]]; then
        if [[ -z "$DS_NAME" ]] || ! valid_ds_name "$DS_NAME"; then
            fatal "The datastore name is missing or not allowed. Go back to the Mount, datastore, extras page."
        fi
        if ds_exists "$DS_NAME"; then
            if [[ $WEB_DS_SKIP -eq 1 ]]; then DS_SKIP=1; else fatal "A datastore called '${DS_NAME}' already exists. Go back and choose another name, or tick that you keep the existing one."; fi
        fi
        if [[ $DS_REUSE -eq 1 && $DS_SKIP -eq 0 ]]; then
            DS_PATH="${MOUNT_PATH}${PROBE_PBS_SUB}"
            fp=$(ds_overlapping "$DS_PATH" | paste -sd' ' - || true)
            if [[ -n "$fp" ]]; then
                printf 'log\t  ⚠ %s is already used by the datastore %s - it is left as it is and no new datastore is added.\n' "$DS_PATH" "$fp"
                DS_SKIP=1
            fi
        fi
    fi
    if [[ $DO_ISCSI -eq 1 ]]; then step_monitor; fi
    step_datastore
    step_nag
    step_motd
    fp=$(proxmox-backup-manager cert info 2>/dev/null | grep -i 'fingerprint' | head -n 1 | sed 's/^[^:]*:[[:space:]]*//' || true)
    local s bad=0
    for s in "${STEP_STATUS[@]}"; do [[ "$s" == "failed" ]] && bad=1; done
    WEB_RUN_DONE=1
    if [[ $bad -eq 1 ]]; then
        printf 'done\tfail\tPart 4 finished with a problem - see the red step and /var/log/pbs-post-install.log. You can run part 4 again.\n'
        return 0
    fi
    printf 'log\t=== All done. Next: open https://%s:8007 - in Proxmox VE add the storage (Datacenter > Storage > Add > Proxmox Backup Server), datastore %s%s\n' \
        "${HOST_IP:-<server-ip>}" "${DS_NAME:-<name>}" "${fp:+, fingerprint $fp}"
    printf 'done\tok\tPart 4 is finished. The installation is complete.\n'
}

web_run_part() {
    local part="${1:-}"
    web_load_answers
    web_run_overrides
    trap web_run_exit EXIT
    # shellcheck disable=SC1091
    OS_CODENAME=$(. /etc/os-release && echo "${VERSION_CODENAME:-}")
    HOST_IP=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
    if [[ "$part" == "2" && $WEB_CHAP_MODE -eq 1 ]]; then
        # the CHAP password arrives on stdin only (never in a file, never in an environment variable)
        IFS= read -r -t 10 CHAP_PASS || CHAP_PASS=""
    fi
    touch "$LOG_FILE"
    echo "=== web installation, part ${part} started $(date '+%F %T')" >> "$LOG_FILE"
    case "$part" in
        1) web_run_part1 ;;
        2) web_run_part2 ;;
        3) web_run_part3 ;;
        4) web_run_part4 ;;
        *) fatal "Part ${part} does not exist in this version." ;;
    esac
}

web_api() {
    local action="${1:-}"
    DRY_RUN=1
    INSTALL_STARTED=1
    # colours become short markers the page turns into styles
    RED=$'\001R'; GREEN=$'\001G'; YELLOW=$'\001Y'; BLUE=$'\001B'; MAGENTA=$'\001M'
    CYAN=$'\001C'; WHITE=$'\001W'; DIM=$'\001D'; BOLD=""; NC=$'\001N'
    kv() { printf 'row\t%s\t%s\n' "$1" "$(web_one_line "$2")"; }
    panel_top() { :; }
    panel_bottom() { :; }
    case "$action" in
        info)
            web_info
            ;;
        check)
            web_load_answers
            web_check_field "${WA_FIELD:-}"
            printf 'ok\t%s\n' "$( [[ -z "$WF_ERR" ]] && echo 1 || echo 0 )"
            printf 'error\t%s\nhint\t%s\nwarn\t%s\nnorm\t%s\n' "$(web_one_line "$WF_ERR")" "$(web_one_line "$WF_HINT")" "$(web_one_line "$WF_WARN")" "$(web_one_line "$WF_NORM")"
            ;;
        plan)
            web_load_answers
            web_plan
            ;;
        discover)
            web_discover
            ;;
        probe)
            web_probe
            ;;
        job_install_tools)
            job_install_tools
            ;;
        *)
            echo "unknown action" >&2
            return 2
            ;;
    esac
}

run_web() {   # run_web [add]: "add" = the guide for one more drive (started from the panel)
    local self
    WEB_MODE=1
    if [[ "${1:-}" == "add" ]]; then export PBS_WEB_ADD=1; fi      # Ctrl+C only closes the guide: no "waiting for the running task" message
    if [[ $EUID -ne 0 ]]; then
        echo "--web needs root. Run:  sudo $0 --web" >&2
        return 2
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        echo "The web guide needs Python 3, and this server has none." >&2
        echo "Nothing was installed. Use the terminal version instead:  $0" >&2
        return 1
    fi
    touch "$LOG_FILE"; chmod 600 "$LOG_FILE"
    INSTALL_STARTED=1
    web_basics
    self=$(readlink -f "$0")
    echo "=== web guide v${VERSION} started $(date '+%F %T')${PBS_WEB_ADD:+ (add drive)}" >> "$LOG_FILE"
    web_guide_py | python3 -I -u - "$self" "${HOST_IP:-}" "$VERSION" "${WEB_PORT:-8443}" || true
    echo "=== web guide closed $(date '+%F %T')" >> "$LOG_FILE"
    return 0
}

run_panel() {   # --panel: a read-only live overview in the browser, closes itself when not used
    local self
    WEB_MODE=1
    if [[ $EUID -ne 0 ]]; then
        echo "--panel needs root. Run:  sudo $0 --panel" >&2
        return 2
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        echo "The control panel needs Python 3, and this server has none." >&2
        return 1
    fi
    web_basics
    self=$(readlink -f "$0")
    web_panel_py | python3 -I -u - "$self" "${HOST_IP:-}" "$VERSION" "${WEB_PORT:-8443}" || true
    return 0
}

# --web-remove-drive <name>: the panel's "Remove drive". The same steps and the same order as the
# terminal's Remove a drive (run_remove_drive), without questions. The page has already asked the
# person to type the drive name. NEVER erases data on the LUN and never touches the Synology.
web_remove_drive() {
    local name="${1:-}" script f ds ds_list busy shared=0 tmp failed=0 rc was_mounted=0
    local TARGET="" PORTAL="" MOUNT_PATH=""
    if [[ $EUID -ne 0 ]]; then echo "Needs root."; return 2; fi
    if [[ ! "$name" =~ ^[A-Za-z0-9_.-]+$ ]]; then echo "Bad drive name - nothing was changed."; return 1; fi
    script="/usr/local/bin/check-iscsi-session-${name}.sh"
    if [[ ! -f "$script" ]]; then echo "No such drive - nothing was changed."; return 1; fi
    touch "$LOG_FILE"; chmod 600 "$LOG_FILE"
    echo "=== web-remove-drive v${VERSION} ${name} $(date '+%F %T')" >> "$LOG_FILE"
    # shellcheck disable=SC1090
    source <(grep -E '^(TARGET|PORTAL|MOUNT_PATH)=' "$script")
    if [[ -z "$TARGET" || -z "$PORTAL" || -z "$MOUNT_PATH" ]]; then
        echo "Could not read the drive details - nothing was changed."; return 1
    fi
    ds_list=$(datastores_on "$MOUNT_PATH" | paste -sd' ' - || true)
    for f in /usr/local/bin/check-iscsi-session-*.sh; do
        if [[ -f "$f" && "$f" != "$script" ]] && grep -qF "TARGET=$(printf '%q' "$TARGET")" "$f"; then shared=1; fi
    done
    for ds in $ds_list; do
        busy=$(running_tasks_for "$ds")
        if [[ "$busy" == "?" ]]; then
            echo "Could not ask PBS whether a task is running on '${ds}'. Check PBS (Administration > Tasks) and try again. Nothing was changed."
            return 1
        elif [[ "$busy" -gt 0 ]]; then
            echo "A task is running on datastore '${ds}' (backup, verify, garbage collection or sync). Wait for it to finish and try again. Nothing was changed."
            return 1
        fi
    done
    for ds in $ds_list; do
        if ! proxmox-backup-manager datastore remove "$ds" >> "$LOG_FILE" 2>&1; then
            echo "PBS could not remove datastore '${ds}'. Nothing else was changed."; return 1
        fi
        echo "OK  Datastore '${ds}' removed from PBS (the files stay on the LUN)"
    done
    tmp=$(mktemp); cron_without_monitor "$name" > "$tmp"; crontab_set "$tmp"; rm -f "$tmp"
    flock -w 30 "/run/lock/iscsi-monitor-${name}.lock" true 2>/dev/null || true
    echo "OK  Monitor stopped (cron job removed)"
    if mountpoint -q "$MOUNT_PATH"; then
        was_mounted=1
        sync
        umount "$MOUNT_PATH" >> "$LOG_FILE" 2>&1 || true
        if mountpoint -q "$MOUNT_PATH"; then
            tmp=$(mktemp)
            { cron_without_monitor "$name"; echo "*/1 * * * * ${script} # iSCSI monitor for ${name}"; } > "$tmp"
            crontab_set "$tmp"; rm -f "$tmp"
            echo "STOPPED  ${MOUNT_PATH} is still mounted - something uses it. The datastore is already removed from PBS;"
            echo "the mount, fstab line and iSCSI login are untouched and the monitor runs again."
            echo "TIP: if your own SSH session is inside ${MOUNT_PATH}, type  cd /  there, then press Remove drive again."
            fuser -vm "$MOUNT_PATH" 2>&1 | head -n 6 || true
            return 1
        fi
    fi
    if [[ $was_mounted -eq 1 ]]; then echo "OK  Unmounted ${MOUNT_PATH}"; else echo "OK  ${MOUNT_PATH} was not mounted"; fi
    if awk -v p="$MOUNT_PATH" '!/^[[:space:]]*#/ && $2 == p { f = 1 } END { exit !f }' /etc/fstab; then
        cp /etc/fstab "/etc/fstab.backup.$(date +%Y%m%d-%H%M%S)"
        tmp=$(mktemp)
        awk -v p="$MOUNT_PATH" '/^[[:space:]]*#/ || $2 != p' /etc/fstab > "$tmp"
        cat "$tmp" > /etc/fstab; rm -f "$tmp"
        echo "OK  Removed the /etc/fstab line (a copy is kept: /etc/fstab.backup.*)"
    fi
    if [[ -d "$MOUNT_PATH" ]]; then
        chattr -i "$MOUNT_PATH" 2>/dev/null || true
        if [[ -z "$(ls -A "$MOUNT_PATH" 2>/dev/null)" ]]; then
            rmdir "$MOUNT_PATH" 2>/dev/null && echo "OK  Removed the empty directory ${MOUNT_PATH}"
        else
            echo "NOTE  ${MOUNT_PATH} is not empty (files on the local disk) - left in place"
        fi
    fi
    for f in proxmox-backup proxmox-backup-proxy; do
        rm -f "/etc/systemd/system/${f}.service.d/10-iscsi-${name}.conf"
        rmdir "/etc/systemd/system/${f}.service.d" 2>/dev/null || true
    done
    systemctl daemon-reload
    rm -f "$script" "$script".bak-* "/etc/pbs-iscsi-monitor-${name}.conf" "/run/lock/iscsi-monitor-${name}.lock" \
          "/run/iscsi-monitor-${name}.state" "/run/iscsi-monitor-${name}.state."*
    echo "OK  Monitor files and boot-order file removed"
    if [[ $shared -eq 1 ]]; then
        echo "OK  The iSCSI login is kept - another drive uses the same target"
    else
        timeout 60 iscsiadm -m node -T "$TARGET" -p "$PORTAL" --logout >> "$LOG_FILE" 2>&1 || {
            rc=$?; if [[ $rc -ne 21 ]]; then echo "NOTE  Logout did not finish cleanly (code ${rc})"; failed=1; fi; }
        if iscsiadm -m node -T "$TARGET" -p "$PORTAL" -o delete >> "$LOG_FILE" 2>&1; then
            echo "OK  iSCSI settings for the target deleted on this server"
        else
            echo "NOTE  Could not delete the saved iSCSI settings: iscsiadm -m node -T ${TARGET} -p ${PORTAL} -o delete"
            failed=1
        fi
    fi
    echo "OK    drive ${name} removed (web)" >> "$LOG_FILE"
    echo "Drive '${name}' is removed from this server. Nothing was erased on the LUN or changed on the Synology."
    echo
    echo "MANUAL STEP on your Proxmox VE host (not on this PBS server): remove the storage entry${ds_list:+ for ${ds_list}} under Datacenter > Storage, and check your backup jobs. This tool does NOT touch your Proxmox VE host."
    echo "On the Synology, delete the LUN only if you want the space back (that deletes the backups on it)."
    echo "Reload the PBS web page (F5): it may still show the removed datastore until you do."
    return "$failed"
}

# --web-fix-login <name>: the panel's "Change the CHAP login". The same steps as --fix-login, without
# questions. The username and the password arrive on stdin (two lines) and nowhere else: never in a
# file, never in the command line of this script, never in the output. Like --fix-login, the login is
# saved for the target (every drive on that target shares it) and tested when the session is not up.
web_fix_login() {
    local name="${1:-}" script LOGIN_RC=0 shared=""
    local TARGET="" PORTAL="" MOUNT_PATH=""
    if [[ $EUID -ne 0 ]]; then echo "Needs root."; return 2; fi
    if [[ ! "$name" =~ ^[A-Za-z0-9_.-]+$ ]]; then echo "Bad drive name - nothing was changed."; return 1; fi
    script="/usr/local/bin/check-iscsi-session-${name}.sh"
    if [[ ! -f "$script" ]]; then echo "No such drive - nothing was changed."; return 1; fi
    IFS= read -r -t 10 CHAP_USER || CHAP_USER=""
    IFS= read -r -t 10 CHAP_PASS || CHAP_PASS=""
    if [[ -z "$CHAP_USER" || -z "$CHAP_PASS" ]]; then
        echo "No login was received - nothing was changed."; return 1
    fi
    touch "$LOG_FILE"; chmod 600 "$LOG_FILE"
    echo "=== web-fix-login v${VERSION} ${name} $(date '+%F %T')" >> "$LOG_FILE"
    # shellcheck disable=SC1090
    source <(grep -E '^(TARGET|PORTAL|MOUNT_PATH)=' "$script")
    if [[ -z "$TARGET" || -z "$PORTAL" ]]; then
        echo "Could not read the target and portal of this drive - nothing was changed."; return 1
    fi
    TARGET_IQN="$TARGET"
    PORTAL_IP="$PORTAL"
    INITIATOR_IQN=$(awk -F= '/^InitiatorName=/ {print $2}' /etc/iscsi/initiatorname.iscsi 2>/dev/null || true)
    ensure_iscsi_service
    create_node_record
    CHAP_MODE=1
    CHAP_KEEP=0
    apply_auth
    node_update node.startup automatic
    node_update node.session.timeo.replacement_timeout "$REPLACEMENT_TIMEOUT"
    echo "OK  The CHAP login is saved on this server for the target ${TARGET##*:}"
    echo "NOTE  Every drive on this target uses this login."
    echo "fix-login: CHAP login re-entered for ${TARGET} (web)" >> "$LOG_FILE"
    if session_active; then
        echo "OK  The connection is already up - the new login is used at the next reconnect."
        echo "NOTE  If you changed the password on the Synology first, nothing else is needed. The monitor reconnects with the new login if the connection ever drops."
        rm -f /run/iscsi-monitor-*.state.authfail
        return 0
    fi
    timeout 30 iscsiadm -m node -T "$TARGET_IQN" -p "$PORTAL_IP" --login >> "$LOG_FILE" 2>&1 || LOGIN_RC=$?
    if [[ $LOGIN_RC -eq 0 || $LOGIN_RC -eq 15 ]]; then
        echo "OK  Connected - the CHAP login works"
        rm -f /run/iscsi-monitor-*.state.authfail
        if [[ -n "$MOUNT_PATH" ]] && ! findmnt -rn -M "$MOUNT_PATH" >/dev/null 2>&1; then
            sleep 3
            if timeout 60 mount "$MOUNT_PATH" >> "$LOG_FILE" 2>&1; then
                echo "OK  Mounted ${MOUNT_PATH}"
            else
                echo "NOTE  Could not mount ${MOUNT_PATH} yet - the monitor retries every minute."
            fi
        fi
        return 0
    fi
    if [[ $LOGIN_RC -eq 24 ]]; then
        echo "FAILED  The Synology rejected the login. Usually the username or password is wrong, or this server is not allowed to use the target."
        echo "This server's initiator name: ${INITIATOR_IQN:-unknown}"
    elif [[ $LOGIN_RC -eq 124 || $LOGIN_RC -eq 8 ]]; then
        echo "FAILED  The Synology did not answer in time. Check the network and that the target is enabled."
    else
        echo "FAILED  The login failed (exit code ${LOGIN_RC}). Check the target's permissions and that a LUN is mapped to it."
    fi
    echo "The login is saved as typed. Change it again here when you know the right one."
    return 1
}

# ===========================================================================
# OFFSITE COPY  (--offsite, and "Offsite copy..." in the panel)  - Backblaze B2 through PBS' own S3 datastore
# ===========================================================================
# One engine, two ways to use it:
#   copy    your local datastore is copied to a B2 bucket by a PBS sync job (only new chunks are sent)
#   direct  a PBS datastore that lives in the B2 bucket (Proxmox VE backs up straight to it)
# Everything is done with proxmox-backup-manager. The B2 secret key is handed to it once, on its command line
# (so it is visible to other local users in the process list for a moment); this script never writes it to a
# file, to the log or to the page. Nothing in your local datastore is changed or removed by any of this.
OFF_DIR="${OFF_DIR:-/var/lib/pbs-post-install/offsite}"
OFF_PBM="${OFF_PBM:-proxmox-backup-manager}"
OFF_MIN_FREE_GIB=16        # less free space than this for the cache: refused
OFF_REC_FREE_GIB=64        # PBS recommends 64-128 GiB for the cache of a hosted S3 store: below this only a note
OFF_APPKEY=""
OFF_CRON="${OFF_CRON:-/etc/cron.d/pbs-offsite-check}"
OFF_SELF="${OFF_SELF:-/usr/local/sbin/pbs-post-install.sh}"

off_mask() {   # hides the secret key in any text that is about to be shown or logged
    local t="$1"
    if [[ -n "${OFF_APPKEY:-}" ]]; then t="${t//"$OFF_APPKEY"/***}"; fi
    printf '%s' "$t"
}

off_run() {   # off_run cmd args... : runs it (or only shows it with --dry-run); output and log are masked
    local out="" rc=0
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then echo "DRY  would run: $(off_mask "$*")"; return 0; fi
    out=$("$@" 2>&1) || rc=$?
    out=$(off_mask "$out")
    out=$(printf '%s\n' "$out" | grep -v -E '^[[:space:]]*Chunkstore create: [0-9]+%[[:space:]]*$' || true)   # PBS prints one line per percent: noise
    if [[ $rc -ne 0 && -n "${out//[[:space:]]/}" ]]; then printf '%s\n' "$out" | sed 's/^/        /'; fi   # on success PBS's own chatter is left out
    echo "offsite: $(off_mask "$*") -> rc=${rc}" >> "$LOG_FILE" 2>/dev/null || true
    return "$rc"
}

off_step_done() { [[ ${DRY_RUN:-0} -eq 1 ]] || echo "OK  done"; }
off_valid_name()   { [[ "$1" =~ ^[a-z][a-z0-9-]{3,19}$ ]]; }
off_valid_bucket() { local re='^[a-z0-9][a-z0-9-]{4,48}[a-z0-9]$'; [[ "$1" =~ $re && "$1" != b2-* ]]; }
off_valid_host()   { [[ "$1" =~ ^s3\.[a-z0-9-]+\.backblazeb2\.com$ ]]; }
off_valid_keyid()  { [[ "$1" =~ ^[A-Za-z0-9]{8,40}$ ]]; }
off_valid_appkey() { local re='^[A-Za-z0-9/+=_.-]{16,80}$'; [[ "$1" =~ $re ]]; }
off_valid_ds()     { [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{2,63}$ ]]; }
off_valid_path()   { local re='^/[A-Za-z0-9._/-]{1,200}$'; [[ "$1" =~ $re && "$1" != *..* ]]; }
off_valid_copytime() { [[ "$1" =~ ^([01]?[0-9]|2[0-3]):[0-5][0-9]$ || "$1" == hourly || "$1" =~ ^[0-9]{1,2}/[0-9]{1,2}:[0-5][0-9]$ ]]; }
off_valid_sched()  { local re='^[A-Za-z0-9*:/,. -]{1,60}$'; [[ "$1" =~ $re ]]; }
off_valid_int()    { [[ "$1" =~ ^[0-9]{1,3}$ ]] && [[ "$1" -ge 1 ]]; }

off_free_gib() {   # free space in GiB of the folder (or the nearest existing parent)
    local p="$1"
    while [[ ! -d "$p" && "$p" != "/" ]]; do p=$(dirname "$p"); done
    df -P -k "$p" 2>/dev/null | awk 'NR==2{printf "%d", $4/1048576}'
}

off_cache_cap() {   # off_cache_cap FREE_GIB -> the default size limit for the cache: half of the free space, 4-128 GiB
    local f="${1:-0}" c
    [[ "$f" =~ ^[0-9]+$ ]] || f=0
    c=$(( f / 2 )); [[ $c -lt 4 ]] && c=4; [[ $c -gt 128 ]] && c=128
    printf '%s' "$c"
}

off_pbs_ver() {   # the installed PBS version (OFF_PBS_VERSION is for tests)
    local v="${OFF_PBS_VERSION:-}"
    # shellcheck disable=SC2016
    if [[ -z "$v" ]]; then v=$(dpkg-query -W -f='${Version}' proxmox-backup-server 2>/dev/null || true); fi
    printf '%s' "$v"
}
off_pbs_old() {   # true when PBS is older than 4.2 (S3 storage is officially supported from 4.2)
    local v a b
    v=$(off_pbs_ver)
    [[ "$v" =~ ^([0-9]+)\.([0-9]+) ]] || return 1
    a=${BASH_REMATCH[1]}; b=${BASH_REMATCH[2]}
    (( a < 4 || (a == 4 && b < 2) ))
}

off_df_list() {   # "mountpoint freeGiB" for every real disk with a plain mount point (OFF_DF_FILE is for tests)
    if [[ -n "${OFF_DF_FILE:-}" ]]; then cat "$OFF_DF_FILE"; return 0; fi
    df -P -k -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs -x proc -x sysfs 2>/dev/null \
        | awk 'NR>1 && NF==6 && $6 !~ /^\/(boot|run|dev|sys|proc|snap)/ && $6 != "/" {printf "%s %d\n", $6, $4/1048576}' || true
}
off_cache_choices() {   # off_cache_choices NAME -> "path freeGiB" lines: other disks with enough room that are not inside a datastore
    local mnt free path
    while read -r mnt free; do
        [[ -n "$mnt" && "$free" =~ ^[0-9]+$ ]] || continue
        [[ "$free" -ge "$OFF_REC_FREE_GIB" ]] || continue
        path="${mnt%/}/pbs-s3-cache/${1}"
        off_valid_path "$path" || continue
        [[ -z "$(ds_overlapping "$path")" ]] || continue
        printf '%s %s\n' "$path" "$free"
    done < <(off_df_list)
}
web_offsite_cache() {   # JSON for the panel: space where the cache goes by default, and better places if the disk is small
    local free first=1 path f
    free=$(off_free_gib "/var/lib/pbs-s3-cache"); free="${free:-0}"
    local pv; pv=$(off_pbs_ver); pv="${pv//[^0-9A-Za-z.+~:-]/}"
    printf '{"default":"/var/lib/pbs-s3-cache","default_free":%s,"rec":%s,"min":%s,"pbs":"%s","pbs_old":%s,"choices":[' "$free" "$OFF_REC_FREE_GIB" "$OFF_MIN_FREE_GIB" "$pv" "$(off_pbs_old && echo true || echo false)"
    while read -r path f; do
        [[ -n "$path" ]] || continue
        if [[ $first -eq 0 ]]; then printf ','; fi
        first=0
        printf '{"path":"%s","free":%s}' "$path" "$f"
    done < <(off_cache_choices "b2-offsite")
    printf ']}\n'
}

off_ds_exists() { awk -v n="$1" '$1=="datastore:" && $2==n {f=1} END{exit f?0:1}' "$DS_CFG" 2>/dev/null; }
off_ds_path()   { awk -v n="$1" '$1=="datastore:"{cur=$2} cur==n && $1=="path"{print $2; exit}' "$DS_CFG" 2>/dev/null; }
off_ds_is_s3()  { awk -v n="$1" '$1=="datastore:"{cur=$2} cur==n && $1=="backend"{f=1} END{exit f?0:1}' "$DS_CFG" 2>/dev/null; }
off_local_stores() {   # names of the datastores that are NOT S3 (these can be copied)
    local n
    while IFS= read -r n; do
        if [[ -n "$n" ]] && ! off_ds_is_s3 "$n"; then echo "$n"; fi
    done < <(awk '$1=="datastore:"{print $2}' "$DS_CFG" 2>/dev/null)
}

off_has() {   # off_has "s3 endpoint" ID  |  off_has sync-job ID  |  off_has prune-job ID
    local -a sub; local j=""
    read -r -a sub <<< "$1"
    j=$("$OFF_PBM" "${sub[@]}" list --output-format json 2>/dev/null) || true
    grep -Eq "\"id\"[[:space:]]*:[[:space:]]*\"${2}\"" <<< "$j"
}

off_conf() { echo "${OFF_DIR}/${1}.conf"; }
off_conf_get() {   # off_conf_get NAME KEY -> value from the saved (non-secret) settings
    awk -F= -v k="$2" '$1==k{v=$0; sub(/^[^=]*=/,"",v); gsub(/^'\''|'\''$/,"",v); print v; exit}' "$(off_conf "$1")" 2>/dev/null
}

off_rollback() {   # undo what this run created, newest first. Never touches data in the bucket or the local datastore.
    local what
    for what in "$@"; do
        case "$what" in
            sync)  off_run "$OFF_PBM" sync-job remove "${OFF_NAME}-sync" || true ;;
            prune) off_run "$OFF_PBM" prune-job remove "${OFF_NAME}-prune" || true ;;
            verify) off_run "$OFF_PBM" verify-job remove "${OFF_NAME}-verify" || true ;;
            ds)    off_run "$OFF_PBM" datastore remove "$OFF_NAME" || true ;;
            ep)    off_run "$OFF_PBM" s3 endpoint remove "$OFF_NAME" || true ;;
        esac
    done
    echo "NOTE  What this run had created was removed again. Nothing in the bucket was deleted."
}

# off_setup_core: all inputs are variables (never asked here), the secret key is in OFF_APPKEY.
#   OFF_NAME OFF_MODE(copy|direct) OFF_BUCKET OFF_HOST OFF_KEYID OFF_APPKEY OFF_SOURCE OFF_CACHE
#   OFF_SCHEDULE OFF_KEEP_DAILY OFF_KEEP_WEEKLY OFF_KEEP_MONTHLY OFF_GC OFF_VERIFY(monthly|weekly|off) OFF_START(0|1)
off_setup_core() {
    local region free made=() ov sj pj vj vsched=""
    if [[ $EUID -ne 0 && ${DRY_RUN:-0} -eq 0 ]]; then echo "FAILED  Needs root."; return 2; fi
    if ! command -v "$OFF_PBM" >/dev/null 2>&1; then echo "FAILED  proxmox-backup-manager was not found - this must run on the PBS server."; return 1; fi
    sj="${OFF_NAME}-sync"; pj="${OFF_NAME}-prune"; vj="${OFF_NAME}-verify"
    OFF_VERIFY="${OFF_VERIFY:-monthly}"
    # ---- 1. check every input (nothing is changed before all of them are fine)
    off_valid_name "$OFF_NAME"   || { echo "FAILED  The name must be 4-20 characters: lowercase letters, digits and -, starting with a letter."; return 1; }
    [[ "$OFF_MODE" == "copy" || "$OFF_MODE" == "direct" ]] || { echo "FAILED  Choose copy or direct."; return 1; }
    off_valid_bucket "$OFF_BUCKET" || { echo "FAILED  The bucket name is not accepted: use only small letters (a-z), digits and -, 6-50 characters, not starting with b2- (PBS refuses capital letters; make a new bucket in Backblaze if yours has them)."; return 1; }
    off_valid_host "$OFF_HOST"   || { echo "FAILED  The endpoint must look like s3.eu-central-003.backblazeb2.com (see the bucket's details in Backblaze)."; return 1; }
    off_valid_keyid "$OFF_KEYID" || { echo "FAILED  The key ID looks wrong (letters and digits only)."; return 1; }
    off_valid_appkey "$OFF_APPKEY" || { echo "FAILED  The application key looks wrong (16-80 letters, digits and / + = _ . -)."; return 1; }
    off_valid_path "$OFF_CACHE"  || { echo "FAILED  The cache folder must be a plain absolute path."; return 1; }
    [[ "$OFF_SCHEDULE" =~ ^[0-9]:[0-5][0-9]$ ]] && OFF_SCHEDULE="0${OFF_SCHEDULE}"
    off_valid_copytime "$OFF_SCHEDULE" || { echo "FAILED  The copy time must look like 02:30, or be hourly, or 0/2:00 (every 2 hours)."; return 1; }
    off_valid_sched "$OFF_GC"    || { echo "FAILED  The garbage-collection schedule has characters that are not allowed."; return 1; }
    case "$OFF_VERIFY" in
        monthly) vsched="*-*-01 06:00" ;;
        weekly)  vsched="sat 06:00" ;;
        off)     vsched="" ;;
        *) echo "FAILED  Choose monthly, weekly or off for the check of the copy."; return 1 ;;
    esac
    for ov in "$OFF_KEEP_DAILY" "$OFF_KEEP_WEEKLY" "$OFF_KEEP_MONTHLY"; do
        off_valid_int "$ov" || { echo "FAILED  The keep numbers must be whole numbers of 1 or more."; return 1; }
    done
    if [[ "$OFF_MODE" == "copy" ]]; then
        off_valid_ds "$OFF_SOURCE" || { echo "FAILED  The datastore to copy has a bad name."; return 1; }
        off_ds_exists "$OFF_SOURCE" || { echo "FAILED  There is no datastore called ${OFF_SOURCE} on this server."; return 1; }
        if off_ds_is_s3 "$OFF_SOURCE"; then echo "FAILED  ${OFF_SOURCE} already lives in an S3 bucket - pick a local datastore to copy."; return 1; fi
    fi
    if [[ -e "$(off_conf "$OFF_NAME")" ]] || off_ds_exists "$OFF_NAME" || off_has "s3 endpoint" "$OFF_NAME" \
       || off_has sync-job "$sj" || off_has prune-job "$pj" || off_has verify-job "$vj"; then
        echo "FAILED  The name ${OFF_NAME} is already used by this server (a datastore, endpoint or job). Pick another name; nothing was changed."; return 1
    fi
    ov=$(ds_overlapping "$OFF_CACHE" | paste -sd' ' - || true)
    if [[ -n "$ov" ]]; then echo "FAILED  The cache folder would be inside or around the datastore ${ov}. The cache needs its own folder."; return 1; fi
    if [[ -d "$OFF_CACHE" && -n "$(ls -A "$OFF_CACHE" 2>/dev/null)" ]]; then echo "FAILED  The cache folder ${OFF_CACHE} is not empty (left over from an earlier copy?). Empty or delete it, or choose another folder."; return 1; fi
    free=$(off_free_gib "$OFF_CACHE"); free="${free:-0}"
    [[ -n "${OFF_CACHE_MAX:-}" ]] || OFF_CACHE_MAX=$(off_cache_cap "$free")
    off_valid_int "$OFF_CACHE_MAX" || { echo "FAILED  The cache size limit must be a whole number of GiB (like 20)."; return 1; }
    if [[ "$OFF_CACHE_MAX" -gt "$free" && "$free" -ge "$OFF_MIN_FREE_GIB" ]]; then
        echo "FAILED  The cache size limit (${OFF_CACHE_MAX} GiB) is more than the free space where the cache would be (${free} GiB). Choose a smaller limit."; return 1
    fi
    if [[ "$free" -lt "$OFF_MIN_FREE_GIB" ]]; then
        echo "FAILED  Only ${free} GiB is free where the cache would be. At least ${OFF_MIN_FREE_GIB} GiB is needed (PBS recommends ${OFF_REC_FREE_GIB}-128 GiB). Pick a folder on a bigger disk."; return 1
    fi
    if [[ "$free" -lt "$OFF_REC_FREE_GIB" ]]; then
        echo "NOTE  ${free} GiB is free for the cache. PBS recommends ${OFF_REC_FREE_GIB}-128 GiB; with less, more data is fetched from B2 again (which can cost download volume)."
    fi
    if off_pbs_old; then
        echo "NOTE  This server runs PBS $(off_pbs_ver). S3 storage is officially supported from PBS 4.2; in older versions it is only a technology preview. Updating PBS first is recommended (the installer's 'Prepare the server' step does it)."
    fi
    echo "NOTE  The cache is limited to ${OFF_CACHE_MAX} GiB, so it can never fill the disk of this server (${free} GiB free now). When it is full, PBS removes the oldest cached data; the backups stay safe in the bucket."
    echo "OK  All inputs look fine."
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then echo "DRY  DRY RUN: nothing will be changed. The steps would be:"; fi
    # ---- 2. the steps (each one is undone again if a later one fails)
    region="${OFF_HOST#s3.}"; region="${region%%.*}"
    echo "STEP  1/6  Adding the Backblaze endpoint (${OFF_HOST}, region ${region})"
    if ! off_run "$OFF_PBM" s3 endpoint create "$OFF_NAME" --access-key "$OFF_KEYID" --secret-key "$OFF_APPKEY" \
            --endpoint '{{bucket}}.s3.{{region}}.backblazeb2.com' --region "$region" --provider-quirks skip-if-none-match-header; then
        echo "FAILED  PBS did not accept the endpoint."; return 1
    fi
    made+=(ep); off_step_done
    echo "STEP  2/6  Testing the bucket with the key"
    if ! off_run "$OFF_PBM" s3 check "$OFF_NAME" "$OFF_BUCKET" --store-prefix "$OFF_NAME"; then
        echo "FAILED  The bucket test failed. Usual reasons: the key ID or application key is wrong, the key is not allowed to use this bucket"
        echo "        (create the key with Read and Write for this one bucket, with a tick in 'Allow List All Bucket Names'), the bucket name is wrong, or the endpoint belongs to another region."
        off_rollback "${made[@]}"; return 1
    fi
    off_step_done
    echo "STEP  3/6  Creating the datastore in the bucket (local cache: ${OFF_CACHE})"
    if [[ ${DRY_RUN:-0} -eq 0 ]]; then
        mkdir -p "$OFF_CACHE" 2>/dev/null || true
        if getent passwd backup >/dev/null 2>&1; then chown backup:backup "$OFF_CACHE" 2>/dev/null || true; fi
    fi
    if ! off_run "$OFF_PBM" datastore create "$OFF_NAME" "$OFF_CACHE" --backend "type=s3,client=${OFF_NAME},bucket=${OFF_BUCKET},max-cache-size=${OFF_CACHE_MAX}G" --gc-schedule "$OFF_GC"; then
        echo "FAILED  PBS did not create the datastore."; off_rollback "${made[@]}"; return 1
    fi
    made=(ds "${made[@]}"); off_step_done
    echo "STEP  4/6  Keeping only what you want in the bucket (prune job: ${OFF_KEEP_DAILY} daily, ${OFF_KEEP_WEEKLY} weekly, ${OFF_KEEP_MONTHLY} monthly)"
    if ! off_run "$OFF_PBM" prune-job create "$pj" --store "$OFF_NAME" --schedule "03:30" \
            --keep-daily "$OFF_KEEP_DAILY" --keep-weekly "$OFF_KEEP_WEEKLY" --keep-monthly "$OFF_KEEP_MONTHLY"; then
        echo "FAILED  PBS did not create the prune job."; off_rollback "${made[@]}"; return 1
    fi
    made=(prune "${made[@]}"); off_step_done
    if [[ -n "$vsched" ]]; then
        echo "STEP  5/6  Checking the copy in the bucket ${OFF_VERIFY} (a verify job; it downloads the data it checks - about the size of the copy per run)"
        if ! off_run "$OFF_PBM" verify-job create "$vj" --store "$OFF_NAME" --schedule "$vsched" --ignore-verified true --outdated-after 30; then
            echo "FAILED  PBS did not create the verify job."; off_rollback "${made[@]}"; return 1
        fi
        made=(verify "${made[@]}"); off_step_done
    else
        echo "STEP  5/6  No automatic check of the copy in the bucket (you chose off). An unchecked copy is only a hope - test a restore now and then."
    fi
    if [[ "$OFF_MODE" == "copy" ]]; then
        echo "STEP  6/6  Creating the copy job ${OFF_SOURCE} -> ${OFF_NAME} (${OFF_SCHEDULE}; only new data is sent; vanished snapshots are NOT deleted in the bucket)"
        if ! off_run "$OFF_PBM" sync-job create "$sj" --store "$OFF_NAME" --remote-store "$OFF_SOURCE" --schedule "$OFF_SCHEDULE" --remove-vanished false; then
            echo "FAILED  PBS did not create the copy job."; off_rollback "${made[@]}"; return 1
        fi
        made=(sync "${made[@]}"); off_step_done
    else
        echo "STEP  6/6  Direct mode: no copy job. Add the datastore ${OFF_NAME} as a storage in Proxmox VE yourself (Datacenter > Storage > Add > Proxmox Backup Server)."
    fi
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then echo "DRY  DRY RUN finished. Nothing was changed."; return 0; fi
    mkdir -p "$OFF_DIR"; chmod 700 "$OFF_DIR"
    {
        echo "NAME='${OFF_NAME}'"; echo "MODE='${OFF_MODE}'"; echo "BUCKET='${OFF_BUCKET}'"; echo "HOST='${OFF_HOST}'"
        echo "REGION='${region}'"; echo "SOURCE='${OFF_SOURCE:-}'"; echo "CACHE='${OFF_CACHE}'"; echo "CACHEMAX='${OFF_CACHE_MAX}'"; echo "SCHEDULE='${OFF_SCHEDULE}'"
        echo "KEEP='${OFF_KEEP_DAILY}/${OFF_KEEP_WEEKLY}/${OFF_KEEP_MONTHLY}'"; echo "GC='${OFF_GC}'"; echo "VERIFY='${OFF_VERIFY}'"; echo "CREATED='$(date '+%F %T')'"
    } > "$(off_conf "$OFF_NAME")"
    chmod 600 "$(off_conf "$OFF_NAME")"
    echo "OK  Set up: ${OFF_NAME} (${OFF_MODE}) in the bucket ${OFF_BUCKET}."
    echo "NOTE  Data is stored in the bucket exactly as PBS holds it: NOT encrypted unless your backups are encrypted (client-side encryption in Proxmox VE). This tool does not set up encryption."
    echo "NOTE  In Backblaze, set the bucket's Lifecycle Settings to 'Keep only the last version' (newer screens: 'Keep only the latest version of each object'). Otherwise garbage collection deletes chunks but the bucket keeps them as hidden versions, and they still cost storage."
    echo "NOTE  A verify downloads the data it checks. Download is free up to 3x what is stored per month, then 0.01 USD/GB: monthly is inside that, weekly is about 4x, daily would be expensive. Your restores count too."
    echo "NOTE  Also test a restore of a small VM from the bucket now and then - it is the only real proof that the copy works."
    if [[ "$OFF_MODE" == "copy" && "${OFF_START:-0}" == "1" ]]; then
        echo "STEP  Starting the first copy now (it keeps running on the server; the first full copy can take many hours)"
        off_run timeout 60 "$OFF_PBM" sync-job run "$sj" || echo "NOTE  The start command did not answer in time. Check Administration > Tasks in the PBS web interface; the schedule starts it anyway."
    fi
    return 0
}

off_cache_deletable() {   # off_cache_deletable NAME CACHE : may the cache folder of the offsite copy NAME be deleted when it is removed?
    # Yes for the folder the user chose (any name), unless it is a system folder or a mount point, it is inside or around a datastore,
    # or another offsite setup uses it. (Setup only accepts a cache folder that was empty, so everything in it came from PBS.)
    local n="$1" c="$2" f d on
    off_valid_name "$n" && off_valid_path "$c" || return 1
    c="${c%/}"
    case "$c" in
        ""|/|/bin|/boot|/dev|/etc|/home|/lib|/lib64|/media|/mnt|/opt|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/var|/var/lib|/var/log|/var/lib/pbs-s3-cache|/var/lib/proxmox-backup|/etc/proxmox-backup|/mnt/datastore) return 1 ;;
    esac
    [[ "$c" == /*/* ]] || return 1
    [[ ! -L "$c" ]] || return 1
    # the offsite datastore itself points at this folder until PBS has removed it - that one does not count
    [[ -z "$(ds_overlapping "$c" | grep -vx -- "$n" | paste -sd' ' - || true)" ]] || return 1
    for f in "${OFF_DIR}"/*.conf; do
        [[ -f "$f" ]] || continue
        on=$(basename "$f" .conf); [[ "$on" == "$n" ]] && continue
        d=$(off_conf_get "$on" CACHE)
        if [[ -n "$d" && ( "$d" == "$c" || "$d" == "$c"/* || "$c" == "$d"/* ) ]]; then return 1; fi
    done
    if command -v mountpoint >/dev/null 2>&1 && mountpoint -q -- "$c" 2>/dev/null; then return 1; fi
    if awk -v p="$c/" 'index($2,p)==1{f=1} END{exit !f}' /proc/mounts 2>/dev/null; then return 1; fi
    if [[ "${OFF_DIR}" == "$c" || "${OFF_DIR}" == "$c"/* ]]; then return 1; fi
    return 0
}

off_remove_core() {   # off_remove_core NAME [1] : removes the jobs, the datastore entry and the endpoint (with 1 also the local cache folder). Data in the bucket always stays.
    local n="${1:-}" delc="${2:-0}" cache rmode rsrc par
    if [[ $EUID -ne 0 && ${DRY_RUN:-0} -eq 0 ]]; then echo "FAILED  Needs root."; return 2; fi
    off_valid_name "$n" || { echo "FAILED  Bad name - nothing was changed."; return 1; }
    [[ -f "$(off_conf "$n")" ]] || { echo "FAILED  ${n} was not set up by this tool - nothing was changed."; return 1; }
    cache=$(off_conf_get "$n" CACHE); rmode=$(off_conf_get "$n" MODE); rsrc=$(off_conf_get "$n" SOURCE)
    OFF_NAME="$n"
    echo "STEP  Removing the copy job, the prune job, the datastore entry and the endpoint of ${n}"
    if off_has sync-job "${n}-sync"; then off_run "$OFF_PBM" sync-job remove "${n}-sync" || { echo "FAILED  The copy job could not be removed."; return 1; }; fi
    if off_has prune-job "${n}-prune"; then off_run "$OFF_PBM" prune-job remove "${n}-prune" || { echo "FAILED  The prune job could not be removed."; return 1; }; fi
    if off_has verify-job "${n}-verify"; then off_run "$OFF_PBM" verify-job remove "${n}-verify" || { echo "FAILED  The verify job could not be removed."; return 1; }; fi
    if off_ds_exists "$n"; then
        off_run "$OFF_PBM" datastore remove "$n" || { echo "FAILED  PBS did not remove the datastore (a task may be running on it). Nothing else was removed."; return 1; }
    fi
    if off_has "s3 endpoint" "$n"; then off_run "$OFF_PBM" s3 endpoint remove "$n" || { echo "FAILED  The endpoint could not be removed."; return 1; }; fi
    if [[ ${DRY_RUN:-0} -eq 0 ]]; then
        rm -f "$(off_conf "$n")"
        compgen -G "${OFF_DIR}/*.conf" >/dev/null || off_alerts_clear      # that was the last one: nothing left to watch
    fi
    echo "OK  ${n} is removed from this server."
    if [[ "$rmode" == "copy" && -n "$rsrc" ]]; then
        echo "NOTE  Your local datastore ${rsrc} was not touched: it is your own backup storage, the offsite copy only read from it."
    fi
    echo "NOTE  Your backups in the Backblaze bucket were NOT deleted (they still cost storage; delete them in Backblaze if you do not need them)."
    if [[ "$delc" == "1" && ${DRY_RUN:-0} -eq 0 && -d "$cache" ]]; then
        if off_cache_deletable "$n" "$cache"; then
            if rm -rf -- "$cache"; then
                echo "OK  The local cache folder ${cache} was deleted (it only held temporary copies of what is in the bucket)."
                # the folder pbs-s3-cache that holds the caches goes too, but only when nothing else is in it (rmdir cannot delete anything that is not empty)
                par=$(dirname "$cache")
                if [[ "$(basename "$par")" == "pbs-s3-cache" ]] && rmdir -- "$par" 2>/dev/null; then
                    echo "OK  The empty folder ${par} was removed too."
                fi
            else
                echo "NOTE  The cache folder ${cache} could not be deleted - delete it yourself when you want the space back."
            fi
        else
            echo "NOTE  The cache folder ${cache} was left alone, because it is a system folder or a disk, it lies inside or around a datastore, or another offsite copy uses it. Delete it yourself if you want the space back."
        fi
    elif [[ -d "$cache" ]]; then
        echo "NOTE  The cache folder ${cache} was left as it is. You can delete it when you want the space back."
    fi
    echo "NOTE  If Proxmox VE uses this datastore as a storage, remove that storage entry under Datacenter > Storage yourself."
    return 0
}

# ---- alerts: a message when an offsite copy fails or stops running
# The settings are in alerts.settings (root only: the address of a push topic works like a password). A cron line runs
# --offsite-check every 15 minutes. It reads PBS' task archive, starts nothing in PBS and downloads nothing.
off_alerts_get() { sed -n "s/^${1}=//p" "${OFF_DIR}/alerts.settings" 2>/dev/null | head -n 1; }

off_alerts_show() {   # "alerts|MODE|where"  - only the server name of a push address is shown, never the topic
    local m; m=$(off_alerts_get MODE)
    case "$m" in
        url)  echo "alerts|url|$(off_alerts_get URL | sed -E 's#^(https?://)([^/@]*@)?([^/?\#]+).*#\1\3#')" ;;
        mail) echo "alerts|mail|$(off_alerts_get MAIL)" ;;
        *)    echo "alerts|none|" ;;
    esac
}

off_alert_send() {   # off_alert_send MODE URL MAIL TITLE TEXT
    case "$1" in
        url)  timeout 20 curl -fsS -m 15 -H "Title: $4" --data-raw "$5" -- "$2" >/dev/null 2>&1 ;;
        mail) printf 'To: %s\nSubject: %s\n\n%s\n' "$3" "$4" "$5" | timeout 20 sendmail -t >/dev/null 2>&1 ;;
        *)    return 1 ;;
    esac
}

off_alerts_clear() { rm -f "$OFF_CRON" "${OFF_DIR}/alerts.settings" "${OFF_DIR}/alerts.state"; }

off_alerts_core() {   # off_alerts_core MODE(none|url|mail) URL MAIL : sends a test message first, and saves only when it could be sent
    local mode="${1:-}" url="${2:-}" mail="${3:-}" host
    if [[ $EUID -ne 0 && ${DRY_RUN:-0} -eq 0 ]]; then echo "FAILED  Needs root."; return 2; fi
    host=$(hostname 2>/dev/null || echo "this server")
    case "$mode" in
        none)
            if [[ ${DRY_RUN:-0} -eq 1 ]]; then echo "DRY  would turn the alerts off"; return 0; fi
            off_alerts_clear
            echo "OK  Alerts are off. You will not get a message when an offsite copy fails."
            return 0 ;;
        url)
            if ! valid_alert_url "$url" || [[ ${#url} -gt 500 ]]; then echo "FAILED  The address must start with http:// or https:// and contain no spaces."; return 1; fi
            command -v curl >/dev/null 2>&1 || { echo "FAILED  curl is not installed. Install it with: apt install curl"; return 1; }
            mail="" ;;
        mail)
            if ! valid_alert_mail "$mail" || [[ ${#mail} -gt 200 ]]; then echo "FAILED  That does not look like an email address."; return 1; fi
            command -v sendmail >/dev/null 2>&1 || { echo "FAILED  sendmail was not found on this server. Set up postfix first, or use a push message."; return 1; }
            url="" ;;
        *) echo "FAILED  Choose none, url or mail."; return 1 ;;
    esac
    compgen -G "${OFF_DIR}/*.conf" >/dev/null || { echo "FAILED  Set up an offsite copy first."; return 1; }
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then echo "DRY  would send a test message, save the settings and add ${OFF_CRON}"; return 0; fi
    echo "STEP  Sending a test message"
    if ! off_alert_send "$mode" "$url" "$mail" "PBS offsite copy test" "Test from ${host}: you will get a message here when an offsite copy fails, and when it works again."; then
        echo "offsite: test alert (${mode}) could not be sent" >> "$LOG_FILE" 2>/dev/null || true
        echo "FAILED  The test message could not be sent, so nothing was changed. Check the address."
        return 1
    fi
    if ! grep -q -- '--offsite-check)' "$OFF_SELF" 2>/dev/null; then
        install_self_copy || true
        grep -q -- '--offsite-check)' "$OFF_SELF" 2>/dev/null || { echo "FAILED  The installer copy ${OFF_SELF} could not be updated, so nothing was changed."; return 1; }
    fi
    if ! ( umask 077; printf 'MODE=%s\nURL=%s\nMAIL=%s\n' "$mode" "$url" "$mail" > "${OFF_DIR}/alerts.settings.new" ) \
        || ! mv "${OFF_DIR}/alerts.settings.new" "${OFF_DIR}/alerts.settings"; then echo "FAILED  The settings could not be saved."; return 1; fi
    printf '%s\n' "# Offsite copy alerts (pbs-post-install). Reads the PBS task log and sends a message when a copy fails." \
        "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
        "*/15 * * * * root ${OFF_SELF} --offsite-check >/dev/null 2>&1" > "$OFF_CRON" || { off_alerts_clear; echo "FAILED  ${OFF_CRON} could not be written, so the alerts are off."; return 1; }
    chmod 644 "$OFF_CRON"
    echo "OK  The test message was sent. Look if it arrived: only you can see that."
    echo "OK  Alerts are on. This server looks every 15 minutes."
    echo "NOTE  You get a message when a job of an offsite copy fails, when the copy has not run for 2 days, once a day while it stays broken, and when it works again. If the whole server is down, no message can be sent."
    return 0
}

web_offsite_alerts() {   # the panel's alert settings: "KEY=value" lines on stdin, ending with END=1
    local line k v m="" u="" ml=""
    WEB_MODE=1
    while IFS= read -r -t 10 line; do
        k="${line%%=*}"; v="${line#*=}"
        case "$k" in MODE) m="$v" ;; URL) u="$v" ;; MAIL) ml="$v" ;; END) break ;; esac
    done
    touch "$LOG_FILE"; chmod 600 "$LOG_FILE"
    echo "=== web-offsite-alerts v${VERSION} ${m} $(date '+%F %T')" >> "$LOG_FILE"
    off_alerts_core "$m" "$u" "$ml"
}

run_offsite_check() {   # --offsite-check (from cron): send a message when an offsite copy got a problem, or got well again
    local mode url mail st="${OFF_DIR}/alerts.state" now lines f n prev row kind what why title text host new=""
    [[ $EUID -eq 0 ]] || { echo "--offsite-check needs root." >&2; return 2; }
    mode=$(off_alerts_get MODE); url=$(off_alerts_get URL); mail=$(off_alerts_get MAIL)
    [[ "$mode" == "url" || "$mode" == "mail" ]] || return 0
    now=$(date +%s); host=$(hostname 2>/dev/null || echo "PBS")
    lines=$(jobs_check || true)
    for f in "${OFF_DIR}"/*.conf; do
        [[ -f "$f" ]] || continue
        n=$(off_conf_get "$(basename "$f" .conf)" NAME); [[ -n "$n" ]] || continue
        prev=$(awk -F'|' -v n="$n" '$1==n{print $2; exit}' "$st" 2>/dev/null || true)
        row=$(awk -F'|' -v n="$n" '$5==n && $1=="bad"{print; exit}' <<< "$lines")
        [[ -n "$row" ]] || row=$(awk -F'|' -v n="$n" '$5==n && $1=="warn"{print; exit}' <<< "$lines")
        if [[ -n "$row" ]]; then
            IFS='|' read -r _ kind what _ _ why <<< "$row"
            if [[ "$prev" =~ ^[0-9]+$ ]] && (( now - prev < 86400 - 300 )); then new+="${n}|${prev}"$'\n'; continue; fi
            title="PBS offsite copy problem on ${host}"
            text="Offsite copy ${n}: the ${kind} ${what} has a problem: ${why}. Your local backups are not touched by this. Details: PBS web interface, Administration > Tasks."
            if off_alert_send "$mode" "$url" "$mail" "$title" "$text"; then new+="${n}|${now}"$'\n'; echo "offsite: alert sent for ${n} (${kind})" >> "$LOG_FILE" 2>/dev/null || true
            else echo "offsite: alert for ${n} could not be sent, trying again in 15 minutes" >> "$LOG_FILE" 2>/dev/null || true; [[ -z "$prev" ]] || new+="${n}|${prev}"$'\n'; fi
        elif [[ -n "$prev" ]]; then
            if awk -F'|' -v n="$n" '$1=="ok" && $5==n{f=1} END{exit !f}' <<< "$lines" \
                && off_alert_send "$mode" "$url" "$mail" "PBS offsite copy is OK again on ${host}" "Offsite copy ${n} works again."; then
                echo "offsite: recovery message sent for ${n}" >> "$LOG_FILE" 2>/dev/null || true
            else new+="${n}|${prev}"$'\n'; fi
        fi
    done
    ( umask 077; printf '%s' "$new" > "${st}.new" ) && mv "${st}.new" "$st"
    return 0
}

off_alerts_ask() {   # the questions for the alerts, starting from what is set now. 1 = stop
    local c=0 def=0
    OFF_AL_MODE=$(off_alerts_get MODE); OFF_AL_URL=$(off_alerts_get URL); OFF_AL_MAIL=$(off_alerts_get MAIL)
    case "$OFF_AL_MODE" in url) def=1 ;; mail) def=2 ;; esac
    echo
    panel_top "Alerts"
    panel_line "Get a message when an offsite copy fails or stops running, and when it works again."
    panel_line "${DIM}Now: $(off_alerts_show | awk -F'|' '{ print ($2=="url" ? "push message to " $3 : $2=="mail" ? "email to " $3 : "off") }')${NC}"
    panel_bottom
    menu_select c "$def" \
        "No alerts|You have to look at the status yourself" \
        "Push message / webhook|ntfy.sh, or any URL that accepts a plain POST request" \
        "Email|Sent with this server's sendmail / postfix" \
        "Back, change nothing"
    case "$c" in
        0) OFF_AL_MODE=none ;;
        1) OFF_AL_MODE=url; ask_input OFF_AL_URL "Alert URL" "e.g. https://ntfy.sh/my-secret-topic  (keep the topic name secret)" "$OFF_AL_URL" ;;
        2) OFF_AL_MODE=mail; ask_input OFF_AL_MAIL "Email address" "where the alerts are sent" "$OFF_AL_MAIL" ;;
        *) return 1 ;;
    esac
}

off_sync_core() {   # off_sync_core NAME : starts the copy job now (the job keeps running inside PBS)
    local n="${1:-}"
    off_valid_name "$n" || { echo "FAILED  Bad name."; return 1; }
    [[ -f "$(off_conf "$n")" ]] || { echo "FAILED  ${n} was not set up by this tool."; return 1; }
    [[ "$(off_conf_get "$n" MODE)" == "copy" ]] || { echo "FAILED  ${n} is a direct datastore - there is no copy job to run. Backups go straight to it from Proxmox VE."; return 1; }
    if ! off_has sync-job "${n}-sync"; then echo "FAILED  The copy job ${n}-sync does not exist in PBS any more."; return 1; fi
    echo "STEP  Copying now: the copy job ${n}-sync (this waits until the copy is finished)"
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then off_run timeout 60 "$OFF_PBM" sync-job run "${n}-sync"; return 0; fi
    local out rc=0 sumline
    out=$(timeout 60 "$OFF_PBM" sync-job run "${n}-sync" 2>&1) || rc=$?
    out=$(off_mask "$out")
    echo "offsite: sync-job run ${n}-sync -> rc=${rc}" >> "$LOG_FILE" 2>/dev/null || true
    if [[ $rc -eq 0 ]]; then
        sumline=$(grep -m1 -E '^Summary: ' <<< "$out" || true)
        echo "OK  The copy is finished and went well."
        [[ -n "$sumline" ]] && echo "NOTE  ${sumline}"
        return 0
    fi
    if [[ $rc -eq 124 ]]; then
        echo "NOTE  The copy is still running (it can take a long time the first time). It keeps running inside PBS: follow it under Administration > Tasks in the PBS web interface, or here in the status."
        return 0
    fi
    printf '%s\n' "$out" | grep -v -E '^[[:space:]]*Chunkstore create: [0-9]+%[[:space:]]*$' | tail -15 | sed 's/^/        /'
    echo "FAILED  The copy did not finish well (see above). Details: Administration > Tasks in the PBS web interface."
    return 1
}

off_conf_set() {   # off_conf_set NAME KEY VALUE : change one line of the saved (non-secret) settings
    local f; f=$(off_conf "$1")
    [[ -f "$f" ]] || return 1
    { grep -v "^${2}=" "$f" || true; echo "${2}='${3}'"; } > "${f}.new" && chmod 600 "${f}.new" && mv "${f}.new" "$f"
}

off_verify_core() {   # off_verify_core NAME : Verify now - PBS reads every backup of the datastore back from the bucket and checks it
    local n="${1:-}" out rc=0
    off_valid_name "$n" || { echo "FAILED  Bad name."; return 1; }
    [[ -f "$(off_conf "$n")" ]] || { echo "FAILED  ${n} was not set up by this tool."; return 1; }
    off_ds_exists "$n" || { echo "FAILED  The datastore ${n} does not exist in PBS any more."; return 1; }
    echo "STEP  Verify now: PBS reads every backup in ${n} back from the bucket and checks it (this waits until it is finished)"
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then off_run timeout 840 "$OFF_PBM" verify "$n"; return 0; fi
    out=$(timeout 840 "$OFF_PBM" verify "$n" 2>&1) || rc=$?
    out=$(off_mask "$out")
    echo "offsite: verify ${n} -> rc=${rc}" >> "$LOG_FILE" 2>/dev/null || true
    if [[ $rc -eq 0 ]]; then
        echo "OK  Verify finished: every backup in ${n} was read back from the bucket and is fine."
        return 0
    fi
    if [[ $rc -eq 124 ]]; then
        echo "NOTE  Verify is still running (a big copy takes a long time). It keeps running inside PBS: follow it under Administration > Tasks in the PBS web interface."
        return 0
    fi
    printf '%s\n' "$out" | tail -15 | sed 's/^/        /'
    echo "FAILED  Verify found a problem or did not finish (see above). Details: Administration > Tasks in the PBS web interface."
    return 1
}

# off_settings_core NAME : change the settings of an offsite copy that is already set up. Values come in
#   OFF_KEEP_DAILY OFF_KEEP_WEEKLY OFF_KEEP_MONTHLY OFF_SCHEDULE(copy mode only) OFF_GC OFF_VERIFY(monthly|weekly|off)
# The cache folder, its size limit, the bucket and the key are NOT changed here.
off_settings_core() {
    local n="${1:-}" mode pj sj vj vsched=""
    if [[ $EUID -ne 0 && ${DRY_RUN:-0} -eq 0 ]]; then echo "FAILED  Needs root."; return 2; fi
    off_valid_name "$n" || { echo "FAILED  Bad name."; return 1; }
    [[ -f "$(off_conf "$n")" ]] || { echo "FAILED  ${n} was not set up by this tool."; return 1; }
    off_ds_exists "$n" || { echo "FAILED  The datastore ${n} does not exist in PBS any more."; return 1; }
    mode=$(off_conf_get "$n" MODE); pj="${n}-prune"; sj="${n}-sync"; vj="${n}-verify"
    local k
    for k in "$OFF_KEEP_DAILY" "$OFF_KEEP_WEEKLY" "$OFF_KEEP_MONTHLY"; do
        off_valid_int "$k" || { echo "FAILED  The keep numbers must be whole numbers of 1 or more."; return 1; }
    done
    if [[ "$mode" == "copy" ]]; then
        [[ "$OFF_SCHEDULE" =~ ^[0-9]:[0-5][0-9]$ ]] && OFF_SCHEDULE="0${OFF_SCHEDULE}"
        off_valid_copytime "$OFF_SCHEDULE" || { echo "FAILED  The copy time must look like 02:30, or be hourly, or 0/2:00 (every 2 hours)."; return 1; }
    fi
    off_valid_sched "$OFF_GC" || { echo "FAILED  The garbage-collection schedule has characters that are not allowed."; return 1; }
    case "${OFF_VERIFY:-}" in
        monthly) vsched="*-*-01 06:00" ;;
        weekly)  vsched="sat 06:00" ;;
        off)     vsched="" ;;
        *) echo "FAILED  Choose monthly, weekly or off for the verify."; return 1 ;;
    esac
    echo "OK  All inputs look fine."
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then echo "DRY  DRY RUN: nothing will be changed. The steps would be:"; fi
    echo "STEP  1/4  Prune: keep ${OFF_KEEP_DAILY} daily, ${OFF_KEEP_WEEKLY} weekly and ${OFF_KEEP_MONTHLY} monthly"
    if off_has prune-job "$pj"; then
        off_run "$OFF_PBM" prune-job update "$pj" --keep-daily "$OFF_KEEP_DAILY" --keep-weekly "$OFF_KEEP_WEEKLY" --keep-monthly "$OFF_KEEP_MONTHLY" || { echo "FAILED  PBS did not change the prune job. Nothing else was changed."; return 1; }
    else
        off_run "$OFF_PBM" prune-job create "$pj" --store "$n" --schedule "03:30" --keep-daily "$OFF_KEEP_DAILY" --keep-weekly "$OFF_KEEP_WEEKLY" --keep-monthly "$OFF_KEEP_MONTHLY" || { echo "FAILED  PBS did not create the prune job. Nothing else was changed."; return 1; }
    fi
    off_step_done
    echo "STEP  2/4  Garbage collection: ${OFF_GC}"
    off_run "$OFF_PBM" datastore update "$n" --gc-schedule "$OFF_GC" || { echo "FAILED  PBS did not change the garbage collection. The steps before this one were saved."; return 1; }
    off_step_done
    if [[ "$mode" == "copy" ]]; then
        echo "STEP  3/4  Copy job: ${OFF_SCHEDULE}"
        if off_has sync-job "$sj"; then
            off_run "$OFF_PBM" sync-job update "$sj" --schedule "$OFF_SCHEDULE" || { echo "FAILED  PBS did not change the copy job. The steps before this one were saved."; return 1; }
        else
            echo "FAILED  The copy job ${sj} does not exist in PBS any more."; return 1
        fi
        off_step_done
    else
        echo "STEP  3/4  Direct datastore: no copy job. Backups come from Proxmox VE, so there is no copy time."
    fi
    if [[ -n "$vsched" ]]; then
        echo "STEP  4/4  Verify job ${OFF_VERIFY} (it downloads the data it checks - about the size of the copy per run)"
        if off_has verify-job "$vj"; then
            off_run "$OFF_PBM" verify-job update "$vj" --schedule "$vsched" || { echo "FAILED  PBS did not change the verify job. The steps before this one were saved."; return 1; }
        else
            off_run "$OFF_PBM" verify-job create "$vj" --store "$n" --schedule "$vsched" --ignore-verified true --outdated-after 30 || { echo "FAILED  PBS did not create the verify job. The steps before this one were saved."; return 1; }
        fi
    else
        echo "STEP  4/4  No automatic verify (you chose off). An unchecked copy is only a hope - test a restore now and then."
        if off_has verify-job "$vj"; then
            off_run "$OFF_PBM" verify-job remove "$vj" || { echo "FAILED  PBS did not remove the verify job. The steps before this one were saved."; return 1; }
        fi
    fi
    off_step_done
    if [[ ${DRY_RUN:-0} -eq 1 ]]; then echo "DRY  DRY RUN finished. Nothing was changed."; return 0; fi
    off_conf_set "$n" KEEP "${OFF_KEEP_DAILY}/${OFF_KEEP_WEEKLY}/${OFF_KEEP_MONTHLY}"
    off_conf_set "$n" GC "$OFF_GC"
    off_conf_set "$n" VERIFY "$OFF_VERIFY"
    [[ "$mode" == "copy" ]] && off_conf_set "$n" SCHEDULE "$OFF_SCHEDULE"
    echo "OK  The settings of ${n} are changed. The cache folder, its size limit and the bucket stay as they were."
    echo "NOTE  Changes you make directly in the PBS web interface are not noticed by this tool; the status here shows what was set through the tool."
    return 0
}

web_offsite_settings() {   # the panel's settings change: "KEY=value" lines on stdin, ending with END=1
    local line k v n=""
    WEB_MODE=1
    OFF_KEEP_DAILY=""; OFF_KEEP_WEEKLY=""; OFF_KEEP_MONTHLY=""; OFF_SCHEDULE=""; OFF_GC=""; OFF_VERIFY=""
    while IFS= read -r -t 10 line; do
        k="${line%%=*}"; v="${line#*=}"
        case "$k" in
            NAME) n="$v" ;; KEEP_DAILY) OFF_KEEP_DAILY="$v" ;; KEEP_WEEKLY) OFF_KEEP_WEEKLY="$v" ;; KEEP_MONTHLY) OFF_KEEP_MONTHLY="$v" ;;
            SCHEDULE) OFF_SCHEDULE="$v" ;; GC) OFF_GC="$v" ;; VERIFY) OFF_VERIFY="$v" ;; END) break ;;
        esac
    done
    touch "$LOG_FILE"; chmod 600 "$LOG_FILE"
    echo "=== web-offsite-settings v${VERSION} ${n} $(date '+%F %T')" >> "$LOG_FILE"
    off_settings_core "$n"
}

web_offsite_setup() {   # the panel's setup: "KEY=value" lines on stdin, ending with END=1 (the secret key only ever comes this way)
    local line k v
    WEB_MODE=1
    OFF_NAME=""; OFF_MODE=""; OFF_BUCKET=""; OFF_HOST=""; OFF_KEYID=""; OFF_APPKEY=""; OFF_SOURCE=""; OFF_CACHE=""; OFF_CACHE_MAX=""
    OFF_SCHEDULE=""; OFF_KEEP_DAILY=""; OFF_KEEP_WEEKLY=""; OFF_KEEP_MONTHLY=""; OFF_GC=""; OFF_VERIFY="monthly"; OFF_START=0
    while IFS= read -r -t 10 line; do
        k="${line%%=*}"; v="${line#*=}"
        case "$k" in
            NAME) OFF_NAME="$v" ;; MODE) OFF_MODE="$v" ;; BUCKET) OFF_BUCKET="$v" ;; HOST) OFF_HOST="$v" ;;
            KEYID) OFF_KEYID="$v" ;; APPKEY) OFF_APPKEY="$v" ;; SOURCE) OFF_SOURCE="$v" ;; CACHE) OFF_CACHE="$v" ;; CACHE_MAX) OFF_CACHE_MAX="$v" ;;
            SCHEDULE) OFF_SCHEDULE="$v" ;; KEEP_DAILY) OFF_KEEP_DAILY="$v" ;; KEEP_WEEKLY) OFF_KEEP_WEEKLY="$v" ;;
            KEEP_MONTHLY) OFF_KEEP_MONTHLY="$v" ;; GC) OFF_GC="$v" ;; VERIFY) OFF_VERIFY="$v" ;; START) OFF_START="$v" ;; END) break ;;
        esac
    done
    touch "$LOG_FILE"; chmod 600 "$LOG_FILE"
    echo "=== web-offsite-setup v${VERSION} ${OFF_NAME} $(date '+%F %T')" >> "$LOG_FILE"
    off_setup_core
}

# The status of every offsite copy as JSON (--text: for people). The panel and the terminal both use this.
off_status_py() {
    cat <<'OFF_STATUS_PY_EOF'
import glob, json, os, re, subprocess, sys, time
OFF_DIR, PBM, DS_CFG = sys.argv[1], sys.argv[2], sys.argv[3]
TEXT = len(sys.argv) > 4 and sys.argv[4] == "--text"


def run(*a):
    try:
        return subprocess.run([PBM] + list(a), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=25, text=True).stdout
    except (OSError, subprocess.SubprocessError):
        return ""


def stores():
    names, cur = set(), None
    try:
        for ln in open(DS_CFG):
            m = re.match(r"datastore:\s*(\S+)", ln)
            if m:
                names.add(m.group(1))
    except OSError:
        pass
    return names


def free_gib(p):
    while p and not os.path.isdir(p) and p != "/":
        p = os.path.dirname(p)
    try:
        s = os.statvfs(p)
        return int(s.f_bavail * s.f_frsize / 2**30)
    except OSError:
        return None


items = []
for f in sorted(glob.glob(os.path.join(OFF_DIR, "*.conf"))):
    d = {}
    try:
        for ln in open(f):
            m = re.match(r"^([A-Z_]+)='?(.*?)'?$", ln.strip())
            if m:
                d[m.group(1)] = m.group(2)
    except OSError:
        continue
    if re.fullmatch(r"[a-z][a-z0-9-]{3,19}", d.get("NAME", "")) and d.get("MODE") in ("copy", "direct"):
        items.append(d)
tasks = []
if items:
    try:
        tasks = json.loads(run("task", "list", "--all", "--limit", "300", "--output-format", "json") or "[]")
    except ValueError:
        tasks = []
    tasks = [t for t in tasks if isinstance(t, dict)]
    tasks.sort(key=lambda t: t.get("starttime", 0) or 0, reverse=True)
have = stores()
out = []
for d in items:
    n = d["NAME"]
    if d["MODE"] == "copy":
        want, label = (lambda t: t.get("worker_type") == "syncjob" and (n + "-sync") in str(t.get("worker_id", ""))), "copy"
    else:
        want, label = (lambda t: t.get("worker_type") == "backup" and str(t.get("worker_id", "")).startswith(n + ":")), "backup"
    last = {"state": "never"}
    for t in tasks:
        if want(t):
            st = t.get("status")
            if t.get("endtime") in (None, 0) and st in (None, ""):
                last = {"state": "running", "started": t.get("starttime")}
            else:
                state = "ok" if str(st).upper() == "OK" else ("warning" if str(st).upper().startswith("WARN") else "failed")
                last = {"state": state, "started": t.get("starttime"), "ended": t.get("endtime"), "status": str(st)[:200]}
            break
    out.append({"name": n, "mode": d["MODE"], "bucket": d.get("BUCKET", ""), "host": d.get("HOST", ""), "source": d.get("SOURCE", ""),
                "schedule": d.get("SCHEDULE", ""), "keep": d.get("KEEP", ""), "gc": d.get("GC", ""), "verify": d.get("VERIFY", ""), "cache": d.get("CACHE", ""), "cache_max_gib": d.get("CACHEMAX", ""),
                "cache_free_gib": free_gib(d.get("CACHE", "")), "created": d.get("CREATED", ""), "datastore_present": n in have,
                "last_what": label, "last": last})
if TEXT:
    if not out:
        print("No offsite copy is set up by this tool.")
    for o in out:
        l = o["last"]
        when = time.strftime("%Y-%m-%d %H:%M", time.localtime(l["ended"])) if l.get("ended") else ""
        print("%s  (%s)  bucket %s" % (o["name"], "copy of %s" % o["source"] if o["mode"] == "copy" else "direct to the bucket", o["bucket"]))
        print("   last %s: %s %s" % (o["last_what"], l["state"], when))
        if l.get("status") and l["state"] not in ("ok",):
            print("   message: %s" % l["status"])
        if o["mode"] == "copy":
            print("   schedule: %s" % o["schedule"])
        print("   keeps (daily/weekly/monthly): %s   garbage collection: %s   check of the copy: %s" % (o["keep"], o["gc"], o.get("verify", "?")))
        print("   cache: %s  (%s GiB free)" % (o["cache"], o["cache_free_gib"]))
        if not o["datastore_present"]:
            print("   WARNING: the datastore %s is missing in PBS" % o["name"])
else:
    print(json.dumps(out))
OFF_STATUS_PY_EOF
}

web_offsite_status() { off_status_py | python3 -I - "$OFF_DIR" "$OFF_PBM" "$DS_CFG" "${1:-}"; }

# ---- the terminal side: pbs-menu > Offsite copy, or  pbs-post-install.sh --offsite
off_pretty() {   # wraps long lines at the terminal width (hanging indent) and colours the plain OK / STEP / NOTE / FAILED lines of the engine
    local w="${COLUMNS:-}"
    [[ "$w" =~ ^[0-9]+$ ]] || w=$(tput cols 2>/dev/null || echo 80)
    [[ "$w" -ge 50 ]] || w=50
    awk -v w=$(( w - 4 )) '{
        line=$0; ind=""
        if (match(line, /^[A-Z]+  /)) ind="    "
        else if (match(line, /^ +/)) ind=substr(line, 1, RLENGTH) "  "
        first=1
        while (length(line) > w) {
            cut=w; while (cut > 20 && substr(line, cut, 1) != " ") cut--
            if (cut <= 20) cut=w
            print substr(line, 1, cut); line=ind substr(line, cut + 1); sub(/^ +$/, "", line)
            if (first) first=0
        }
        print line; fflush()
    }' | sed -u -e "s/^OK  /  ${GREEN}✔${NC} /" -e "s/^FAILED  /  ${RED}✘${NC} /" -e "s/^NOTE  /  ${YELLOW}·${NC} /" \
           -e "s/^STEP  /  ${CYAN}»${NC} /" -e "s/^DRY  /  ${MAGENTA}·${NC} /"
}

off_defaults() {
    OFF_NAME="b2-offsite"; OFF_MODE="copy"; OFF_SOURCE=""; OFF_SCHEDULE="02:00"
    OFF_KEEP_DAILY=14; OFF_KEEP_WEEKLY=8; OFF_KEEP_MONTHLY=6; OFF_GC="sat 05:00"; OFF_VERIFY="monthly"; OFF_START=0
    OFF_CACHE="/var/lib/pbs-s3-cache/${OFF_NAME}"; OFF_CACHE_MAX=""
}

off_cache_ask() {   # off_cache_ask FREE : the cache would go on a small disk - show the options. Returns 1 = stop and make the disk bigger first
    local free="$1" items=() paths=() c=0 n p f
    echo
    panel_top "Space for the cache: only ${free} GiB free"
    panel_line "PBS recommends ${OFF_REC_FREE_GIB}-128 GiB for the cache of the bucket. With less, PBS fetches data from Backblaze again,"
    panel_line "which can cost download volume. It would go to ${WHITE}${OFF_CACHE}${NC}, on the disk of this server."
    panel_line "Best: give the PBS VM a bigger disk (100-150 GB in total), or use another disk."
    panel_bottom
    items=("Keep ${OFF_CACHE} (${free} GiB free)|Works, but with less room than PBS recommends")
    paths=("")
    while read -r p f; do
        [[ -n "$p" ]] || continue
        items+=("Use ${p} (${f} GiB free)|On another disk with enough room")
        paths+=("$p")
    done < <(off_cache_choices "$OFF_NAME")
    items+=("Type another folder|The folder must not be inside a datastore" "Stop here - I will make the disk bigger first|Nothing is changed")
    menu_select c 0 "${items[@]}"
    n=${#paths[@]}
    if [[ $c -eq $n ]]; then
        ask_input OFF_CACHE "Cache folder" "must not be inside a datastore" "$OFF_CACHE"
    elif [[ $c -eq $(( n + 1 )) ]]; then
        return 1
    elif [[ $c -gt 0 ]]; then
        OFF_CACHE="${paths[c]}"
    fi
    return 0
}

off_taken() {   # off_taken NAME : is the name already used by this server (setup file, datastore, endpoint, copy job)?
    [[ -e "$(off_conf "$1")" ]] || off_ds_exists "$1" || off_has "s3 endpoint" "$1" || off_has sync-job "$1-sync"
}
off_auto_name() {   # off_auto_name SOURCE : a free name for a new setup: b2-offsite, else b2-<source>, else with -2, -3 ...
    local src="${1:-}" base cand i=1
    if ! off_taken b2-offsite; then echo "b2-offsite"; return 0; fi
    base=$(printf '%s' "$src" | tr 'A-Z_.' 'a-z--' | tr -c 'a-z0-9-' '-' | sed 's/--*/-/g;s/^-//;s/-$//')
    base="b2-${base:-offsite}"; base="${base:0:17}"; base="${base%-}"
    cand="$base"
    while off_taken "$cand" && [[ $i -lt 50 ]]; do i=$((i+1)); cand="${base}-${i}"; done
    echo "$cand"
}

off_set_ask() {   # the questions of the setup. Four answers are needed; the rest has a default that is fine for most. Returns 1 when stopped.
    local stores=() c=0 free
    off_defaults
    mapfile -t stores < <(off_local_stores)
    echo
    panel_top "In Backblaze first (one time)"
    panel_line "1. Make a ${YELLOW}private bucket${NC}, with a name in ${YELLOW}small letters${NC} (B2 Cloud Storage > Buckets)."
    panel_line "2. In its Lifecycle Settings choose ${YELLOW}Keep only the last version${NC} (else deleted data keeps costing storage)."
    panel_line "3. Make an ${YELLOW}Application Key${NC} for ${YELLOW}this one bucket${NC}: Read and Write, with a tick in ${YELLOW}Allow List All Bucket Names${NC}."
    panel_line "4. Write down the ${YELLOW}keyID${NC}, the ${YELLOW}applicationKey${NC} (shown once) and the bucket's ${YELLOW}Endpoint${NC}"
    panel_line "   (like s3.eu-central-003.backblazeb2.com)."
    panel_bottom
    echo
    panel_top "Free disk space on this server"
    panel_line "PBS needs a temporary working area (the cache) on this server's disk. PBS recommends ${YELLOW}64-128 GiB${NC} free for it."
    panel_line "Setting up a new PBS VM? Give it a ${YELLOW}100-150 GB${NC} system disk, or a second disk for the cache."
    panel_bottom
    echo
    while true; do
        ask_required OFF_BUCKET "Bucket name" "small letters (a-z), digits and - only, 6-50 characters"
        off_valid_bucket "$OFF_BUCKET" && break
        err "Not accepted: PBS only takes small letters (a-z), digits and -, 6-50 characters, not starting with b2-. If your bucket has capital letters, make a new bucket in Backblaze."
    done
    ask_required OFF_HOST "Endpoint" "copy it from the bucket details, e.g. s3.eu-central-003.backblazeb2.com"
    OFF_HOST="${OFF_HOST#https://}"; OFF_HOST="${OFF_HOST%/}"
    ask_required OFF_KEYID "keyID"
    ask_secret OFF_APPKEY "applicationKey"
    if [[ ${#stores[@]} -eq 0 ]]; then
        echo "  ${RED}✘${NC} This server has no local datastore of its own to keep a backup of (the installer makes one, or you can add one in PBS). Only \"Create an offsite datastore in Backblaze\" is possible for now."
        OFF_MODE="direct"
    else
        echo
        echo "  ${WHITE}How should the offsite copy work?${NC}"
        menu_select c 0 "Keep a backup of an existing datastore in the cloud (recommended)|Your backups stay where they are. A copy of them is sent to Backblaze, by default every night" \
                        "Create an offsite datastore in Backblaze|Proxmox VE backs up straight into Backblaze. No other copy: slower, and a backup fails when the internet is down"
        [[ $c -lt 0 ]] && c=0
        if [[ $c -eq 1 ]]; then OFF_MODE="direct"; else OFF_MODE="copy"; fi
    fi
    if [[ "$OFF_MODE" == "copy" ]]; then
        if [[ ${#stores[@]} -eq 1 ]]; then
            OFF_SOURCE="${stores[0]}"
            echo "  ${GREEN}✔${NC} Copying the datastore ${WHITE}${OFF_SOURCE}${NC}."
        else
            echo "  ${WHITE}Which datastore should be copied to Backblaze?${NC}"
            menu_select c 0 "${stores[@]}"
            [[ $c -lt 0 ]] && c=0
            OFF_SOURCE="${stores[c]}"
        fi
    fi
    if [[ "$OFF_MODE" == "copy" ]]; then
        while true; do
            ask_input OFF_SCHEDULE "At what time should the copy run every night?" "like 02:30; or type hourly, or 0/2:00 = every 2 hours" "$OFF_SCHEDULE"
            [[ "$OFF_SCHEDULE" =~ ^[0-9]:[0-5][0-9]$ ]] && OFF_SCHEDULE="0${OFF_SCHEDULE}"
            off_valid_copytime "$OFF_SCHEDULE" && break
            err "Not accepted: use a time like 02:30, or hourly, or 0/2:00."
            OFF_SCHEDULE="02:00"
        done
    fi
    OFF_NAME=$(off_auto_name "${OFF_SOURCE:-}"); OFF_CACHE="/var/lib/pbs-s3-cache/${OFF_NAME}"
    if [[ "$OFF_NAME" != "b2-offsite" ]]; then echo "  ${GREEN}✔${NC} This setup is called ${WHITE}${OFF_NAME}${NC} (b2-offsite is already in use)."; fi
    free=$(off_free_gib "$OFF_CACHE"); free="${free:-0}"
    if [[ "$free" -lt "$OFF_REC_FREE_GIB" ]]; then off_cache_ask "$free" || return 1; fi
    free=$(off_free_gib "$OFF_CACHE"); OFF_CACHE_MAX=$(off_cache_cap "${free:-0}")
    if ask_yn "Change the other settings (name, cache folder, cache size, how long to keep)? The defaults are fine for most." "" n; then
        local oldname="$OFF_NAME"
        while true; do
            ask_input OFF_NAME "Name of the datastore" "4-20 characters: small letters, digits and -, starting with a letter" "$OFF_NAME"
            if ! off_valid_name "$OFF_NAME"; then err "Not accepted: use 4-20 characters, small letters, digits and -, starting with a letter."; OFF_NAME="$oldname"; continue; fi
            if [[ "$OFF_NAME" != "$oldname" ]] && off_taken "$OFF_NAME"; then err "The name ${OFF_NAME} is already used by this server. Choose another."; OFF_NAME="$oldname"; continue; fi
            break
        done
        if [[ "$OFF_NAME" != "$oldname" && "$OFF_CACHE" == */"$oldname" ]]; then OFF_CACHE="${OFF_CACHE%/*}/${OFF_NAME}"; fi
        ask_input OFF_CACHE "Cache folder" "needs ${OFF_REC_FREE_GIB}+ GiB free, and must not be inside a datastore" "$OFF_CACHE"
        free=$(off_free_gib "$OFF_CACHE"); OFF_CACHE_MAX=$(off_cache_cap "${free:-0}")
        ask_input OFF_CACHE_MAX "Largest size of the cache in GiB" "PBS removes the oldest cached data when it is full; keep it below the free space (${free:-0} GiB now)" "$OFF_CACHE_MAX"
        ask_input OFF_KEEP_DAILY "Keep daily backups" "number" "$OFF_KEEP_DAILY"
        ask_input OFF_KEEP_WEEKLY "Keep weekly backups" "number" "$OFF_KEEP_WEEKLY"
        ask_input OFF_KEEP_MONTHLY "Keep monthly backups" "number" "$OFF_KEEP_MONTHLY"
        ask_input OFF_GC "Clean-up (garbage collection) schedule" "" "$OFF_GC"
        ask_input OFF_VERIFY "Check the copy in the bucket" "monthly = free (inside Backblaze's free download); weekly = about 4x the copy downloaded per month; off = never" "$OFF_VERIFY"
    fi
    if [[ "$OFF_MODE" == "copy" ]]; then
        if ask_yn "Start the first copy right now? (otherwise it starts at the schedule: ${OFF_SCHEDULE})" "" n; then OFF_START=1; fi
    fi
}

off_settings_ask() {   # off_settings_ask NAME : ask for the new values, starting from what is set now. 1 = stop
    local n="$1" k mode
    mode=$(off_conf_get "$n" MODE)
    k=$(off_conf_get "$n" KEEP)
    IFS=/ read -r OFF_KEEP_DAILY OFF_KEEP_WEEKLY OFF_KEEP_MONTHLY <<< "$k"
    OFF_KEEP_DAILY="${OFF_KEEP_DAILY:-14}"; OFF_KEEP_WEEKLY="${OFF_KEEP_WEEKLY:-8}"; OFF_KEEP_MONTHLY="${OFF_KEEP_MONTHLY:-6}"
    OFF_SCHEDULE=$(off_conf_get "$n" SCHEDULE); OFF_SCHEDULE="${OFF_SCHEDULE:-02:00}"
    OFF_GC=$(off_conf_get "$n" GC); OFF_GC="${OFF_GC:-sat 05:00}"
    OFF_VERIFY=$(off_conf_get "$n" VERIFY); OFF_VERIFY="${OFF_VERIFY:-monthly}"
    echo
    echo "  ${WHITE}Settings of ${n}${NC} ${DIM}(press Enter to keep a value)${NC}"
    ask_input OFF_KEEP_DAILY "Prune: keep daily backups" "number" "$OFF_KEEP_DAILY"
    ask_input OFF_KEEP_WEEKLY "Prune: keep weekly backups" "number" "$OFF_KEEP_WEEKLY"
    ask_input OFF_KEEP_MONTHLY "Prune: keep monthly backups" "number" "$OFF_KEEP_MONTHLY"
    if [[ "$mode" == "copy" ]]; then
        ask_input OFF_SCHEDULE "Copy time every night" "like 02:30; or type hourly, or 0/2:00 = every 2 hours" "$OFF_SCHEDULE"
    fi
    ask_input OFF_GC "Garbage collection schedule" "" "$OFF_GC"
    ask_input OFF_VERIFY "Verify" "monthly = free (inside Backblaze's free download); weekly = about 4x the copy downloaded per month; off = never" "$OFF_VERIFY"
    echo "  ${DIM}The cache folder and its size limit are set when the datastore is created and cannot be changed here.${NC}"
}

off_pause() { echo; read -r -n 1 -s -p "  ${DIM}Press any key to continue...${NC}" _k || true; echo; }

off_pick() {   # off_pick VAR : the name of the offsite copy to use (asks only when there is more than one). 1 = none set up
    local __v="$1" names=() c=0
    mapfile -t names < <(awk -F= '$1=="NAME"{gsub(/'\''/,"",$2); print $2}' "${OFF_DIR}"/*.conf 2>/dev/null)
    if [[ ${#names[@]} -eq 0 ]]; then echo; echo "  No offsite copy is set up by this tool."; return 1; fi
    if [[ ${#names[@]} -gt 1 ]]; then
        echo "  ${WHITE}Which one?${NC}"
        menu_select c 0 "${names[@]}"
        if [[ $c -lt 0 ]]; then return 1; fi
    fi
    printf -v "$__v" '%s' "${names[c]}"
}

run_offsite() {
    local c n was_dry dc=0
    if [[ $EUID -ne 0 ]]; then echo "--offsite needs root. Run:  sudo $0 --offsite" >&2; return 2; fi
    if [[ ${DRY_RUN:-0} -eq 0 && ( ! -t 0 || ! -t 1 ) ]]; then echo "--offsite is interactive - run it directly in a terminal." >&2; return 2; fi
    if ! command -v "$OFF_PBM" >/dev/null 2>&1; then echo "This must run on the PBS server (proxmox-backup-manager was not found)." >&2; return 2; fi
    INSTALL_STARTED=1
    touch "$LOG_FILE"; chmod 600 "$LOG_FILE"
    while true; do
        printf '\033[2J\033[H'
        render_banner
        echo
        panel_top "Offsite copy (Backblaze B2)"
        panel_line "Keeps a second copy of your backups in a Backblaze B2 bucket."
        panel_line "${DIM}Nothing in your local datastore is changed.${NC}"
        panel_line "${DIM}Backblaze costs money: storage, plus download after a free allowance.${NC}"
        panel_bottom
        menu_select c 0 \
            "Status|Is the copy running, and when did it last work" \
            "Set up an offsite copy|Four questions, the rest is chosen for you" \
            "Copy now|Start the copy job right now (copy setups only)" \
            "Verify now|Read every backup back from the bucket and check it (downloads data)" \
            "Change settings|Prune (how long to keep), copy time, garbage collection, verify plan" \
            "Alerts|Get a message when a copy fails or stops running (push message or email)" \
            "Remove an offsite copy|Take the setup away from this server (your backups in the bucket are kept)" \
            "Back"
        case "$c" in
            0) echo; web_offsite_status --text | sed 's/^/  /' || true
               off_alerts_show | awk -F'|' '{ print "  Alerts: " ($2=="url" ? "push message to " $3 : $2=="mail" ? "email to " $3 : "off - you get no message when a copy fails") }'
               off_pause ;;
            1)
                if ! off_set_ask; then OFF_APPKEY=""; echo; echo "  Nothing was changed."; off_pause; continue; fi
                echo
                local pv sched_txt vtxt ltxt
                was_dry=${DRY_RUN:-0}; DRY_RUN=1
                pv=$(off_setup_core 2>&1 | grep -v '^DRY  ' || true)
                DRY_RUN=$was_dry
                if grep -q '^FAILED' <<< "$pv"; then
                    printf '%s\n' "$pv" | grep -v '^STEP  ' | off_pretty || true
                    echo; echo "  Nothing was changed. Fix the point above and set it up again."
                    OFF_APPKEY=""; off_pause; continue
                fi
                echo "  ${WHITE}What will happen:${NC}"
                if [[ "$OFF_MODE" == "copy" ]]; then
                    if [[ "$OFF_SCHEDULE" =~ ^[0-9]{1,2}:[0-9]{2}$ ]]; then sched_txt="Every night at ${OFF_SCHEDULE}"; else sched_txt="On the schedule ${OFF_SCHEDULE}"; fi
                    printf '%s\n' "NOTE  ${sched_txt}, new backups from ${CYAN}${OFF_SOURCE}${NC} are sent to the bucket ${CYAN}${OFF_BUCKET}${NC}. Nothing on ${CYAN}${OFF_SOURCE}${NC} is changed." | off_pretty
                else
                    printf '%s\n' "NOTE  A new datastore ${CYAN}${OFF_NAME}${NC} is created in the bucket ${CYAN}${OFF_BUCKET}${NC}. Proxmox VE can then back up to it directly (you add it as a storage in Proxmox VE yourself). Your other datastores are not touched." | off_pretty
                fi
                printf '%s\n' "$pv" | grep '^NOTE  ' | off_pretty || true
                echo; echo "  ${WHITE}The steps, in this order:${NC}"
                case "$OFF_VERIFY" in
                    weekly) vtxt="Check the copy in the bucket every week (it downloads the data it checks)" ;;
                    off)    vtxt="No automatic check of the copy (not recommended)" ;;
                    *)      vtxt="Check the copy in the bucket once a month (it downloads the data it checks)" ;;
                esac
                if [[ "$OFF_MODE" == "copy" ]]; then ltxt="Create the copy job: new backups from ${CYAN}${OFF_SOURCE}${NC} are sent to the bucket (${sched_txt,,})"
                else ltxt="Nothing more here: you add the datastore as a storage in Proxmox VE yourself"; fi
                printf '    %s\n' "1. Connect this server to your Backblaze account" \
                                   "2. Test that the bucket and the key work" \
                                   "3. Create the datastore ${CYAN}${OFF_NAME}${NC} in the bucket (local cache folder: ${CYAN}${OFF_CACHE}${NC}, at most ${CYAN}${OFF_CACHE_MAX} GiB${NC})" \
                                   "4. Clean up old backups in the bucket: keep ${OFF_KEEP_DAILY} daily, ${OFF_KEEP_WEEKLY} weekly and ${OFF_KEEP_MONTHLY} monthly" \
                                   "5. ${vtxt}" \
                                   "6. ${ltxt}" | off_pretty
                if [[ $was_dry -eq 1 ]]; then
                    echo; echo "  ${WHITE}The exact commands (--dry-run):${NC}"; DRY_RUN=1; off_setup_core 2>&1 | grep '^\(STEP\|DRY\)  ' | off_pretty || true; DRY_RUN=$was_dry
                    OFF_APPKEY=""; off_pause; continue
                fi
                echo
                if ask_yn "Go ahead and set it up?" "" n; then
                    off_setup_core 2>&1 | off_pretty || true
                else
                    echo "  Nothing was changed."
                fi
                OFF_APPKEY=""
                off_pause ;;
            2) if off_pick n; then echo; off_sync_core "$n" 2>&1 | off_pretty || true; fi; off_pause ;;
            3) if off_pick n; then
                   echo
                   if ask_yn "Verify ${n} now? PBS downloads every backup in the bucket to check it: about the size of the whole copy (free up to 3x what is stored per month, then 0.01 USD/GB). A big copy takes a long time." "" n; then
                       echo; off_verify_core "$n" 2>&1 | off_pretty || true
                   else
                       echo "  Nothing was started."
                   fi
               fi
               off_pause ;;
            4) if off_pick n; then
                   if off_settings_ask "$n"; then
                       echo
                       if ask_yn "Save these changes to ${n}?" "" y; then
                           echo; off_settings_core "$n" 2>&1 | off_pretty || true
                       else
                           echo "  Nothing was changed."
                       fi
                   fi
               fi
               off_pause ;;
            5) if off_pick n; then
                   if off_alerts_ask; then echo; off_alerts_core "$OFF_AL_MODE" "$OFF_AL_URL" "$OFF_AL_MAIL" 2>&1 | off_pretty || true; else echo "  Nothing was changed."; fi
               fi
               off_pause ;;
            6) if off_pick n; then
                   echo
                   if ask_yn "Remove ${n} from this server? Your backups in the Backblaze bucket are NOT deleted." "danger" n; then
                       local cdir; cdir=$(off_conf_get "$n" CACHE); dc=0
                       if [[ -d "$cdir" ]] && off_cache_deletable "$n" "$cdir"; then
                           echo
                           if ask_yn "Also delete the local cache folder ${cdir} ($(du -sh "$cdir" 2>/dev/null | cut -f1))? It only holds temporary copies of what is in the bucket." "" y; then dc=1; fi
                       fi
                       off_remove_core "$n" "$dc" 2>&1 | off_pretty || true
                   else
                       echo "  Nothing was changed."
                   fi
               fi
               off_pause ;;
            *) return 0 ;;
        esac
    done
}
usage() {
    cat <<EOF
PBS Post-Install v${VERSION}

  ./pbs-post-install.sh              interactive installer (run as root, in a terminal)
  ./pbs-post-install.sh --status     health dashboard - changes nothing
                                     exit code 0 = healthy, 1 = problem found, 2 = not installed
  ./pbs-post-install.sh --fix-login  type the CHAP username/password again for an installed
                                     target (Synology log: "CHAP required but absent")
  ./pbs-post-install.sh --add-drive  connect one more Synology LUN (own mount path, datastore, monitor)
  ./pbs-post-install.sh --remove-drive  take a drive away again (datastore, monitor, mount, iSCSI login)
  ./pbs-post-install.sh --refresh-monitor  give existing drives the monitor script of this version
                                     (only the monitor script is replaced, nothing else is touched)
  ./pbs-post-install.sh --web        browser guide (the same installation in 4 steps with progress)
  ./pbs-post-install.sh --panel      control panel in your browser: live overview, drives menu, safe buttons
  ./pbs-post-install.sh --offsite    offsite copy of your backups to Backblaze B2 (add --dry-run to just look)
  ./pbs-post-install.sh --uninstall  remove everything this installer set up (backups on the Synology stay)
  ./pbs-post-install.sh --dry-run    add to the installer, --add-drive, --remove-drive, --refresh-monitor or --uninstall:
                                     shows what would happen and changes nothing
  ./pbs-post-install.sh --motd       install / update only the login dashboard + menu
  ./pbs-post-install.sh --motd-remove  remove the login screen (restores /etc/motd)
  ./pbs-post-install.sh --motd-update  install THIS file as login screen + installer copy, keep all settings
                                     (it downloads nothing; to get a new version: pbs-motd --update-installer)
  ./pbs-post-install.sh --version
  ./pbs-post-install.sh --help
EOF
}

# ===========================================================================
# MAIN
# ===========================================================================
# ---------------------------------------------------------------------------
# Start menu: terminal or browser (only when started by hand without options)
# ---------------------------------------------------------------------------
choose_mode() {
    local ans have_py=1 have_pbs=1
    command -v python3 >/dev/null 2>&1 || have_py=0
    command -v proxmox-backup-manager >/dev/null 2>&1 || have_pbs=0
    while true; do
        printf '\033[H\033[2J\033[3J'
        echo
        printf '  %sPBS Post-Install%s  %sv%s%s\n\n' "$CYAN" "$NC" "$DIM" "$VERSION" "$NC"
        panel_top "How do you want to set this up?"
        panel_blank
        panel_line "${CYAN}1${NC}  ${WHITE}Terminal${NC}  ${DIM}(this window)${NC}"
        panel_line "   ${DIM}Answer the questions here. Works everywhere, also over SSH.${NC}"
        panel_blank
        if [[ $have_py -eq 1 ]]; then
            panel_line "${CYAN}2${NC}  ${WHITE}Web guide${NC}"
            panel_line "   ${DIM}Answer the questions in your browser. Shows a link to open on your${NC}"
            panel_line "   ${DIM}own computer. Then it installs in 4 steps, with a button between them.${NC}"
        else
            panel_line "${DIM}2  Web guide - not available: this server has no Python 3${NC}"
        fi
        panel_blank
        if [[ $have_py -eq 1 && $have_pbs -eq 1 ]]; then
            panel_line "${CYAN}3${NC}  ${WHITE}Control panel${NC}  ${DIM}(for a server that is already set up)${NC}"
            panel_line "   ${DIM}Live overview in your browser: space, drives, services, safe buttons.${NC}"
        else
            panel_line "${DIM}3  Control panel - not available yet: needs Python 3 and Proxmox Backup Server${NC}"
        fi
        panel_blank
        if [[ $have_pbs -eq 1 ]]; then
            panel_line "${CYAN}4${NC}  ${WHITE}Offsite copy${NC}  ${DIM}(Backblaze B2)${NC}"
            panel_line "   ${DIM}A second copy of your backups in the cloud. Set up, check or remove it.${NC}"
        else
            panel_line "${DIM}4  Offsite copy - not available yet: needs Proxmox Backup Server${NC}"
        fi
        panel_blank
        panel_line "${CYAN}q${NC}  ${WHITE}Quit${NC}"
        panel_blank
        panel_bottom
        echo
        read -r -p "  Choose [1] : " ans || ans="q"
        case "${ans:-1}" in
            1|t|T) printf '\033[H\033[2J\033[3J'; return 0 ;;
            2|w|W)
                if [[ $have_py -eq 1 ]]; then
                    printf '\033[H\033[2J\033[3J'
                    local rc=0
                    run_web || rc=$?
                    exit "$rc"
                fi ;;
            3|p|P)
                if [[ $have_py -eq 1 && $have_pbs -eq 1 ]]; then
                    printf '\033[H\033[2J\033[3J'
                    local rc=0
                    run_panel || rc=$?
                    exit "$rc"
                fi ;;
            4|o|O)
                if [[ $have_pbs -eq 1 ]]; then
                    printf '\033[H\033[2J\033[3J'
                    run_offsite || true    # its own menu has Back: return to this menu
                fi ;;
            q|Q) exit 0 ;;
        esac
    done
}

main() {
    local rc=0 a
    local -a rest=()
    for a in "$@"; do
        if [[ "$a" == "--dry-run" ]]; then DRY_RUN=1; else rest+=("$a"); fi
    done
    set -- "${rest[@]}"
    if [[ $DRY_RUN -eq 1 ]]; then
        case "${1:-}" in
            ""|--add-drive|--remove-drive|--uninstall|--refresh-monitor|--offsite) ;;
            *) echo "--dry-run works with: (no option), --add-drive, --remove-drive, --refresh-monitor, --offsite and --uninstall" >&2; exit 2 ;;
        esac
        echo "DRY RUN: nothing on this server will be changed." >&2
    fi
    case "${1:-}" in
        "")
            if [[ $DRY_RUN -eq 0 && -t 0 && -t 1 ]]; then choose_mode; fi
            ;;
        --add-drive) ADD_DRIVE=1 ;;
        --remove-drive)
            run_remove_drive || rc=$?
            exit "$rc"
            ;;
        --refresh-monitor)
            run_refresh_monitor || rc=$?
            exit "$rc"
            ;;
        --web)
            run_web || rc=$?
            exit "$rc"
            ;;
        --panel)
            run_panel || rc=$?
            exit "$rc"
            ;;
        --offsite)
            run_offsite || rc=$?
            exit "$rc"
            ;;
        --web-offsite-setup)
            web_offsite_setup || rc=$?
            exit "$rc"
            ;;
        --web-offsite-sync)
            WEB_MODE=1
            off_sync_core "${2:-}" || rc=$?
            exit "$rc"
            ;;
        --web-offsite-verify)
            WEB_MODE=1
            off_verify_core "${2:-}" || rc=$?
            exit "$rc"
            ;;
        --web-offsite-settings)
            web_offsite_settings || rc=$?
            exit "$rc"
            ;;
        --web-offsite-remove)
            WEB_MODE=1
            off_remove_core "${2:-}" "$([[ "${3:-}" == "delcache" ]] && echo 1 || echo 0)" || rc=$?
            exit "$rc"
            ;;
        --web-offsite-status)
            web_offsite_status "${2:-}" || rc=$?
            exit "$rc"
            ;;
        --offsite-check)
            run_offsite_check || rc=$?
            exit "$rc"
            ;;
        --web-offsite-alerts)
            web_offsite_alerts || rc=$?
            exit "$rc"
            ;;
        --web-jobs)
            jobs_check || true
            off_alerts_show || true
            exit 0
            ;;
        --web-offsite-cache)
            web_offsite_cache || rc=$?
            exit "$rc"
            ;;
        --web-add)
            run_web add || rc=$?
            exit "$rc"
            ;;
        --web-remove-drive)
            WEB_MODE=1
            web_remove_drive "${2:-}" || rc=$?
            exit "$rc"
            ;;
        --web-refresh-monitor)
            WEB_MODE=1; PANEL_YES=1
            run_refresh_monitor || rc=$?
            exit "$rc"
            ;;
        --web-fix-login)
            WEB_MODE=1
            web_fix_login "${2:-}" || rc=$?
            exit "$rc"
            ;;
        --web-api)
            web_api "${2:-}" || rc=$?
            exit "$rc"
            ;;
        --web-run)
            web_run_part "${2:-}" || rc=$?
            exit "$rc"
            ;;
        --uninstall)
            run_uninstall || rc=$?
            exit "$rc"
            ;;
        --status|-s)
            run_status || rc=$?
            exit "$rc"
            ;;
        --fix-login)
            run_fix_login || rc=$?
            exit "$rc"
            ;;
        --motd)
            run_motd_only || rc=$?
            exit "$rc"
            ;;
        --motd-remove)
            run_motd_remove || rc=$?
            exit "$rc"
            ;;
        --motd-update)
            run_motd_update || rc=$?
            exit "$rc"
            ;;
        --version|-V)
            echo "pbs-post-install v${VERSION}"
            exit 0
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
    preflight
    if [[ $ADD_DRIVE -eq 1 ]]; then
        prepare_add_drive
    fi
    run_setup
    run_install
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
