# shellcheck shell=bash
# ---------------------------------------------------------------------------
# srvguard - Fail2ban manager: status, bans, unbans, guided install.
# ---------------------------------------------------------------------------

F2B_LOCAL=/etc/fail2ban/jail.d/srvguard.local

f2b() { timeout 10 fail2ban-client "$@"; }

f2b_ready() {
    if ! has_cmd fail2ban-client; then
        ui_warn "Fail2ban is not installed. Use 'Install / configure fail2ban'."
        return 1
    fi
    sg_need_root || return 1
    if ! f2b ping >/dev/null 2>&1; then
        ui_fail "Fail2ban server is not running."
        ui_hint "Start it with: systemctl enable --now fail2ban   (or option 'Restart fail2ban')"
        return 1
    fi
}

f2b_jails() { f2b status 2>/dev/null | sed -n 's/.*Jail list:[[:space:]]*//p' | tr -d ' ' | tr ',' '\n' | grep .; }

f2b_status() {
    f2b_ready || return
    ui_section "Fail2ban $(f2b version 2>/dev/null)"
    local j out
    { printf 'JAIL\tFAILED NOW\tTOTAL FAILED\tBANNED NOW\tTOTAL BANNED\n'
      for j in $(f2b_jails); do
          out=$(f2b status "$j" 2>/dev/null)
          printf '%s\t%s\t%s\t%s\t%s\n' "$j" \
              "$(awk -F: '/Currently failed/{gsub(/[ \t]/,"",$2);print $2}' <<<"$out")" \
              "$(awk -F: '/Total failed/{gsub(/[ \t]/,"",$2);print $2}' <<<"$out")" \
              "$(awk -F: '/Currently banned/{gsub(/[ \t]/,"",$2);print $2}' <<<"$out")" \
              "$(awk -F: '/Total banned/{gsub(/[ \t]/,"",$2);print $2}' <<<"$out")"
      done
    } | ui_table
    local bt fr mr
    bt=$(f2b get sshd bantime 2>/dev/null); fr=$(f2b get sshd findtime 2>/dev/null); mr=$(f2b get sshd maxretry 2>/dev/null)
    [[ -n "$bt" ]] && ui_hint "sshd jail: bantime ${bt}s, findtime ${fr}s, maxretry ${mr}"
}

f2b_banned() {
    f2b_ready || return
    local j ips any=0
    for j in $(f2b_jails); do
        ips=$(f2b status "$j" 2>/dev/null | sed -n 's/.*Banned IP list:[[:space:]]*//p')
        [[ -z "${ips// }" ]] && continue
        any=1
        ui_section "Jail: $j ($(wc -w <<<"$ips") banned)"
        tr ' ' '\n' <<<"$ips" | grep . | awk -v per="$(( ($(ui_width) - 2) / 20 ))" '{printf "  %-18s", $0; if (NR % per == 0) print ""} END{if (NR % per) print ""}'
    done
    (( any )) || ui_ok "No IPs are currently banned"
}

f2b_unban() {
    f2b_ready || return
    ui_prompt "IP to unban (from all jails)" || return
    valid_ip "$UI_INPUT" || { ui_fail "Invalid IP address"; return; }
    if f2b unban "$UI_INPUT" >/dev/null 2>&1; then
        ui_ok "Unbanned $UI_INPUT"; sg_audit "fail2ban unban ip=$UI_INPUT"
    else
        ui_fail "Unban failed (IP not banned?)"
    fi
}

f2b_ban() {
    f2b_ready || return
    ui_prompt "IP to ban" || return
    local ip="$UI_INPUT" jail me
    valid_ip "$ip" || { ui_fail "Invalid IP address"; return; }
    me=$(sg_my_ip)
    if [[ -n "$me" && "$ip" == "$me" ]]; then ui_fail "That is YOUR current SSH client IP. Refusing to ban."; return; fi
    case "$ip" in 127.*|::1) ui_fail "Refusing to ban localhost"; return ;; esac
    ui_info "Jails: $(f2b_jails | tr '\n' ' ')"
    ui_prompt "Jail" "sshd" || return; jail="$UI_INPUT"
    valid_jail "$jail" && f2b_jails | grep -qxF -- "$jail" || { ui_fail "Unknown jail"; return; }
    ui_confirm "Ban $ip in jail $jail?" || return
    if f2b set "$jail" banip "$ip" >/dev/null 2>&1; then ui_ok "Banned $ip"; sg_audit "fail2ban ban ip=$ip jail=$jail"
    else ui_fail "Ban failed"; fi
}

