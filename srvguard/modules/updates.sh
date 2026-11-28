# shellcheck shell=bash
# ---------------------------------------------------------------------------
# srvguard - Updates & packages (apt, unattended-upgrades, reboot status).
# Every apt run: locked, non-interactive, keeps existing config files,
# output saved to the srvguard log dir.
# ---------------------------------------------------------------------------

APT_OPTS=(-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold -o Dpkg::Use-Pty=0)

upd_apt_log() { printf '%s/apt-%s.log' "$SG_LOG_DIR" "$(date +%Y%m%d-%H%M%S)"; }

upd_wait_dpkg_lock() {
    local i=0
    while has_cmd fuser && fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock >/dev/null 2>&1; do
        (( i == 0 )) && ui_info "Waiting for another package manager (apt/unattended-upgrades) to finish..."
        (( ++i > 120 )) && { ui_fail "dpkg is still locked after 10 minutes"; return 1; }
        sleep 5
    done
}

upd_refresh() {
    sg_need_root || return 1
    sg_lock || return 1
    upd_wait_dpkg_lock || { sg_unlock; return 1; }
    local log; log=$(upd_apt_log)
    ui_spin "Refreshing package lists" "$log" apt-get update
    local rc=$?
    sg_unlock
    rm -f -- "$SG_STATE_DIR/updates.cache"
    return "$rc"
}

upd_list() {
    local list sec n
    list=$(apt list --upgradable 2>/dev/null | grep -v '^Listing')
    n=$(grep -c . <<<"$list")
    if (( n == 0 )); then ui_ok "All packages are up to date"; return; fi
    sec=$(grep -c -- '-security' <<<"$list")
    ui_section "Upgradable packages: $n ($sec security)"
    { printf 'PACKAGE\tNEW VERSION\tSOURCE\tTYPE\n'
      awk '{split($1,a,"/"); src=a[2]; t=(src ~ /-security/)?"SECURITY":"normal"; printf "%s\t%s\t%s\t%s\n", a[1], $2, src, t}' <<<"$list" |
      sort -t$'\t' -k4,4r -k1,1
    } | ui_table | sed "s/SECURITY/${C_RED}SECURITY${C_RESET}/"
    has_cmd apt-mark && [[ -n "$(apt-mark showhold 2>/dev/null)" ]] && ui_warn "Held packages (not upgraded): $(apt-mark showhold | tr '\n' ' ')"
}

upd_check() {
    upd_refresh || return
    upd_list | ui_page
    if has_cmd snap && snap list >/dev/null 2>&1; then
        local s; s=$(snap refresh --list 2>/dev/null | tail -n +2)
        [[ -n "$s" ]] && { ui_section "Snap updates"; sed 's/^/  /' <<<"$s"; }
    fi
}

upd_run_apt() {  # upd_run_apt "description" apt-get args...
    local desc="$1"; shift
    sg_need_root || return 1
    sg_lock || return 1
    upd_wait_dpkg_lock || { sg_unlock; return 1; }
    local log rc; log=$(upd_apt_log)
    sg_audit "apt start: $desc"
    ui_info "Running: $* (log: $log)"
    [[ -z "${TMUX:-}${STY:-}" && -n "${SSH_CONNECTION:-}$(sg_my_ip)" ]] &&
        ui_hint "Over SSH: the update keeps running even if your connection drops."
    # apt/dpkg must never be killed half-way (broken packages). Run it detached
    # from the terminal: it ignores Ctrl+C / hang-up and writes only to the log.
    ( trap '' INT HUP PIPE QUIT; sg_low "$@" < /dev/null > "$log" 2>&1; echo "$?" > "$log.rc" ) &
    local pid=$!
    trap 'printf "\n"; ui_warn "Ctrl+C ignored: interrupting apt can break dpkg. It continues in the background (log: $log)."' INT
    tail -n +1 --pid="$pid" -f -- "$log" 2>/dev/null |
        grep --line-buffered -E '^(Setting up|Unpacking|Removing|Get:[0-9]+|E:|W:)' |
        awk -v w=$(( $(ui_width) - 4 )) '{print "   " substr($0, 1, w); fflush()}'
    wait "$pid" 2>/dev/null
    trap 'echo; exit 130' INT
    rc=$(cat -- "$log.rc" 2>/dev/null); rm -f -- "$log.rc"
    valid_int "${rc:-x}" || rc=1
    sg_unlock
    rm -f -- "$SG_STATE_DIR/updates.cache"
    if (( rc == 0 )); then ui_ok "$desc completed"; sg_audit "apt ok: $desc"
    else ui_fail "$desc failed (exit $rc). See $log"; sg_audit "apt FAILED rc=$rc: $desc"; fi
    [[ -f /var/run/reboot-required ]] && ui_warn "A reboot is required to complete the update."
    return "$rc"
}

