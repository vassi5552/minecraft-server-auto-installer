#!/usr/bin/env bash
#
# Minecraft Server Installer
# Supports: Paper, Purpur, Folia, Vanilla, Fabric, Quilt
#
# Usage:
#   ./install.sh [OPTIONS]
#
# Run ./install.sh --help for full list of options.
#
# UI notes:
#   * Pure bash, no extra dependencies (curl + jq + java as before).
#   * Interactive menus (arrows / j,k / Enter), spinner and download progress
#     bar are drawn on /dev/tty, so --log files and pipes stay clean.
#   * Colors are disabled automatically when stdout is not a terminal
#     or NO_COLOR is set. Unicode glyphs fall back to ASCII on non-UTF-8 locales.
#
set -Eeuo pipefail

# Check this before init_ui() or main(): both use Bash 4.1+ features.
if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 1) )); then
    printf 'Error: bash 4.1+ is required (found %s)\n' "$BASH_VERSION" >&2
    exit 1
fi

# =========================================================
# CONSTANTS
# =========================================================

readonly SCRIPT_VERSION="2.1.0"
readonly SCRIPT_NAME="${0##*/}"
readonly UI_WIDTH=56

readonly USER_AGENT="${MC_INSTALLER_USER_AGENT:-minecraft-server-auto-installer/${SCRIPT_VERSION} (https://github.com/vassi5552/minecraft-server-auto-installer)}"
readonly MANIFEST_URL="https://piston-meta.mojang.com/mc/game/version_manifest_v2.json"
readonly PAPER_API="https://fill.papermc.io/v3/projects"
readonly PURPUR_API="https://api.purpurmc.org/v2/purpur"
readonly FABRIC_LOADER_API="https://meta.fabricmc.net/v2/versions/loader"
readonly FABRIC_INSTALLER_API="https://meta.fabricmc.net/v2/versions/installer"
readonly FABRIC_GAME_API="https://meta.fabricmc.net/v2/versions/game"
readonly QUILT_LOADER_API="https://meta.quiltmc.org/v3/versions/loader"
readonly QUILT_GAME_API="https://meta.quiltmc.org/v3/versions/game"
readonly QUILT_INSTALLER_URL="https://quiltmc.org/api/v1/downloads/installer"

readonly DEFAULT_RAM="4G"
readonly DEFAULT_MODE="latest"

# =========================================================
# GLOBAL STATE
# =========================================================

# Selection (may be set via env / flags / config / interactive)
MC_VERSION="${MC_VERSION:-}"
CORE="${CORE:-}"
MODE="${MODE:-}"
RAM="${RAM:-}"
SERVER_DIR="${SERVER_DIR:-}"

# Behavior flags
NON_INTERACTIVE="${NON_INTERACTIVE:-false}"
DRY_RUN="${DRY_RUN:-false}"
FORCE="${FORCE:-false}"
ASSUME_YES="${ASSUME_YES:-false}"
ALLOW_ROOT="${ALLOW_ROOT:-false}"
GENERATE_SYSTEMD="${GENERATE_SYSTEMD:-false}"
LOG_FILE="${LOG_FILE:-}"
CONFIG_FILE="${CONFIG_FILE:-}"
BACKUP_BEFORE_UPDATE="${BACKUP_BEFORE_UPDATE:-true}"

# Runtime state
EULA_ACCEPTED=""
INSTALL_COMPLETE="false"
# True only when this run created SERVER_DIR from scratch.
SERVER_DIR_CREATED="false"
# Set only while an --update is in progress: folder holding the jars saved
# for rollback, and the file names inside it (see update_server / cleanup).
UPDATE_BACKUP_DIR=""
UPDATE_FILES=()
# True when SERVER_DIR already existed and --force allowed reusing it.
SERVER_DIR_EXISTED="false"
# JSON array of Minecraft versions the chosen core supports; empty = unknown
# (set by load_core_supported).
CORE_SUPPORTED=""
CURL_RETRY_OPTS=()
TMP_FILES=()
SPIN_PID=""
DL_PID=""