f2b_check_ip() {
    f2b_ready || return
    ui_prompt "IP to check" || return
    valid_ip "$UI_INPUT" || { ui_fail "Invalid IP"; return; }
    local j found=0
    for j in $(f2b_jails); do
        if f2b status "$j" 2>/dev/null | sed -n 's/.*Banned IP list:[[:space:]]*//p' | tr ' ' '\n' | grep -qxF -- "$UI_INPUT"; then
            ui_warn "$UI_INPUT is banned in jail '$j'"; found=1
        fi
    done
    (( found )) || ui_ok "$UI_INPUT is not banned"
    [[ -r /var/log/fail2ban.log ]] && { ui_section "History"; grep -F -- " $UI_INPUT" /var/log/fail2ban.log | tail -n 10 | sg_clean | sed 's/^/  /'; }
}

f2b_activity() {
    local log=/var/log/fail2ban.log
    sg_need_root || return
    [[ -r "$log" ]] || { ui_info "No $log"; return; }
    ui_section "Recent fail2ban actions"
    grep -E 'NOTICE +\[[^]]+\] +(Restore )?(Ban|Unban) ' "$log" | tail -n 30 | sg_clean | awk '{
        jail=""; act=""; for(i=3;i<=NF;i++) if ($i ~ /^\[.+\]$/) { jail=$i; act=$(i+1); break }
        printf "  %s %s  %-8s %-12s %s\n", $1, substr($2,1,8), act, jail, $NF }' |
        sed -e "s/ Ban /${C_RED} Ban ${C_RESET}/" -e "s/ Unban /${C_GREEN} Unban ${C_RESET}/"
    ui_section "Bans per day (last 10 days)"
    grep -E 'NOTICE +\[[^]]+\] +Ban ' "$log" | awk '{c[$1]++} END{for(d in c) print d, c[d]}' | sort | tail -n 10 | sed 's/^/  /'
}

