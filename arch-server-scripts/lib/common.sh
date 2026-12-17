#!/usr/bin/env bash
# =============================================================================
# lib/common.sh — shared helpers for TheDisciple9149's Server Builder 1.0.0.
#
# Sourced by server-build.sh, serverupdate.sh, serverstatus and every module
# in modules/. Sourcing this file only sets variables and defines functions;
# it executes nothing and changes nothing on the machine.
#
# ENVIRONMENT / PATHS
#   DRY_RUN          1 = rehearse: destructive commands and file writes are
#                    printed, never performed. Default 0.
#   TD_STATE_DIR     override for STATE_DIR   (default /etc/thedisciple-server/state)
#   TD_CONFIG_DIR    override for CONFIG_DIR  (default /etc/thedisciple-server)
#   TD_INSTALL_LIB_DIR override for INSTALL_LIB_DIR
#                    (default /usr/local/lib/thedisciple-server)
#   TD_SKIP_NETWORK_CHECK=1  check_network() always succeeds (for tests).
#
# STATE
#   Module markers:  $STATE_DIR/<module>.installed   (contains the date)
#   Settings:        $CONFIG_DIR/server.conf         (key=value lines)
#
# HELPERS
#   log / warn / die            messages (warn/die go to stderr)
#   run <cmd...>                run a destructive command, or print it in
#                               dry-run mode as "[DRY-RUN] <cmd...>"
#   write_file <path> [mode]    write stdin to a file (parent dirs created);
#                               dry-run prints a header plus the content
#   append_file <path>          same, but appends
#   prompt_yes_no <q> <Y|N>     returns 0 for yes, 1 for no; prints nothing
#                               to stdout; reads /dev/tty if available, else
#                               stdin; EOF/empty answer = the default
#   read_input <prompt> [def]   echoes the typed line (or the default)
#   read_secret <prompt>        echoes a silently-typed line (password)
#   mark_installed <module>     write the module's .installed marker
#   is_installed <module>       true if the marker exists
#   state_set <key> <value>     save a setting in server.conf
#   state_get <key> [default]   echo a setting (or the default); always
#                               returns 0 so it is safe under `set -e`
#   detect_lan_subnet           echo e.g. 192.168.1.0/24 (empty if unknown)
#   detect_lan_ip               echo e.g. 192.168.1.50   (empty if unknown)
#   require_root                die unless root (skipped in dry-run)
#   check_network               nonzero + clear message if offline
#   backup_now                  run /usr/local/bin/backup-server.sh if it
#                               exists, else warn; dry-run just prints
#
# GLOBALS other modules may use (set by server-build.sh / config_module):
#   ADMIN_USER, LAN_SUBNET, LAN_IP, SCRIPT_DIR, REPO_DIR
# =============================================================================

# --- Paths and mode ---------------------------------------------------------
DRY_RUN="${DRY_RUN:-0}"
STATE_DIR="${TD_STATE_DIR:-/etc/thedisciple-server/state}"
CONFIG_DIR="${TD_CONFIG_DIR:-/etc/thedisciple-server}"
INSTALL_LIB_DIR="${TD_INSTALL_LIB_DIR:-/usr/local/lib/thedisciple-server}"
export DRY_RUN STATE_DIR CONFIG_DIR INSTALL_LIB_DIR

# Globals: keep whatever the caller already set, default to empty so that
# `set -u` in entry scripts never trips over them.
ADMIN_USER="${ADMIN_USER:-}"
LAN_SUBNET="${LAN_SUBNET:-}"
LAN_IP="${LAN_IP:-}"
SCRIPT_DIR="${SCRIPT_DIR:-}"
REPO_DIR="${REPO_DIR:-}"

