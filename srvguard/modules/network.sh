# shellcheck shell=bash
# ---------------------------------------------------------------------------
# srvguard - Network overview, connections and UFW firewall management.
# All firewall changes include anti-lockout protection for SSH.
# ---------------------------------------------------------------------------

net_overview() {
    ui_section "Interfaces"
    if has_cmd ip; then ip -br -c=never addr 2>/dev/null | sed 's/^/  /' || ip -br addr | sed 's/^/  /'; fi
    ui_section "Routing & DNS"
    ui_kv "Default route" "$(ip route show default 2>/dev/null | head -n1)"
    local dns=""
    if has_cmd resolvectl; then dns=$(resolvectl dns 2>/dev/null | awk -F: 'NF>1 && $2!=""{print $2}' | xargs)
    fi
    [[ -z "$dns" ]] && dns=$(awk '/^nameserver/{print $2}' /etc/resolv.conf 2>/dev/null | xargs)
    ui_kv "DNS servers" "${dns:-unknown}"
    ui_kv "Hostname" "$(hostname -f 2>/dev/null || hostname)"
    ui_section "Traffic since boot"
    { printf 'IFACE\tRX\tTX\n'
      awk -F'[: ]+' 'NR>2 && $2!="lo"{print $2"\t"$3"\t"$11}' /proc/net/dev |
        while IFS=$'\t' read -r i r t; do printf '%s\t%s\t%s\n' "$i" "$(human_bytes "$r")" "$(human_bytes "$t")"; done
    } | ui_table
}

net_listening() {
    ui_section "Listening ports"
    sg_is_root || ui_hint "Run as root to see the owning process of every socket."
    { printf 'PROTO\tADDRESS\tPORT\tEXPOSURE\tPROCESS\n'
      ss -Hltnup 2>/dev/null | awk '{
          a=$5; port=a; sub(/.*:/,"",port); addr=a; sub(/:[^:]*$/,"",addr);
          p=$0; if (match(p, /users:\(\("[^"]+"/)) { p=substr(p, RSTART+9, RLENGTH-10) } else p="-";
          ex=(addr ~ /^(0\.0\.0\.0|\*|\[::\]|::)$/) ? "PUBLIC" : ((addr ~ /^(127\.|\[::1\]|::1)/) ? "local" : "iface");
          printf "%s\t%s\t%s\t%s\t%s\n", $1, addr, port, ex, p }' | sort -t$'\t' -k3,3n -u
    } | ui_table | sed "s/PUBLIC/${C_YELLOW}PUBLIC${C_RESET}/"
}

net_connections() {
    ui_section "Established connections by remote IP (top 15)"
    local est; est=$(ss -Htn state established 2>/dev/null)
    ui_kv "Established TCP" "$(grep -c . <<<"$est")"
    ui_kv "SYN-RECV (half-open)" "$(ss -Htn state syn-recv 2>/dev/null | grep -c .)"
    { printf 'CONNECTIONS\tREMOTE IP\n'
      awk '{a=$4; sub(/:[^:]*$/,"",a); gsub(/^\[|\]$/,"",a); sub(/^::ffff:/,"",a); print a}' <<<"$est" | grep . |
        sort | uniq -c | sort -rn | head -n 15 | awk '{print $1"\t"$2}'
    } | ui_table
    ui_hint "Many connections from one IP can indicate abuse; ban it via Fail2ban > Ban an IP."
}

net_test() {
    ui_menu "Connectivity test" "1|Ping a host" "2|DNS lookup" "3|Check a remote TCP port" "4|Trace route"
    local c="$UI_CHOICE" host port
    [[ "$c" =~ ^[1-4]$ ]] || return
    ui_prompt "Host or IP" "1.1.1.1" || return
    host="$UI_INPUT"; valid_hostname "$host" || { ui_fail "Invalid host"; return; }
    case "$c" in
        1) ping -c 4 -W 2 -- "$host" 2>&1 | sg_clean | sed 's/^/  /' ;;
        2) getent ahosts "$host" | awk '{print "  "$1}' | sort -u ;;
        3) ui_prompt "Port" 443 || return; port="$UI_INPUT"; valid_port "$port" || { ui_fail "Invalid port"; return; }
           if timeout 4 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$host" "$port" 2>/dev/null; then ui_ok "$host:$port is reachable"
           else ui_fail "$host:$port is NOT reachable"; fi ;;
        4) if has_cmd tracepath; then tracepath -m 20 -- "$host" 2>&1 | sg_clean | sed 's/^/  /'
           elif has_cmd traceroute; then traceroute -m 20 -- "$host" 2>&1 | sg_clean | sed 's/^/  /'
           else ui_info "Install 'iputils-tracepath' for this feature"; fi ;;
    esac
}