upd_upgrade() {
    upd_refresh || return
    upd_list
    local n; n=$(apt list --upgradable 2>/dev/null | grep -vc '^Listing')
    (( n > 0 )) || return 0
    ui_confirm "Install these $n updates (keeps your config files)?" || return
    upd_run_apt "Package upgrade" apt-get "${APT_OPTS[@]}" upgrade
}

upd_security_only() {
    sg_need_root || return
    if ! has_cmd unattended-upgrade; then
        ui_warn "unattended-upgrades is needed to install security updates only."
        ui_hint "Use 'Configure automatic security updates' to install it."
        return
    fi
    upd_refresh || return
    local n; n=$(apt list --upgradable 2>/dev/null | grep -c -- '-security')
    (( n > 0 )) || { ui_ok "No pending security updates"; return; }
    ui_confirm "Install $n security update(s) now?" || return
    upd_run_apt "Security updates" unattended-upgrade -v
}

upd_full_upgrade() {
    upd_refresh || return
    ui_section "Changes a full-upgrade would make"
    apt-get -s full-upgrade 2>/dev/null | grep -E '^(Inst|Remv)' | awk '{printf "  %s %s\n", $1, $2}' | head -n 60
    ui_confirm_word "full-upgrade may install/remove packages (e.g. new kernels)." "yes" || return
    upd_run_apt "Full upgrade" apt-get "${APT_OPTS[@]}" full-upgrade
}

upd_cleanup() {
    sg_need_root || return
    ui_section "Packages that autoremove would remove"
    local rm; rm=$(apt-get -s autoremove --purge 2>/dev/null | awk '/^Remv|^Purg/{print "  "$2}')
    if [[ -n "$rm" ]]; then echo "$rm"; else ui_ok "No unused packages"; fi
    ui_kv "APT cache size" "$(du -sh /var/cache/apt/archives 2>/dev/null | cut -f1)"
    ui_confirm "Remove unused packages and clean the APT cache?" || return
    [[ -n "$rm" ]] && upd_run_apt "Autoremove" apt-get -y autoremove --purge
    apt-get clean && ui_ok "APT cache cleaned"
    sg_audit "apt autoremove/clean"
}

upd_reboot_status() {
    ui_section "Reboot status"
    if [[ -f /var/run/reboot-required ]]; then
        ui_fail "Reboot required"
        [[ -r /var/run/reboot-required.pkgs ]] && ui_kv "Triggered by" "$(sort -u /var/run/reboot-required.pkgs | tr '\n' ' ')"
    else
        ui_ok "No reboot required"
    fi
    local running latest
    running=$(uname -r)
    latest=$(ls -1 /boot/vmlinuz-* 2>/dev/null | sed 's|/boot/vmlinuz-||' | sort -V | tail -n1)
    ui_kv "Running kernel" "$running"
    [[ -n "$latest" ]] && ui_kv "Newest installed" "$latest"
    [[ -n "$latest" && "$latest" != "$running" ]] && ui_warn "A newer kernel is installed; reboot to use it."
    if has_cmd needrestart && sg_is_root; then
        local svc; svc=$(needrestart -b -r l 2>/dev/null | sed -n 's/^NEEDRESTART-SVC: //p' | tr '\n' ' ')
        [[ -n "$svc" ]] && ui_warn "Services using outdated libraries: $svc" || ui_ok "No services need restarting"
    fi
}

upd_reboot() {
    sg_need_root || return
    upd_reboot_status
    echo
    ui_warn "Logged-in users: $(who | awk '{print $1}' | sort -u | tr '\n' ' ')"
    ui_confirm_word "The server will reboot NOW and all sessions will be disconnected." "$(hostname)" || { ui_info "Cancelled"; return; }
    sg_audit "reboot requested"
    ui_info "Rebooting in 5 seconds (Ctrl+C to abort)..."; sleep 5
    if has_systemd; then systemctl reboot; else shutdown -r now; fi
}