# UI state (filled in by init_ui; empty strings are safe defaults)
UI_TTY="false"
BOLD='' DIM='' RED='' GREEN='' YELLOW='' CYAN='' RESET=''
G_OK='+' G_ERR='x' G_WARN='!' G_INFO='*' G_ARROW='>' G_PROMPT='>' G_DOT='|' G_LOGO='#'
G_BAR_FULL='#' G_BAR_EMPTY='-' G_DOWN='v'
G_TL='+' G_TR='+' G_BL='+' G_BR='+' G_H='-' G_V='|'
G_HINT='up/down: move, Enter: select'
SPIN_FRAMES=('-' '\' '|' '/')

# =========================================================
# UI: INIT, GLYPHS, COLORS
# =========================================================

init_ui() {
    UI_TTY="false"
    # Reinitialization after loading config must reset every UI value, because
    # TERM and locale settings may have changed since the previous call.
    BOLD='' DIM='' RED='' GREEN='' YELLOW='' CYAN='' RESET=''
    G_OK='+' G_ERR='x' G_WARN='!' G_INFO='*' G_ARROW='>' G_PROMPT='>' G_DOT='|' G_LOGO='#'
    G_BAR_FULL='#' G_BAR_EMPTY='-' G_DOWN='v'
    G_TL='+' G_TR='+' G_BL='+' G_BR='+' G_H='-' G_V='|'
    G_HINT='up/down: move, Enter: select'
    SPIN_FRAMES=('-' '\' '|' '/')
    if [[ -t 0 && -t 1 ]] && { : >/dev/tty; } 2>/dev/null; then
        UI_TTY="true"
    fi

    if [[ -z "${NO_COLOR:-}" && -t 1 && "${TERM:-dumb}" != "dumb" ]]; then
        BOLD=$'\033[1m'
        DIM=$'\033[2m'
        RED=$'\033[31m'
        GREEN=$'\033[32m'
        YELLOW=$'\033[33m'
        CYAN=$'\033[36m'
        RESET=$'\033[0m'
    fi

    local charmap=""
    charmap=$(locale charmap 2>/dev/null || true)
    # glibc reports "UTF-8", musl/BSD/some setups "utf-8" or "UTF8": compare
    # case-insensitively and ignore the dash.
    charmap="${charmap^^}"
    if [[ "${charmap//-/}" == "UTF8" && "${TERM:-}" != "linux" ]]; then
        G_OK='✔' G_ERR='✖' G_WARN='▲' G_INFO='●' G_ARROW='❯' G_PROMPT='›' G_DOT='·' G_LOGO='■'
        G_BAR_FULL='█' G_BAR_EMPTY='░' G_DOWN='⬇'
        G_TL='╭' G_TR='╮' G_BL='╰' G_BR='╯' G_H='─' G_V='│'
        G_HINT='↑/↓ move · Enter select'
        SPIN_FRAMES=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
    fi
}

cursor_hide() { if [[ "$UI_TTY" == "true" ]]; then printf '\033[?25l' >/dev/tty; fi; }
cursor_show() { if [[ "$UI_TTY" == "true" ]]; then printf '\033[?25h' >/dev/tty; fi; }

# rep CHAR COUNT -> prints CHAR repeated COUNT times (multibyte-safe)
rep() {
    local _s="" _k
    for (( _k = 0; _k < $2; _k++ )); do _s+="$1"; done
    printf '%s' "$_s"
}

# =========================================================
# UI: MESSAGES
# =========================================================

info() { printf '  %s%s%s %s\n' "$CYAN"   "$G_INFO" "$RESET" "$*"; }
ok()   { printf '  %s%s%s %s\n' "$GREEN"  "$G_OK"   "$RESET" "$*"; }
warn() { printf '  %s%s%s %s\n' "$YELLOW" "$G_WARN" "$RESET" "$*" >&2; }
note() { printf '    %s%s%s\n'  "$DIM" "$*" "$RESET"; }

fail() {
    spinner_stop
    printf '  %s%s%s %s%s%s\n' "$RED" "$G_ERR" "$RESET" "$BOLD" "$*" "$RESET" >&2
    exit 1
}

# answered LABEL VALUE  -> "  ✔ Label            value"
answered() {
    # Fixed label column; a label that is longer still gets one space before
    # the value instead of running into it.
    local w=24
    if (( ${#1} >= w )); then w=$(( ${#1} + 1 )); fi
    printf '  %s%s%s %-*s %s%s%s\n' "$GREEN" "$G_OK" "$RESET" "$w" "$1" "$BOLD" "$2" "$RESET"
}

# section TITLE -> "── Title ──────────────"
section() {
    local title="$1" fill
    fill=$(( UI_WIDTH - ${#title} - 5 ))
    # A very long title would give a negative count and no rule at all.
    if (( fill < 3 )); then fill=3; fi
    printf '\n  %s%s%s %s%s%s %s%s%s\n' \
        "$CYAN" "$G_H$G_H" "$RESET" "$BOLD" "$title" "$RESET" \
        "$DIM" "$(rep "$G_H" "$fill")" "$RESET"
}

banner() {
    local w=54 left right sub pad1 pad2 bar
    left="$G_LOGO Minecraft Server Installer"
    right="v${SCRIPT_VERSION}"
    sub="Paper $G_DOT Purpur $G_DOT Folia $G_DOT Vanilla $G_DOT Fabric $G_DOT Quilt"
    pad1=$(( w - 2 - ${#left} - ${#right} ))
    pad2=$(( w - 2 - ${#sub} ))
    bar="${CYAN}${G_V}${RESET}"

    printf '\n  %s%s%s%s\n' "$CYAN" "$G_TL" "$(rep "$G_H" "$w")" "$G_TR$RESET"
    printf '  %s %s%s%s%*s%s%s%s %s\n' \
        "$bar" "$BOLD" "$left" "$RESET" "$pad1" '' "$DIM" "$right" "$RESET" "$bar"
    printf '  %s %s%s%s%*s %s\n' "$bar" "$DIM" "$sub" "$RESET" "$pad2" '' "$bar"
    printf '  %s%s%s%s\n' "$CYAN" "$G_BL" "$(rep "$G_H" "$w")" "$G_BR$RESET"
}

# box_kv COLOR TITLE LABEL VALUE [LABEL VALUE ...]
box_kv() {
    local color="$1" title="$2"
    shift 2
    local -a labels=() values=()
    local lw=0 w i n pad line
    w=$(( ${#title} + 4 ))
    if (( w < 46 )); then w=46; fi

    while (( $# >= 2 )); do
        labels+=("$1")
        values+=("$2")
        if (( ${#1} > lw )); then lw=${#1}; fi
        shift 2
    done
    n=${#labels[@]}
    for (( i = 0; i < n; i++ )); do
        if (( lw + ${#values[i]} + 4 > w )); then w=$(( lw + ${#values[i]} + 4 )); fi
    done

    line="  ${color}${G_TL}${G_H} ${BOLD}${title}${RESET}${color} $(rep "$G_H" $(( w - ${#title} - 3 )))${G_TR}${RESET}"
    printf '%s\n' "$line"
    for (( i = 0; i < n; i++ )); do
        pad=$(( w - lw - ${#values[i]} - 4 ))
        line="  ${color}${G_V}${RESET} ${DIM}$(printf '%-*s' "$lw" "${labels[i]}")${RESET}  ${BOLD}${values[i]}${RESET}$(rep ' ' "$pad") ${color}${G_V}${RESET}"
        printf '%s\n' "$line"
    done
    line="  ${color}${G_BL}$(rep "$G_H" "$w")${G_BR}${RESET}"
    printf '%s\n' "$line"
}

# =========================================================
# UI: SPINNER (drawn on /dev/tty, no-op without a terminal)
# =========================================================

spinner_start() {
    local msg="$1" parent=$BASHPID
    [[ "$UI_TTY" == "true" ]] || return 0
    [[ -z "$SPIN_PID" ]] || return 0
    cursor_hide
    (
        i=0
        n=${#SPIN_FRAMES[@]}
        # Stops by itself as soon as the owning shell is gone.
        while kill -0 "$parent" 2>/dev/null; do
            printf '\r  %s%s%s %s\033[K' "$CYAN" "${SPIN_FRAMES[i % n]}" "$RESET" "$msg" >/dev/tty
            i=$(( i + 1 ))
            sleep 0.08
        done
    ) >/dev/null 2>&1 &
    SPIN_PID=$!
}

spinner_stop() {
    [[ -n "$SPIN_PID" ]] || return 0
    kill "$SPIN_PID" 2>/dev/null || true
    wait "$SPIN_PID" 2>/dev/null || true
    SPIN_PID=""
    printf '\r\033[K' >/dev/tty
    cursor_show
}

# =========================================================
# CLEANUP
# =========================================================

cleanup() {
    local exit_code=$?

    # Disable all handlers before doing cleanup.
    trap - EXIT INT TERM

    spinner_stop
    if [[ -n "$DL_PID" ]]; then
        kill "$DL_PID" 2>/dev/null || true
        # Make sure curl is really gone before its .tmp file is removed below.
        wait "$DL_PID" 2>/dev/null || true
        printf '\r\033[K' >/dev/tty 2>/dev/null || true
    fi
    cursor_show
    if (( ${#TMP_FILES[@]} > 0 )); then
        rm -f -- "${TMP_FILES[@]}"
    fi

    # An --update that did not finish (error, Ctrl+C, SIGTERM) must not leave a
    # half-updated server: put the saved jar(s) back.
    if (( exit_code != 0 )) && [[ -n "$UPDATE_BACKUP_DIR" && -d "$UPDATE_BACKUP_DIR" ]]; then
        local _f _restored=true
        for _f in "${UPDATE_FILES[@]}"; do
            cp -p -- "$UPDATE_BACKUP_DIR/$_f" "$SERVER_DIR/$_f" 2>/dev/null || _restored=false
        done
        if [[ "$_restored" == "true" ]]; then
            warn "Update did not finish; the previous jar(s) were restored"
        else
            warn "Update did not finish and restoring failed; copies are in $UPDATE_BACKUP_DIR"
        fi
    fi

    if (( exit_code == 130 || exit_code == 143 )); then
        # Wipe the "^C" echo / half-drawn progress line before reporting.
        if [[ "$UI_TTY" == "true" ]]; then printf '\r\033[K' >/dev/tty 2>/dev/null || true; fi
        warn "Interrupted"
        if [[ "$SERVER_DIR_CREATED" == "true" && -d "${SERVER_DIR:-}" ]]; then
            note "Partial files were kept in $SERVER_DIR"
        fi
    fi

    # Preserve a partially-created server directory when the user explicitly
    # interrupts the installer (Ctrl+C / SIGTERM), so work can be inspected
    # or resumed. Remove it only after an ordinary installation failure.
    if (( exit_code != 0 && exit_code != 130 && exit_code != 143 )) \
        && [[ "$INSTALL_COMPLETE" != "true" ]] \
        && [[ "$SERVER_DIR_CREATED" == "true" ]] \
        && [[ -n "${SERVER_DIR:-}" ]] \
        && [[ -d "$SERVER_DIR" ]]; then
        warn "Installation failed. Removing directory created by this run: $SERVER_DIR"
        rm -rf -- "$SERVER_DIR" || warn "Could not remove partial directory: $SERVER_DIR"
    fi

    exit "$exit_code"
}

handle_signal() {
    local exit_code="$1"
    trap - INT TERM
    exit "$exit_code"
}

trap cleanup EXIT
trap 'handle_signal 130' INT
trap 'handle_signal 143' TERM

# =========================================================
# HELP / VERSION
# =========================================================

usage() {
    cat <<EOF
${BOLD}${SCRIPT_NAME}${RESET} v${SCRIPT_VERSION} — Minecraft Server Installer

${BOLD}USAGE${RESET}
    ${SCRIPT_NAME} [OPTIONS]

${BOLD}SELECTION${RESET} (skips interactive prompts when set)
    ${CYAN}--core${RESET} CORE          paper|purpur|folia|vanilla|fabric|quilt
    ${CYAN}--mc${RESET} VERSION         Minecraft version, e.g. 1.21.4
    ${CYAN}--mode${RESET} MODE          latest|stable|manual (default: latest)
    ${CYAN}--ram${RESET} SIZE           e.g. 4, 8G, 4096M (default: 4G)
    ${CYAN}--dir${RESET} PATH           install directory (default: server-CORE-MC)

${BOLD}BEHAVIOR${RESET}
    ${CYAN}--yes${RESET}, ${CYAN}-y${RESET}            answer yes to confirmation prompts
    ${CYAN}--allow-root${RESET}         explicitly allow running as root (--yes does not imply it)
    ${CYAN}--systemd${RESET}            generate a systemd unit without asking (--yes never does)
    ${CYAN}--non-interactive${RESET}    never prompt; require all selection via flags/config
    ${CYAN}--dry-run${RESET}            show what would be done, don't download/write
    ${CYAN}--force${RESET}              allow installing into an existing directory
                         (backs up overwritten files and, unless --no-backup, the worlds)
    ${CYAN}--config${RESET} FILE        load trusted shell settings from FILE (CLI overrides config);
                         may be repeated, files are loaded in order
    ${CYAN}--log${RESET} FILE           write all output to FILE (in addition to console)
    ${CYAN}--no-backup${RESET}          do not back up the worlds before --update / --force

${BOLD}ACTIONS${RESET}
    ${CYAN}--update${RESET}             update server.jar in an existing installation
    ${CYAN}--backup${RESET}             create a backup of world/ and server.properties
    ${CYAN}--uninstall${RESET}          remove installation directory (asks first)
    ${CYAN}--list-versions${RESET}      print available Minecraft release versions
    ${CYAN}--list-builds${RESET}        print available builds for --core + --mc

${BOLD}OTHER${RESET}
    ${CYAN}-h${RESET}, ${CYAN}--help${RESET}           show this help
    ${CYAN}-V${RESET}, ${CYAN}--version${RESET}        show script version

${BOLD}ENVIRONMENT${RESET}
    MC_VERSION, CORE, MODE, RAM, SERVER_DIR   — same as flags
    NO_COLOR=1                                — disable colored output
    MC_EULA_ACCEPT=true                       — accept the Minecraft EULA in automated runs
    MC_INSTALLER_USER_AGENT                   — custom API User-Agent with project/contact URL

${BOLD}REQUIREMENTS${RESET}
    bash 4.1+; curl and jq (1.6+) for installs, updates and listings;
    java for installs/updates (version depends on MC); tar for backups

${BOLD}EXAMPLES${RESET}
    # Fully interactive
    ./${SCRIPT_NAME}

    # Non-interactive, latest Paper 1.21.4 with 8 GB RAM
    ./${SCRIPT_NAME} --core paper --mc 1.21.4 --ram 8G --dir mc --yes

    # CI-style: everything from config, no prompts
    ./${SCRIPT_NAME} --config server.conf --non-interactive --yes

    # Update server.jar in-place with world backup
    ./${SCRIPT_NAME} --update --dir mc --yes

    # See available builds
    ./${SCRIPT_NAME} --list-builds --core paper --mc 1.21.4
EOF
}

# =========================================================
# CONFIG FILE
# =========================================================

load_config_file() {
    local file="$1"
    [[ -f "$file" ]] || fail "Config file not found: $file"

    # Config is a trusted Bash file, not a passive KEY=value parser.
    # shellcheck disable=SC1090
    source "$file"
    # Apply UI-related settings (notably NO_COLOR) before reporting the config.
    init_ui

    # File may set variables like MC_VERSION, CORE, MODE, RAM, SERVER_DIR.
    # stderr: keeps stdout clean for --list-versions / --list-builds in pipes.
    info "Loaded config from $file" >&2
}

# =========================================================
# PROMPTS (respect --non-interactive / --yes)
#
# All interactive answers collapse into a single "✔ Label  value" line.
# Menus and prompts talk to the terminal only when one is available.
# Local variable names in these helpers start with "_" so they can never
# collide with the variable name a caller passes in.
# =========================================================

_clear_prompt_line() {
    if [[ "$UI_TTY" == "true" ]]; then printf '\033[1A\033[2K\r' >/dev/tty; fi
}

# ask_text LABEL DEFAULT VARNAME [quiet]
ask_text() {
    local _label="$1" _default="${2:-}" _var="$3" _mode="${4:-show}" _answer _hint=""
    if [[ -n "$_default" ]]; then _hint=" ${DIM}[${_default}]${RESET}"; fi

    read -rp "  ${CYAN}?${RESET} ${_label}${_hint} ${G_PROMPT} " _answer \
        || fail "No input available"
    _answer="${_answer:-$_default}"
    _clear_prompt_line

    if [[ "$_mode" != "quiet" ]]; then answered "$_label" "$_answer"; fi
    printf -v "$_var" '%s' "$_answer"
}

# ask_number LABEL DEFAULT MIN MAX VARNAME [UNIT]
#   UNIT is shown in the prompt only, so the collapsed "✔ Label  value" line
#   keeps a short label that fits the aligned column.
ask_number() {
    local _label="$1" _default="$2" _min="$3" _max="$4" _var="$5" _unit="${6:-}" _answer

    while true; do
        read -rp "  ${CYAN}?${RESET} ${_label}${_unit:+ ($_unit)} ${DIM}[${_default}]${RESET} ${G_PROMPT} " _answer \
            || fail "No input available"
        _answer="${_answer:-$_default}"
        _clear_prompt_line
        if [[ "$_answer" =~ ^[0-9]{1,9}$ ]] && (( 10#$_answer >= _min && 10#$_answer <= _max )); then
            break
        fi
        warn "Enter a number between $_min and $_max"
    done

    _answer=$(( 10#$_answer ))
    answered "$_label" "$_answer"
    printf -v "$_var" '%s' "$_answer"
}

# prompt_yes_no PROMPT DEFAULT(y/n) VARNAME [SHORT_LABEL]
prompt_yes_no() {
    local _prompt="$1" _default="$2" _var="$3" _label="${4:-${1%\?}}"
    local _assume_policy="${5:-yes}" _answer _hint _result _shown

    if [[ "$ASSUME_YES" == "true" ]]; then
        if [[ "$_assume_policy" == "default" ]]; then
            case "${_default,,}" in
                y|yes) _result="true" ;;
                *)     _result="false" ;;
            esac
            printf -v "$_var" '%s' "$_result"
        else
            printf -v "$_var" '%s' "true"
        fi
        return 0
    fi

    if [[ "$NON_INTERACTIVE" == "true" ]]; then
        case "${_default,,}" in
            y|yes) printf -v "$_var" '%s' "true"  ;;
            *)     printf -v "$_var" '%s' "false" ;;
        esac
        return 0
    fi

    case "${_default,,}" in
        y|yes) _hint="Y/n" ;;
        *)     _hint="y/N" ;;
    esac

    while true; do
        read -rp "  ${CYAN}?${RESET} ${_prompt} ${DIM}[${_hint}]${RESET} ${G_PROMPT} " _answer \
            || fail "No input available"
        _answer="${_answer:-$_default}"
        case "${_answer,,}" in
            y|yes) _result="true";  break ;;
            n|no)  _result="false"; break ;;
            *) _clear_prompt_line; warn "Please answer y or n" ;;
        esac
    done
    _clear_prompt_line

    if [[ "$_result" == "true" ]]; then _shown="yes"; else _shown="no"; fi
    answered "$_label" "$_shown"
    printf -v "$_var" '%s' "$_result"
}

# Prompts the user for a value and repeats the request until one of the VALID values ​​is entered
ask_valid() {
    local _label="$1" _default="$2" _var="$3"
    shift 3
    # With nothing to choose from the loop below could never finish.
    (( $# > 0 )) || fail "$_label: no valid values to choose from"
    local -a _valid=("$@")
    local _answer _hit _v _n=${#_valid[@]}

    while true; do
        ask_text "$_label" "$_default" _answer quiet
        if [[ -z "$_answer" ]]; then
            if (( _n <= 8 )); then
                warn "Please enter one of: ${_valid[*]}"
            else
                warn "Please enter one of the $_n available values (e.g. ${_valid[0]}, ${_valid[1]}, ${_valid[2]}, ...)"
            fi
            continue
        fi
        _hit=false
        for _v in "${_valid[@]}"; do
            if [[ "$_answer" == "$_v" ]]; then _hit=true; break; fi
        done
        if [[ "$_hit" == "true" ]]; then
            answered "$_label" "$_answer"
            printf -v "$_var" '%s' "$_answer"
            return 0
        fi
        warn "'$_answer' is not in the list. Try again."
    done
}

# Draws the menu items. Reads the variables of the calling menu_select
# (bash dynamic scoping): _n _cur _maxw _labels _descs
_menu_draw() {
    local _i
    for (( _i = 0; _i < _n; _i++ )); do
        if (( _i == _cur )); then
            printf '  %s%s %-*s%s  %s%s%s\033[K\n' \
                "$BOLD$CYAN" "$G_ARROW" "$_maxw" "${_labels[_i]}" "$RESET" \
                "$DIM" "${_descs[_i]}" "$RESET"
        else
            printf '    %-*s  %s%s%s\033[K\n' \
                "$_maxw" "${_labels[_i]}" "$DIM" "${_descs[_i]}" "$RESET"
        fi
    done
}

# menu_select TITLE DEFAULT_VALUE VARNAME ITEM...
#   ITEM = "value|label|description"
# Arrow keys / j,k move, 1-9 jump, Enter selects. Falls back to a numbered
# prompt when no terminal is available. Result (the item's value) -> VARNAME.
menu_select() {
    local _title="$1" _default="$2" _var="$3"
    shift 3
    local -a _values=() _labels=() _descs=()
    local _item _rest _i _n _cur=0 _maxw=0 _key _extra

    for _item in "$@"; do
        _rest="${_item#*|}"
        _values+=("${_item%%|*}")
        _labels+=("${_rest%%|*}")
        if [[ "$_rest" == *"|"* ]]; then
            _descs+=("${_rest#*|}")
        else
            _descs+=("")
        fi
    done
    _n=${#_values[@]}
    (( _n > 0 )) || fail "menu_select: no items given"

    for (( _i = 0; _i < _n; _i++ )); do
        if [[ "${_values[_i]}" == "$_default" ]]; then _cur=$_i; fi
        if (( ${#_labels[_i]} > _maxw )); then _maxw=${#_labels[_i]}; fi
    done

    # ---- plain numbered fallback -------------------------------------
    # NB: no terminal means we cannot move the cursor; loop on invalid
    # numbers instead of exiting, so a mistyped option can be corrected.
    if [[ "$UI_TTY" != "true" ]]; then
        while true; do
            printf '\n%s\n' "$_title"
            for (( _i = 0; _i < _n; _i++ )); do
                printf '  %d) %-*s  %s\n' $(( _i + 1 )) "$_maxw" "${_labels[_i]}" "${_descs[_i]}"
            done
            read -rp "Choice [$(( _cur + 1 ))]: " _key || fail "No input available"
            _key="${_key:-$(( _cur + 1 ))}"
            if [[ "$_key" =~ ^[0-9]{1,6}$ ]] && (( 10#$_key >= 1 && 10#$_key <= _n )); then
                printf -v "$_var" '%s' "${_values[10#$_key - 1]}"
                return 0
            fi
            warn "Invalid selection: '$_key'. Choose a number between 1 and $_n."
        done
    fi

    # ---- interactive -------------------------------------------------
    cursor_hide
    printf '  %s?%s %s%s%s  %s%s%s\n' \
        "$CYAN" "$RESET" "$BOLD" "$_title" "$RESET" "$DIM" "$G_HINT" "$RESET" >/dev/tty
    _menu_draw >/dev/tty

    while true; do
        IFS= read -rsn1 _key || { cursor_show; fail "No input available"; }
        if [[ "$_key" == $'\033' ]]; then
            _extra=""
            IFS= read -rsn2 -t 0.1 _extra || true
            _key+="$_extra"
        fi
        case "$_key" in
            $'\033[A'|$'\033OA'|k|K) _cur=$(( (_cur + _n - 1) % _n )) ;;
            $'\033[B'|$'\033OB'|j|J) _cur=$(( (_cur + 1) % _n )) ;;
            [1-9]) if (( _key <= _n )); then _cur=$(( _key - 1 )); fi ;;
            '') break ;;
        esac
        printf '\033[%dA' "$_n" >/dev/tty
        _menu_draw >/dev/tty
    done

    # Erase title + items; the caller prints the collapsed "✔ answer" line.
    printf '\033[%dA\033[J' $(( _n + 1 )) >/dev/tty
    cursor_show
    printf -v "$_var" '%s' "${_values[_cur]}"
}

# =========================================================
# DEPENDENCY / ENVIRONMENT CHECKS
# =========================================================

# Suggests an install command for the current distro.
install_hint() {
    local cmd
    local -a packages=()

    for cmd in "$@"; do
        case "$cmd" in
            curl) packages+=(curl) ;;
            jq)   packages+=(jq) ;;
            java)
                if command -v pacman >/dev/null 2>&1; then packages+=(jre-openjdk-headless)
                elif command -v apt-get >/dev/null 2>&1; then packages+=(default-jre-headless)
                elif command -v dnf >/dev/null 2>&1; then packages+=(java-latest-openjdk-headless)
                elif command -v zypper >/dev/null 2>&1; then packages+=(java-21-openjdk-headless)
                fi
                ;;
            tar) packages+=(tar) ;;
        esac
    done

    if   command -v pacman  >/dev/null 2>&1; then printf 'sudo pacman -S %s' "${packages[*]}"
    elif command -v apt-get >/dev/null 2>&1; then printf 'sudo apt install %s' "${packages[*]}"
    elif command -v dnf     >/dev/null 2>&1; then printf 'sudo dnf install %s' "${packages[*]}"
    elif command -v zypper  >/dev/null 2>&1; then printf 'sudo zypper install %s' "${packages[*]}"
    fi
}

check_dependencies() {
    local cmd hint jq_ver missing=""
    local check_tools=true
    local -a required=() missing_tools=()

    case "$ACTION" in
        uninstall)
            # Removing a directory does not require the network, jq, Java or tar.
            check_tools=false
            ;;
        backup)
            if [[ "$DRY_RUN" == "true" ]]; then
                check_tools=false
            else
                required+=(tar)
            fi
            ;;
        list-versions|list-builds)
            required+=(curl jq)
            ;;
        update)
            required+=(curl jq java)
            if [[ "$BACKUP_BEFORE_UPDATE" == "true" && "$DRY_RUN" != "true" ]]; then
                required+=(tar)
            fi
            ;;
        install)
            required+=(curl jq java)
            # tar is checked by backup_world only when an existing install
            # actually contains something to archive. --force on a new path
            # must not require it.
            ;;
        *)
            required+=(curl jq java)
            ;;
    esac

    # Keep every expansion of required/missing arrays inside a branch where
    # the array is known to be non-empty. Bash 4.1-4.3 with set -u treats an
    # empty array expansion as an unbound variable.
    if [[ "$check_tools" == "true" ]]; then
        for cmd in "${required[@]}"; do
            if ! command -v "$cmd" >/dev/null 2>&1; then missing+="$cmd "; fi
        done
        if [[ -n "$missing" ]]; then
            missing="${missing% }"
            read -r -a missing_tools <<< "$missing"
            hint=$(install_hint "${missing_tools[@]}")
            warn "Missing required tools: $missing"
            if [[ -n "$hint" ]]; then note "Try: $hint"; fi
            fail "Please install the missing tools and run the installer again"
        fi

        if [[ " ${required[*]} " == *" jq "* ]]; then
            jq_ver=$(jq --version 2>/dev/null | sed 's/^jq-//' || true)
            if [[ -n "$jq_ver" ]]; then
                local jq_major jq_minor
                IFS=. read -r jq_major jq_minor _ <<< "$jq_ver"
                # "1.6-123-gabcdef" / "1.7rc1": keep only the leading digits.
                jq_major="${jq_major%%[!0-9]*}"
                jq_minor="${jq_minor%%[!0-9]*}"
                if [[ -n "$jq_major" ]] \
                    && (( 10#$jq_major < 1 || (10#$jq_major == 1 && 10#${jq_minor:-0} < 6) )); then
                    fail "jq 1.6+ is required (found $jq_ver)"
                fi
            fi
        fi

        if [[ " ${required[*]} " == *" curl "* ]]; then
            # Detect old curl without --retry.
            if curl --help all 2>/dev/null | grep -q -- '--retry'; then
                CURL_RETRY_OPTS=(--retry 3 --retry-delay 2)
            else
                warn "Old curl detected; --retry disabled"
                CURL_RETRY_OPTS=()
            fi
        fi
    fi
}

check_not_root() {
    if (( EUID == 0 )); then
        # Only --allow-root (ALLOW_ROOT=true) lifts this check. --yes answers
        # confirmation prompts, it is deliberately not a privilege override.
        if [[ "$ALLOW_ROOT" == "true" ]]; then
            warn "Running as root by explicit request. Server files will be owned by root."
            return 0
        fi
        warn "Running as root. Server files will be owned by root."
        if [[ "$NON_INTERACTIVE" == "true" || "$ASSUME_YES" == "true" ]]; then
            fail "Refusing to run as root without confirmation; pass --allow-root to override (--yes does not imply it)"
        fi
        local proceed
        prompt_yes_no "Continue anyway?" n proceed "Run as root"
        [[ "$proceed" == "true" ]] || exit 1
    fi
}

check_disk_space() {
    local need_kb=$(( 2 * 1024 * 1024 ))  # 2 GB
    local avail_kb target="."
    if [[ -d "${SERVER_DIR:-}" ]]; then target="$SERVER_DIR"; fi
    # df may parse a relative path beginning with '-' as an option.
    [[ "$target" == -* ]] && target="./$target"
    avail_kb=$(df -Pk "$target" 2>/dev/null | awk 'NR==2 {print $4}' || true)

    if [[ "$avail_kb" =~ ^[0-9]+$ ]] && (( avail_kb < need_kb )); then
        warn "Less than 2 GB free on target filesystem ($(( avail_kb / 1024 )) MB)"
    fi
}

check_port_free() {
    local port="$1"
    command -v ss >/dev/null 2>&1 || return 0

    if ss -tln 2>/dev/null | awk -v p=":$port" '$4 ~ (p "$") { f = 1 } END { exit !f }'; then
        warn "Port $port appears to be in use"
    fi
}

system_ram_mb() {
    local kb=""
    if [[ -r /proc/meminfo ]]; then
        kb=$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo || true)
    fi
    if [[ "$kb" =~ ^[0-9]+$ ]]; then
        printf '%s\n' $(( kb / 1024 ))
    else
        printf '0\n'
    fi
}

# 8G -> 8192, 4096M -> 4096
ram_to_mb() {
    case "$1" in
        *G) printf '%s\n' $(( ${1%G} * 1024 )) ;;
        *M) printf '%s\n' "${1%M}" ;;
    esac
}

check_java_minimum() {
    local required="$1" purpose="$2"
    local actual
    actual=$(detect_java_major)

    if (( actual == 0 )); then
        warn "Could not detect Java version"
        return 0
    fi

    if (( actual < required )); then
        fail "$purpose requires Java $required+, but Java $actual is installed"
    fi

    ok "Java $actual detected ${DIM}($purpose needs $required+)${RESET}"
}

check_java_for_mc() {
    local mc_version="$1"
    local required
    required=$(required_java_for_mc "$mc_version")
    check_java_minimum "$required" "Minecraft $mc_version"
}

mc_java_compatible() {
    local mc_version="$1" required actual
    required=$(required_java_for_mc "$mc_version")
    actual=$(detect_java_major)
    (( actual == 0 || actual >= required ))
}

detect_java_major() {
    local v
    # Skip noise such as "Picked up JAVA_TOOL_OPTIONS: ..." printed before the version line.
    v=$(java -version 2>&1 | awk -F '"' '/version "/ {print $2; exit}' || true)
    [[ -n "$v" ]] || { echo 0; return; }

    if [[ "$v" == 1.* ]]; then
        echo "${v#1.}" | cut -d. -f1
    else
        echo "$v" | cut -d. -f1
    fi
}

required_java_for_mc() {
    case "$1" in
        # New year-based versions (26.1+) require Java 25.
        2[6-9]|2[6-9].*|[3-9][0-9]|[3-9][0-9].*) echo 25 ;;
        # Future 1.x minor releases stay on at least the Java 21 baseline.
        1.2[2-9]|1.2[2-9].*|1.[3-9][0-9]|1.[3-9][0-9].*) echo 21 ;;
        # Bare versions ("1.21", "1.20") are real releases too.
        1.21|1.21.*|1.20.5|1.20.6)               echo 21 ;;
        1.18|1.18.*|1.19|1.19.*|1.20|1.20.[0-4]) echo 17 ;;
        1.17|1.17.*)                             echo 16 ;;
        *)                                       echo 8  ;;
    esac
}

# =========================================================
# API HELPERS
# =========================================================

curl_error_text() {
    case "$1" in
        6)  printf 'could not resolve host (check your internet connection)' ;;
        7)  printf 'connection refused' ;;
        22) printf 'server returned an error (the version or build may not exist for this core)' ;;
        28) printf 'operation timed out' ;;
        35|60) printf 'TLS/SSL problem' ;;
        *)  printf 'curl exit code %s' "$1" ;;
    esac
}

# api URL [SPINNER_MESSAGE]
api() {
    local url="$1" msg="${2:-}" rc=0
    if [[ -n "$msg" ]]; then spinner_start "$msg"; fi
    curl -fsL --connect-timeout 15 --max-time 120 \
        ${CURL_RETRY_OPTS[@]+"${CURL_RETRY_OPTS[@]}"} \
        -H "User-Agent: $USER_AGENT" "$url" || rc=$?
    spinner_stop
    if (( rc != 0 )); then
        fail "Request failed: $(curl_error_text "$rc") — $url"
    fi
}

get_mc_manifest() {
    api "$MANIFEST_URL" "Fetching Minecraft version manifest"
}

mc_version_exists() {
    printf '%s' "$1" | jq -e --arg v "$2" \
        'any(.versions[]; .id == $v and .type == "release")' >/dev/null
}

# fmt_bytes N -> "38.1 MB"
fmt_bytes() {
    local b="$1"
    if   (( b >= 1073741824 )); then printf '%d.%d GB' $(( b / 1073741824 )) $(( b * 10 / 1073741824 % 10 ))
    elif (( b >= 1048576 ));    then printf '%d.%d MB' $(( b / 1048576 ))    $(( b * 10 / 1048576 % 10 ))
    elif (( b >= 1024 ));       then printf '%d KB'    $(( b / 1024 ))
    else                             printf '%d B'     "$b"
    fi
}

# Content-Length of the LAST response in a curl -D header dump (0 if unknown).
content_length() {
    [[ -s "$1" ]] || { echo 0; return; }
    awk '/^HTTP\//{l=0} tolower($1)=="content-length:"{gsub(/\r/,"",$2); l=$2} END{print l+0}' "$1"
}

file_size() {
    local s=0
    if [[ -f "$1" ]]; then
        s=$(wc -c < "$1")
        s=${s//[[:space:]]/}
    fi
    printf '%s' "${s:-0}"
}

# draw_progress DESC SIZE TOTAL ELAPSED_SECONDS  (one line, on /dev/tty)
draw_progress() {
    local desc="$1" size="$2" total="$3" elapsed="$4"
    local bar_w=24 filled pct speed="" line frame

    if (( elapsed > 0 && size > 0 )); then speed="  $(fmt_bytes $(( size / elapsed )))/s"; fi

    if (( total > 0 && size <= total )); then
        pct=$(( size * 100 / total ))
        filled=$(( size * bar_w / total ))
        line="$(rep "$G_BAR_FULL" "$filled")${DIM}$(rep "$G_BAR_EMPTY" $(( bar_w - filled )))${RESET}"
        line="${CYAN}${line}${RESET} $(printf '%3d%%' "$pct")  $(fmt_bytes "$size") / $(fmt_bytes "$total")${speed}"
    else
        frame=${SPIN_FRAMES[elapsed % ${#SPIN_FRAMES[@]}]}
        line="${CYAN}${frame}${RESET} $(fmt_bytes "$size")${speed}"
    fi
    printf '\r  %s%s%s %s  %s\033[K' "$CYAN" "$G_DOWN" "$RESET" "$desc" "$line" >/dev/tty
}

# Runs curl in the background and draws a progress bar by watching the file.
download_with_progress() {
    local url="$1" out="$2" desc="$3"
    local hdr rc=0 size=0 total=0 start=$SECONDS
    hdr=$(mktemp)
    TMP_FILES+=("$hdr")

    cursor_hide
    curl -fL -sS --connect-timeout 15 --max-time 1800 \
        ${CURL_RETRY_OPTS[@]+"${CURL_RETRY_OPTS[@]}"} \
        -D "$hdr" -o "$out" "$url" &
    DL_PID=$!

    while kill -0 "$DL_PID" 2>/dev/null; do
        size=$(file_size "$out")
        if (( total == 0 || size > total )); then total=$(content_length "$hdr"); fi
        draw_progress "$desc" "$size" "$total" $(( SECONDS - start ))
        sleep 0.1
    done
    wait "$DL_PID" || rc=$?
    DL_PID=""

    printf '\r\033[K' >/dev/tty
    cursor_show
    rm -f -- "$hdr"
    if (( rc == 0 )); then
        ok "Downloaded $desc ${DIM}($(fmt_bytes "$(file_size "$out")"))${RESET}"
    fi
    return "$rc"
}

# download URL DEST [DESCRIPTION]
# Atomic download: writes to DEST.tmp then renames.
download() {
    local url="$1"
    local dest="$2"
    local desc="${3:-file}"

    if [[ "$DRY_RUN" == "true" ]]; then
        info "[dry-run] Would download $desc: $url -> $dest"
        return 0
    fi

    # Registered up front so cleanup() also removes the partial file on
    # Ctrl+C / SIGTERM (it is harmless once the file has been renamed).
    TMP_FILES+=("$dest.tmp")

    if [[ "$UI_TTY" == "true" ]]; then
        if ! download_with_progress "$url" "$dest.tmp" "$desc"; then
            rm -f -- "$dest.tmp"
            fail "Download failed: $url"
        fi
    else
        info "Downloading $desc..."
        if ! curl -fL -sS --connect-timeout 15 --max-time 1800 \
            ${CURL_RETRY_OPTS[@]+"${CURL_RETRY_OPTS[@]}"} "$url" -o "$dest.tmp"; then
            rm -f -- "$dest.tmp"
            fail "Download failed: $url"
        fi
    fi
    [[ -s "$dest.tmp" ]] || { rm -f -- "$dest.tmp"; fail "Downloaded file is empty: $url"; }
    mv -- "$dest.tmp" "$dest"
}

# run_installer DESC CMD...  (spinner + captured output, shown only on failure)
run_installer() {
    local desc="$1" out rc=0
    shift

    if [[ "$UI_TTY" == "true" ]]; then spinner_start "$desc"; else info "$desc..."; fi
    out=$("$@" 2>&1) || rc=$?
    spinner_stop

    if (( rc != 0 )); then
        printf '%s\n' "$out" | sed 's/^/      /' >&2
        return "$rc"
    fi
}

# =========================================================
# JAVA / ENV QUERIES
# =========================================================

list_versions() {
    local manifest
    manifest=$(get_mc_manifest)
    printf '%s' "$manifest" \
        | jq -r '.versions[] | select(.type == "release") | "\(.id)\t\(.releaseTime)"'
}

list_builds() {
    [[ -n "$CORE" ]]       || fail "--core is required for --list-builds"
    [[ -n "$MC_VERSION" ]] || fail "--mc is required for --list-builds"

    case "$CORE" in
        paper|purpur|folia|vanilla|fabric|quilt) ;;
        *) fail "Unknown core: $CORE" ;;
    esac

    local manifest payload version_meta_url
    manifest=$(get_mc_manifest)
    if ! mc_version_exists "$manifest" "$MC_VERSION"; then
        fail "Minecraft release '$MC_VERSION' not found in manifest"
    fi
    load_core_supported "$CORE" "$manifest"
    core_supports "$MC_VERSION" \
        || fail "$CORE does not support Minecraft $MC_VERSION"

    case "$CORE" in
        paper|folia)
            payload=$(api "$PAPER_API/$CORE/versions/$MC_VERSION/builds" "Fetching $CORE builds")
            printf '%s' "$payload" | jq -e 'type == "array" and length > 0' >/dev/null \
                || fail "No $CORE builds available for Minecraft $MC_VERSION"
            printf '%s' "$payload" \
                | jq -r 'sort_by((.id | tostring | tonumber?) // 0) | reverse[] | "\(.id)\t\(.channel)"'
            ;;
        purpur)
            payload=$(api "$PURPUR_API/$MC_VERSION" "Fetching Purpur builds")
            printf '%s' "$payload" \
                | jq -e '.builds.all | type == "array" and length > 0' >/dev/null \
                || fail "No Purpur builds available for Minecraft $MC_VERSION"
            printf '%s' "$payload" \
                | jq -r '.builds.all | sort_by(tonumber) | reverse[]'
            ;;
        vanilla)
            version_meta_url=$(printf '%s' "$manifest" | jq -r --arg v "$MC_VERSION" \
                '.versions[] | select(.id == $v) | .url // empty')
            [[ -n "$version_meta_url" && "$version_meta_url" != "null" ]] \
                || fail "Could not find Mojang metadata for Minecraft $MC_VERSION"
            payload=$(api "$version_meta_url" "Checking Vanilla server availability")
            printf '%s' "$payload" | jq -e \
                '.downloads.server.url? | type == "string" and length > 0' >/dev/null \
                || fail "Mojang does not provide a Vanilla server jar for Minecraft $MC_VERSION"
            printf 'Only one build per version for vanilla.\n'
            ;;
        fabric)
            payload=$(api "$FABRIC_LOADER_API/$MC_VERSION" "Fetching Fabric loaders")
            printf '%s' "$payload" \
                | jq -e '[.[]?.loader.version? | select(type == "string" and length > 0)] | length > 0' >/dev/null \
                || fail "No Fabric loaders available for Minecraft $MC_VERSION"
            printf '%s' "$payload" \
                | jq -r 'sort_by(.loader.version | split("+")[0] | split("-") as $v | [($v[0] | split(".") | map(tonumber? // 0)), (if ($v | length) == 1 then 1 else 0 end), ($v[1:] | join("-"))]) | reverse[] | .loader.version'
            ;;
        quilt)
            payload=$(api "$QUILT_LOADER_API/$MC_VERSION" "Fetching Quilt loaders")
            printf '%s' "$payload" \
                | jq -e '[.[]?.loader.version? | select(type == "string" and length > 0)] | length > 0' >/dev/null \
                || fail "No Quilt loaders available for Minecraft $MC_VERSION"
            printf '%s' "$payload" \
                | jq -r 'sort_by(.loader.version | split("+")[0] | split("-") as $v | [($v[0] | split(".") | map(tonumber? // 0)), (if ($v | length) == 1 then 1 else 0 end), ($v[1:] | join("-"))]) | reverse[] | .loader.version'
            ;;
    esac
}

# =========================================================
# SELECTION: MC VERSION
# =========================================================

# load_core_supported CORE MANIFEST
# Fills CORE_SUPPORTED with a JSON array of the Minecraft versions CORE can
# install. It stays empty (= unknown) when the answer can't be used; callers
# then skip the compatibility check instead of blocking the install.
load_core_supported() {
    local core="$1" manifest="$2" json="" raw="" url="" filter=""

    case "$core" in
        # Paper/Folia may expose supported versions as object keys or nested
        # string values, depending on the API response shape.
        paper|folia) url="$PAPER_API/$core"; filter='[.versions? // empty | if type == "object" then (keys_unsorted[], (.[]? | .. | strings)) else .. | strings end] | unique' ;;
        purpur)      url="$PURPUR_API";      filter='[.versions[]? | strings]' ;;
        fabric)      url="$FABRIC_GAME_API"; filter='[.[]? | (.version? // empty)]' ;;
        quilt)       url="$QUILT_GAME_API";  filter='[.[]? | (.version? // empty)]' ;;
        vanilla)     raw="$manifest";        filter='[.versions[] | select(.type == "release") | .id]' ;;
    esac

    # This lookup is only a convenience: a failed request or an unexpected
    # answer must not stop the installer (the download phase reports real errors).
    # api() runs in a subshell here, so its fail() cannot exit the script.
    if [[ -n "$url" ]]; then
        raw=$(api "$url" "Fetching $core versions" 2>/dev/null) || raw=""
    fi
    if [[ -n "$raw" ]]; then
        json=$(printf '%s' "$raw" | jq -c "$filter" 2>/dev/null) || json=""
    fi

    # Must overlap with real Minecraft releases, otherwise the answer is junk.
    if [[ -z "$json" ]] || ! printf '%s' "$manifest" | jq -e --argjson s "$json" \
        'any(.versions[]; .type == "release" and (.id as $v | $s | any(.[]; . == $v)))' \
        >/dev/null 2>&1; then
        CORE_SUPPORTED=""
        warn "Could not determine which Minecraft versions $core supports; skipping the compatibility check"
        return 0
    fi
    CORE_SUPPORTED="$json"
}

# core_supports VERSION -> success if the selected core can run VERSION
# (or if support is unknown).
core_supports() {
    [[ -n "$CORE_SUPPORTED" ]] || return 0
    printf '%s' "$CORE_SUPPORTED" | jq -e --arg v "$1" 'any(.[]; . == $v)' >/dev/null
}

# core_releases MANIFEST -> release versions the core supports, newest first
core_releases() {
    if [[ -n "$CORE_SUPPORTED" ]]; then
        printf '%s' "$1" | jq -r --argjson s "$CORE_SUPPORTED" \
            '.versions[] | select(.type == "release") | .id | select(. as $v | $s | any(.[]; . == $v))'
    else
        printf '%s' "$1" | jq -r '.versions[] | select(.type == "release") | .id'
    fi
}

# Needs CORE: the core is chosen first, then only versions it supports are offered.
select_mc_version() {
    section "Minecraft version"

    [[ -n "$CORE" ]] || fail "Internal error: the server core must be chosen before the Minecraft version"

    local manifest latest choice v
    local -a popular=() items=() releases=()

    if [[ -n "$MC_VERSION" ]]; then
        # Validate if provided externally
        manifest=$(get_mc_manifest)
        if ! mc_version_exists "$manifest" "$MC_VERSION"; then
            fail "Minecraft release '$MC_VERSION' not found in manifest"
        fi
        load_core_supported "$CORE" "$manifest"
        core_supports "$MC_VERSION" \
            || fail "$CORE does not support Minecraft $MC_VERSION (see --list-versions or pick another core)"
        answered "Minecraft version" "$MC_VERSION"
        check_java_for_mc "$MC_VERSION"
        return
    fi

    # Shortlist of commonly used releases shown in the menu. It is only a list
    # of *candidates*: an entry is offered only if Mojang's manifest really has
    # it and the chosen core supports it (see the loop below), so a version that
    # does not exist (yet) or is unsupported is dropped silently. Edit freely.
    local candidates=(
        "1.21.11" "1.21.10" "1.21.8"
        "1.20.6" "1.20.4"
        "1.19.4" "1.18.2" "1.16.5"
    )

    if [[ "$NON_INTERACTIVE" == "true" ]]; then
        fail "--mc is required in non-interactive mode"
    fi

    manifest=$(get_mc_manifest)
    load_core_supported "$CORE" "$manifest"

    mapfile -t releases < <(core_releases "$manifest")
    (( ${#releases[@]} > 0 )) || fail "No Minecraft releases found for $CORE"
    latest="${releases[0]}"

    for v in "${candidates[@]}"; do
        if mc_version_exists "$manifest" "$v" && core_supports "$v"; then
            popular+=("$v")
        fi
    done

    items+=("latest|Latest release|$latest")
    if (( ${#popular[@]} > 0 )); then
        for v in "${popular[@]}"; do
            items+=("$v|$v|")
        done
    fi
    items+=("__manual__|Other...|type any version, e.g. 1.20.1")

    while true; do
        menu_select "Choose Minecraft version" "latest" choice "${items[@]}"

        case "$choice" in
            latest)
                MC_VERSION="$latest"
                ;;
            __manual__)
                while true; do
                    ask_text "Minecraft version" "" MC_VERSION quiet
                    if [[ -z "$MC_VERSION" ]] || ! mc_version_exists "$manifest" "$MC_VERSION"; then
                        warn "Minecraft release '$MC_VERSION' not found in manifest"
                    elif ! core_supports "$MC_VERSION"; then
                        warn "$CORE does not support Minecraft $MC_VERSION"
                    elif ! mc_java_compatible "$MC_VERSION"; then
                        warn "Minecraft $MC_VERSION requires Java $(required_java_for_mc "$MC_VERSION")+, but Java $(detect_java_major) is installed"
                    else
                        break
                    fi
                done
                ;;
            *)
                MC_VERSION="$choice"
                ;;
        esac

        if mc_java_compatible "$MC_VERSION"; then
            break
        fi
        warn "Minecraft $MC_VERSION requires Java $(required_java_for_mc "$MC_VERSION")+, but Java $(detect_java_major) is installed. Choose another version or update Java."
    done

    answered "Minecraft version" "$MC_VERSION"
    check_java_for_mc "$MC_VERSION"
}

# =========================================================
# SELECTION: CORE
# =========================================================

select_core() {
    section "Server"

    if [[ -n "$CORE" ]]; then
        case "$CORE" in
            paper|purpur|folia|vanilla|fabric|quilt) ;;
            *) fail "Invalid --core: $CORE" ;;
        esac
        answered "Server core" "$CORE"
        return
    fi

    if [[ "$NON_INTERACTIVE" == "true" ]]; then
        fail "--core is required in non-interactive mode"
    fi

    menu_select "Choose server core" "paper" CORE \
        "paper|Paper|fast Spigot fork, plugin support (recommended)" \
        "purpur|Purpur|Paper fork with many extra gameplay options" \
        "folia|Folia|multithreaded Paper fork, needs Folia-ready plugins" \
        "vanilla|Vanilla|official Mojang server, no plugins or mods" \
        "fabric|Fabric|lightweight mod loader" \
        "quilt|Quilt|Fabric-compatible mod loader"

    answered "Server core" "$CORE"
}

# =========================================================
# SELECTION: BUILD MODE
# =========================================================

select_build_mode() {
    if [[ -n "$MODE" ]]; then
        case "$MODE" in
            latest|stable|manual) ;;
            *) fail "Invalid --mode: $MODE" ;;
        esac
    else
        if [[ "$CORE" == "vanilla" ]]; then
            MODE="latest"
        elif [[ "$NON_INTERACTIVE" == "true" ]]; then
            MODE="$DEFAULT_MODE"
        else
            local -a items=("latest|Latest|newest available build")
            case "$CORE" in
                paper|folia) items+=("stable|Stable|newest build from the STABLE channel") ;;
            esac
            items+=("manual|Manual|pick a specific build / loader version")
            menu_select "Choose build" "latest" MODE "${items[@]}"
        fi
    fi

    case "$CORE" in
        vanilla)
            # Mojang publishes one server jar per version: there is no build
            # choice, so an explicit --mode must not leak into the summary.
            if [[ "$MODE" != "latest" ]]; then
                info "Build mode '$MODE' is not applicable to vanilla; using latest"
                MODE="latest"
            fi
            ;;
        purpur|fabric|quilt)
            if [[ "$MODE" == "stable" ]]; then
                MODE="latest"
                info "Stable mode is not applicable to $CORE; using latest"
            fi
            ;;
    esac

    if [[ "$CORE" != "vanilla" ]]; then answered "Build" "$MODE"; fi
}

