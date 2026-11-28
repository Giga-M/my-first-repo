# shellcheck shell=bash
# ---------------------------------------------------------------------------
# srvguard - Search: files, file contents, logs, packages.
# User input is always passed as data (after -- / -e), never evaluated.
# ---------------------------------------------------------------------------

src_limit() { head -n "$SG_MAX_RESULTS"; }

src_by_name() {
    ui_prompt "File name pattern (wildcards ok, e.g. *.conf or nginx*)" || return
    local pat="$UI_INPUT"; valid_pattern "$pat" || { ui_fail "Invalid pattern"; return; }
    fs_ask_dir "Search in directory" "/" || return
    ui_section "Files matching '$pat' in $FS_DIR (max $SG_MAX_RESULTS)"
    if has_cmd plocate && [[ "$pat" != */* ]] && ui_confirm "Use fast 'locate' index (may be up to a day old)?"; then
        plocate -i -l "$SG_MAX_RESULTS" -- "$pat" 2>/dev/null | grep -F -- "$FS_DIR" | sg_clean | sed 's/^/  /'
        return
    fi
    sg_low find "$FS_DIR" -xdev -iname "$pat" -printf '%TY-%Tm-%Td\t%s\t%p\n' 2>/dev/null | src_limit | sg_clean |
        while IFS=$'\t' read -r d s p; do printf '  %s  %8s  %s\n' "$d" "$(human_bytes "$s")" "$p"; done
}

src_content() {
    ui_prompt "Text to search for" || return
    local pat="$UI_INPUT"; valid_pattern "$pat" || { ui_fail "Invalid search text"; return; }
    fs_ask_dir "Search in directory" "/etc" || return
    local mode=-F
    ui_confirm "Treat as regular expression? (default: plain text)" && mode=-E
    local ci=()
    ui_confirm "Case-insensitive?" && ci=(-i)
    ui_section "Files in $FS_DIR containing '$pat'"
    # skip binaries and files > 10MB to protect a small server
    sg_low find "$FS_DIR" -xdev -type f -size -10M -print0 2>/dev/null |
        sg_low xargs -0 -r grep -I -n -s -H --color=never "$mode" "${ci[@]}" -m 3 -e "$pat" -- 2>/dev/null |
        src_limit | sg_clean | awk -v c="$C_CYAN" -v r="$C_RESET" -F: '{f=$1; l=$2; $1=""; $2=""; t=substr($0,3); printf "  %s%s:%s%s  %s\n", c, f, l, r, substr(t,1,120)}' | ui_page
}

src_logs() {
    ui_prompt "Text to search in logs" || return
    local pat="$UI_INPUT"; valid_pattern "$pat" || { ui_fail "Invalid search text"; return; }
    ui_menu "Where" "1|System journal (journalctl)" "2|/var/log files (incl. rotated .gz)" "3|Both"
    local w="$UI_CHOICE"
    [[ "$w" =~ ^[123]$ ]] || return
    local since=()
    if [[ "$w" == 1 || "$w" == 3 ]]; then
        ui_prompt "Journal since (e.g. today, -2h, 2026-01-01; empty = all)" "-7d"
        [[ -n "$UI_INPUT" && "$UI_INPUT" =~ ^[A-Za-z0-9:\ +-]+$ ]] && since=(--since "$UI_INPUT")
    fi
    {
    if [[ "$w" == 1 || "$w" == 3 ]] && has_cmd journalctl; then
        ui_section "Journal"
        journalctl --no-pager -q -o short-iso "${since[@]}" -g "$pat" 2>/dev/null | tail -n "$SG_MAX_RESULTS" | sg_clean | sed 's/^/  /'
    fi
    if [[ "$w" == 2 || "$w" == 3 ]]; then
        ui_section "/var/log"
        sg_low find /var/log -xdev -type f -readable \( -name '*.log' -o -name '*.log.[0-9]*' -o -name 'syslog*' -o -name 'messages*' -o -name 'auth.log*' -o -name 'kern.log*' \) -print0 2>/dev/null |
            sg_low xargs -0 -r zgrep -H -F -i -s -- "$pat" 2>/dev/null | tail -n "$SG_MAX_RESULTS" | cut -c1-200 | sg_clean | sed 's/^/  /'
    fi
    } | ui_page
}

src_by_attr() {
    fs_ask_dir "Search in directory" "/" || return
    ui_menu "Find files by" "1|Owner (user)" "2|Permission (e.g. 777)" "3|SUID/SGID" "4|Size larger than (MB)" "5|No owner (orphaned)" "6|Executable files"
    local args=()
    case "$UI_CHOICE" in
        1) ui_prompt "Username" || return; valid_username "$UI_INPUT" && id -- "$UI_INPUT" >/dev/null 2>&1 || { ui_fail "No such user"; return; }; args=(-user "$UI_INPUT") ;;
        2) ui_prompt "Mode (octal)" 777 || return; [[ "$UI_INPUT" =~ ^[0-7]{3,4}$ ]] || { ui_fail "Invalid mode"; return; }; args=(-perm "$UI_INPUT") ;;
        3) args=( \( -perm -4000 -o -perm -2000 \) ) ;;
        4) ui_prompt "Size MB" 100 || return; valid_int "$UI_INPUT" || return; args=(-size +"$UI_INPUT"M) ;;
        5) args=( \( -nouser -o -nogroup \) ) ;;
        6) args=(-perm /111) ;;
        *) return ;;
    esac
    ui_section "Results (max $SG_MAX_RESULTS)"
    sg_low find "$FS_DIR" -xdev -type f "${args[@]}" -printf '%m\t%u:%g\t%s\t%p\n' 2>/dev/null | src_limit | sg_clean |
        while IFS=$'\t' read -r m o s p; do printf '  %4s  %-16s %8s  %s\n' "$m" "$o" "$(human_bytes "$s")" "$p"; done | ui_page
}

src_package() {
    ui_menu "Package search" "1|Which package owns a file" "2|Which package provides a command" "3|Files installed by a package"
    case "$UI_CHOICE" in
        1) ui_prompt "Full file path" || return; valid_pattern "$UI_INPUT" || return
           dpkg -S -- "$UI_INPUT" 2>&1 | sg_clean | sed 's/^/  /' ;;
        2) ui_prompt "Command name" || return; [[ "$UI_INPUT" =~ ^[A-Za-z0-9._+-]+$ ]] || { ui_fail "Invalid"; return; }
           local p; p=$(command -v -- "$UI_INPUT")
           if [[ -n "$p" ]]; then ui_kv "Path" "$p"; dpkg -S -- "$(readlink -f -- "$p")" 2>/dev/null | sed 's/^/  /'
           else ui_info "Not installed."; [[ -x /usr/lib/command-not-found ]] && /usr/lib/command-not-found -- "$UI_INPUT" 2>&1 | sed 's/^/  /'; fi ;;
        3) ui_prompt "Package name" || return; [[ "$UI_INPUT" =~ ^[a-z0-9][a-z0-9.+-]+$ ]] || { ui_fail "Invalid"; return; }
           dpkg -L -- "$UI_INPUT" 2>&1 | sg_clean | ui_page ;;
    esac
}

src_menu() {
    while true; do
        ui_clear; ui_header "Search" "Files, contents, logs and packages"
        ui_menu "Search" \
            "1|Find files by name" "2|Search text inside files" "3|Search logs" \
            "4|Find files by owner/permission/size" "5|Recently modified files" "6|Package & command lookup"
        case "$UI_CHOICE" in
            1) src_by_name ;;
            2) src_content ;;
            3) src_logs ;;
            4) src_by_attr ;;
            5) fs_recent ;;
            6) src_package ;;
            0|q|Q) return ;;
            *) ui_warn "Invalid option" ;;
        esac
        ui_pause
    done
}
