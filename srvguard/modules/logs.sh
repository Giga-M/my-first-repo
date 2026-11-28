# shellcheck shell=bash
# ---------------------------------------------------------------------------
# srvguard - Log viewer: errors, kernel, sudo usage, live tail, journal size.
# ---------------------------------------------------------------------------

log_errors() {
    ui_section "Errors since last boot (priority err and above)"
    if has_cmd journalctl && journalctl -q -n1 >/dev/null 2>&1; then
        journalctl -b -p err --no-pager -q -o short-iso 2>/dev/null | tail -n 60 | cut -c1-200 | sg_clean | sed 's/^/  /'
        ui_section "Most frequent error sources"
        journalctl -b -p err --no-pager -q -o short 2>/dev/null | awk '{s=$5; sub(/\[.*$/,"",s); sub(/:$/,"",s); c[s]++} END{for(k in c) print c[k], k}' | sort -rn | head -n 8 | sg_clean | sed 's/^/  /'
    elif [[ -r /var/log/syslog ]]; then
        grep -iE 'error|fail|critical' /var/log/syslog | tail -n 60 | cut -c1-200 | sg_clean | sed 's/^/  /'
    else
        ui_info "No accessible system log (try sudo)"
    fi
}

log_kernel() {
    ui_section "Kernel warnings & errors"
    if has_cmd journalctl && journalctl -k -q -n1 >/dev/null 2>&1; then
        journalctl -k -b -p warning --no-pager -q -o short-iso 2>/dev/null | tail -n 50 | cut -c1-200 | sg_clean | sed 's/^/  /'
    else
        dmesg -T --level=err,warn 2>/dev/null | tail -n 50 | sg_clean | sed 's/^/  /' || ui_info "dmesg restricted (try sudo)"
    fi
}

log_sudo() {
    ui_section "Commands run with sudo (latest 40)"
    local src=""
    if [[ -r /var/log/auth.log ]]; then src=$(grep -E 'sudo(\[[0-9]+\])?: ' /var/log/auth.log)
    elif has_cmd journalctl; then src=$(journalctl -q --no-pager -o short-iso _COMM=sudo 2>/dev/null); fi
    [[ -z "$src" ]] && { ui_info "Nothing found (or no access)"; return; }
    { printf 'TIME\tUSER\tRUNAS\tCOMMAND\n'
      grep 'COMMAND=' <<<"$src" | tail -n 40 | awk '{
          if ($1 ~ /^[0-9][0-9][0-9][0-9]-/) ts=substr($1,1,10)" "substr($1,12,5); else ts=$1" "$2" "$3;
          u=$0; sub(/^.*sudo(\[[0-9]+\])?: +/,"",u); sub(/ .*/,"",u);
          r=$0; sub(/^.*USER=/,"",r); sub(/ .*/,"",r);
          c=$0; sub(/^.*COMMAND=/,"",c);
          printf "%s\t%s\t%s\t%s\n", ts, u, r, substr(c,1,70) }'
    } | ui_table
    local fails; fails=$(grep -cE 'sudo.*(authentication failure|incorrect password attempts|NOT in sudoers)' <<<"$src")
    (( fails > 0 )) && ui_warn "Failed sudo attempts: $fails"
}