# =========================================================
# SELECTION: RAM
# =========================================================

select_ram() {
    local total_mb
    total_mb=$(system_ram_mb)

    if [[ -z "$RAM" ]]; then
        if [[ "$NON_INTERACTIVE" == "true" ]]; then
            RAM="$DEFAULT_RAM"
        else
            local gb desc choice sys_txt=""
            local -a items=()
            for gb in 2 4 6 8 12 16 24 32; do
                if (( total_mb == 0 || gb * 1024 <= total_mb )); then
                    desc=""
                    case "$gb" in
                        2) desc="small server, a few players" ;;
                        4) desc="default" ;;
                        8) desc="many players / light modpacks" ;;
                    esac
                    items+=("${gb}G|${gb} GB|$desc")
                fi
            done
            if (( ${#items[@]} == 0 )); then items+=("1G|1 GB|very little system memory"); fi
            items+=("__custom__|Custom...|e.g. 6G or 3072M")

            if (( total_mb > 0 )); then sys_txt=" (system: $(fmt_bytes $(( total_mb * 1048576 ))))"; fi
            menu_select "Memory for the server${sys_txt}" "4G" choice "${items[@]}"

            if [[ "$choice" == "__custom__" ]]; then
                ask_text "Memory (e.g. 6, 6G, 3072M)" "4G" RAM quiet
            else
                RAM="$choice"
            fi
        fi
    fi

    while true; do
        RAM="${RAM^^}"
        if [[ "$RAM" =~ ^[1-9][0-9]*$ ]]; then
            RAM="${RAM}G"
        fi

        if [[ "$RAM" =~ ^[1-9][0-9]*[MG]$ ]]; then
            break
        fi

        if [[ "$NON_INTERACTIVE" == "true" ]]; then
            fail "Invalid RAM format. Example: 8, 8G or 8192M"
        fi
        warn "Invalid RAM format. Use a positive size such as 8, 8G or 8192M."
        ask_text "Memory (e.g. 6, 6G, 3072M)" "4G" RAM quiet
    done

    answered "Memory" "$RAM"

    if (( total_mb > 0 )) && (( $(ram_to_mb "$RAM") > total_mb )); then
        warn "$RAM is more than the installed system memory ($(( total_mb / 1024 )) GB)"
    fi
}

# =========================================================
# SELECTION: FOLDER
# =========================================================

select_folder() {
    local default_dir="server-$CORE-$MC_VERSION"

    if [[ -z "$SERVER_DIR" ]]; then
        if [[ "$NON_INTERACTIVE" == "true" ]]; then
            SERVER_DIR="$default_dir"
        else
            while true; do
                ask_text "Install folder" "$default_dir" SERVER_DIR quiet
                if [[ "$SERVER_DIR" =~ [[:space:]] ]]; then
                    warn "Folder name must not contain spaces"
                    continue
                fi
                break
            done
        fi
    fi
    answered "Install folder" "$SERVER_DIR"

    if [[ "$SERVER_DIR" =~ [[:space:]] ]]; then fail "Folder name must not contain spaces"; fi

    if [[ -e "$SERVER_DIR" ]]; then
        if [[ "$FORCE" != "true" ]]; then
            fail "Folder already exists: $SERVER_DIR (use --force to allow)"
        fi
        warn "Folder exists, --force enabled: $SERVER_DIR"
        # The actual backup happens in backup_existing_install(), after the
        # user has confirmed the installation (and never in --dry-run).
        SERVER_DIR_EXISTED="true"
    fi

    if [[ "$DRY_RUN" == "true" ]]; then
        info "[dry-run] Would create directory: $SERVER_DIR"
    else
        if [[ ! -e "$SERVER_DIR" ]]; then
            mkdir -p -- "$SERVER_DIR"
            SERVER_DIR_CREATED="true"
        else
            mkdir -p -- "$SERVER_DIR"
        fi
    fi

    check_disk_space
}

# With --force into an existing directory: keep copies of every file that
# this installer may overwrite, and (unless --no-backup) archive the worlds.
# Runs only after the user confirmed the install.
backup_existing_install() {
    [[ "$SERVER_DIR_EXISTED" == "true" ]] || return 0

    section "Backup"
    local ts f suffix=1
    local -a files=(
        server.properties eula.txt
        server.jar fabric-server-launch.jar quilt-server-launch.jar
        start.sh minecraft-server.service
    )
    ts="$(date +%Y%m%d-%H%M%S)-$$"
    while :; do
        local collision=false
        for f in "${files[@]}"; do
            if [[ -e "$SERVER_DIR/$f.bak.$ts" ]]; then collision=true; break; fi
        done
        [[ "$collision" == "true" ]] || break
        ts="$(date +%Y%m%d-%H%M%S)-$$-$suffix"
        suffix=$(( suffix + 1 ))
    done

    if [[ "$DRY_RUN" == "true" ]]; then
        info "[dry-run] Would back up existing server files with suffix .bak.$ts"
    else
        for f in "${files[@]}"; do
            if [[ -f "$SERVER_DIR/$f" ]]; then
                if ! cp -p -- "$SERVER_DIR/$f" "$SERVER_DIR/$f.bak.$ts"; then
                    rm -f -- "$SERVER_DIR/$f.bak.$ts"
                    fail "Could not back up $f; installation was not started"
                fi
            fi
        done
    fi

    if [[ "$BACKUP_BEFORE_UPDATE" == "true" ]]; then
        backup_world
    else
        note "World backup skipped (--no-backup)"
    fi
}

# =========================================================
# DOWNLOADERS
# =========================================================

download_paper_family() {
    local core="$1" version="$2" mode="$3"
    local builds build_id build download_url checksum

    builds=$(api "$PAPER_API/$core/versions/$version/builds" "Fetching $core builds")

    case "$mode" in
        stable)
            # The API has used different names for its "good" channel; accept
            # STABLE and RECOMMENDED, case-insensitively. Sort IDs explicitly.
            build_id=$(printf '%s' "$builds" | jq -r \
                'map(select((.channel // "") | ascii_upcase | . == "STABLE" or . == "RECOMMENDED"))
                 | sort_by((.id | tostring | tonumber?) // 0) | last.id // empty')
            if [[ -z "$build_id" ]]; then
                local _channels
                _channels=$(printf '%s' "$builds" | jq -r '[.[].channel // "?"] | unique | join(", ")')
                fail "No stable build of $core $version (channels offered: ${_channels:-none}); use --mode latest or --mode manual"
            fi
            ;;
        latest)
            build_id=$(printf '%s' "$builds" | jq -r 'sort_by((.id | tostring | tonumber?) // 0) | last.id // empty')
            ;;
        manual)
            if [[ "$NON_INTERACTIVE" == "true" ]]; then
                fail "Manual build mode requires interactive input"
            fi
            local -a _valid_builds
            mapfile -t _valid_builds < <(printf '%s' "$builds" | jq -r 'sort_by((.id | tostring | tonumber?) // 0) | reverse[] | .id | tostring')
            (( ${#_valid_builds[@]} > 0 )) || fail "No builds available for $core $version"
            printf '\n  %sAvailable builds%s %s(newest 20)%s\n' "$BOLD" "$RESET" "$DIM" "$RESET"
            printf '%s' "$builds" | jq -r 'sort_by((.id | tostring | tonumber?) // 0) | reverse[:20][] | "\(.id)  \(.channel)"' | sed 's/^/    /'
            printf '\n'
            ask_valid "Build ID" "" build_id "${_valid_builds[@]}"
            ;;
    esac

    [[ -n "$build_id" ]] || fail "No $mode build found for $core $version"

    build=$(api "$PAPER_API/$core/versions/$version/builds/$build_id" "Fetching build $build_id")
    download_url=$(printf '%s' "$build" | jq -r '.downloads["server:default"].url // empty')
    checksum=$(printf '%s' "$build" | jq -r '.downloads["server:default"].checksums.sha256 // empty')

    [[ -n "$download_url" ]] || fail "Download URL unavailable"

    download "$download_url" "$SERVER_DIR/server.jar" "$core build $build_id"

    if [[ "$DRY_RUN" != "true" && -n "$checksum" ]]; then
        if command -v sha256sum >/dev/null 2>&1; then
            if printf '%s  %s\n' "$checksum" "$SERVER_DIR/server.jar" | sha256sum -c - >/dev/null 2>&1; then
                ok "Checksum verified ${DIM}(sha256)${RESET}"
            else
                fail "Checksum verification failed"
            fi
        elif command -v shasum >/dev/null 2>&1; then
            if printf '%s  %s\n' "$checksum" "$SERVER_DIR/server.jar" | shasum -a 256 -c - >/dev/null 2>&1; then
                ok "Checksum verified ${DIM}(sha256)${RESET}"
            else
                fail "Checksum verification failed"
            fi
        else
            warn "SHA-256 checksum was provided, but no sha256sum/shasum utility is available; verification skipped"
        fi
    fi
}

download_purpur() {
    local version="$1" mode="$2"
    local builds build md5_expected md5_actual

    builds=$(api "$PURPUR_API/$version" "Fetching Purpur builds")

    if [[ "$mode" == "manual" ]]; then
        if [[ "$NON_INTERACTIVE" == "true" ]]; then
            fail "Manual build mode requires interactive input"
        fi
        local -a _valid_builds
        mapfile -t _valid_builds < <(printf '%s' "$builds" | jq -r '.builds.all[]? | tostring')
        (( ${#_valid_builds[@]} > 0 )) || fail "No Purpur builds available for $version"
        printf '\n  %sAvailable builds%s %s(newest 20)%s\n' "$BOLD" "$RESET" "$DIM" "$RESET"
        printf '%s' "$builds" | jq -r '.builds.all[-20:][]' | sed 's/^/    /'
        printf '\n'
        ask_valid "Build number" "" build "${_valid_builds[@]}"
    else
        # "// empty" turns JSON null into "", the extra test covers a literal "null".
        build=$(printf '%s' "$builds" | jq -r '.builds.latest // empty')
        [[ -n "$build" && "$build" != "null" ]] || fail "No Purpur builds available for $version"
    fi

    download \
        "$PURPUR_API/$version/$build/download" \
        "$SERVER_DIR/server.jar" \
        "Purpur $version build $build"

    md5_expected=$(printf '%s' "$builds" \
        | jq -r --arg b "$build" '.builds.md5[$b] // empty')
    if [[ "$DRY_RUN" != "true" && -n "$md5_expected" ]]; then
        if command -v md5sum >/dev/null 2>&1; then
            md5_actual=$(md5sum "$SERVER_DIR/server.jar" | awk '{print $1}')
        elif command -v md5 >/dev/null 2>&1; then
            md5_actual=$(md5 -q "$SERVER_DIR/server.jar")
        else
            warn "MD5 checksum was provided, but no md5sum/md5 utility is available; verification skipped"
            md5_actual=""
        fi
        if [[ -n "$md5_actual" ]]; then
            [[ "$md5_actual" == "$md5_expected" ]] || fail "Purpur md5 checksum mismatch"
            ok "Checksum verified ${DIM}(md5)${RESET}"
        fi
    fi
}

download_vanilla() {
    local version="$1"
    local manifest version_url server_url sha1_expected sha1_actual

    manifest=$(get_mc_manifest)
    version_url=$(printf '%s' "$manifest" \
        | jq -r --arg v "$version" '.versions[] | select(.id == $v) | .url')

    [[ -n "$version_url" && "$version_url" != "null" ]] \
        || fail "Minecraft version '$version' not found"

    local version_json
    version_json=$(api "$version_url" "Fetching version details")
    server_url=$(printf '%s' "$version_json" | jq -r '.downloads.server.url // empty')
    sha1_expected=$(printf '%s' "$version_json" | jq -r '.downloads.server.sha1 // empty')

    [[ -n "$server_url" ]] \
        || fail "No server jar available for $version (old versions may be client-only)"

    download "$server_url" "$SERVER_DIR/server.jar" "vanilla server jar"

    if [[ "$DRY_RUN" != "true" && -n "$sha1_expected" ]]; then
        if command -v sha1sum >/dev/null 2>&1; then
            sha1_actual=$(sha1sum "$SERVER_DIR/server.jar" | awk '{print $1}')
        elif command -v shasum >/dev/null 2>&1; then
            sha1_actual=$(shasum -a 1 "$SERVER_DIR/server.jar" | awk '{print $1}')
        elif command -v sha1 >/dev/null 2>&1; then
            sha1_actual=$(sha1 -q "$SERVER_DIR/server.jar")
        else
            warn "SHA-1 checksum was provided, but no sha1sum/shasum/sha1 utility is available; verification skipped"
            sha1_actual=""
        fi
        if [[ -n "$sha1_actual" ]]; then
            [[ "$sha1_actual" == "$sha1_expected" ]] || fail "Vanilla sha1 checksum mismatch"
            ok "Checksum verified ${DIM}(sha1)${RESET}"
        fi
    fi
}

download_fabric() {
    local version="$1" mode="$2"
    local loaders loader installer_url installer_file

    # The current universal Fabric installer is compatible with Java 8+;
    # check before making API requests, alongside the Minecraft requirement.
    check_java_minimum 8 "Fabric installer"

    loaders=$(api "$FABRIC_LOADER_API/$version" "Fetching Fabric loaders")
    loaders=$(printf '%s' "$loaders" | jq -c 'sort_by(.loader.version | split("+")[0] | split("-")[0] | split(".") | map(tonumber? // 0)) | reverse')
    [[ "$(printf '%s' "$loaders" | jq '[.[]?.loader.version? | select(type == "string" and length > 0)] | length')" -gt 0 ]] \
        || fail "Fabric is not available for $version or returned no usable loader versions"

    if [[ "$mode" == "manual" ]]; then
        if [[ "$NON_INTERACTIVE" == "true" ]]; then
            fail "Manual loader mode requires interactive input"
        fi
        printf '\n  %sFabric loaders%s %s(newest 20)%s\n' "$BOLD" "$RESET" "$DIM" "$RESET"
        printf '%s' "$loaders" | jq -r '.[:20][].loader.version' | sed 's/^/    /'
        printf '\n'
        local -a _valid_loaders
        mapfile -t _valid_loaders < <(printf '%s' "$loaders" | jq -r '.[].loader.version')
        ask_valid "Loader version" "" loader "${_valid_loaders[@]}"
    else
        loader=$(printf '%s' "$loaders" | jq -r '.[0].loader.version // empty')
    fi
    [[ -n "$loader" && "$loader" != "null" ]] || fail "Could not determine a Fabric loader version for $version"

    # Newest *stable* installer (it is always fetched fresh, so flags such as
    # -downloadMinecraft are available); fall back to the newest entry.
    installer_url=$(api "$FABRIC_INSTALLER_API" "Fetching Fabric installer info" \
        | jq -r 'sort_by(.version | split("+")[0] | split("-")[0] | split(".") | map(tonumber? // 0)) | reverse | (map(select(.stable == true)) + .) | .[0].url // empty')
    [[ -n "$installer_url" && "$installer_url" != "null" ]] \
        || fail "Could not determine the Fabric installer download URL"
    installer_file="$SERVER_DIR/fabric-installer.jar"
    TMP_FILES+=("$installer_file")   # removed by cleanup() if interrupted mid-install

    download "$installer_url" "$installer_file" "Fabric installer"

    if [[ "$DRY_RUN" == "true" ]]; then
        info "[dry-run] Would run Fabric installer for $version (loader $loader)"
        return 0
    fi

    if ! run_installer "Installing Fabric loader $loader" \
        java -jar "$installer_file" server \
            -mcversion "$version" \
            -loader "$loader" \
            -downloadMinecraft \
            -dir "$SERVER_DIR"; then
        rm -f -- "$installer_file"
        note "If the output above complains about an unknown option, the installer no longer accepts -downloadMinecraft."
        fail "Fabric installer failed"
    fi

    rm -f -- "$installer_file"
    [[ -s "$SERVER_DIR/server.jar" ]] \
        || fail "Fabric installer finished, but server.jar was not created"
    [[ -s "$SERVER_DIR/fabric-server-launch.jar" ]] \
        || fail "Fabric installer finished, but fabric-server-launch.jar was not created"
    ok "Fabric loader $loader installed"
}

download_quilt() {
    local version="$1" mode="$2"
    local loaders loader installer_file

    # The current universal Quilt installer requires Java 17+, independently
    # of the Java version required by the selected Minecraft release.
    check_java_minimum 17 "Quilt installer"

    loaders=$(api "$QUILT_LOADER_API/$version" "Fetching Quilt loaders")
    loaders=$(printf '%s' "$loaders" | jq -c 'sort_by(.loader.version | split("+")[0] | split("-")[0] | split(".") | map(tonumber? // 0)) | reverse')
    [[ "$(printf '%s' "$loaders" | jq '[.[]?.loader.version? | select(type == "string" and length > 0)] | length')" -gt 0 ]] \
        || fail "Quilt is not available for $version or returned no usable loader versions"

    if [[ "$mode" == "manual" ]]; then
        if [[ "$NON_INTERACTIVE" == "true" ]]; then
            fail "Manual loader mode requires interactive input"
        fi
        printf '\n  %sQuilt loaders%s %s(newest 20)%s\n' "$BOLD" "$RESET" "$DIM" "$RESET"
        printf '%s' "$loaders" | jq -r '.[:20][].loader.version' | sed 's/^/    /'
        printf '\n'
        local -a _valid_loaders
        mapfile -t _valid_loaders < <(printf '%s' "$loaders" | jq -r '.[].loader.version')
        ask_valid "Loader version" "" loader "${_valid_loaders[@]}"
    else
        loader=$(printf '%s' "$loaders" | jq -r '.[0].loader.version // empty')
    fi
    [[ -n "$loader" && "$loader" != "null" ]] || fail "Could not determine a Quilt loader version for $version"

    installer_file="$SERVER_DIR/quilt-installer.jar"
    TMP_FILES+=("$installer_file")   # removed by cleanup() if interrupted mid-install
    download "$QUILT_INSTALLER_URL" "$installer_file" "Quilt installer"

    if [[ "$DRY_RUN" == "true" ]]; then
        info "[dry-run] Would run Quilt installer for $version (loader $loader)"
        return 0
    fi

    if ! run_installer "Installing Quilt loader $loader" \
        java -jar "$installer_file" install server "$version" "$loader" \
            --download-server \
            "--install-dir=$SERVER_DIR"; then
        rm -f -- "$installer_file"
        fail "Quilt installer failed"
    fi

    rm -f -- "$installer_file"
    [[ -s "$SERVER_DIR/quilt-server-launch.jar" ]] \
        || fail "Quilt installer finished, but quilt-server-launch.jar was not created"
    ok "Quilt loader $loader installed"
}

# =========================================================
# FILES: START SCRIPT, SYSTEMD UNIT, PROPERTIES
# =========================================================

server_jar_for_core() {
    case "$1" in
        fabric) printf '%s\n' "fabric-server-launch.jar" ;;
        quilt)  printf '%s\n' "quilt-server-launch.jar" ;;
        paper|purpur|folia|vanilla) printf '%s\n' "server.jar" ;;
        *) fail "Unknown core: $1" ;;
    esac
}

generate_start_script() {
    local start_file="$SERVER_DIR/start.sh"
    local server_jar
    server_jar=$(server_jar_for_core "$CORE")

    if [[ "$DRY_RUN" == "true" ]]; then
        info "[dry-run] Would generate $start_file"
        return 0
    fi

    cat > "$start_file" <<EOF
#!/usr/bin/env bash
set -Eeuo pipefail
cd "\$(dirname "\$0")"
exec java -Xms$RAM -Xmx$RAM -jar "$server_jar" nogui
EOF
    chmod +x "$start_file"
    ok "Start script generated ${DIM}($start_file)${RESET}"
}

generate_systemd_unit() {
    local unit_file="$SERVER_DIR/minecraft-server.service"
    local abs_dir
    local server_jar
    server_jar=$(server_jar_for_core "$CORE")

    if [[ "$DRY_RUN" == "true" ]]; then
        info "[dry-run] Would generate $unit_file"
        return 0
    fi

    abs_dir=$(cd -- "$SERVER_DIR" && pwd)

    cat > "$unit_file" <<EOF
[Unit]
Description=Minecraft Server ($CORE $MC_VERSION)
After=network.target

[Service]
Type=simple
WorkingDirectory=$abs_dir
ExecStart=$(command -v java) -Xms$RAM -Xmx$RAM -jar $server_jar nogui
Restart=on-failure
RestartSec=10
# Uncomment and adjust if running as dedicated user:
# User=minecraft
# Group=minecraft

[Install]
WantedBy=multi-user.target
EOF

    ok "systemd unit generated ${DIM}($unit_file)${RESET}"
    note "Install with:"
    note "  sudo cp \"$abs_dir/minecraft-server.service\" /etc/systemd/system/"
    note "  sudo systemctl daemon-reload"
    note "  sudo systemctl enable --now minecraft-server"
}

generate_default_properties() {
    if [[ "$DRY_RUN" == "true" ]]; then
        info "[dry-run] Would generate default server.properties"
        return 0
    fi

    cat > "$SERVER_DIR/server.properties" <<'EOF'
motd=Minecraft Server
server-port=25565
gamemode=survival
difficulty=normal
max-players=20
view-distance=10
simulation-distance=10
online-mode=true
pvp=true
allow-nether=true
white-list=false
allow-flight=false
enable-command-block=false
spawn-protection=16
EOF
    ok "Default configuration generated"
}

configure_basic() {
    local MOTD GAMEMODE MAX_PLAYERS SERVER_PORT PVP ONLINE_MODE

    ask_text "Server MOTD" "Minecraft Server" MOTD

    menu_select "Gamemode" "survival" GAMEMODE \
        "survival|Survival|gather resources, fight mobs" \
        "creative|Creative|unlimited blocks, flying" \
        "adventure|Adventure|can't break blocks without the right tool" \
        "spectator|Spectator|fly through blocks, watch only"
    answered "Gamemode" "$GAMEMODE"

    ask_number "Maximum players" 20    1 1000  MAX_PLAYERS
    ask_number "Server port"     25565 1 65535 SERVER_PORT
    check_port_free "$SERVER_PORT"

    local v
    prompt_yes_no "Enable PvP"  y v "Enable PvP" default; PVP="$v"
    prompt_yes_no "Online mode" y v "Online mode" default; ONLINE_MODE="$v"

    if [[ "$DRY_RUN" == "true" ]]; then
        info "[dry-run] Would write basic server.properties"
        return 0
    fi

    cat > "$SERVER_DIR/server.properties" <<EOF
motd=$MOTD
gamemode=$GAMEMODE
max-players=$MAX_PLAYERS
server-port=$SERVER_PORT
pvp=$PVP
online-mode=$ONLINE_MODE
difficulty=normal
view-distance=10
simulation-distance=10
allow-nether=true
white-list=false
allow-flight=false
enable-command-block=false
spawn-protection=16
EOF
    ok "Basic configuration saved"
}

configure_server() {
    local MOTD GAMEMODE DIFFICULTY MAX_PLAYERS VIEW_DISTANCE SIMULATION_DISTANCE
    local SERVER_PORT PVP ONLINE_MODE ALLOW_NETHER WHITELIST ALLOW_FLIGHT
    local COMMAND_BLOCKS SPAWN_PROTECTION

    ask_text "Server MOTD" "Minecraft Server" MOTD

    menu_select "Gamemode" "survival" GAMEMODE \
        "survival|Survival|gather resources, fight mobs" \
        "creative|Creative|unlimited blocks, flying" \
        "adventure|Adventure|can't break blocks without the right tool" \
        "spectator|Spectator|fly through blocks, watch only"
    answered "Gamemode" "$GAMEMODE"

    menu_select "Difficulty" "normal" DIFFICULTY \
        "peaceful|Peaceful|no hostile mobs" \
        "easy|Easy|" \
        "normal|Normal|" \
        "hard|Hard|"
    answered "Difficulty" "$DIFFICULTY"

    ask_number "Maximum players"               20    1 1000    MAX_PLAYERS
    ask_number "View distance"                 10    2   32    VIEW_DISTANCE       chunks
    ask_number "Simulation distance"           10    2   32    SIMULATION_DISTANCE chunks
    ask_number "Server port"                   25565 1 65535   SERVER_PORT
    check_port_free "$SERVER_PORT"

    local v
    prompt_yes_no "Enable PvP"            y v "Enable PvP" default; PVP="$v"
    prompt_yes_no "Online mode"           y v "Online mode" default; ONLINE_MODE="$v"
    prompt_yes_no "Allow Nether"          y v "Allow Nether" default; ALLOW_NETHER="$v"
    prompt_yes_no "Enable whitelist"      n v "Enable whitelist" default; WHITELIST="$v"
    prompt_yes_no "Allow flight"          n v "Allow flight" default; ALLOW_FLIGHT="$v"
    prompt_yes_no "Enable command blocks" n v "Enable command blocks" default; COMMAND_BLOCKS="$v"

    ask_number "Spawn protection radius" 16 0 100000 SPAWN_PROTECTION

    if [[ "$DRY_RUN" == "true" ]]; then
        info "[dry-run] Would write full server.properties"
        return 0
    fi

    cat > "$SERVER_DIR/server.properties" <<EOF
motd=$MOTD
server-port=$SERVER_PORT
gamemode=$GAMEMODE
difficulty=$DIFFICULTY
max-players=$MAX_PLAYERS
view-distance=$VIEW_DISTANCE
simulation-distance=$SIMULATION_DISTANCE
online-mode=$ONLINE_MODE
pvp=$PVP
allow-nether=$ALLOW_NETHER
white-list=$WHITELIST
allow-flight=$ALLOW_FLIGHT
enable-command-block=$COMMAND_BLOCKS
spawn-protection=$SPAWN_PROTECTION
EOF
    ok "server.properties generated"
}

select_config_mode() {
    if [[ "$NON_INTERACTIVE" == "true" ]]; then
        generate_default_properties
        return
    fi

    local choice
    menu_select "How do you want to configure server.properties?" "default" choice \
        "full|Full|walk through every setting" \
        "basic|Basic|MOTD, gamemode, players, port, PvP, online mode" \
        "default|Default|sensible defaults, edit the file later"

    case "$choice" in
        full)    configure_server ;;
        basic)   configure_basic  ;;
        default) generate_default_properties
                 note "You can edit server.properties at any time." ;;
    esac
}

