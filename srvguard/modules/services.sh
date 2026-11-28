# shellcheck shell=bash
# ---------------------------------------------------------------------------
# srvguard - systemd service control.
# ---------------------------------------------------------------------------

SVC_CRITICAL='^(ssh|sshd|systemd-.*|dbus|dbus-broker|networking|NetworkManager|systemd-networkd|systemd-resolved|cron|rsyslog|ufw|fail2ban|getty@.*|serial-getty@.*)\.service$'

svc_need() {
    has_systemd || { ui_fail "systemd is not running on this system."; return 1; }
}

svc_norm() {  # normalise a unit name; echoes it or fails
    local u="$1"
    valid_unit "$u" || return 1
    [[ "$u" == *.* ]] || u="$u.service"
    printf '%s' "$u"
}

svc_ask_unit() {
    ui_prompt "Service name (e.g. nginx)" || return 1
    SVC_UNIT=$(svc_norm "$UI_INPUT") || { ui_fail "Invalid unit name"; return 1; }
    if ! systemctl list-unit-files --no-legend -- "$SVC_UNIT" 2>/dev/null | grep -q . &&
       ! systemctl list-units --all --no-legend -- "$SVC_UNIT" 2>/dev/null | grep -q .; then
        ui_fail "Unit $SVC_UNIT not found"; return 1
    fi
}

svc_list_running() {
    svc_need || return
    ui_section "Running services"
    { printf 'SERVICE\tSTATE\tDESCRIPTION\n'
      systemctl list-units --type=service --state=running --no-legend --plain 2>/dev/null |
        awk '{d=""; for(i=5;i<=NF;i++) d=d" "$i; printf "%s\t%s\t%s\n", $1, $4, substr(d,2,50)}'
    } | ui_table
}

svc_list_failed() {
    svc_need || return
    local f; f=$(systemctl list-units --state=failed --no-legend --plain 2>/dev/null)
    if [[ -z "$f" ]]; then ui_ok "No failed units"; return; fi
    ui_section "Failed units"
    { printf 'UNIT\tLOAD\tACTIVE\tSUB\n'; awk '{printf "%s\t%s\t%s\t%s\n",$1,$2,$3,$4}' <<<"$f"; } | ui_table
    if sg_is_root && ui_confirm "Show last log lines for each failed unit?"; then
        local u; for u in $(awk '{print $1}' <<<"$f"); do
            ui_section "$u"; journalctl -u "$u" -n 8 --no-pager -q 2>/dev/null | sg_clean | sed 's/^/  /'
        done
    fi
    if sg_is_root && ui_confirm "Reset failed state (systemctl reset-failed)?"; then
        systemctl reset-failed && ui_ok "Reset" && sg_audit "systemctl reset-failed"
    fi
}

svc_enabled() {
    svc_need || return
    ui_section "Enabled at boot"
    systemctl list-unit-files --type=service --state=enabled --no-legend 2>/dev/null | awk '{print "  "$1}' | column -c "$(ui_width)" 2>/dev/null
}

svc_status() {
    svc_need || return
    svc_ask_unit || return
    systemctl status --no-pager -n 15 -- "$SVC_UNIT" 2>&1 | sg_clean | sed 's/^/  /'
}

svc_logs() {
    svc_need || return
    svc_ask_unit || return
    ui_prompt "Lines" 50; valid_int "$UI_INPUT" || UI_INPUT=50
    journalctl -u "$SVC_UNIT" -n "$UI_INPUT" --no-pager -q 2>&1 | sg_clean | ui_page
}

svc_action() {
    svc_need || return
    sg_need_root || return
    svc_ask_unit || return
    local u="$SVC_UNIT"
    ui_kv "Unit" "$u"
    ui_kv "Active" "$(systemctl is-active -- "$u" 2>/dev/null)"
    ui_kv "Enabled" "$(systemctl is-enabled -- "$u" 2>/dev/null)"
    ui_menu "Action for $u" "1|Start" "2|Stop" "3|Restart" "4|Reload" "5|Enable at boot" "6|Disable at boot" "7|Enable + start now"
    local act
    case "$UI_CHOICE" in
        1) act=start ;; 2) act=stop ;; 3) act=restart ;; 4) act=reload ;;
        5) act=enable ;; 6) act=disable ;; 7) act="enable --now" ;;
        *) return ;;
    esac
    if [[ "$u" =~ $SVC_CRITICAL ]] && [[ "$act" =~ ^(stop|disable|restart)$ ]]; then
        ui_confirm_word "$u is a critical service. '$act' may cut your access or break the system." "$act" || return
    else
        ui_confirm "Run: systemctl $act $u ?" || return
    fi
    # shellcheck disable=SC2086
    if systemctl $act -- "$u"; then
        ui_ok "systemctl $act $u: done"; sg_audit "systemctl $act $u"
    else
        ui_fail "systemctl $act $u failed"
        journalctl -u "$u" -n 10 --no-pager -q 2>/dev/null | sg_clean | sed 's/^/   /'
    fi
    ui_kv "Now" "$(systemctl is-active -- "$u" 2>/dev/null)"
}

svc_timers() {
    svc_need || return
    ui_section "Scheduled timers"
    systemctl list-timers --no-pager 2>/dev/null | head -n -3 | cut -c1-"$(ui_width)" | sed 's/^/  /'
    ui_section "Cron"
    grep -hvE '^\s*(#|$)' /etc/crontab /etc/cron.d/* 2>/dev/null | grep -vE '^[A-Z_]+=' | sed 's/^/  /' | head -n 30
}

svc_resources() {
    svc_need || return
    ui_section "Memory per service (top 15)"
    { printf 'SERVICE\tMEMORY\n'
      systemctl list-units --type=service --state=running --no-legend --plain 2>/dev/null | awk '{print $1}' |
      while read -r u; do
          m=$(systemctl show -p MemoryCurrent --value -- "$u" 2>/dev/null)
          [[ "$m" =~ ^[0-9]+$ ]] && printf '%s\t%s\n' "$m" "$u"
      done | sort -rn | head -n 15 | while IFS=$'\t' read -r m u; do printf '%s\t%s\n' "$u" "$(human_bytes "$m")"; done
    } | ui_table
}

svc_menu() {
    while true; do
        ui_clear; ui_header "Services" "systemd service control"
        ui_menu "Services" \
            "1|Running services" "2|Failed units" "3|Enabled at boot" "4|Service status" \
            "5|Start / stop / restart / enable" "6|Service logs" "7|Timers & cron jobs" "8|Memory per service"
        case "$UI_CHOICE" in
            1) svc_list_running | ui_page ;;
            2) svc_list_failed ;;
            3) svc_enabled | ui_page ;;
            4) svc_status ;;
            5) svc_action ;;
            6) svc_logs ;;
            7) svc_timers | ui_page ;;
            8) svc_resources ;;
            0|q|Q) return ;;
            *) ui_warn "Invalid option" ;;
        esac
        ui_pause
    done
}