log_choose_file() {
    local -a cands=(/var/log/syslog /var/log/auth.log /var/log/kern.log /var/log/fail2ban.log /var/log/ufw.log
                    /var/log/nginx/access.log /var/log/nginx/error.log /var/log/apache2/access.log /var/log/apache2/error.log
                    /var/log/mysql/error.log /var/log/unattended-upgrades/unattended-upgrades.log /var/log/apt/history.log "$SG_LOG_FILE")
    local items=() f i=1
    LOG_FILES=()
    for f in "${cands[@]}"; do [[ -r "$f" ]] && { LOG_FILES+=("$f"); items+=("$i|$f"); i=$((i+1)); }; done
    items+=("$i|Other file in /var/log ...")
    ui_menu "Choose log" "${items[@]}"
    if valid_int "$UI_CHOICE" && (( UI_CHOICE >= 1 && UI_CHOICE <= ${#LOG_FILES[@]} )); then
        LOG_PICK="${LOG_FILES[UI_CHOICE-1]}"
    elif [[ "$UI_CHOICE" == "$i" ]]; then
        ui_prompt "Path (must be under /var/log)" || return 1
        local real; real=$(readlink -f -- "$UI_INPUT" 2>/dev/null)
        [[ "$real" == /var/log/* && -f "$real" && -r "$real" ]] || { ui_fail "Not a readable file under /var/log"; return 1; }
        LOG_PICK="$real"
    else
        return 1
    fi
}

log_tail() {
    log_choose_file || return
    ui_prompt "Highlight word (optional)" ""
    local hl="$UI_INPUT"
    ui_info "Following $LOG_PICK - press Ctrl+C to stop"
    trap 'true' INT
    if [[ -n "$hl" ]] && valid_pattern "$hl"; then
        tail -n 30 -F -- "$LOG_PICK" 2>/dev/null | sg_clean | grep --line-buffered --color=always -i -F -e "$hl" -e ''
    else
        tail -n 30 -F -- "$LOG_PICK" 2>/dev/null | sg_clean
    fi
    trap - INT
    echo
}

log_view() {
    log_choose_file || return
    ui_prompt "Number of lines" 200; valid_int "$UI_INPUT" || UI_INPUT=200
    tail -n "$UI_INPUT" -- "$LOG_PICK" | sg_clean | ui_page
}

log_journal_space() {
    ui_section "Log disk usage"
    has_cmd journalctl && ui_kv "Journal" "$(journalctl --disk-usage 2>/dev/null | sed 's/.*take up //; s/ in the.*//')"
    ui_kv "/var/log total" "$(du -sh /var/log 2>/dev/null | cut -f1)"
    { printf 'SIZE\tPATH\n'; du -sh /var/log/* 2>/dev/null | sort -rh | head -n 10; } | ui_table
    local max; max=$(grep -sE '^\s*SystemMaxUse=' /etc/systemd/journald.conf /etc/systemd/journald.conf.d/*.conf | tail -n1 | cut -d= -f2)
    ui_kv "Journal limit" "${max:-default (10% of disk)}"
    sg_is_root || return
    if ui_confirm "Set a permanent journal size limit (recommended on small disks)?"; then
        ui_prompt "Max journal size" "200M"; [[ "$UI_INPUT" =~ ^[0-9]+[MG]$ ]] || { ui_fail "Use e.g. 200M or 1G"; return; }
        mkdir -p /etc/systemd/journald.conf.d
        printf '# Managed by srvguard\n[Journal]\nSystemMaxUse=%s\n' "$UI_INPUT" | sg_write_file /etc/systemd/journald.conf.d/50-srvguard.conf 644
        has_systemd && systemctl restart systemd-journald
        journalctl --vacuum-size="$UI_INPUT" 2>&1 | tail -n1 | sed 's/^/  /'
        ui_ok "Journal limited to $UI_INPUT"; sg_audit "journald SystemMaxUse=$UI_INPUT"
    fi
}

log_boots() {
    ui_section "Boot history"
    has_cmd journalctl && journalctl --list-boots --no-pager 2>/dev/null | tail -n 10 | sed 's/^/  /'
    ui_section "Reboots & shutdowns"
    last -x -n 10 reboot shutdown 2>/dev/null | grep -v '^$' | sed 's/^/  /'
}

log_menu() {
    while true; do
        ui_clear; ui_header "Logs" "System, kernel, auth and application logs"
        ui_menu "Logs" \
            "1|Errors since boot" "2|Kernel warnings" "3|Sudo command history" "4|View a log file" \
            "5|Follow a log live (tail -f)" "6|Log disk usage / limit journal" "7|Boot & reboot history" "8|srvguard action log"
        case "$UI_CHOICE" in
            1) log_errors | ui_page ;;
            2) log_kernel | ui_page ;;
            3) log_sudo | ui_page ;;
            4) log_view ;;
            5) log_tail ;;
            6) log_journal_space ;;
            7) log_boots ;;
            8) tail -n 100 -- "$SG_LOG_FILE" 2>/dev/null | sg_clean | ui_page ;;
            0|q|Q) return ;;
            *) ui_warn "Invalid option" ;;
        esac
        ui_pause
    done
}