# =========================================================
# EULA
# =========================================================

accept_eula() {
    local proceed

    if [[ "$NON_INTERACTIVE" == "true" || "$ASSUME_YES" == "true" ]]; then
        # --yes must not silently accept a legal agreement. Require a separate
        # explicit opt-in in both automated and assume-yes runs.
        if [[ "${MC_EULA_ACCEPT:-false}" == "true" ]]; then
            EULA_ACCEPTED=true
        else
            EULA_ACCEPTED=false
            if [[ "$ASSUME_YES" == "true" && "$NON_INTERACTIVE" != "true" ]]; then
                warn "--yes does not accept the Minecraft EULA; set MC_EULA_ACCEPT=true to accept it explicitly"
            fi
        fi
    else
        info "By accepting you agree to the Minecraft EULA:"
        note "https://aka.ms/MinecraftEULA"
        prompt_yes_no "Do you accept the EULA?" n proceed "Minecraft EULA"
        EULA_ACCEPTED="$proceed"
    fi

    if [[ "$DRY_RUN" == "true" ]]; then
        info "[dry-run] Would write eula.txt (eula=$EULA_ACCEPTED)"
        return 0
    fi

    if [[ "$EULA_ACCEPTED" == "true" ]]; then
        printf 'eula=true\n' > "$SERVER_DIR/eula.txt"
        ok "Minecraft EULA accepted"
    else
        printf 'eula=false\n' > "$SERVER_DIR/eula.txt"
        warn "EULA not accepted. The server will not start until you edit eula.txt"
    fi
}