f2b_install() {
    sg_need_root || return
    ui_section "Fail2ban install & configuration"
    if ! has_cmd fail2ban-client; then
        ui_confirm "Install fail2ban from Ubuntu repositories?" || return
        sg_lock || return
        apt-get update -qq >/dev/null 2>&1
        apt-get install -y fail2ban 2>&1 | tail -n 3 | sed 's/^/   /'
        sg_unlock
        has_cmd fail2ban-client || { ui_fail "Installation failed"; return 1; }
        sg_audit "installed fail2ban"
    fi
    local me ports backend="auto" ignore="127.0.0.1/8 ::1" bantime maxretry
    me=$(sg_my_ip); ports=$(sg_ssh_ports | tr ' ' ',')
    [[ -n "$me" ]] && ignore+=" $me"
    [[ -r /var/log/auth.log ]] || backend="systemd"
    ui_prompt "Ban time (e.g. 1h, 1d)" "1h"; bantime="$UI_INPUT"
    [[ "$bantime" =~ ^[0-9]+[smhdw]?$ ]] || bantime="1h"
    ui_prompt "Max failures before ban" "5"; maxretry="$UI_INPUT"
    valid_int "$maxretry" && (( maxretry >= 2 && maxretry <= 20 )) || maxretry=5
    ui_prompt "Extra IPs/CIDRs to never ban (space separated, optional)" ""
    local x words=(); sg_words words "$UI_INPUT"
    for x in "${words[@]}"; do valid_cidr "$x" && ignore+=" $x" || ui_warn "Skipping invalid entry: $x"; done

    local conf
    conf=$(cat <<EOF
# Managed by srvguard - $(date '+%F %T')
[DEFAULT]
bantime  = $bantime
findtime = 10m
maxretry = $maxretry
# repeat offenders get exponentially longer bans (max 1 week)
bantime.increment = true
bantime.maxtime   = 1w
ignoreip = $ignore

[sshd]
enabled = true
port    = $ports
backend = $backend
mode    = aggressive

[recidive]
enabled  = true
backend  = auto
logpath  = /var/log/fail2ban.log
bantime  = 1w
findtime = 1d
maxretry = 5
EOF
)
    ui_section "Preview: $F2B_LOCAL"
    sed 's/^/  /' <<<"$conf"
    [[ -n "$me" ]] && ui_ok "Your IP ($me) is whitelisted to prevent lock-out" || ui_warn "Could not detect your SSH client IP to whitelist."
    ui_confirm "Write config and (re)start fail2ban?" || return
    local backup=''; [[ -f "$F2B_LOCAL" ]] && backup=$(sg_backup_file "$F2B_LOCAL")
    sg_write_file "$F2B_LOCAL" 644 <<<"$conf"
    if ! fail2ban-client -t >/dev/null 2>&1; then
        ui_fail "Configuration test failed - rolling back"
        fail2ban-client -t 2>&1 | tail -n 5 | sed 's/^/   /'
        if [[ -n "$backup" ]]; then cp -a -- "$backup" "$F2B_LOCAL"; else rm -f -- "$F2B_LOCAL"; fi
        return 1
    fi
    if has_systemd; then
        systemctl enable fail2ban >/dev/null 2>&1
        systemctl restart fail2ban && ui_ok "fail2ban restarted"
    else
        f2b reload >/dev/null 2>&1 || fail2ban-client start >/dev/null 2>&1
    fi
    sg_audit "fail2ban configured ($F2B_LOCAL) bantime=$bantime maxretry=$maxretry"
    sleep 2
    # verify the jails really started (config test does not catch backend errors)
    local running; running=$(f2b_jails | tr '\n' ' ')
    if [[ " $running " != *" sshd "* || " $running " != *" recidive "* ]]; then
        ui_fail "Not all jails started (running: ${running:-none}). Recent errors:"
        grep -E 'ERROR' /var/log/fail2ban.log 2>/dev/null | tail -n 3 | cut -c1-200 | sed 's/^/   /'
        return 1
    fi
    ui_ok "Jails running: $running"
    f2b_status
}

f2b_restart() {
    sg_need_root || return
    has_cmd fail2ban-client || { ui_fail "fail2ban not installed"; return; }
    if fail2ban-client -t >/dev/null 2>&1; then
        if has_systemd; then systemctl restart fail2ban; else fail2ban-client restart >/dev/null 2>&1; fi
        ui_ok "fail2ban restarted"; sg_audit "fail2ban restart"
    else
        ui_fail "Config test failed; not restarting:"; fail2ban-client -t 2>&1 | tail -n 5 | sed 's/^/   /'
    fi
}

f2b_menu() {
    while true; do
        ui_clear; ui_header "Fail2ban Manager" "Brute-force protection"
        ui_menu "Fail2ban" \
            "1|Status of all jails" "2|List banned IPs" "3|Unban an IP" "4|Ban an IP manually" \
            "5|Check an IP" "6|Recent activity" "7|Install / configure fail2ban" "8|Test config & restart" \
            "9|Show active config"
        case "$UI_CHOICE" in
            1) f2b_status ;;
            2) f2b_banned | ui_page ;;
            3) f2b_unban ;;
            4) f2b_ban ;;
            5) f2b_check_ip ;;
            6) f2b_activity | ui_page ;;
            7) f2b_install ;;
            8) f2b_restart ;;
            9) sg_need_root && { [[ -f $F2B_LOCAL ]] && sed 's/^/  /' "$F2B_LOCAL"; ls /etc/fail2ban/jail.d/ 2>/dev/null | sed 's/^/  jail.d: /'; } ;;
            0|q|Q) return ;;
            *) ui_warn "Invalid option" ;;
        esac
        ui_pause
    done
}
