# shellcheck shell=bash
# ---------------------------------------------------------------------------
# srvguard - SSH login analysis (auth.log or journald).
# Normalises sshd log lines into TSV:  type ts user ip method count
#   type = ok | fail | invalid
# ---------------------------------------------------------------------------

SSH_SCOPE="current"   # current | all  (all = include rotated / compressed logs)

# Raw sshd log lines, oldest first.
ssh_log_raw() {
    local f files=()
    if [[ -n "${SG_AUTH_LOG:-}" ]]; then
        cat -- "$SG_AUTH_LOG"; return
    fi
    if [[ -r /var/log/auth.log ]]; then
        if [[ "$SSH_SCOPE" == "all" ]]; then
            # oldest rotation first: auth.log.4.gz ... auth.log.1 auth.log
            while IFS= read -r f; do files+=("$f"); done < <(ls -1 /var/log/auth.log* 2>/dev/null | sort -t. -k3,3rn)
            for f in "${files[@]}"; do
                [[ "$f" == /var/log/auth.log ]] && continue
                zcat -f -- "$f" 2>/dev/null
            done
        fi
        grep -E 'sshd(-session)?\[' /var/log/auth.log 2>/dev/null
    elif has_cmd journalctl; then
        local since=(--since "-7d")
        [[ "$SSH_SCOPE" == "all" ]] && since=()
        journalctl -q --no-pager -o short-iso "${since[@]}" _COMM=sshd _COMM=sshd-session 2>/dev/null
    fi
}

ssh_log_available() {
    [[ -n "${SG_AUTH_LOG:-}" || -r /var/log/auth.log ]] && return 0
    if has_cmd journalctl && journalctl -q -n1 _COMM=sshd >/dev/null 2>&1; then return 0; fi
    ui_fail "No readable SSH log (need /var/log/auth.log or journal access). Try: sudo srvguard"
    return 1
}

# POSIX awk (works with mawk). Emits normalised TSV.
SSH_AWK='
{
    if ($1 ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T/) ts = substr($1,1,10) " " substr($1,12,8)
    else ts = $1 " " $2 " " $3
    msg = $0
    if (!sub(/^.*sshd(-session)?\[[0-9]+\]: /, "", msg)) next
    rep = 1
    if (msg ~ /^message repeated [0-9]+ times: \[ /) {
        split(msg, r, " "); rep = r[3] + 0
        sub(/^message repeated [0-9]+ times: \[ /, "", msg); sub(/ *\]$/, "", msg)
    }
    n = split(msg, f, " ")
    type = ""; user = "-"; ip = "-"; method = "-"
    if (msg ~ /^Accepted /) {
        type = "ok"; method = f[2]; user = f[4]
    } else if (msg ~ /^Failed (password|publickey|none|keyboard-interactive)/) {
        type = "fail"; method = f[2]
        if (f[4] == "invalid" && f[5] == "user") { type = "invalid"; user = (f[6] == "from") ? "(empty)" : f[6] } else user = f[4]
    } else if (msg ~ /^Invalid user /) {
        type = "invalid"; user = (f[3] == "from") ? "(empty)" : f[3]; method = "probe"
    } else next
    for (i = 1; i < n; i++) if (f[i] == "from") { ip = f[i+1] }
    if (ip !~ /^[0-9A-Fa-f.:]+$/) ip = "?"
    if (user != "(empty)") gsub(/[^A-Za-z0-9._@-]/, "?", user)
    if (length(user) > 32) user = substr(user, 1, 32) "~"
    printf "%s\t%s\t%s\t%s\t%s\t%d\n", type, ts, user, ip, method, rep
}'

# Parsed events (cached per call chain in a temp file for speed).
SSH_PARSED=''
ssh_parse() {
    if [[ -z "$SSH_PARSED" || ! -f "$SSH_PARSED" ]]; then
        SSH_PARSED=$(mktemp "${TMPDIR:-/tmp}/srvguard-ssh.XXXXXX")
        ssh_log_raw | awk "$SSH_AWK" > "$SSH_PARSED"
    fi
}
ssh_reset() { [[ -n "$SSH_PARSED" ]] && rm -f -- "$SSH_PARSED"; SSH_PARSED=''; }

# "Invalid user X from IP" (probe) is usually followed by "Failed password for
# invalid user X from IP" for the SAME attempt. De-duplicate in stream order.
ssh_attempts() {  # TSV: ts user ip count
    awk -F'\t' '
        $1=="fail" {print $2"\t"$3"\t"$4"\t"$6; next}
        $1=="invalid" && $5=="probe" {k=$4"|"$3; pend[k]++; print $2"\t"$3"\t"$4"\t"$6; next}
        $1=="invalid" {k=$4"|"$3; if (pend[k]>0) {pend[k]--; next} print $2"\t"$3"\t"$4"\t"$6}' "$SSH_PARSED"
}

ssh_banned_set() {
    has_cmd fail2ban-client && sg_is_root || return 0
    local j
    for j in $(timeout 5 fail2ban-client status 2>/dev/null | sed -n 's/.*Jail list:[[:space:]]*//p' | tr ',' ' '); do
        timeout 5 fail2ban-client status "$j" 2>/dev/null | sed -n 's/.*Banned IP list:[[:space:]]*//p'
    done | tr ' ' '\n' | grep . | sort -u
}

ssh_successful() {
    local n="${1:-$SG_SSH_ROWS}"
    ui_section "Successful SSH logins (last $n)"
    local rows; rows=$(awk -F'\t' '$1=="ok"' "$SSH_PARSED" | tail -n "$n")
    [[ -z "$rows" ]] && { ui_info "No successful logins found in the selected logs"; return; }
    { printf 'TIME\tUSER\tFROM\tMETHOD\n'; awk -F'\t' '{print $2"\t"$3"\t"$4"\t"$5}' <<<"$rows"; } | ui_table
}

ssh_failed() {
    local n="${1:-$SG_SSH_ROWS}"
    ui_section "Failed SSH attempts (last $n)"
    local rows; rows=$(ssh_attempts | tail -n "$n")
    [[ -z "$rows" ]] && { ui_ok "No failed attempts found"; return; }
    { printf 'TIME\tUSER\tFROM\tx\n'; cat <<<"$rows"; } | ui_table
}

ssh_top_ips() {
    local n="${1:-15}" banned
    ui_section "Top attacking IPs"
    banned=$(ssh_banned_set)
    local rows; rows=$(ssh_attempts | awk -F'\t' '{c[$3]+=$4; if(!($3 in f)) f[$3]=$1; l[$3]=$1}
        END{for(i in c) printf "%d\t%s\t%s\t%s\n", c[i], i, f[i], l[i]}' | sort -t$'\t' -k1,1rn | head -n "$n")
    [[ -z "$rows" ]] && { ui_ok "No attackers found"; return; }
    { printf 'ATTEMPTS\tIP\tFIRST SEEN\tLAST SEEN\tFAIL2BAN\n'
      while IFS=$'\t' read -r c ip first last; do
          local st="-"; grep -qxF -- "$ip" <<<"$banned" && st="BANNED"
          printf '%s\t%s\t%s\t%s\t%s\n' "$c" "$ip" "$first" "$last" "$st"
      done <<<"$rows"
    } | ui_table
}

ssh_top_users() {
    local n="${1:-15}"
    ui_section "Most targeted usernames"
    local rows; rows=$(ssh_attempts | awk -F'\t' '{c[$2]+=$4} END{for(u in c) printf "%d\t%s\n", c[u], u}' | sort -rn | head -n "$n")
    [[ -z "$rows" ]] && { ui_ok "None"; return; }
    { printf 'ATTEMPTS\tUSERNAME\tEXISTS ON SYSTEM\n'
      while IFS=$'\t' read -r c u; do
          local ex="no"; getent passwd "$u" >/dev/null 2>&1 && ex="YES"
          printf '%s\t%s\t%s\n' "$c" "$u" "$ex"
      done <<<"$rows"
    } | ui_table
}

ssh_summary() {
    local ok fails uips ips users suspicious
    ui_section "SSH summary ($SSH_SCOPE logs)"
    ok=$(awk -F'\t' '$1=="ok"' "$SSH_PARSED" | grep -c .)
    fails=$(ssh_attempts | awk -F'\t' '{s+=$4} END{print s+0}')
    uips=$(ssh_attempts | cut -f3 | sort -u | grep -c .)
    ips=$(awk -F'\t' '$1=="ok"{print $4}' "$SSH_PARSED" | sort -u | tr '\n' ' ')
    users=$(awk -F'\t' '$1=="ok"{print $3}' "$SSH_PARSED" | sort -u | tr '\n' ' ')
    ui_kv "Successful logins" "$ok"
    ui_kv "Login users" "${users:--}"
    ui_kv "Login source IPs" "${ips:--}"
    ui_kv "Failed attempts" "$fails from $uips unique IPs"
    # Successful logins from IPs that also brute-forced: possible compromise.
    suspicious=$(awk -F'\t' 'NR==FNR{b[$3]+=$4; next} $1=="ok"{ok[$4]=$3}
        END{for(i in ok) if (b[i]>=5) printf "%s (user %s, %d failures)\n", i, ok[i], b[i]}' <(ssh_attempts) "$SSH_PARSED")
    if [[ -n "$suspicious" ]]; then
        ui_fail "Successful login from IPs with many failures (possible brute-force success!):"
        sed 's/^/     /' <<<"$suspicious"
    else
        ui_ok "No successful login from a brute-forcing IP"
    fi
    local rootok; rootok=$(awk -F'\t' '$1=="ok" && $3=="root"' "$SSH_PARSED" | grep -c .)
    (( rootok > 0 )) && ui_warn "Direct root logins: $rootok (prefer a sudo user)"
    local pw; pw=$(awk -F'\t' '$1=="ok" && $5=="password"' "$SSH_PARSED" | grep -c .)
    (( pw > 0 )) && ui_warn "Password-based logins: $pw (prefer SSH keys)"
}

ssh_per_day() {
    ui_section "Activity per day"
    # merge successes (from parsed) and de-duplicated attempts, keyed by day
    { printf 'DAY\tSUCCESS\tFAILED\tGRAPH (failed)\n'
      { awk -F'\t' '$1=="ok"{print "ok\t"$2"\t1"}' "$SSH_PARSED"; ssh_attempts | awk -F'\t' '{print "bad\t"$1"\t"$4}'; } |
      sort -t$'\t' -k2,2 -s |
      awk -F'\t' -v B="$BAR_FULL" '{split($2,d," "); day=(d[1] ~ /-/)? d[1] : d[1]" "d[2];
                   if(!(day in seen)){seen[day]=1; order[++n]=day}
                   if($1=="ok") ok[day]+=$3; else bad[day]+=$3; if (bad[day]>mx) mx=bad[day]}
                  END{for(i=1;i<=n;i++){ day=order[i]; len=(mx>0)? int(bad[day]*30/mx) : 0; g="";
                      for(j=0;j<len;j++) g=g B; printf "%s\t%d\t%d\t%s\n", day, ok[day], bad[day], g }}' | tail -n 14
    } | ui_table
}

ssh_lookup_ip() {
    ui_prompt "IP address to look up" || return
    valid_ip "$UI_INPUT" || { ui_fail "Invalid IP"; return; }
    local ip="$UI_INPUT"
    ui_section "Events for $ip"
    { printf 'TYPE\tTIME\tUSER\tMETHOD\tx\n'
      awk -F'\t' -v ip="$ip" '$4==ip{print $1"\t"$2"\t"$3"\t"$5"\t"$6}' "$SSH_PARSED" | tail -n 40
    } | ui_table
    ssh_banned_set | grep -qxF -- "$ip" && ui_info "$ip is currently banned by fail2ban"
}

ssh_sessions() {
    ui_section "Currently logged in"
    who -u 2>/dev/null | sg_clean | sed 's/^/  /'
    ui_section "Last logins (wtmp)"
    if has_cmd last; then last -n 15 -w -a 2>/dev/null | grep -v '^$' | sg_clean | sed 's/^/  /'
    else ui_info "'last' not available"; fi
    if sg_is_root && has_cmd lastb; then
        ui_section "Last failed logins (btmp)"
        lastb -n 10 -w -a 2>/dev/null | grep -v '^$' | sg_clean | sed 's/^/  /'
    fi
}

# Non-interactive report used by CLI and reports.
ssh_report() {
    ssh_log_available || return 1
    ssh_reset; ssh_parse
    ssh_summary; ssh_successful 10; ssh_top_ips 10; ssh_top_users 10
    ssh_reset
}

ssh_menu() {
    ssh_log_available || { ui_pause; return; }
    while true; do
        ui_clear; ui_header "SSH Login Analysis" "Source: $( [[ -r /var/log/auth.log || -n ${SG_AUTH_LOG:-} ]] && echo "${SG_AUTH_LOG:-/var/log/auth.log}" || echo journald ) $S_DOT scope: $SSH_SCOPE logs"
        ui_menu "SSH logs" \
            "1|Summary & alerts" "2|Successful logins" "3|Failed attempts" "4|Top attacking IPs" \
            "5|Most targeted usernames" "6|Activity per day" "7|Look up an IP" "8|Sessions & last logins" \
            "9|Toggle scope (current / all rotated logs)"
        ssh_reset
        case "$UI_CHOICE" in
            1) ssh_parse; ssh_summary ;;
            2) ssh_parse; ui_prompt "How many rows" "$SG_SSH_ROWS"; valid_int "$UI_INPUT" || UI_INPUT=$SG_SSH_ROWS; ssh_successful "$UI_INPUT" | ui_page ;;
            3) ssh_parse; ui_prompt "How many rows" "$SG_SSH_ROWS"; valid_int "$UI_INPUT" || UI_INPUT=$SG_SSH_ROWS; ssh_failed "$UI_INPUT" | ui_page ;;
            4) ssh_parse; ssh_top_ips 20 ;;
            5) ssh_parse; ssh_top_users 20 ;;
            6) ssh_parse; ssh_per_day ;;
            7) ssh_parse; ssh_lookup_ip ;;
            8) ssh_sessions | ui_page ;;
            9) [[ "$SSH_SCOPE" == current ]] && SSH_SCOPE=all || SSH_SCOPE=current; continue ;;
            0|q|Q) ssh_reset; return ;;
            *) ui_warn "Invalid option" ;;
        esac
        ssh_reset
        ui_pause
    done
}