# =========================================================
# BACKUP
# =========================================================

backup_world() {
    [[ -d "$SERVER_DIR" ]] || fail "Directory not found: $SERVER_DIR"

    if [[ "$DRY_RUN" == "true" ]]; then
        info "[dry-run] Would create world backup in $SERVER_DIR/backups"
        return 0
    fi

    local backup_dir="$SERVER_DIR/backups"
    local ts archive suffix=1 level_name="world" tar_dir="$SERVER_DIR"

    if [[ -f "$SERVER_DIR/server.properties" ]]; then
        level_name=$(awk '
            /^[[:space:]]*[#!]/ { next }
            {
                line = $0
                sub(/^[[:space:]]*/, "", line)
                if (line ~ /^level-name[[:space:]]*=/) {
                    sub(/^level-name[[:space:]]*=[[:space:]]*/, "", line)
                    sub(/\r$/, "", line)
                    sub(/[[:space:]]*$/, "", line)
                    value = line
                }
            }
            END { if (value != "") print value }
        ' "$SERVER_DIR/server.properties")
        level_name="${level_name:-world}"
    fi

    # A configured world may be nested or start with '-', but it must remain
    # relative to SERVER_DIR so the archive cannot include files outside it.
    while [[ "$level_name" == ./* ]]; do level_name="${level_name#./}"; done
    case "$level_name" in
        /*|..|../*|*/../*|*/..|.|*/./*|*/.)
            fail "Unsafe level-name in server.properties: $level_name"
            ;;
    esac
    [[ -n "$level_name" ]] || level_name="world"

    # tar interprets a directory operand beginning with '-' as an option.
    [[ "$tar_dir" == -* ]] && tar_dir="./$tar_dir"

    local world_main="$level_name" world_nether="${level_name}_nether" world_end="${level_name}_the_end"
    [[ "$world_main" == -* ]] && world_main="./$world_main"
    [[ "$world_nether" == -* ]] && world_nether="./$world_nether"
    [[ "$world_end" == -* ]] && world_end="./$world_end"

    local -a items=()
    if [[ -d "$SERVER_DIR/$level_name" ]]; then items+=("$world_main"); fi
    if [[ -d "$SERVER_DIR/${level_name}_nether" ]]; then items+=("$world_nether"); fi
    if [[ -d "$SERVER_DIR/${level_name}_the_end" ]]; then items+=("$world_end"); fi
    if [[ -f "$SERVER_DIR/server.properties" ]]; then items+=("server.properties"); fi

    if (( ${#items[@]} == 0 )); then
        warn "Nothing to back up in $SERVER_DIR"
        return 0
    fi

    if ! command -v tar >/dev/null 2>&1; then
        local hint
        hint=$(install_hint tar)
        warn "Missing required tool: tar"
        if [[ -n "$hint" ]]; then note "Try: $hint"; fi
        fail "Please install tar and run the backup again"
    fi

    mkdir -p -- "$backup_dir"
    ts="$(date +%Y%m%d-%H%M%S)-$$"
    archive="$backup_dir/backup-$ts.tar.gz"
    while [[ -e "$archive" ]]; do
        archive="$backup_dir/backup-$ts-$suffix.tar.gz"
        suffix=$(( suffix + 1 ))
    done

    local rc=0
    if [[ "$UI_TTY" == "true" ]]; then spinner_start "Creating backup"; else info "Creating backup: $archive"; fi
    tar -czf "$archive" -C "$tar_dir" "${items[@]}" || rc=$?
    spinner_stop
    if (( rc != 0 )); then
        rm -f -- "$archive"
        fail "Backup failed (tar exit code $rc)"
    fi
    ok "Backup created ${DIM}($archive)${RESET}"
}

# =========================================================
# UPDATE MODE
# =========================================================

check_update_target() {
    [[ -n "$SERVER_DIR" ]] || fail "--dir is required for --update"
    [[ -d "$SERVER_DIR" ]] || fail "Directory not found: $SERVER_DIR"

    if [[ -n "$CORE" ]]; then
        local server_jar
        server_jar=$(server_jar_for_core "$CORE")
        [[ -f "$SERVER_DIR/$server_jar" ]] \
            || fail "No $server_jar found in $SERVER_DIR; nothing to update"
    elif [[ ! -f "$SERVER_DIR/server.jar" \
        && ! -f "$SERVER_DIR/fabric-server-launch.jar" \
        && ! -f "$SERVER_DIR/quilt-server-launch.jar" ]]; then
        fail "No server.jar, fabric-server-launch.jar or quilt-server-launch.jar found in $SERVER_DIR; nothing to update"
    fi
}

update_server() {
    [[ -n "$SERVER_DIR" ]] || fail "--dir is required for --update"
    [[ -d "$SERVER_DIR" ]] || fail "Directory not found: $SERVER_DIR"
    [[ -n "$CORE" ]] || fail "--core is required for --update"
    [[ -n "$MC_VERSION" ]] || fail "--mc is required for --update"

    local server_jar
    server_jar=$(server_jar_for_core "$CORE")
    [[ -f "$SERVER_DIR/$server_jar" ]] \
        || fail "No $server_jar found in $SERVER_DIR; nothing to update"

    if [[ "$BACKUP_BEFORE_UPDATE" == "true" ]]; then
        section "Backup"
        backup_world
    fi

    section "Update"
    info "Updating $server_jar in $SERVER_DIR"
    local keep_dir=""
    if [[ "$DRY_RUN" == "true" ]]; then
        info "[dry-run] Would save the current jar(s) to $SERVER_DIR/backups/update-<timestamp>/"
    else
        # Every update gets its own timestamped folder, so an earlier backup is
        # never overwritten. cleanup() restores from it if this run fails or is
        # interrupted before the update has finished.
        local f ts suffix=1
        ts="$(date +%Y%m%d-%H%M%S)-$$"
        keep_dir="$SERVER_DIR/backups/update-$ts"
        while [[ -e "$keep_dir" ]]; do
            keep_dir="$SERVER_DIR/backups/update-$ts-$suffix"
            suffix=$(( suffix + 1 ))
        done
        mkdir -p -- "$keep_dir"
        UPDATE_FILES=("$server_jar")
        if [[ ( "$CORE" == "fabric" || "$CORE" == "quilt" ) && -f "$SERVER_DIR/server.jar" ]]; then
            UPDATE_FILES+=("server.jar")
        fi
        for f in "${UPDATE_FILES[@]}"; do
            if ! cp -p -- "$SERVER_DIR/$f" "$keep_dir/$f"; then
                rm -f -- "$keep_dir/$f"
                rm -rf -- "$keep_dir"
                fail "Could not save $f for rollback; update was not started"
            fi
        done
        # Publish the rollback directory only after every required jar was copied.
        UPDATE_BACKUP_DIR="$keep_dir"
    fi

    case "$CORE" in
        paper|folia) download_paper_family "$CORE" "$MC_VERSION" "$MODE" ;;
        purpur)      download_purpur       "$MC_VERSION" "$MODE"         ;;
        vanilla)     download_vanilla      "$MC_VERSION"                 ;;
        fabric)      download_fabric       "$MC_VERSION" "$MODE"         ;;
        quilt)       download_quilt        "$MC_VERSION" "$MODE"         ;;
        *) fail "Unknown core: $CORE (pass --core)" ;;
    esac

    # Done: from here on a failure must not roll the new files back.
    UPDATE_BACKUP_DIR=""

    printf '\n'
    ok "Update complete"
    if [[ -n "$keep_dir" ]]; then
        note "Previous jar(s) saved in $keep_dir"
        note "To roll back, copy them back into $SERVER_DIR"
    fi
}

