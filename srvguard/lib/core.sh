# shellcheck shell=bash
# ---------------------------------------------------------------------------
# srvguard - core: environment hardening, config, logging, validation, locks.
# ---------------------------------------------------------------------------

SG_VERSION="1.0.0"

# --- Defaults (overridable from /etc/srvguard/srvguard.conf) ---------------
SG_WARN_PCT=80            # usage % that turns yellow
SG_CRIT_PCT=90            # usage % that turns red
SG_MAX_RESULTS=200        # max lines returned by searches/scans
SG_LOW_PRIORITY=1         # run heavy scans with nice/ionice
SG_REPORT_KEEP=30         # number of reports to keep
SG_BACKUP_KEEP=7          # number of /etc backups to keep
SG_SSH_ROWS=20            # rows shown in ssh log tables
SG_UPDATE_CACHE_MIN=60    # minutes to cache pending-update counts
SG_CONFIG_FILE="${SG_CONFIG:-/etc/srvguard/srvguard.conf}"
SG_INTEGRITY_PATHS="/etc/passwd /etc/shadow /etc/group /etc/gshadow /etc/sudoers /etc/sudoers.d /etc/ssh /etc/pam.d /etc/crontab /etc/cron.d /etc/cron.daily /etc/systemd/system /etc/ld.so.preload /root/.ssh /usr/bin /usr/sbin /usr/local/bin /usr/local/sbin"

sg_is_root() { [[ ${EUID:-$(id -u)} -eq 0 ]]; }
has_cmd()    { command -v "$1" >/dev/null 2>&1; }
has_systemd(){ [[ -d /run/systemd/system ]] && has_cmd systemctl; }

# --- Hardened runtime ------------------------------------------------------
sg_harden_env() {
    # Fixed PATH so a hostile $PATH cannot hijack commands run as root.
    export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    # Variables that can inject code into the programs we run.
    unset LD_PRELOAD LD_LIBRARY_PATH LD_AUDIT GCONV_PATH PYTHONPATH PYTHONHOME PYTHONSTARTUP \
          PERL5LIB PERL5OPT PERLLIB RUBYOPT RUBYLIB NODE_OPTIONS LOCALDOMAIN HOSTALIASES RES_OPTIONS \
          LESSOPEN LESSCLOSE LESSKEY EDITOR VISUAL PROMPT_COMMAND
    # Pagers must never offer a shell escape (matters when sudo is restricted).
    export PAGER=cat SYSTEMD_PAGER=cat GIT_PAGER=cat LESSSECURE=1 SYSTEMD_LESS=FRXMK
    # Predictable, locale-independent parsing and regex ranges ([a-z] etc).
    SG_LOCALE_ORIG="${LC_ALL:-${LC_CTYPE:-${LANG:-}}}"
    if [[ -d /usr/lib/locale/C.utf8 || -d /usr/lib/locale/C.UTF-8 ]]; then export LC_ALL=C.UTF-8; else export LC_ALL=C; fi
    export LC_NUMERIC=C
    if sg_is_root; then
        export TMPDIR=/tmp
        # Test hooks are honoured only for non-root users or in explicit dev mode.
        if [[ "${SG_DEV:-0}" != "1" ]]; then unset SG_LOG_DIR_OVERRIDE SG_STATE_DIR_OVERRIDE SG_AUTH_LOG; fi
    fi
    umask 022   # our own files are created with explicit private modes
    unset IFS CDPATH ENV BASH_ENV GLOBIGNORE
    IFS=$' \t\n'
    # Never run apt / dpkg interactively from inside the tool.
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l APT_LISTCHANGES_FRONTEND=none
}