# --- Messages ---------------------------------------------------------------
log()  { printf '%s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# --- run: destructive commands go through here ------------------------------
# NOTE: run never reads stdin. Do NOT pipe into it (e.g. a password piped to
# chpasswd): in dry-run mode nothing reads the pipe. Commands that take piped
# input get an explicit dry-run branch at the call site instead.
run() {
    if [[ "$DRY_RUN" == "1" ]]; then
        printf '[DRY-RUN]'
        printf ' %q' "$@"
        printf '\n'
    else
        "$@"
    fi
}

# --- write_file / append_file ----------------------------------------------
# Usage: write_file /path/to/file [mode] <<'EOF' ... EOF
#    or: { generate the content; } | write_file /path/to/file 0644
write_file() {
    local dest="$1" mode="${2:-0644}" dir tmp
    if [[ "$DRY_RUN" == "1" ]]; then
        printf '[DRY-RUN] would write %s (mode %s):\n' "$dest" "$mode"
        cat
        return 0
    fi
    dir="$(dirname "$dest")"
    mkdir -p "$dir"
    tmp="$(mktemp "$dir/.write_file.XXXXXX")"
    cat > "$tmp"
    chmod "$mode" "$tmp"
    mv "$tmp" "$dest"
}

append_file() {
    local dest="$1" dir
    if [[ "$DRY_RUN" == "1" ]]; then
        printf '[DRY-RUN] would append to %s:\n' "$dest"
        cat
        return 0
    fi
    dir="$(dirname "$dest")"
    mkdir -p "$dir"
    cat >> "$dest"
}

# --- Prompting --------------------------------------------------------------
# True if /dev/tty can actually be opened (it exists but fails to open when
# there is no controlling terminal, e.g. in a test harness).
_td_tty_available() {
    ( : < /dev/tty ) 2>/dev/null
}

# _td_read_line <varname> [silent] — read one line from /dev/tty if
# available, else stdin. Returns nonzero on EOF with no input.
_td_read_line() {
    local _var="$1" _silent="${2:-0}" _line=""
    if _td_tty_available; then
        if [[ "$_silent" == "1" ]]; then
            IFS= read -rs _line < /dev/tty || true
            printf '\n' >&2
        else
            IFS= read -r _line < /dev/tty || true
        fi
    else
        if [[ "$_silent" == "1" ]]; then
            IFS= read -rs _line || true
            printf '\n' >&2
        else
            IFS= read -r _line || true
        fi
    fi
    printf -v "$_var" '%s' "$_line"
    [[ -n "$_line" ]]
}

# prompt_yes_no <question> <default Y|N>
# Echoes nothing to stdout (the prompt goes to stderr). Returns 0 = yes,
# 1 = no. Empty answer or EOF takes the default. Keeps asking on garbage.
prompt_yes_no() {
    local question="$1" default="${2:-N}" answer hint
    case "${default^^}" in
        Y) default="Y"; hint="[Y/n]" ;;
        *) default="N"; hint="[y/N]" ;;
    esac
    # Add the [Y/n] hint unless the question already carries one.
    if [[ "$question" != *"[Y/n]"* && "$question" != *"[y/N]"* \
       && "$question" != *"(Y/n)"* && "$question" != *"(y/N)"* ]]; then
        question="$question $hint"
    fi
    while true; do
        printf '%s ' "$question" >&2
        if ! _td_read_line answer; then
            answer=""   # EOF or empty line -> default below
        fi
        case "${answer,,}" in
            "")        [[ "$default" == "Y" ]] && return 0 || return 1 ;;
            y|yes)     return 0 ;;
            n|no)      return 1 ;;
            *)         printf 'Please answer yes or no.\n' >&2 ;;
        esac
    done
}

# read_input <prompt> [default] — echoes the answer (or default on EOF/empty).
read_input() {
    local prompt="$1" default="${2:-}" answer=""
    if [[ -n "$default" ]]; then
        printf '%s [%s]: ' "$prompt" "$default" >&2
    else
        printf '%s: ' "$prompt" >&2
    fi
    _td_read_line answer || true
    printf '%s\n' "${answer:-$default}"
}

# read_secret <prompt> — like read_input but silent (for passwords).
# Echoes the secret on stdout; never prints it anywhere else.
read_secret() {
    local prompt="$1" answer=""
    printf '%s: ' "$prompt" >&2
    _td_read_line answer 1 || true
    printf '%s\n' "$answer"
}

# --- Installed markers ------------------------------------------------------
_td_check_name() {
    [[ "$1" =~ ^[A-Za-z0-9_.-]+$ ]] || die "invalid name: '$1'"
}

mark_installed() {
    local module="$1"
    _td_check_name "$module"
    if [[ "$DRY_RUN" == "1" ]]; then
        printf '[DRY-RUN] would mark %s installed (%s/%s.installed)\n' \
            "$module" "$STATE_DIR" "$module"
        return 0
    fi
    mkdir -p "$STATE_DIR"
    date '+%Y-%m-%d %H:%M:%S %Z' > "$STATE_DIR/$module.installed"
}

is_installed() {
    local module="$1"
    _td_check_name "$module"
    [[ -f "$STATE_DIR/$module.installed" ]]
}

# --- server.conf settings ---------------------------------------------------
state_set() {
    local key="$1" value="$2" file="$CONFIG_DIR/server.conf" tmp
    _td_check_name "$key"
    if [[ "$value" == *$'\n'* ]]; then
        die "state_set: value for '$key' must be a single line"
    fi
    if [[ "$DRY_RUN" == "1" ]]; then
        printf '[DRY-RUN] would set %s=%s in %s\n' "$key" "$value" "$file"
        return 0
    fi
    mkdir -p "$CONFIG_DIR"
    [[ -f "$file" ]] || : > "$file"
    tmp="$(mktemp "$CONFIG_DIR/.server.conf.XXXXXX")"
    awk -v k="$key" -v v="$value" '
        BEGIN { done = 0 }
        {
            split($0, parts, "=")
            if (parts[1] == k) {
                if (!done) { print k "=" v; done = 1 }
            } else {
                print
            }
        }
        END { if (!done) print k "=" v }
    ' "$file" > "$tmp"
    chmod 0644 "$tmp"
    mv "$tmp" "$file"
}