# =========================================================
# UNINSTALL MODE
# =========================================================

uninstall_server() {
    [[ -n "$SERVER_DIR" ]] || fail "--dir is required for --uninstall"
    [[ -d "$SERVER_DIR" ]] || fail "Directory not found: $SERVER_DIR"

    local proceed size
    # BSD/macOS du does not accept GNU-style --; prefix a relative leading-dash path.
    local du_target="$SERVER_DIR"
    [[ "$du_target" == -* ]] && du_target="./$du_target"
    size=$(du -sh "$du_target" 2>/dev/null | cut -f1 || true)
    warn "This will permanently delete ${SERVER_DIR}${size:+ ($size)}"
    prompt_yes_no "Delete $SERVER_DIR and all its contents?" n proceed "Delete"
    [[ "$proceed" == "true" ]] || { info "Aborted"; exit 0; }

    if [[ "$DRY_RUN" == "true" ]]; then
        info "[dry-run] Would remove $SERVER_DIR"
        return 0
    fi

    rm -rf -- "$SERVER_DIR"
    ok "Removed $SERVER_DIR"
    note "If you installed a systemd unit, remove it manually:"
    note "  sudo systemctl disable --now minecraft-server"
    note "  sudo rm /etc/systemd/system/minecraft-server.service"
}