# --- Directories -----------------------------------------------------------
sg_init_dirs() {
    if sg_is_root; then
        SG_LOG_DIR="${SG_LOG_DIR_OVERRIDE:-/var/log/srvguard}"
        SG_STATE_DIR="${SG_STATE_DIR_OVERRIDE:-/var/lib/srvguard}"
    else
        # $HOME can be unset (minimal shells, services): fall back to passwd.
        local home="${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}"
        [[ -n "$home" && -d "$home" && -w "$home" ]] || home="${TMPDIR:-/tmp}/srvguard-$(id -u)"
        local base="${XDG_STATE_HOME:-$home/.local/state}/srvguard"
        SG_LOG_DIR="${SG_LOG_DIR_OVERRIDE:-$base/log}"
        SG_STATE_DIR="${SG_STATE_DIR_OVERRIDE:-$base}"
    fi
    SG_REPORT_DIR="$SG_STATE_DIR/reports"
    SG_BACKUP_DIR="$SG_STATE_DIR/backups"
    SG_LOG_FILE="$SG_LOG_DIR/actions.log"
    SG_LOCK_FILE="$SG_STATE_DIR/srvguard.lock"
    local d
    for d in "$SG_STATE_DIR" "$SG_LOG_DIR" "$SG_REPORT_DIR" "$SG_BACKUP_DIR"; do
        if [[ ! -d "$d" ]]; then mkdir -p -m 700 -- "$d" 2>/dev/null || true; fi
    done
}

# --- Safe config loader ----------------------------------------------------
# The config is *parsed*, never sourced, so it cannot execute code.
# Only whitelisted keys with validated values are accepted.
sg_load_config() {
    local file="$SG_CONFIG_FILE" line key val owner perm
    [[ -f "$file" && -r "$file" ]] || return 0
    owner=$(stat -c %u -- "$file" 2>/dev/null) || return 0
    perm=$(stat -c %a -- "$file" 2>/dev/null) || return 0
    local dperm downer; dperm=$(stat -c %a -- "$(dirname -- "$file")"); downer=$(stat -c %u -- "$(dirname -- "$file")")
    if [[ "$owner" != "0" && "$owner" != "${EUID}" ]] || (( 8#$perm & 8#022 )) || [[ -L "$file" ]] ||
       { [[ "$downer" != "0" && "$downer" != "${EUID}" ]] || (( 8#$dperm & 8#022 )); }; then
        ui_warn "Ignoring insecure config $file (file and its directory must be owned by root and not group/world-writable)"
        return 0
    fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || continue
        key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
        val="${val#\"}"; val="${val%\"}"; val="${val#\'}"; val="${val%\'}"
        case "$key" in
            WARN_PCT|CRIT_PCT|MAX_RESULTS|REPORT_KEEP|BACKUP_KEEP|SSH_ROWS|UPDATE_CACHE_MIN)
                valid_int "$val" && printf -v "SG_$key" '%s' "$val" ;;
            LOW_PRIORITY)
                [[ "$val" =~ ^[01]$ ]] && SG_LOW_PRIORITY="$val" ;;
            INTEGRITY_PATHS)
                [[ "$val" =~ ^[A-Za-z0-9_./\ -]+$ ]] && SG_INTEGRITY_PATHS="$val" ;;
            COLOR)
                [[ "$val" =~ ^(auto|always|never)$ ]] && SG_COLOR="$val" ;;
            ASCII)
                [[ "$val" =~ ^[01]$ ]] && SG_ASCII="$val" ;;
            *) : ;;
        esac
    done < "$file"
}

# --- Self integrity: refuse to run as root from insecure files -------------
sg_self_check() {
    sg_is_root || return 0
    # Code that a non-root user can modify must never run as root: they could
    # edit it (even while it runs, bash reads scripts incrementally).
    local f bad=0 perm owner fix="run install.sh"
    (( ${SG_BUNDLED:-0} )) && fix="run: sudo bash $SG_SELF install"
    while IFS= read -r -d '' f; do
        owner=$(stat -c %u -- "$f"); perm=$(stat -c %a -- "$f")
        if (( 8#$perm & 8#002 )); then
            ui_err "SECURITY: $f is world-writable. Refusing to run as root (fix: chmod go-w $f)."
            bad=2
        elif [[ "$owner" != "0" ]] || (( 8#$perm & 8#020 )); then
            if [[ "${SG_DEV:-0}" == "1" || "${SG_INSTALLING:-0}" == "1" ]]; then :
            else ui_err "SECURITY: $f is not root-owned or is group-writable. Refusing to run as root ($fix)."; bad=2; fi
        fi
    done < <(if (( ${SG_BUNDLED:-0} )); then printf '%s\0' "$SG_SELF" "$(dirname -- "$SG_SELF")"
             else find "$SG_HOME" -maxdepth 2 \( -type f -o -type d \) -print0 2>/dev/null; fi)
    if (( bad == 2 )); then
        [[ -x /usr/local/bin/srvguard && "$SG_SELF" != /usr/local/bin/srvguard ]] &&
            ui_err "srvguard is already installed: just run  sudo srvguard"
        exit 1
    fi
    return 0
}

# --- Logging ---------------------------------------------------------------
sg_actor() { printf '%s' "${SUDO_USER:-${USER:-$(id -un)}}"; }

sg_log() {
    local level="$1"; shift
    local msg="$*"
    msg="${msg//$'\n'/ }"
    printf '%s [%s] user=%s %s\n' "$(date '+%F %T')" "$level" "$(sg_actor)" "$msg" \
        >> "$SG_LOG_FILE" 2>/dev/null || true
}

# Audit-trail for state-changing actions: local log + syslog (auth facility).
sg_audit() {
    sg_log ACTION "$*"
    has_cmd logger && logger -t srvguard -p authpriv.notice -- "user=$(sg_actor) $*" 2>/dev/null || true
}

# --- Privilege helpers -----------------------------------------------------
sg_need_root() {
    if ! sg_is_root; then
        ui_fail "This action needs root privileges. Re-run with: sudo srvguard"
        return 1
    fi
}

sg_need_cmd() {
    local c
    for c in "$@"; do
        if ! has_cmd "$c"; then ui_fail "Required command '$c' is not installed."; return 1; fi
    done
}

# Run heavy commands with low CPU and IO priority (protects small servers).
sg_low() {
    if [[ "$SG_LOW_PRIORITY" == "1" ]]; then
        if has_cmd ionice; then nice -n 15 ionice -c3 "$@"; else nice -n 15 "$@"; fi
    else
        "$@"
    fi
}

# Exclusive lock for state-changing operations (apt, configs ...).
sg_lock() {
    exec {SG_LOCK_FD}>>"$SG_LOCK_FILE" || return 1
    if ! flock -n "$SG_LOCK_FD"; then
        ui_fail "Another srvguard operation is running (lock: $SG_LOCK_FILE)."
        return 1
    fi
}
sg_unlock() { [[ -n "${SG_LOCK_FD:-}" ]] && { flock -u "$SG_LOCK_FD"; exec {SG_LOCK_FD}>&-; SG_LOCK_FD=''; }; return 0; }

# Backup a file before modifying it. Prints the backup path.
sg_backup_file() {
    local f="$1" dest
    [[ -e "$f" ]] || return 0
    dest="$SG_BACKUP_DIR/$(basename -- "$f").$(date +%Y%m%d-%H%M%S).bak"
    cp -a -- "$f" "$dest" && printf '%s' "$dest"
}

# Atomically write stdin to a root-owned file with the given mode.
sg_write_file() {
    local f="$1" mode="${2:-644}" tmp
    tmp=$(mktemp "$(dirname -- "$f")/.srvguard.XXXXXX") || return 1
    cat > "$tmp" || { rm -f -- "$tmp"; return 1; }
    chmod "$mode" -- "$tmp" && chown root:root -- "$tmp" 2>/dev/null
    mv -f -- "$tmp" "$f"
}

# --- Validation ------------------------------------------------------------
valid_int()  { [[ "$1" =~ ^[0-9]{1,9}$ ]]; }
valid_port() { valid_int "$1" && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
valid_ipv4() {
    local ip="$1" o
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    for o in "${BASH_REMATCH[@]:1}"; do (( 10#$o <= 255 )) || return 1; done
}
valid_ipv6() { [[ "$1" == *:* && "$1" =~ ^[0-9A-Fa-f:.]{2,45}$ && "$1" != *:::* ]]; }
valid_ip()   { valid_ipv4 "$1" || valid_ipv6 "$1"; }
valid_cidr() {
    local ip="${1%/*}" m="${1#*/}"
    [[ "$1" == */* ]] || { valid_ip "$1"; return; }
    valid_int "$m" || return 1
    if valid_ipv4 "$ip"; then (( 10#$m <= 32 )); else valid_ipv6 "$ip" && (( 10#$m <= 128 )); fi
}
valid_unit()     { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9@._:-]{0,127}$ ]]; }
valid_username() { [[ "$1" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; }
valid_hostname() { [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,252})$ && "$1" != *..* ]] || valid_ip "$1"; }
valid_pattern()  { [[ -n "$1" && ${#1} -le 256 && "$1" != *$'\n'* ]]; }
# Split user input into words WITHOUT pathname expansion ("*" stays "*").
# usage: sg_words arrayname "$input"
sg_words() { IFS=$' \t' read -r -a "$1" <<<"$2"; }

valid_jail()     { [[ "$1" =~ ^[A-Za-z0-9_.-]{1,64}$ ]]; }

# Validate a directory path supplied by the user; prints canonical path.
valid_dir() {
    local p="$1" real
    [[ -n "$p" && "$p" != *$'\n'* ]] || return 1
    real=$(readlink -f -- "$p" 2>/dev/null) || return 1
    [[ -d "$real" ]] || return 1
    case "$real" in /proc|/proc/*|/sys|/sys/*|/dev|/dev/*) return 1 ;; esac
    printf '%s' "$real"
}

# --- Untrusted text ------------------------------------------------------------
# Log lines, file names, process arguments and file contents can contain
# terminal control sequences (title/clipboard changes, fake output...).
# Replace every control character except TAB and LF before display.
sg_clean() {
    if has_cmd stdbuf; then LC_ALL=C stdbuf -oL tr '\000-\010\013-\037\177' '?'
    else LC_ALL=C tr '\000-\010\013-\037\177' '?'; fi
}
sg_cleanstr() { printf '%s' "$1" | LC_ALL=C tr '\000-\010\012-\037\177' '?'; }

# --- Formatting ------------------------------------------------------------
human_bytes() {
    if has_cmd numfmt; then numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1"
    else echo "$1"; fi
}

# The IP of the SSH client running this session (used for anti-lockout).
# sudo strips SSH_CONNECTION, so also look at the login session's ancestors.
sg_my_ip() {
    local c="${SSH_CLIENT:-${SSH_CONNECTION:-}}" pid=$$ i
    if [[ -z "$c" ]] && sg_is_root; then
        for (( i = 0; i < 12 && pid > 1; i++ )); do
            c=$(tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null | sed -n 's/^SSH_CONNECTION=//p')
            [[ -n "$c" ]] && break
            pid=$(awk '{print $4}' "/proc/$pid/stat" 2>/dev/null) || break
        done
    fi
    [[ -z "$c" ]] && c=$(who -m 2>/dev/null | sed -n 's/.*(\(.*\)).*/\1/p')
    c="${c%% *}"
    valid_ip "$c" && printf '%s' "$c"
}

# SSH ports sshd is listening on (effective config).
sg_ssh_ports() {
    local ports=''
    if sg_is_root && has_cmd sshd; then
        ports=$(sshd -T 2>/dev/null | awk '$1=="port"{print $2}' | sort -un | tr '\n' ' ')
    fi
    if [[ -z "$ports" && -n "${SSH_CONNECTION:-}" ]]; then
        ports=$(awk '{print $4}' <<<"$SSH_CONNECTION")
    fi
    [[ -z "$ports" ]] && ports=22
    printf '%s' "${ports% }"
}