# --- UFW ---------------------------------------------------------------------
ufw_need() {
    sg_need_root || return 1
    has_cmd ufw || { ui_warn "UFW is not installed. Use 'Set up UFW firewall'."; return 1; }
}

ufw_active() { ufw status 2>/dev/null | grep -q '^Status: active'; }

fw_status() {
    sg_need_root || return
    if has_cmd ufw; then
        ui_section "UFW"
        ufw status verbose 2>&1 | sed 's/^/  /'
    elif has_cmd nft; then
        ui_section "nftables"
        nft list ruleset 2>&1 | head -n 60 | sed 's/^/  /'
    else
        ui_section "iptables"
        iptables -S 2>&1 | head -n 60 | sed 's/^/  /'
    fi
}

fw_rule_spec() {  # prompts port/proto/source; sets FW_SPEC array
    FW_SPEC=()
    ui_prompt "Port or range (e.g. 80, 8000:8100)" || return 1
    local port="$UI_INPUT" proto from
    if [[ "$port" =~ ^([0-9]+):([0-9]+)$ ]]; then
        valid_port "${BASH_REMATCH[1]}" && valid_port "${BASH_REMATCH[2]}" || { ui_fail "Invalid range"; return 1; }
    else
        valid_port "$port" || { ui_fail "Invalid port"; return 1; }
    fi
    ui_prompt "Protocol (tcp/udp/any)" tcp; proto="$UI_INPUT"
    [[ "$proto" =~ ^(tcp|udp|any)$ ]] || { ui_fail "Invalid protocol"; return 1; }
    [[ "$port" == *:* && "$proto" == any ]] && { ui_fail "Port ranges need tcp or udp"; return 1; }
    ui_prompt "Source IP/CIDR (empty = anywhere)" ""; from="$UI_INPUT"
    if [[ -n "$from" ]]; then valid_cidr "$from" || { ui_fail "Invalid source"; return 1; }; fi
    if [[ -n "$from" ]]; then
        FW_SPEC=(from "$from" to any port "$port")
        [[ "$proto" != any ]] && FW_SPEC+=(proto "$proto")
    else
        if [[ "$proto" == any ]]; then FW_SPEC=("$port"); else FW_SPEC=("$port/$proto"); fi
    fi
}

fw_allow() {
    ufw_need || return
    fw_rule_spec || return
    ui_confirm "ufw allow ${FW_SPEC[*]} ?" || return
    ufw allow "${FW_SPEC[@]}" 2>&1 | sed 's/^/  /' && sg_audit "ufw allow ${FW_SPEC[*]}"
}

fw_deny() {
    ufw_need || return
    fw_rule_spec || return
    local p; for p in $(sg_ssh_ports); do
        if [[ " ${FW_SPEC[*]} " == *" $p "* || " ${FW_SPEC[*]} " == *" $p/"* ]]; then
            ui_confirm_word "Port $p is your SSH port! Denying it can lock you out." "deny" || return
        fi
    done
    ui_confirm "ufw deny ${FW_SPEC[*]} ?" || return
    ufw deny "${FW_SPEC[@]}" 2>&1 | sed 's/^/  /' && sg_audit "ufw deny ${FW_SPEC[*]}"
}

fw_delete() {
    ufw_need || return
    ufw status numbered 2>&1 | sed 's/^/  /'
    ui_prompt "Rule number to delete" || return
    valid_int "$UI_INPUT" || { ui_fail "Invalid number"; return; }
    local n="$UI_INPUT" rule p
    rule=$(ufw status numbered | grep -E "^\[ *$n\]")
    [[ -z "$rule" ]] && { ui_fail "No such rule"; return; }
    for p in $(sg_ssh_ports); do
        if grep -qE "^\[ *$n\] +$p(/tcp)?[ (].*(ALLOW|LIMIT)" <<<"$rule"; then
            ui_confirm_word "This rule allows your SSH port $p. Deleting it may lock you out." "delete" || return
        fi
    done
    ui_info "Deleting: $rule"
    ui_confirm "Confirm delete?" || return
    ufw --force delete "$n" 2>&1 | sed 's/^/  /' && sg_audit "ufw delete rule: $rule"
}