upd_auto_config() {
    sg_need_root || return
    ui_section "Automatic security updates"
    if ! has_cmd unattended-upgrade; then
        ui_confirm "Install unattended-upgrades?" || return
        upd_run_apt "Install unattended-upgrades" apt-get "${APT_OPTS[@]}" install unattended-upgrades || return
    fi
    local reboot="false" rtime="04:00"
    if ui_confirm "Allow automatic reboot when an update needs it?"; then
        reboot="true"; ui_prompt "Reboot time (HH:MM)" "04:00"
        [[ "$UI_INPUT" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] && rtime="$UI_INPUT"
    fi
    sg_write_file /etc/apt/apt.conf.d/20auto-upgrades 644 <<'EOF'
// Managed by srvguard
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Download-Upgradeable-Packages "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
    sg_write_file /etc/apt/apt.conf.d/52srvguard-unattended 644 <<EOF
// Managed by srvguard - overrides defaults in 50unattended-upgrades
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-New-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "$reboot";
Unattended-Upgrade::Automatic-Reboot-Time "$rtime";
EOF
    ui_ok "Automatic security updates enabled (daily). Auto-reboot: $reboot$( [[ $reboot == true ]] && echo " at $rtime")"
    ui_hint "Dry-run test: unattended-upgrade --dry-run -d"
    sg_audit "unattended-upgrades configured reboot=$reboot time=$rtime"
}

upd_history() {
    local f=/var/log/apt/history.log
    [[ -r "$f" ]] || { ui_info "No apt history"; return; }
    ui_section "Recent package operations"
    awk '/^Start-Date:/{d=$2" "$3} /^Commandline:/{c=$0; sub(/^Commandline: /,"",c)}
         /^Requested-By:/{u=$2} /^(Install|Upgrade|Remove|Purge):/{a=$1; n=gsub(/\),/,"&")+1}
         /^End-Date:/{printf "%s\t%s\t%s\t%s\n", d, (u?u:"-"), a" "n" pkg(s)", substr(c,1,50); u=""; a=""; c=""}' "$f" |
        tail -n 20 | { printf 'DATE\tBY\tACTION\tCOMMAND\n'; cat; } | ui_table
}

upd_pkg_search() {
    ui_prompt "Package name or keyword" || return
    valid_pattern "$UI_INPUT" && [[ "$UI_INPUT" =~ ^[A-Za-z0-9.+_-]+$ ]] || { ui_fail "Invalid name"; return; }
    ui_section "Installed packages matching '$UI_INPUT'"
    dpkg-query -W -f='${db:Status-Abbrev}\t${Package}\t${Version}\n' 2>/dev/null | awk -F'\t' -v p="$UI_INPUT" '$1 ~ /^ii/ && index($2,p){print $2"\t"$3}' |
        head -n 50 | { printf 'PACKAGE\tVERSION\n'; cat; } | ui_table
    ui_section "Available in repositories"
    apt-cache search --names-only -- "$UI_INPUT" 2>/dev/null | head -n 20 | sed 's/^/  /'
}

upd_install_pkg() {
    sg_need_root || return
    ui_prompt "Package(s) to install (space separated)" || return
    local p pk=() words=(); sg_words words "$UI_INPUT"
    for p in "${words[@]}"; do [[ "$p" =~ ^[a-z0-9][a-z0-9.+-]+$ ]] && pk+=("$p") || ui_warn "Skipping invalid name: $p"; done
    (( ${#pk[@]} )) || return
    apt-get -s install "${pk[@]}" 2>&1 | grep -E '^(Inst|E:)' | sed 's/^/  /' | head -n 30
    ui_confirm "Install: ${pk[*]}?" || return
    upd_run_apt "Install ${pk[*]}" apt-get "${APT_OPTS[@]}" install "${pk[@]}"
}

upd_remove_pkg() {
    sg_need_root || return
    ui_prompt "Package to remove" || return
    [[ "$UI_INPUT" =~ ^[a-z0-9][a-z0-9.+-]+$ ]] || { ui_fail "Invalid name"; return; }
    local sim; sim=$(apt-get -s remove -- "$UI_INPUT" 2>&1 | grep -E '^Remv' | awk '{print $2}')
    [[ -z "$sim" ]] && { ui_info "Nothing to remove"; return; }
    ui_warn "Will remove: $(tr '\n' ' ' <<<"$sim")"
    if grep -qxE 'openssh-server|sudo|systemd|apt|ufw|fail2ban|linux-image-.*|grub.*|netplan.io|cloud-init' <<<"$sim"; then
        ui_confirm_word "This removes critical packages!" "remove" || return
    else
        ui_confirm "Proceed?" || return
    fi
    upd_run_apt "Remove $UI_INPUT" apt-get -y remove -- "$UI_INPUT"
}

upd_menu() {
    while true; do
        ui_clear; ui_header "Updates & Packages" "$(sys_os_name)"
        ui_menu "Updates" \
            "1|Check for updates" "2|Upgrade all packages" "3|Install security updates only" "4|Full upgrade (dist-upgrade)" \
            "5|Remove unused packages & clean cache" "6|Reboot status / services to restart" "7|Configure automatic security updates" \
            "8|Update history" "9|Search packages" "10|Install a package" "11|Remove a package" "12|Reboot server"
        case "$UI_CHOICE" in
            1) upd_check ;;
            2) upd_upgrade ;;
            3) upd_security_only ;;
            4) upd_full_upgrade ;;
            5) upd_cleanup ;;
            6) upd_reboot_status ;;
            7) upd_auto_config ;;
            8) upd_history ;;
            9) upd_pkg_search ;;
            10) upd_install_pkg ;;
            11) upd_remove_pkg ;;
            12) upd_reboot ;;
            0|q|Q) return ;;
            *) ui_warn "Invalid option" ;;
        esac
        ui_pause
    done
}