state_get() {
    local key="$1" default="${2:-}" file="$CONFIG_DIR/server.conf" value=""
    if [[ -f "$file" ]]; then
        value="$(awk -v k="$key" '
            {
                split($0, parts, "=")
                if (parts[1] == k) {
                    sub(/^[^=]*=/, "")
                    print
                    exit
                }
            }
        ' "$file")"
    fi
    printf '%s\n' "${value:-$default}"
    return 0
}

# --- Network detection ------------------------------------------------------
# Both echo an empty string (and return 0) when detection fails, so callers
# under `set -e` can decide on their own fallback instead of dying inside a
# command substitution.

_td_default_iface() {
    command -v ip >/dev/null 2>&1 || return 0
    ip route show default 2>/dev/null | awk '{print $5; exit}'
}

detect_lan_ip() {
    local iface ip_addr=""
    iface="$(_td_default_iface)"
    if [[ -n "$iface" ]]; then
        ip_addr="$(ip -o -f inet addr show dev "$iface" scope global 2>/dev/null \
            | awk '{split($4, a, "/"); print a[1]; exit}')"
    fi
    if [[ -z "$ip_addr" ]] && command -v hostname >/dev/null 2>&1; then
        ip_addr="$(hostname -I 2>/dev/null | awk '{print $1}')"
    fi
    printf '%s\n' "$ip_addr"
    return 0
}

detect_lan_subnet() {
    local iface subnet="" ip_addr
    iface="$(_td_default_iface)"
    if command -v ip >/dev/null 2>&1; then
        if [[ -n "$iface" ]]; then
            subnet="$(ip -o -f inet route show scope link dev "$iface" 2>/dev/null \
                | awk '$1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\// {print $1; exit}')"
        fi
        if [[ -z "$subnet" ]]; then
            subnet="$(ip -o -f inet route show scope link 2>/dev/null \
                | awk '$1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\// {print $1; exit}')"
        fi
    fi
    if [[ -z "$subnet" ]]; then
        # Last resort: assume a /24 around our own address.
        ip_addr="$(detect_lan_ip)"
        if [[ "$ip_addr" =~ ^([0-9]+\.[0-9]+\.[0-9]+)\.[0-9]+$ ]]; then
            subnet="${BASH_REMATCH[1]}.0/24"
        fi
    fi
    printf '%s\n' "$subnet"
    return 0
}

# --- Guards and checks ------------------------------------------------------
require_root() {
    if [[ "$DRY_RUN" == "1" ]]; then
        return 0
    fi
    if [[ $EUID -ne 0 ]]; then
        die "this must run as root. Re-run with: sudo $0 $*"
    fi
}

check_network() {
    if [[ "${TD_SKIP_NETWORK_CHECK:-0}" == "1" ]]; then
        return 0
    fi
    if ! command -v ip >/dev/null 2>&1; then
        warn "cannot check the network: the 'ip' command is missing (iproute2)."
        return 1
    fi
    if [[ -z "$(_td_default_iface)" ]]; then
        warn "no network connection: there is no default route."
        warn "Plug in an ethernet cable or join a Wi-Fi network, then re-run."
        return 1
    fi
    # Reachability: ping first, then HTTPS (some networks block ping).
    if ping -c1 -W2 1.1.1.1 >/dev/null 2>&1; then
        return 0
    fi
    if ping -c1 -W2 8.8.8.8 >/dev/null 2>&1; then
        return 0
    fi
    if command -v curl >/dev/null 2>&1 \
        && curl -fsI --max-time 5 https://archlinux.org >/dev/null 2>&1; then
        return 0
    fi
    warn "the network interface is up but the internet is unreachable."
    warn "Check the cable/router, then re-run. (Pacman needs internet.)"
    return 1
}

# backup_now — take a backup before a destructive step, if backups are set up.
# Never fails the caller: a missing backup script is a warning, not an error.
backup_now() {
    if [[ "$DRY_RUN" == "1" ]]; then
        printf '[DRY-RUN] /usr/local/bin/backup-server.sh\n'
        return 0
    fi
    if [[ -x /usr/local/bin/backup-server.sh ]]; then
        /usr/local/bin/backup-server.sh
    else
        warn "no backup script at /usr/local/bin/backup-server.sh — skipping backup."
    fi
    return 0
}