# =========================================================
# MAIN INSTALL FLOW
# =========================================================

install_server() {
    backup_existing_install

    section "Download"
    case "$CORE" in
        paper|folia) download_paper_family "$CORE" "$MC_VERSION" "$MODE" ;;
        purpur)      download_purpur       "$MC_VERSION" "$MODE"         ;;
        vanilla)     download_vanilla      "$MC_VERSION"                 ;;
        fabric)      download_fabric       "$MC_VERSION" "$MODE"         ;;
        quilt)       download_quilt        "$MC_VERSION" "$MODE"         ;;
        *) fail "Unknown core: $CORE" ;;
    esac

    section "Minecraft EULA"
    accept_eula

    section "Server configuration"
    select_config_mode

    section "Finishing up"
    generate_start_script

    # The server files are now installed and configured. Mark the installation
    # complete before the optional unit generation so a unit-write failure does
    # not cause cleanup() to remove an otherwise usable server.
    INSTALL_COMPLETE="true"

    # The unit is generated only when asked for: explicitly with --systemd
    # (any mode) or by answering the prompt. --yes / --non-interactive never
    # create it implicitly; they just point at the flag.
    if [[ "$GENERATE_SYSTEMD" == "true" ]]; then
        generate_systemd_unit
    elif [[ "$NON_INTERACTIVE" == "true" || "$ASSUME_YES" == "true" ]]; then
        note "No systemd unit generated (pass --systemd to create one)"
    else
        local want_unit
        prompt_yes_no "Generate a systemd unit?" n want_unit "systemd unit"
        if [[ "$want_unit" == "true" ]]; then
            generate_systemd_unit
        fi
    fi

    printf '\n'
    if [[ "$DRY_RUN" == "true" ]]; then
        box_kv "$YELLOW" "$G_INFO Dry run finished (nothing written)" \
            "Directory" "$SERVER_DIR" \
            "Server"    "$CORE $MC_VERSION"
    else
        box_kv "$GREEN" "$G_OK Installation complete" \
            "Directory" "$SERVER_DIR" \
            "Server"    "$CORE $MC_VERSION" \
            "Memory"    "$RAM" \
            "Start"     "cd \"$SERVER_DIR\" && ./start.sh"
    fi
    printf '\n'

    if [[ "$EULA_ACCEPTED" != "true" ]]; then
        warn "EULA not accepted. Edit $SERVER_DIR/eula.txt before starting."
    fi
}

