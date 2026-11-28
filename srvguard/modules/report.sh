# shellcheck shell=bash
# ---------------------------------------------------------------------------
# srvguard - Reports (plain-text, ANSI-free) and scheduled daily checks.
# ---------------------------------------------------------------------------

CRON_FILE=/etc/cron.d/srvguard

report_build() {
    sys_dashboard
    echo
    security_audit quick
    local arc=$?
    echo
    if ssh_log_available 2>/dev/null; then ssh_report; fi
    if has_cmd fail2ban-client && sg_is_root; then echo; f2b_status 2>/dev/null; fi
    if sg_is_root && [[ -f "$(INTEG_DIR)/baseline.sha256" ]]; then echo; integrity_check; fi
    echo
    ui_section "Disk"
    fs_usage
    return "$arc"
}

# report_generate [--quiet]  -> prints path, returns audit status (0/1/2)
report_generate() {
    local quiet="${1:-}" f rc
    f="$SG_REPORT_DIR/report-$(hostname)-$(date +%Y%m%d-%H%M%S).txt"
    if [[ "$quiet" == "--quiet" ]]; then
        report_build 2>&1 | ui_strip > "$f"; rc=${PIPESTATUS[0]}
    else
        report_build 2>&1 | tee >(ui_strip > "$f"); rc=${PIPESTATUS[0]}
        sleep 0.3
    fi
    chmod 600 -- "$f" 2>/dev/null
    ls -1t "$SG_REPORT_DIR"/report-*.txt 2>/dev/null | tail -n +"$(( SG_REPORT_KEEP + 1 ))" | while read -r old; do rm -f -- "$old"; done
    sg_log INFO "report generated $f rc=$rc"
    if [[ "$quiet" == "--quiet" ]]; then
        # one-line summary for cron mail / syslog
        local score; score=$(grep -m1 'Security score' "$f" | grep -oE '[0-9]+%')
        printf 'srvguard report %s: score %s, %s\n' "$f" "${score:-?}" "$(grep -m1 -E 'passed .* failed' "$f" | xargs)"
        has_cmd logger && logger -t srvguard -- "daily report: score ${score:-?} file=$f"
    else
        ui_ok "Report saved: $f"
    fi
    return "$rc"
}

report_list() {
    ui_section "Saved reports ($SG_REPORT_DIR)"
    ls -1t "$SG_REPORT_DIR" 2>/dev/null | head -n 20 | sed 's/^/  /'
}

report_view() {
    local files=() f i=1 items=()
    while IFS= read -r f; do files+=("$f"); items+=("$i|$(basename -- "$f")"); i=$((i+1)); done < <(ls -1t "$SG_REPORT_DIR"/*.txt 2>/dev/null | head -n 15)
    (( ${#files[@]} )) || { ui_info "No reports yet"; return; }
    ui_menu "Open report" "${items[@]}"
    valid_int "$UI_CHOICE" && (( UI_CHOICE >= 1 && UI_CHOICE <= ${#files[@]} )) || return
    ui_page < "${files[UI_CHOICE-1]}"
}

report_compare() {
    local a b
    mapfile -t _r < <(ls -1t "$SG_REPORT_DIR"/audit-*.txt "$SG_REPORT_DIR"/report-*.txt 2>/dev/null | head -n 2)
    (( ${#_r[@]} == 2 )) || { ui_info "Need at least two reports"; return; }
    b="${_r[0]}"; a="${_r[1]}"
    ui_section "Audit changes: $(basename -- "$a") -> $(basename -- "$b")"
    diff <(grep -E '^ (\[OK\]|\[!!\]|\[XX\]|✔|⚠|✘) ' "$a") <(grep -E '^ (\[OK\]|\[!!\]|\[XX\]|✔|⚠|✘) ' "$b") |
        grep -E '^[<>]' | sed -e "s/^</  ${C_RED}-${C_RESET}/" -e "s/^>/  ${C_GREEN}+${C_RESET}/" || ui_ok "No differences"
}

report_schedule() {
    sg_need_root || return
    ui_section "Scheduled daily checks"
    if [[ -f "$CRON_FILE" ]]; then
        ui_info "Current schedule:"; grep -v '^#' "$CRON_FILE" | sed 's/^/  /'
        if ui_confirm "Remove the schedule?"; then rm -f -- "$CRON_FILE"; ui_ok "Removed"; sg_audit "cron schedule removed"; fi
        return
    fi
    local bin; bin=$(command -v srvguard || printf '%s/srvguard' "$SG_HOME")
    ui_prompt "Daily run time (HH:MM)" "06:15"
    [[ "$UI_INPUT" =~ ^([01][0-9]|2[0-3]):([0-5][0-9])$ ]] || { ui_fail "Invalid time"; return; }
    local h="${BASH_REMATCH[1]#0}" m="${BASH_REMATCH[2]#0}"
    sg_write_file "$CRON_FILE" 644 <<EOF
# Managed by srvguard: daily report (audit, ssh, fail2ban, integrity, disk)
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
${m:-0} ${h:-0} * * * root nice -n 15 $bin report --quiet >/dev/null 2>&1
EOF
    ui_ok "Daily report scheduled at $UI_INPUT (reports in $SG_REPORT_DIR, summary in syslog)"
    sg_audit "cron schedule created $UI_INPUT"
}

report_menu() {
    while true; do
        ui_clear; ui_header "Reports" "Saved in $SG_REPORT_DIR"
        ui_menu "Reports" "1|Generate full report now" "2|List reports" "3|View a report" \
            "4|Compare last two audits" "5|Schedule daily report (cron)"
        case "$UI_CHOICE" in
            1) ui_info "Generating report (audit, SSH, fail2ban, integrity, disk)..."; report_generate --quiet; report_list ;;
            2) report_list ;;
            3) report_view ;;
            4) report_compare ;;
            5) report_schedule ;;
            0|q|Q) return ;;
            *) ui_warn "Invalid option" ;;
        esac
        ui_pause
    done
}
