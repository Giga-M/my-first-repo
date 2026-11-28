#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# srvguard installer
#   sudo ./install.sh              install / upgrade
#   sudo ./install.sh --deps       also install recommended packages
#   sudo ./install.sh --cron       also schedule a daily report (06:15)
#   sudo ./install.sh --uninstall  remove (keeps config, logs, reports)
#   sudo ./install.sh --purge      remove everything incl. config/logs
# ---------------------------------------------------------------------------
set -o errexit -o nounset -o pipefail
umask 022

PREFIX=/opt/srvguard
BIN=/usr/local/bin/srvguard
CONF_DIR=/etc/srvguard
SRC="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/srvguard"
RECOMMENDED=(fail2ban ufw unattended-upgrades needrestart iproute2 psmisc bsdextrautils plocate)

say()  { printf '\e[36m›\e[0m %s\n' "$*"; }
okay() { printf '\e[32m✔\e[0m %s\n' "$*"; }
die()  { printf '\e[31m✘\e[0m %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Run as root: sudo $0 $*"
(( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )) || die "bash >= 4.4 required"

uninstall() {
    local purge="${1:-0}"
    rm -f -- "$BIN" /etc/bash_completion.d/srvguard /etc/logrotate.d/srvguard /etc/cron.d/srvguard
    rm -rf -- "$PREFIX"
    if [[ "$purge" == 1 ]]; then
        rm -rf -- "$CONF_DIR" /var/log/srvguard /var/lib/srvguard
        okay "srvguard purged (config, logs, reports, baselines removed)"
    else
        okay "srvguard removed (kept $CONF_DIR, /var/log/srvguard, /var/lib/srvguard)"
    fi
    say "Hardening files written by srvguard are NOT removed (they keep protecting the server):"
    say "  /etc/ssh/sshd_config.d/00-srvguard-hardening.conf, /etc/sysctl.d/99-srvguard-hardening.conf,"
    say "  /etc/fail2ban/jail.d/srvguard.local, /etc/apt/apt.conf.d/52srvguard-unattended"
}

WITH_DEPS=0 WITH_CRON=0
for a in "$@"; do
    case "$a" in
        --uninstall) uninstall 0; exit 0 ;;
        --purge)     uninstall 1; exit 0 ;;
        --deps)      WITH_DEPS=1 ;;
        --cron)      WITH_CRON=1 ;;
        -h|--help)   sed -n '2,9p' "$0"; exit 0 ;;
        *) die "Unknown option: $a" ;;
    esac
done

[[ -f "$SRC/srvguard" ]] || die "Cannot find $SRC/srvguard (run from the repository directory)"
if [[ -r /etc/os-release ]] && ! grep -qiE '^ID=(ubuntu|debian)' /etc/os-release; then
    say "Warning: built for Ubuntu/Debian; other distributions are untested."
fi

say "Installing to $PREFIX"
install -d -m 755 -o root -g root "$PREFIX" "$PREFIX/lib" "$PREFIX/modules"
install -m 755 -o root -g root "$SRC/srvguard" "$PREFIX/srvguard"
install -m 644 -o root -g root "$SRC"/lib/*.sh "$PREFIX/lib/"
install -m 644 -o root -g root "$SRC"/modules/*.sh "$PREFIX/modules/"
# remove modules that no longer exist in this version
for f in "$PREFIX"/modules/*.sh; do [[ -f "$SRC/modules/$(basename "$f")" ]] || rm -f -- "$f"; done
ln -sfn "$PREFIX/srvguard" "$BIN"
okay "Installed $BIN -> $PREFIX/srvguard"

install -d -m 755 -o root -g root "$CONF_DIR"
if [[ ! -f "$CONF_DIR/srvguard.conf" ]]; then
    install -m 644 -o root -g root "$SRC/conf/srvguard.conf" "$CONF_DIR/srvguard.conf"
    okay "Config created: $CONF_DIR/srvguard.conf"
else
    chown root:root "$CONF_DIR/srvguard.conf"; chmod go-w "$CONF_DIR/srvguard.conf"
    okay "Existing config kept: $CONF_DIR/srvguard.conf"
fi
install -d -m 700 -o root -g root /var/log/srvguard /var/lib/srvguard

# Log rotation keeps the tool's own logs small.
cat > /etc/logrotate.d/srvguard <<'EOF'
/var/log/srvguard/*.log {
    weekly
    rotate 8
    compress
    missingok
    notifempty
    create 0600 root root
}
EOF
chmod 644 /etc/logrotate.d/srvguard

# Bash completion.
if [[ -d /etc/bash_completion.d ]]; then
    cat > /etc/bash_completion.d/srvguard <<'EOF'
_srvguard() {
    local cur=${COMP_WORDS[COMP_CWORD]} prev=${COMP_WORDS[COMP_CWORD-1]}
    case "$prev" in
        audit)     COMPREPLY=($(compgen -W "quick full" -- "$cur")); return ;;
        ssh)       COMPREPLY=($(compgen -W "summary ok failed ips users days --all" -- "$cur")); return ;;
        f2b)       COMPREPLY=($(compgen -W "status banned" -- "$cur")); return ;;
        updates)   COMPREPLY=($(compgen -W "list check" -- "$cur")); return ;;
        integrity) COMPREPLY=($(compgen -W "init check" -- "$cur")); return ;;
        report)    COMPREPLY=($(compgen -W "--quiet" -- "$cur")); return ;;
    esac
    (( COMP_CWORD == 1 )) && COMPREPLY=($(compgen -W "status monitor audit ssh f2b unban updates ports disk find grep integrity report version help" -- "$cur"))
}
complete -F _srvguard srvguard
EOF
    chmod 644 /etc/bash_completion.d/srvguard
fi

if (( WITH_DEPS )); then
    say "Installing recommended packages: ${RECOMMENDED[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${RECOMMENDED[@]}" >/dev/null
    okay "Packages installed (fail2ban/ufw are NOT enabled until you configure them in srvguard)"
else
    missing=()
    for p in "${RECOMMENDED[@]}"; do dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' || missing+=("$p"); done
    (( ${#missing[@]} )) && say "Optional packages not installed: ${missing[*]}  (use --deps)"
fi

if (( WITH_CRON )); then
    cat > /etc/cron.d/srvguard <<EOF
# Managed by srvguard: daily report (audit, ssh, fail2ban, integrity, disk)
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
15 6 * * * root nice -n 15 $BIN report --quiet >/dev/null 2>&1
EOF
    chmod 644 /etc/cron.d/srvguard
    okay "Daily report scheduled at 06:15"
fi

"$BIN" version >/dev/null && okay "Self-test OK: $("$BIN" version)"
echo
say "Start the interactive console:   sudo srvguard"
say "Quick commands:                  srvguard help"