# =========================================================
# ARGUMENT PARSING
# =========================================================

ACTION="install"

require_option_value() {
    local option="$1"
    local value="${2:-}"
    [[ -n "$value" ]] || fail "$option requires a value"
}

parse_args() {
    while (( $# > 0 )); do
        case "$1" in
            -h|--help)         usage; exit 0 ;;
            -V|--version)      printf '%s\n' "$SCRIPT_VERSION"; exit 0 ;;

            --core|--mc|--mode|--ram|--dir|--config|--log)
                local option="$1"
                require_option_value "$option" "${2:-}"
                case "$option" in
                    --core)   CORE="$2" ;;
                    --mc)     MC_VERSION="$2" ;;
                    --mode)   MODE="$2" ;;
                    --ram)    RAM="$2" ;;
                    --dir)    SERVER_DIR="$2" ;;
                    # --config files were already loaded by main() (via
                    # find_config_args); here the value is only validated and
                    # consumed, so a file is never handled twice.
                    --config) ;;
                    --log)    LOG_FILE="$2" ;;
                esac
                shift 2
                ;;

            -y|--yes)          ASSUME_YES=true; shift ;;
            --systemd)         GENERATE_SYSTEMD=true; shift ;;
            --allow-root)      ALLOW_ROOT=true; shift ;;
            --non-interactive) NON_INTERACTIVE=true; shift ;;
            --dry-run)         DRY_RUN=true; shift ;;
            --force)           FORCE=true; shift ;;
            --no-backup)       BACKUP_BEFORE_UPDATE=false; shift ;;

            --update)          ACTION="update"; shift ;;
            --backup)          ACTION="backup"; shift ;;
            --uninstall)       ACTION="uninstall"; shift ;;
            --list-versions)   ACTION="list-versions"; shift ;;
            --list-builds)     ACTION="list-builds"; shift ;;

            *) fail "Unknown argument: $1 (try --help)" ;;
        esac
    done
}

# Prints every --config FILE of the command line, one per line, in order.
# This is only a pre-scan: a missing value is reported later by parse_args, so
# it must not abort here (e.g. "--help --config"). Values of the other options
# are skipped so that "--dir --config" is not mistaken for a config option.
find_config_args() {
    while (( $# > 0 )); do
        case "$1" in
            --config)
                if (( $# >= 2 )); then
                    printf '%s\n' "$2"
                    shift 2
                else
                    shift
                fi
                ;;
            --core|--mc|--mode|--ram|--dir|--log)
                shift
                if (( $# > 0 )); then shift; fi
                ;;
            *) shift ;;
        esac
    done
}

# -h/--help and -V/--version are answered before the config file is loaded and
# before any other work, so they keep working with a broken command line.
# Values of options that take one are skipped, so they are never mistaken for flags.
handle_info_flags() {
    while (( $# > 0 )); do
        case "$1" in
            -h|--help)    usage; exit 0 ;;
            -V|--version) printf '%s\n' "$SCRIPT_VERSION"; exit 0 ;;
            --core|--mc|--mode|--ram|--dir|--config|--log)
                shift
                if (( $# > 0 )); then shift; fi
                ;;
            *) shift ;;
        esac
    done
}

setup_logging() {
    [[ -n "$LOG_FILE" ]] || return 0
    # Check it up front: once tee/sed run inside process substitutions a failed
    # "sed >> $LOG_FILE" would be silent and only the console would get output.
    if ! { : >> "$LOG_FILE"; } 2>/dev/null; then
        fail "Cannot write to log file: $LOG_FILE (does the directory exist? do you have permission?)"
    fi
    # Console keeps colors; the log file gets the same text without ANSI codes.
    # Menus, spinner and progress bar go to /dev/tty and never reach the log.
    # Plain sed is portable to BSD/macOS; sed -u is GNU-specific.
    exec > >(tee >(sed $'s/\033\\[[0-9;?]*[A-Za-z]//g' >> "$LOG_FILE")) 2>&1
    info "Logging to $LOG_FILE" >&2
}

# =========================================================
# MAIN
# =========================================================

main() {
    init_ui
    handle_info_flags "$@"

    # Config files: $CONFIG_FILE from the environment first, then every
    # --config in command-line order (later files override earlier ones).
    # The command line itself is applied afterwards by parse_args.
    local -a config_files=() cli_configs=()
    local cfg
    if [[ -n "$CONFIG_FILE" ]]; then config_files+=("$CONFIG_FILE"); fi
    mapfile -t cli_configs < <(find_config_args "$@")
    if (( ${#cli_configs[@]} > 0 )); then config_files+=("${cli_configs[@]}"); fi
    if (( ${#config_files[@]} > 0 )); then
        for cfg in "${config_files[@]}"; do load_config_file "$cfg"; done
    fi

    parse_args "$@"
    init_ui
    setup_logging

    case "$ACTION" in
        list-versions|list-builds) ;;   # keep output script-friendly
        *) banner ;;
    esac

    # Do this before dependency checks and the root confirmation: an empty
    # directory is not an update target and should not lead to menus or API work.
    if [[ "$ACTION" == "update" ]]; then check_update_target; fi

    check_dependencies

    # Listing is read-only: no root prompt, no menus, nothing but data on stdout.
    case "$ACTION" in
        list-versions|list-builds) ;;
        *) check_not_root ;;
    esac

    case "$ACTION" in
        list-versions)
            list_versions
            exit 0
            ;;
        list-builds)
            # --core and --mc are mandatory here (checked by list_builds, errors
            # go to stderr); no interactive selection, no section/answered output.
            list_builds
            exit 0
            ;;
        backup)
            [[ -n "$SERVER_DIR" ]] || fail "--dir is required for --backup"
            [[ -d "$SERVER_DIR" ]] || fail "Directory not found: $SERVER_DIR"
            section "Backup"
            backup_world
            exit 0
            ;;
        uninstall)
            section "Uninstall"
            uninstall_server
            exit 0
            ;;
        update)
            select_core
            # If --core was chosen interactively, validate its jar before any
            # Minecraft version selection or further network requests.
            check_update_target
            select_mc_version
            select_build_mode
            update_server
            exit 0
            ;;
        install)
            ;;
        *)
            fail "Unknown action: $ACTION"
            ;;
    esac

    # Core first: the version list is then limited to what that core supports.
    select_core
    select_mc_version
    select_build_mode

    section "Resources"
    select_ram
    select_folder

    local -a summary=(
        "Minecraft" "$MC_VERSION"
        "Core"      "$CORE"
        "Build"     "$MODE"
        "Memory"    "$RAM"
        "Folder"    "$SERVER_DIR"
    )
    if [[ "$DRY_RUN" == "true" ]]; then summary+=("Dry run" "yes, nothing will be written"); fi

    printf '\n'
    box_kv "$CYAN" "Installation summary" "${summary[@]}"

    local confirm=true
    if [[ "$ASSUME_YES" != "true" && "$NON_INTERACTIVE" != "true" ]]; then
        printf '\n'
        prompt_yes_no "Install?" n confirm "Install"
    fi
    if [[ "$confirm" != "true" ]]; then
        info "Aborted"
        # Don't leave an empty folder behind if we created it just now.
        if [[ "$SERVER_DIR_CREATED" == "true" && -d "$SERVER_DIR" ]]; then
            rmdir -- "$SERVER_DIR" 2>/dev/null || true
        fi
        exit 0
    fi

    install_server
}

# Guard so script can be sourced (for tests) without auto-running
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi
