# shellcheck shell=bash
# ---------------------------------------------------------------------------
# srvguard - System dashboard, live monitor and process management.
# All metrics come from /proc where possible (cheap on small servers).
# ---------------------------------------------------------------------------

# CPU usage % sampled over a short interval from /proc/stat.
sys_cpu_pct() {
    local interval="${1:-0.3}" a b
    read -r -a a < /proc/stat
    sleep "$interval"
    read -r -a b < /proc/stat
    awk -v a="${a[*]:1:8}" -v b="${b[*]:1:8}" 'BEGIN{
        n=split(a,x," "); split(b,y," ");
        for(i=1;i<=n;i++){ta+=x[i]; tb+=y[i]}
        idle=(y[4]+y[5])-(x[4]+x[5]); tot=tb-ta;
        if(tot<=0){print 0; exit} printf "%d\n", (100*(tot-idle)/tot)+0.5 }'
}

# Prints: mem_total_kb mem_avail_kb swap_total_kb swap_free_kb
sys_mem() {
    awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} /^SwapTotal:/{st=$2} /^SwapFree:/{sf=$2}
         END{print t+0, a+0, st+0, sf+0}' /proc/meminfo
}

sys_os_name() {
    awk -F= '$1=="PRETTY_NAME"{gsub(/"/,"",$2); print $2}' /etc/os-release 2>/dev/null || uname -s
}

sys_uptime() {
    local s d h m
    read -r s _ < /proc/uptime; s=${s%.*}
    d=$(( s / 86400 )); h=$(( s % 86400 / 3600 )); m=$(( s % 3600 / 60 ))
    printf '%dd %dh %dm' "$d" "$h" "$m"
}

# Pending updates "total security" with caching (apt-check is slow Python).
sys_update_counts() {
    local cache="$SG_STATE_DIR/updates.cache" age out
    if [[ -f "$cache" ]]; then
        age=$(( $(date +%s) - $(stat -c %Y -- "$cache") ))
        if (( age < SG_UPDATE_CACHE_MIN * 60 )); then
            out=$(<"$cache"); [[ "$out" =~ ^[0-9]+\ [0-9]+$ ]] && { echo "$out"; return; }
        fi
    fi
    [[ "${1:-}" == "--cached-only" ]] && { echo "? ?"; return; }
    if [[ -x /usr/lib/update-notifier/apt-check ]]; then
        out=$(/usr/lib/update-notifier/apt-check 2>&1 >/dev/null | tr ';' ' ')
    fi
    if ! [[ "${out:-}" =~ ^[0-9]+\ [0-9]+$ ]]; then
        local sim; sim=$(apt-get -s -o Debug::NoLocking=1 upgrade 2>/dev/null | grep '^Inst ')
        out="$(grep -c . <<<"$sim" | sed 's/^$/0/') $(grep -ci 'security' <<<"$sim")"
        [[ -z "$sim" ]] && out="0 0"
    fi
    echo "$out" > "$cache" 2>/dev/null
    echo "$out"
}

sys_failed_units() {
    has_systemd || { echo "-"; return; }
    systemctl list-units --state=failed --no-legend --plain 2>/dev/null | grep -c .
}

# Count of failed SSH auth attempts in the current auth log (cheap grep).
sys_ssh_fail_count() {
    local f="${SG_AUTH_LOG:-/var/log/auth.log}"
    if [[ -r "$f" ]]; then
        grep -cE 'sshd(-session)?\[[0-9]+\]: (Failed|Invalid user)' -- "$f"
    else
        echo "?"
    fi
}

sys_f2b_banned_total() {
    has_cmd fail2ban-client && sg_is_root || { echo "-"; return; }
    local jails j n total=0
    jails=$(timeout 5 fail2ban-client status 2>/dev/null | sed -n 's/.*Jail list:[[:space:]]*//p' | tr ',' ' ')
    [[ -z "$jails" ]] && { echo "off"; return; }
    for j in $jails; do
        n=$(timeout 5 fail2ban-client status "$j" 2>/dev/null | awk -F: '/Currently banned/{gsub(/ /,"",$2); print $2}')
        total=$(( total + ${n:-0} ))
    done
    echo "$total"
}

# Short one-line health strip used on the main menu (must stay cheap).
sys_quick_strip() {
    local cpu mt ma st sf mp dp upd sec rb=''
    cpu=$(sys_cpu_pct 0.2)
    read -r mt ma st sf < <(sys_mem)
    mp=$(( mt > 0 ? (mt - ma) * 100 / mt : 0 ))
    dp=$(df -P / 2>/dev/null | awk 'NR==2{gsub(/%/,"",$5); print $5}')
    read -r upd sec < <(sys_update_counts --cached-only)
    printf '  %sCPU%s %s %s%3s%%%s   %sMEM%s %s %s%3s%%%s   %sDISK /%s %s %s%3s%%%s\n' \
        "$C_GRAY" "$C_RESET" "$(ui_bar "$cpu" 10)" "$(ui_pct_color "$cpu")" "$cpu" "$C_RESET" \
        "$C_GRAY" "$C_RESET" "$(ui_bar "$mp" 10)" "$(ui_pct_color "$mp")" "$mp" "$C_RESET" \
        "$C_GRAY" "$C_RESET" "$(ui_bar "${dp:-0}" 10)" "$(ui_pct_color "${dp:-0}")" "${dp:-0}" "$C_RESET"
    [[ -f /var/run/reboot-required ]] && rb="  ${C_RED}${S_FAIL} reboot required${C_RESET}"
    local updtxt="${C_GRAY}updates: run check${C_RESET}"
    if [[ "$upd" != "?" ]]; then
        if (( sec > 0 )); then updtxt="${C_RED}${S_WARN} ${sec} security / ${upd} updates${C_RESET}"
        elif (( upd > 0 )); then updtxt="${C_YELLOW}${S_INFO} ${upd} updates${C_RESET}"
        else updtxt="${C_GREEN}${S_OK} system up to date${C_RESET}"; fi
    fi
    printf '  %s  %s%s %s up %s%s\n' "$updtxt" "$C_GRAY" "$S_DOT" "$(hostname)" "$(sys_uptime)" "$C_RESET$rb"
}

sys_dashboard() {
    local cpu cores l1 l5 l15 mt ma st sf mp sp lc
    ui_header "System Dashboard" "$(hostname) $S_DOT $(sys_os_name) $S_DOT kernel $(uname -r) $S_DOT $(date '+%F %T')"

    ui_section "Resources"
    cpu=$(sys_cpu_pct 0.4); cores=$(nproc 2>/dev/null || echo 1)
    read -r l1 l5 l15 _ < /proc/loadavg
    read -r mt ma st sf < <(sys_mem)
    mp=$(( mt > 0 ? (mt - ma) * 100 / mt : 0 ))
    sp=$(( st > 0 ? (st - sf) * 100 / st : 0 ))
    ui_meter "CPU" "$cpu" "$cores core(s)"
    ui_meter "Memory" "$mp" "$(( (mt - ma) / 1024 ))M / $(( mt / 1024 ))M used"
    if (( st > 0 )); then ui_meter "Swap" "$sp" "$(( (st - sf) / 1024 ))M / $(( st / 1024 ))M used"
    else ui_kv "Swap" "${C_YELLOW}none configured${C_RESET} ${C_GRAY}(consider a small swapfile on low-RAM servers)${C_RESET}"; fi
    lc=$(awk -v l="$l1" -v c="$cores" 'BEGIN{print (l>c)?"hi":"ok"}')
    if [[ "$lc" == "hi" ]]; then ui_kv "Load (1/5/15)" "${C_RED}$l1${C_RESET} $l5 $l15"
    else ui_kv "Load (1/5/15)" "${C_GREEN}$l1${C_RESET} $l5 $l15"; fi
    ui_kv "Uptime" "$(sys_uptime)"
    ui_kv "Processes" "$(ps -e --no-headers 2>/dev/null | wc -l) total, $(awk '{print $4}' /proc/loadavg) running/total"

    ui_section "Disks"
    df -P -T -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null | awk 'NR>1{gsub(/%/,"",$6); print $7, $6, $5, $4}' |
    while read -r mnt pct avail used; do
        ui_meter "$mnt" "$pct" "$(human_bytes $(( used * 1024 ))) used, $(human_bytes $(( avail * 1024 ))) free"
    done
    df -P -i -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null | awk 'NR>1{gsub(/%/,"",$5); if ($5+0 >= 80) print $6, $5}' |
    while read -r mnt pct; do ui_warn "Inodes on $mnt at ${pct}% used"; done

    ui_section "Security & Maintenance"
    local upd sec fails banned failed
    read -r upd sec < <(sys_update_counts)
    if [[ "$upd" == "?" ]]; then ui_info "Pending updates: unknown"
    elif (( sec > 0 )); then ui_fail "Pending updates: $upd ($sec security)"
    elif (( upd > 0 )); then ui_warn "Pending updates: $upd"
    else ui_ok "System is up to date"; fi
    if [[ -f /var/run/reboot-required ]]; then ui_fail "Reboot required"; else ui_ok "No reboot required"; fi
    fails=$(sys_ssh_fail_count)
    if [[ "$fails" == "?" ]]; then
        if [[ -e "${SG_AUTH_LOG:-/var/log/auth.log}" ]]; then ui_info "SSH failures: auth log not readable (run as root)"
        else ui_info "SSH failures: no auth.log (see SSH menu, uses journald)"; fi
    elif (( fails > 50 )); then ui_warn "SSH failed attempts (current log): $fails"
    else ui_ok "SSH failed attempts (current log): $fails"; fi
    banned=$(sys_f2b_banned_total)
    case "$banned" in
        -)   ui_info "Fail2ban: not installed or not root" ;;
        off) ui_warn "Fail2ban: installed but not running" ;;
        *)   ui_ok "Fail2ban: $banned IP(s) currently banned" ;;
    esac
    failed=$(sys_failed_units)
    if [[ "$failed" == "-" ]]; then ui_info "systemd not available"
    elif (( failed > 0 )); then ui_fail "Failed systemd units: $failed"
    else ui_ok "No failed systemd units"; fi
    ui_kv "Logged-in users" "$(who 2>/dev/null | wc -l)"

    ui_section "Top processes (CPU)"
    { printf 'PID\tUSER\tCPU%%\tMEM%%\tCOMMAND\n'
      ps -eo pid=,user=,pcpu=,pmem=,comm= --sort=-pcpu 2>/dev/null | head -5 | awk '{printf "%s\t%s\t%s\t%s\t%s\n",$1,$2,$3,$4,$5}'
    } | ui_table
}

# Live, low-overhead monitor. q to quit.
sys_monitor() {
    local interval="${1:-3}" key
    valid_int "$interval" && (( interval >= 1 )) || interval=3
    while true; do
        ui_clear
        sys_monitor_frame "$interval"
        printf '\n %sRefreshing every %ss %s press q to quit%s' "$C_GRAY" "$interval" "$S_DOT" "$C_RESET"
        if IFS= read -r -s -n1 -t "$interval" key; then [[ "$key" == [qQ] ]] && break; fi
        [[ -t 0 ]] || break
    done
    echo
}

sys_monitor_frame() {
    local cpu cores mt ma st sf mp sp
    ui_header "Live Monitor" "$(hostname) $S_DOT $(date '+%F %T') $S_DOT up $(sys_uptime)"
    cpu=$(sys_cpu_pct 0.5); cores=$(nproc)
    read -r mt ma st sf < <(sys_mem)
    mp=$(( mt > 0 ? (mt - ma) * 100 / mt : 0 )); sp=$(( st > 0 ? (st - sf) * 100 / st : 0 ))
    echo
    ui_meter "CPU" "$cpu" "load $(cut -d' ' -f1-3 /proc/loadavg) / $cores cores"
    ui_meter "Memory" "$mp" "$(( (mt - ma) / 1024 ))M / $(( mt / 1024 ))M"
    (( st > 0 )) && ui_meter "Swap" "$sp" "$(( (st - sf) / 1024 ))M / $(( st / 1024 ))M"
    df -P -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null | awk 'NR>1{gsub(/%/,"",$5); print $6, $5}' |
        while read -r m p; do ui_meter "$m" "$p"; done
    ui_section "Network (bytes/s)"
    sys_net_rates 1
    ui_section "Top processes"
    { printf 'PID\tUSER\tCPU%%\tMEM%%\tCOMMAND\n'
      ps -eo pid=,user=,pcpu=,pmem=,comm= --sort=-pcpu | head -8 | awk '{printf "%s\t%s\t%s\t%s\t%s\n",$1,$2,$3,$4,$5}'
    } | ui_table
}

# RX/TX rate per interface over N seconds.
sys_net_rates() {
    local t="${1:-1}" a b
    a=$(awk -F'[: ]+' 'NR>2{print $2, $3, $11}' /proc/net/dev)
    sleep "$t"
    b=$(awk -F'[: ]+' 'NR>2{print $2, $3, $11}' /proc/net/dev)
    { printf 'IFACE\tRX/s\tTX/s\n'
      awk -v t="$t" 'NR==FNR{rx[$1]=$2; tx[$1]=$3; next}
          $1!="lo" && ($1 in rx){printf "%s\t%d\t%d\n", $1, ($2-rx[$1])/t, ($3-tx[$1])/t}' \
          <(echo "$a") <(echo "$b") |
      while IFS=$'\t' read -r i r x; do printf '%s\t%s\t%s\n' "$i" "$(human_bytes "$r")" "$(human_bytes "$x")"; done
    } | ui_table
}

# --- Processes -------------------------------------------------------------
proc_top() {
    local sort="${1:-pcpu}" n="${2:-15}"
    { printf 'PID\tPPID\tUSER\tCPU%%\tMEM%%\tRSS\tSTART\tCOMMAND\n'
      ps -eo pid=,ppid=,user=,pcpu=,pmem=,rss=,start=,args= --sort=-"$sort" 2>/dev/null | head -n "$n" |
        awk '{rss=$6; c=""; for(i=8;i<=NF;i++) c=c" "$i; c=substr(c,2,60);
              printf "%s\t%s\t%s\t%s\t%s\t%dM\t%s\t%s\n",$1,$2,$3,$4,$5,rss/1024,$7,c}'
    } | ui_table
}

proc_find() {
    ui_prompt "Process name or pattern" || return
    valid_pattern "$UI_INPUT" || { ui_fail "Invalid pattern"; return; }
    { printf 'PID\tUSER\tCOMMAND\n'
      pgrep -a -f -- "$UI_INPUT" 2>/dev/null | grep -v "^$$ " | while read -r pid cmd; do
          printf '%s\t%s\t%s\n' "$pid" "$(ps -o user= -p "$pid" 2>/dev/null)" "${cmd:0:70}"
      done
    } | ui_table
}

proc_kill() {
    ui_prompt "PID to terminate" || return
    local pid="$UI_INPUT"
    valid_int "$pid" || { ui_fail "Invalid PID"; return; }
    if (( pid <= 1 )) || [[ "$pid" == "$$" || "$pid" == "$PPID" ]]; then
        ui_fail "Refusing to kill PID $pid (init or this session)."; return
    fi
    if ! ps -p "$pid" >/dev/null 2>&1; then ui_fail "No such process"; return; fi
    ps -o pid,user,pcpu,pmem,etime,args -p "$pid" | sg_clean | sed 's/^/  /'
    local comm; comm=$(ps -o comm= -p "$pid")
    if [[ "$comm" =~ ^(sshd|sshd-session|systemd|systemd-journal|dbus-daemon|init)$ ]]; then
        ui_confirm_word "'$comm' is a critical process. Killing it may lock you out." "kill" || return
    else
        ui_confirm "Send SIGTERM to $pid ($comm)?" || return
    fi
    if kill -TERM "$pid" 2>/dev/null; then
        sg_audit "kill TERM pid=$pid comm=$comm"
        local i; for i in 1 2 3 4 5; do ps -p "$pid" >/dev/null 2>&1 || break; sleep 1; done
        if ps -p "$pid" >/dev/null 2>&1; then
            ui_warn "Process still alive after 5s."
            if ui_confirm "Force kill (SIGKILL)?"; then
                kill -KILL "$pid" && sg_audit "kill KILL pid=$pid comm=$comm" && ui_ok "Killed"
            fi
        else
            ui_ok "Process $pid terminated"
        fi
    else
        ui_fail "Could not signal $pid (permission denied?)"
    fi
}

proc_zombies() {
    local z
    z=$(ps -eo pid=,ppid=,stat=,comm= | awk '$3 ~ /Z/')
    if [[ -z "$z" ]]; then ui_ok "No zombie processes"; return; fi
    { printf 'PID\tPPID\tSTAT\tCOMMAND\n'; awk '{printf "%s\t%s\t%s\t%s\n",$1,$2,$3,$4}' <<<"$z"; } | ui_table
    ui_hint "Zombies are cleaned when their parent (PPID) reaps them or exits."
}

proc_oom() {
    ui_section "Out-of-memory kills"
    local out=''
    if has_cmd journalctl; then
        out=$(journalctl -k --no-pager -q -o short-iso 2>/dev/null | grep -iE 'out of memory|oom-kill|killed process' | tail -n 20)
    fi
    [[ -z "$out" ]] && out=$(dmesg -T 2>/dev/null | grep -iE 'out of memory|oom-kill|killed process' | tail -n 20)
    if [[ -z "$out" ]]; then ui_ok "No OOM events found"; else sed 's/^/  /' <<<"$out" | sg_clean; fi
}

sys_menu_processes() {
    while true; do
        ui_clear; ui_header "Processes" "Inspect and control running processes"
        ui_menu "Processes" \
            "1|Top by CPU" "2|Top by memory" "3|Process tree" "4|Find process" \
            "5|Terminate a process" "6|Zombie processes" "7|OOM-kill history"
        case "$UI_CHOICE" in
            1) proc_top pcpu 20 ;;
            2) proc_top rss 20 ;;
            3) if has_cmd pstree; then pstree -pu | head -n 80 | sg_clean; else ps -ejH -o pid,user,args | cut -c1-120 | head -n 80 | sg_clean; fi ;;
            4) proc_find ;;
            5) proc_kill ;;
            6) proc_zombies ;;
            7) proc_oom ;;
            0|q|Q) return ;;
            *) ui_warn "Invalid option" ;;
        esac
        ui_pause
    done
}

sys_menu_dashboard() {
    while true; do
        ui_clear; sys_dashboard
        ui_menu "Dashboard" "1|Refresh" "2|Live monitor" "3|Refresh pending-updates count now"
        case "$UI_CHOICE" in
            1) continue ;;
            2) ui_prompt "Refresh interval in seconds" 3; sys_monitor "$UI_INPUT" ;;
            3) rm -f -- "$SG_STATE_DIR/updates.cache"; sys_update_counts >/dev/null ;;
            0|q|Q) return ;;
        esac
    done
}