fw_setup() {
    sg_need_root || return
    ui_section "UFW firewall setup (anti-lockout)"
    if ! has_cmd ufw; then
        ui_confirm "Install ufw?" || return
        sg_lock || return; apt-get install -y ufw 2>&1 | tail -n 2 | sed 's/^/  /'; sg_unlock
        has_cmd ufw || { ui_fail "Install failed"; return; }
        sg_audit "installed ufw"
    fi
    local ports p extra=() me
    ports=$(sg_ssh_ports); me=$(sg_my_ip)
    ui_info "Detected SSH port(s): $ports (will be allowed with rate limiting)"
    [[ -n "$me" ]] && ui_info "Your current IP: $me"
    ui_confirm "Also allow HTTP/HTTPS (80, 443)?" && extra+=(80/tcp 443/tcp)
    ui_prompt "Other ports to allow (space separated, e.g. 51820/udp)" ""
    local words=(); sg_words words "$UI_INPUT"
    for p in "${words[@]}"; do
        if [[ "$p" =~ ^([0-9]+)(/(tcp|udp))?$ ]] && valid_port "${BASH_REMATCH[1]}"; then extra+=("$p"); else ui_warn "Skipping invalid: $p"; fi
    done
    ui_section "Plan"
    printf '  ufw default deny incoming\n  ufw default allow outgoing\n'
    for p in $ports; do printf '  ufw limit %s/tcp   (SSH, rate limited)\n' "$p"; done
    for p in "${extra[@]}"; do printf '  ufw allow %s\n' "$p"; done
    printf '  ufw enable\n'
    ui_confirm "Apply firewall plan?" || return
    ufw default deny incoming >/dev/null && ufw default allow outgoing >/dev/null
    for p in $ports; do ufw limit "$p/tcp" >/dev/null; done
    for p in "${extra[@]}"; do ufw allow "$p" >/dev/null; done
    # final anti-lockout verification BEFORE enabling
    for p in $ports; do
        if ! ufw show added 2>/dev/null | grep -qE "(limit|allow) $p/tcp"; then
            ui_fail "SSH rule for port $p missing - aborting before enable"; return 1
        fi
    done
    ufw --force enable 2>&1 | sed 's/^/  /'
    sg_audit "ufw setup: ssh=$ports extra=${extra[*]}"
    ufw status verbose | sed 's/^/  /'
}

fw_toggle() {
    ufw_need || return
    if ufw_active; then
        ui_confirm_word "Disable the firewall? The server will be fully exposed." "disable" || return
        ufw disable && sg_audit "ufw disable"
    else
        local p; for p in $(sg_ssh_ports); do
            ufw show added 2>/dev/null | grep -qE "(limit|allow) $p(/tcp)?\b" || {
                ui_fail "No allow rule for SSH port $p. Use 'Set up UFW' first."; return; }
        done
        ufw --force enable && sg_audit "ufw enable"
    fi
}

net_menu() {
    while true; do
        ui_clear; ui_header "Network & Firewall" "$(hostname)"
        ui_menu "Network" \
            "1|Interfaces, routes, DNS" "2|Listening ports" "3|Active connections" "4|Live bandwidth" \
            "5|Connectivity test" "6|Firewall status" "7|Set up UFW firewall (safe)" "8|Allow a port" \
            "9|Deny a port" "10|Delete a firewall rule" "11|Enable / disable UFW"
        case "$UI_CHOICE" in
            1) net_overview ;;
            2) net_listening | ui_page ;;
            3) net_connections ;;
            4) ui_info "Sampling 3 seconds..."; sys_net_rates 3 ;;
            5) net_test ;;
            6) fw_status | ui_page ;;
            7) fw_setup ;;
            8) fw_allow ;;
            9) fw_deny ;;
            10) fw_delete ;;
            11) fw_toggle ;;
            0|q|Q) return ;;
            *) ui_warn "Invalid option" ;;
        esac
        ui_pause
    done
}
