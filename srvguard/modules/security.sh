# shellcheck shell=bash
# ---------------------------------------------------------------------------
# srvguard - Security audit, hardening wizards and file-integrity baseline.
# The audit is read-only. Hardening actions always preview, back up,
# validate and log before applying anything.
# ---------------------------------------------------------------------------

AUD_PASS=0 AUD_WARN=0 AUD_FAIL=0 AUD_SKIP=0
AUD_FIXES=()

# aud <PASS|WARN|FAIL|INFO|SKIP> "title" ["detail"] ["fix command / advice"]
aud() {
    local r="$1" t d fix="${4:-}" line
    t=$(sg_cleanstr "$2"); d=$(sg_cleanstr "${3:-}")   # findings may contain attacker-chosen names
    case "$r" in
        PASS) AUD_PASS=$((AUD_PASS+1)); line="$(ui_ok "$t")" ;;
        WARN) AUD_WARN=$((AUD_WARN+1)); line="$(ui_warn "$t")" ;;
        FAIL) AUD_FAIL=$((AUD_FAIL+1)); line="$(ui_fail "$t")" ;;
        SKIP) AUD_SKIP=$((AUD_SKIP+1)); line=" ${C_GRAY}${S_DOT} $t (skipped)${C_RESET}" ;;
        *)    line="$(ui_info "$t")" ;;
    esac
    printf '%s\n' "$line"
    [[ -n "$d" ]] && printf '   %s%s%s\n' "$C_GRAY" "$d" "$C_RESET"
    if [[ -n "$fix" && ( "$r" == WARN || "$r" == FAIL ) ]]; then
        printf '   %s%s fix: %s%s\n' "$C_CYAN" "$S_ARROW" "$fix" "$C_RESET"
        AUD_FIXES+=("[$r] $t :: $fix")
    fi
}

# --- SSH configuration -----------------------------------------------------
SSHD_T=''
ssh_eff() {   # effective lowercase sshd option value
    local key="${1,,}"
    if [[ -z "$SSHD_T" ]]; then
        if sg_is_root && has_cmd sshd; then
            SSHD_T=$(sshd -T 2>/dev/null)
        fi
        if [[ -z "$SSHD_T" ]]; then
            # Fallback parser: sshd uses the FIRST value found; drop-ins come first on Ubuntu.
            local f files=()
            for f in /etc/ssh/sshd_config.d/*.conf /etc/ssh/sshd_config; do [[ -r "$f" ]] && files+=("$f"); done
            (( ${#files[@]} )) && SSHD_T=$(awk 'tolower($1)=="match"{exit} NF>=2 && $1 !~ /^#/ {k=tolower($1); if(!(k in s)){s[k]=1; v=$2; print k, tolower(v)}}' "${files[@]}" 2>/dev/null)
            SSHD_T="${SSHD_T:-none none}"
        fi
    fi
    awk -v k="$key" '$1==k{print $2; exit}' <<<"$SSHD_T"
}

audit_ssh() {
    ui_section "SSH server"
    if ! has_cmd sshd && [[ ! -f /etc/ssh/sshd_config ]]; then aud INFO "OpenSSH server not installed"; return; fi
    SSHD_T=''
    local v f2b_on=0
    has_cmd fail2ban-client && sg_is_root && timeout 5 fail2ban-client ping >/dev/null 2>&1 && f2b_on=1

    v=$(ssh_eff permitrootlogin); v=${v:-prohibit-password}
    case "$v" in
        no) aud PASS "Root login disabled (PermitRootLogin no)" ;;
        prohibit-password|without-password) aud WARN "Root may log in with keys (PermitRootLogin $v)" "" "Use a sudo user and set PermitRootLogin no (Security > Harden SSH)" ;;
        *) aud FAIL "Root login with password allowed (PermitRootLogin $v)" "" "Set PermitRootLogin no (Security > Harden SSH)" ;;
    esac
    v=$(ssh_eff passwordauthentication); v=${v:-yes}
    if [[ "$v" == "no" ]]; then aud PASS "Password authentication disabled (keys only)"
    elif (( f2b_on )); then aud WARN "Password authentication enabled (fail2ban mitigates brute force)" "" "Use SSH keys and set PasswordAuthentication no"
    else aud FAIL "Password authentication enabled and no fail2ban" "" "Use SSH keys + PasswordAuthentication no, and install fail2ban"; fi
    v=$(ssh_eff kbdinteractiveauthentication)
    [[ "$v" == "yes" && "$(ssh_eff usepam)" == "yes" && "$(ssh_eff passwordauthentication)" == "no" ]] &&
        aud WARN "KbdInteractiveAuthentication yes may still allow password prompts" "" "Set KbdInteractiveAuthentication no"
    v=$(ssh_eff permitemptypasswords)
    [[ "${v:-no}" == "no" ]] && aud PASS "Empty passwords not permitted" || aud FAIL "PermitEmptyPasswords is enabled" "" "Set PermitEmptyPasswords no"
    v=$(ssh_eff maxauthtries); v=${v:-6}
    if valid_int "$v" && (( v <= 4 )); then aud PASS "MaxAuthTries $v"; else aud WARN "MaxAuthTries is $v (recommended <= 4)" "" "Set MaxAuthTries 4"; fi
    v=$(ssh_eff permituserenvironment)
    [[ "${v:-no}" == "no" ]] && aud PASS "PermitUserEnvironment disabled" || aud FAIL "PermitUserEnvironment is enabled (users can inject LD_PRELOAD etc.)" "" "Set PermitUserEnvironment no"
    local f wf=''
    for f in /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf; do
        [[ -e "$f" ]] || continue
        if [[ "$(stat -c %u -- "$f")" != 0 ]] || (( 8#$(stat -c %a -- "$f") & 8#022 )); then wf+="$f "; fi
    done
    [[ -z "$wf" ]] && aud PASS "sshd config files are root-owned and not writable by others" ||
        aud FAIL "sshd config writable by non-root: $wf" "" "chown root:root <file>; chmod 644 <file>"
    v=$(ssh_eff x11forwarding)
    [[ "${v:-no}" == "no" ]] && aud PASS "X11 forwarding disabled" || aud WARN "X11 forwarding enabled" "" "Set X11Forwarding no"
    v=$(ssh_eff logingracetime); v=${v:-120}
    if valid_int "$v" && (( v > 0 && v <= 60 )); then aud PASS "LoginGraceTime ${v}s"; else aud WARN "LoginGraceTime ${v}s (recommended <= 60)" "" "Set LoginGraceTime 30"; fi
    v=$(ssh_eff port)
    aud INFO "SSH port: ${v:-22}" "$([[ "${v:-22}" == 22 ]] && echo 'Default port: expect heavy bot traffic (fail2ban recommended).')"
    if [[ -n "$(ssh_eff allowusers)$(ssh_eff allowgroups)" ]]; then aud PASS "SSH login restricted with AllowUsers/AllowGroups"
    else aud INFO "No AllowUsers/AllowGroups restriction" "Optional: restrict SSH to specific users or a group."; fi
}

# --- Firewall ----------------------------------------------------------------
audit_firewall() {
    ui_section "Firewall"
    if ! sg_is_root; then aud SKIP "Firewall status needs root"; return; fi
    if has_cmd ufw && ufw status 2>/dev/null | grep -q '^Status: active'; then
        aud PASS "UFW firewall is active"
        local def; def=$(ufw status verbose 2>/dev/null | sed -n 's/^Default: //p')
        [[ "$def" == *"deny (incoming)"* || "$def" == *"reject (incoming)"* ]] && aud PASS "Default incoming policy: deny" ||
            aud WARN "Default incoming policy is not deny ($def)" "" "ufw default deny incoming"
    elif fw_nft_filtering; then
        aud PASS "nftables input filtering present"
    elif has_cmd iptables && iptables -S INPUT 2>/dev/null | grep -v 'f2b-' | grep -qE '^-P INPUT (DROP|REJECT)|-j (DROP|REJECT)'; then
        aud PASS "iptables input filtering present"
    else
        aud FAIL "No active host firewall detected" "" "Network & Firewall > Set up UFW (keeps SSH open)"
    fi
    # IPv6: a firewall that only filters IPv4 leaves every service open on IPv6.
    if [[ "$(sysctl_get net.ipv6.conf.all.disable_ipv6)" == 0 ]] && ip -6 addr show scope global 2>/dev/null | grep -q inet6; then
        if has_cmd ufw && ufw status 2>/dev/null | grep -q '^Status: active' && grep -qsE '^IPV6=no' /etc/default/ufw; then
            aud FAIL "Server has public IPv6 but UFW does not filter IPv6 (IPV6=no)" "" "Set IPV6=yes in /etc/default/ufw, then: ufw reload"
        else
            aud PASS "IPv6 is covered by the firewall configuration"
        fi
    fi
    # Docker publishes ports through its own iptables chains, BEFORE ufw rules.
    if has_cmd docker && docker info >/dev/null 2>&1; then
        local pub; pub=$(docker ps --format '{{.Names}} {{.Ports}}' 2>/dev/null | grep -E '(0\.0\.0\.0|\[::\]|:::):[0-9]+' | awk '{print $1}' | tr '\n' ' ')
        if [[ -n "$pub" ]]; then
            aud WARN "Docker containers publish ports on all interfaces, bypassing UFW: $pub" "" "Publish as 127.0.0.1:PORT:PORT, or filter in the DOCKER-USER chain"
        else
            aud PASS "No Docker ports published on all interfaces"
        fi
    fi
}

# nftables filtering on the input hook, ignoring fail2ban's own tables.
fw_nft_filtering() {
    has_cmd nft || return 1
    local fam name
    while read -r _ fam name; do
        [[ "$name" == f2b-* ]] && continue
        nft list table "$fam" "$name" 2>/dev/null | grep -qE 'hook input.*policy drop|^\s+.*(drop|reject)\s*$' && return 0
    done < <(nft list tables 2>/dev/null)
    return 1
}

# --- Exposed services ------------------------------------------------------
audit_ports() {
    ui_section "Listening services"
    has_cmd ss || { aud SKIP "ss not available"; return; }
    local listen pub risky p
    listen=$(ss -Hltnu 2>/dev/null | awk '{print $1, $5}')
    pub=$(awk '{a=$2; port=a; sub(/.*:/,"",port); addr=a; sub(/:[^:]*$/,"",addr);
               if (addr ~ /^(0\.0\.0\.0|\*|\[::\]|::)$/) print $1"/"port}' <<<"$listen" | sort -u -t/ -k2n | tr '\n' ' ')
    aud INFO "Ports open on all interfaces: ${pub:-none}"
    declare -A risky_map=([3306]="MySQL" [5432]="PostgreSQL" [6379]="Redis" [27017]="MongoDB" [11211]="Memcached"
        [9200]="Elasticsearch" [2375]="Docker API (unauthenticated!)" [5984]="CouchDB" [8086]="InfluxDB" [9000]="PHP-FPM/Portainer" [23]="Telnet" [21]="FTP")
    risky=0
    for p in "${!risky_map[@]}"; do
        if [[ " $pub " == *"/$p "* ]]; then
            aud FAIL "${risky_map[$p]} (port $p) is listening on all interfaces" "" "Bind it to 127.0.0.1 or block it in the firewall"
            risky=1
        fi
    done
    (( risky == 0 )) && aud PASS "No commonly-attacked database/admin ports exposed"
}

# --- Updates ---------------------------------------------------------------
audit_updates() {
    ui_section "Updates"
    local st upd sec
    st=$(dpkg-query -W -f='${Status}' unattended-upgrades 2>/dev/null)
    if [[ "$st" == "install ok installed" ]]; then
        if grep -qsE 'Unattended-Upgrade\s+"1"' /etc/apt/apt.conf.d/20auto-upgrades /etc/apt/apt.conf.d/*auto-upgrades 2>/dev/null; then
            aud PASS "Automatic security updates enabled"
            local stamp age
            stamp=$(ls -1t /var/lib/apt/periodic/unattended-upgrades-stamp /var/log/unattended-upgrades/unattended-upgrades.log 2>/dev/null | head -n1)
            if [[ -n "$stamp" ]]; then
                age=$(( ($(date +%s) - $(stat -c %Y -- "$stamp")) / 86400 ))
                if (( age > 3 )); then aud WARN "Automatic updates last ran $age days ago (stalled?)" "" "Check: systemctl status apt-daily-upgrade.timer; journalctl -u apt-daily-upgrade"
                else aud PASS "Automatic updates ran within the last $(( age + 1 )) day(s)"; fi
            fi
        else
            aud WARN "unattended-upgrades installed but not enabled" "" "Updates > Configure automatic security updates"
        fi
    else
        aud FAIL "unattended-upgrades not installed" "" "Updates > Configure automatic security updates"
    fi
    read -r upd sec < <(sys_update_counts)
    if [[ "$upd" == "?" ]]; then aud SKIP "Pending update count unavailable"
    elif (( sec > 0 )); then aud FAIL "$sec pending security update(s) ($upd total)" "" "Updates > Install security updates"
    elif (( upd > 0 )); then aud WARN "$upd pending update(s)" "" "Updates > Upgrade packages"
    else aud PASS "No pending updates"; fi
    if [[ -f /var/run/reboot-required ]]; then
        aud WARN "Reboot required to load updated kernel/libraries" "$(tr '\n' ' ' < /var/run/reboot-required.pkgs 2>/dev/null | cut -c1-120)" "Reboot in a maintenance window"
    else
        aud PASS "No reboot pending"
    fi
}

# --- Accounts --------------------------------------------------------------
audit_accounts() {
    ui_section "Accounts & privileges"
    local uid0 empty np users
    uid0=$(awk -F: '$3==0 && $1!="root"{print $1}' /etc/passwd | tr '\n' ' ')
    [[ -z "$uid0" ]] && aud PASS "Only root has UID 0" || aud FAIL "Extra UID 0 accounts: $uid0" "" "Remove or change UID of these accounts"
    if sg_is_root && [[ -r /etc/shadow ]]; then
        empty=$(awk -F: '$2=="" {print $1}' /etc/shadow | tr '\n' ' ')
        [[ -z "$empty" ]] && aud PASS "No accounts with empty passwords" || aud FAIL "Accounts with EMPTY password: $empty" "" "passwd -l <user>"
    else
        aud SKIP "Empty password check needs root"
    fi
    users=$(awk -F: '($3>=1000 && $3<65534) || $3==0 {print $1":"$7}' /etc/passwd | grep -vE ':(/usr/sbin/nologin|/sbin/nologin|/bin/false|/usr/bin/false)$' | cut -d: -f1 | tr '\n' ' ')
    aud INFO "Accounts with a login shell: ${users:-none}"
    local sudoers; sudoers=$(getent group sudo admin wheel 2>/dev/null | awk -F: '$4!=""{print $4}' | tr ',\n' '  ')
    aud INFO "Members of sudo/admin groups: ${sudoers:-none}"
    if sg_is_root; then
        np=$(grep -hsE '^[^#].*NOPASSWD' /etc/sudoers /etc/sudoers.d/* 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ' ')
        [[ -z "$np" ]] && aud PASS "No passwordless sudo rules" ||
            aud WARN "Passwordless sudo (NOPASSWD) for: $np" "Common on cloud images; a stolen SSH key then gives full root." "Set a password for the user and remove NOPASSWD in /etc/sudoers.d/"
    else
        aud SKIP "sudoers check needs root"
    fi
    local maxd; maxd=$(awk '$1=="PASS_MAX_DAYS"{print $2}' /etc/login.defs 2>/dev/null)
    if valid_int "${maxd:-x}" && (( maxd <= 365 )); then aud PASS "Password max age: $maxd days"
    else aud INFO "Password max age: ${maxd:-unset} (fine if you use SSH keys only)"; fi
}

# --- File permissions --------------------------------------------------------
# chk_perm path maxmode owner-uid
chk_perm() {
    local f="$1" max="$2" ouid="${3:-0}" mode uid
    [[ -e "$f" ]] || return 0
    mode=$(stat -c %a -- "$f"); uid=$(stat -c %u -- "$f")
    if (( (8#$mode & ~8#$max) == 0 )) && [[ "$uid" == "$ouid" ]]; then
        aud PASS "$f permissions $mode"
    else
        aud FAIL "$f has mode $mode owner uid $uid (expected <= $max, uid $ouid)" "" "chown root: $f && chmod $max $f"
    fi
}

audit_perms() {
    ui_section "Critical file permissions"
    chk_perm /etc/passwd 644; chk_perm /etc/group 644
    chk_perm /etc/shadow 640; chk_perm /etc/gshadow 640
    chk_perm /etc/sudoers 440; chk_perm /etc/ssh/sshd_config 644
    chk_perm /etc/crontab 644; chk_perm /root 750
    local f bad=''
    for f in /etc/ssh/ssh_host_*_key; do
        [[ -e "$f" ]] || continue
        (( (8#$(stat -c %a -- "$f") & 8#077) == 0 )) || bad+="$f "
    done
    [[ -z "$bad" ]] && aud PASS "SSH host private keys are private" || aud FAIL "Host keys readable by others: $bad" "" "chmod 600 /etc/ssh/ssh_host_*_key"
    local h home perm openhomes='' keybad=''
    while IFS=: read -r h _ _ _ _ home _; do
        [[ -d "$home" && "$home" == /home/* ]] || continue
        perm=$(stat -c %a -- "$home")
        (( 8#$perm & 8#007 )) && openhomes+="$home($perm) "
        if [[ -d "$home/.ssh" ]]; then
            (( 8#$(stat -c %a -- "$home/.ssh") & 8#022 )) && keybad+="$home/.ssh "
            [[ -f "$home/.ssh/authorized_keys" ]] && (( 8#$(stat -c %a -- "$home/.ssh/authorized_keys") & 8#022 )) && keybad+="$home/.ssh/authorized_keys "
        fi
    done < /etc/passwd
    [[ -z "$openhomes" ]] && aud PASS "Home directories not accessible by others" || aud WARN "World-accessible home dirs: $openhomes" "" "chmod 750 <dir>"
    # shellcheck disable=SC2088
    [[ -z "$keybad" ]] && aud PASS "~/.ssh and authorized_keys permissions OK" || aud FAIL "Writable by group/others: $keybad" "" "chmod 700 ~/.ssh; chmod 600 ~/.ssh/authorized_keys"
    if [[ -s /etc/ld.so.preload ]]; then aud WARN "/etc/ld.so.preload is in use (common rootkit technique)" "$(head -c 200 /etc/ld.so.preload)" "Verify every library listed is legitimate"; fi
}

# --- Kernel / sysctl ---------------------------------------------------------
SYSCTL_BASELINE=(
    "kernel.randomize_va_space=2"
    "kernel.kptr_restrict=1"
    "kernel.dmesg_restrict=1"
    "fs.protected_hardlinks=1"
    "fs.protected_symlinks=1"
    "fs.suid_dumpable=0"
    "net.ipv4.tcp_syncookies=1"
    "net.ipv4.conf.all.rp_filter=1"
    "net.ipv4.conf.all.accept_redirects=0"
    "net.ipv4.conf.default.accept_redirects=0"
    "net.ipv4.conf.all.send_redirects=0"
    "net.ipv4.conf.all.accept_source_route=0"
    "net.ipv4.conf.all.log_martians=1"
    "net.ipv4.icmp_echo_ignore_broadcasts=1"
    "net.ipv6.conf.all.accept_redirects=0"
)

sysctl_get() { local p="/proc/sys/${1//./\/}"; [[ -r "$p" ]] && cat -- "$p" 2>/dev/null; }

# sysctl_ok key wanted current -> 0 if compliant
sysctl_ok() {
    case "$1" in
        kernel.kptr_restrict|net.ipv4.conf.all.rp_filter) [[ "$3" =~ ^[0-9]+$ ]] && (( $3 >= $2 )) ;;
        *) [[ "$3" == "$2" ]] ;;
    esac
}

audit_kernel() {
    ui_section "Kernel hardening (sysctl)"
    local kv k want have bad=() n=0
    for kv in "${SYSCTL_BASELINE[@]}"; do
        k="${kv%=*}"; want="${kv#*=}"; have=$(sysctl_get "$k")
        [[ -z "$have" ]] && continue
        n=$((n+1))
        sysctl_ok "$k" "$want" "$have" || bad+=("$k=$have (want $want)")
    done
    if (( ${#bad[@]} == 0 )); then
        aud PASS "Kernel network/memory hardening settings OK ($n checked)"
    else
        aud WARN "${#bad[@]} of $n kernel settings not hardened" "" "Security > Apply kernel (sysctl) hardening"
        local b; for b in "${bad[@]}"; do printf '     %s%s %s%s\n' "$C_GRAY" "$S_DOT" "$b" "$C_RESET"; done
    fi
    have=$(sysctl_get net.ipv4.ip_forward)
    [[ "$have" == 1 ]] && aud INFO "IP forwarding is enabled (expected with Docker/VPN/router)"
}

# --- Misc system checks --------------------------------------------------------
audit_misc() {
    ui_section "System services & logging"
    local st
    if has_cmd fail2ban-client; then
        if sg_is_root; then
            if timeout 5 fail2ban-client ping >/dev/null 2>&1; then
                timeout 5 fail2ban-client status 2>/dev/null | grep -q 'sshd' && aud PASS "Fail2ban running with sshd jail" ||
                    aud WARN "Fail2ban running but no sshd jail" "" "Fail2ban > Install / configure"
            else
                aud FAIL "Fail2ban installed but not running" "" "systemctl enable --now fail2ban"
            fi
        else aud SKIP "Fail2ban status needs root"; fi
    else
        aud WARN "Fail2ban not installed" "" "Fail2ban > Install / configure"
    fi
    if has_cmd timedatectl && [[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" == "yes" ]]; then
        aud PASS "Clock synchronised (NTP)"
    elif has_cmd timedatectl && has_systemd; then
        aud WARN "Clock not NTP-synchronised (log timestamps / TLS may break)" "" "timedatectl set-ntp true"
    fi
    if [[ -d /var/log/journal ]] || [[ -r /var/log/syslog ]] || [[ -r /var/log/auth.log ]]; then
        aud PASS "Persistent system logging present"
    else
        aud WARN "No persistent logs (journal is volatile, no rsyslog)" "" "mkdir -p /var/log/journal && systemctl restart systemd-journald"
    fi
    st=$(findmnt -no OPTIONS /tmp 2>/dev/null)
    if [[ -n "$st" ]]; then [[ "$st" == *noexec* ]] && aud PASS "/tmp mounted noexec" || aud INFO "/tmp is a separate mount without noexec"
    else aud INFO "/tmp is not a separate mount (optional hardening)"; fi
    if has_cmd apparmor_status || [[ -d /sys/kernel/security/apparmor ]]; then
        if [[ "$(cat /sys/module/apparmor/parameters/enabled 2>/dev/null)" == "Y" ]]; then aud PASS "AppArmor enabled"
        else aud WARN "AppArmor not enabled" "" "Enable AppArmor (default on Ubuntu)"; fi
    fi
    local core; core=$(sysctl_get kernel.core_pattern)
    aud INFO "Core pattern: ${core:-unknown}"
}

# --- Filesystem scans (slower; run in full audit) -------------------------------
SUID_KNOWN='^/(usr/)?(bin|sbin|lib|libexec|lib/[a-z0-9_-]+)/(sudo|su|passwd|chsh|chfn|gpasswd|newgrp|mount|umount|fusermount3?|pkexec|ping|ping6|traceroute6?\.iputils|chage|expiry|crontab|ssh-agent|at|wall|write|bsd-write|dotlockfile|unix_chkpwd|pam_extrausers_chkpwd|mount\.nfs|mount\.cifs|ntfs-3g|newuidmap|newgidmap|staprun|Xorg\.wrap|sg|ssh-keysign|dbus-daemon-launch-helper|polkit-agent-helper-1|snap-confine|chrome-sandbox|vmware-user-suid-wrapper|mail-lock|mail-unlock|mail-touchlock|lockfile|plocate|mlocate|locate|utempter|ksu|uuidd|camel-lock-helper-[0-9.]+|lxc-user-nic|qemu-bridge-helper|chkpwd|ubuntu-pro-client|nvidia-modprobe)$|/dbus-1(\.0)?/|/openssh/|/policykit-1/|/polkit-1/|/snapd/|/eject/dmcrypt-get-device|/x86_64-linux-gnu/utempter/'

audit_fs_scan() {
    ui_section "Filesystem scan (low priority)"
    if ! sg_is_root; then aud SKIP "Filesystem scan needs root"; return; fi
    local dirs=() d ww unowned suid unknown
    for d in /etc /usr /bin /sbin /opt /srv /var/www /root /home; do [[ -d "$d" && ! -L "$d" ]] && dirs+=("$d"); done
    ww=$(sg_low find "${dirs[@]}" -xdev -type f -perm -0002 ! -path '/home/*/.cache/*' 2>/dev/null | head -n 20)
    [[ -z "$ww" ]] && aud PASS "No world-writable files in system paths" ||
        aud FAIL "World-writable files found" "$(tr '\n' ' ' <<<"$ww" | cut -c1-300)" "chmod o-w <file>"
    ww=$(sg_low find / -xdev -type d -perm -0002 ! -perm -1000 2>/dev/null | head -n 20)
    [[ -z "$ww" ]] && aud PASS "All world-writable directories have the sticky bit" ||
        aud FAIL "World-writable dirs without sticky bit" "$(tr '\n' ' ' <<<"$ww" | cut -c1-300)" "chmod +t <dir>"
    unowned=$(sg_low find "${dirs[@]}" -xdev \( -nouser -o -nogroup \) 2>/dev/null | head -n 20)
    [[ -z "$unowned" ]] && aud PASS "No files without a valid owner/group" ||
        aud WARN "Unowned files (deleted user?)" "$(tr '\n' ' ' <<<"$unowned" | cut -c1-300)" "chown root:root <file> or remove"
    suid=$(sg_low find / -xdev -type f \( -perm -4000 -o -perm -2000 \) 2>/dev/null)
    unknown=$(grep -vE "$SUID_KNOWN" <<<"$suid" | grep . | head -n 20)
    aud INFO "SUID/SGID binaries found: $(grep -c . <<<"$suid")"
    [[ -z "$unknown" ]] && aud PASS "No unexpected SUID/SGID binaries" ||
        aud WARN "Unexpected SUID/SGID binaries" "$(tr '\n' ' ' <<<"$unknown" | cut -c1-400)" "Verify with: dpkg -S <file>; remove bit with chmod u-s,g-s"
    local scripts; scripts=$(sg_low find /tmp /var/tmp /dev/shm -xdev -type f \( -perm -u+x -o -name '*.sh' -o -name '.*' \) 2>/dev/null | head -n 15)
    [[ -z "$scripts" ]] && aud PASS "No executables/hidden files in /tmp, /var/tmp, /dev/shm" ||
        aud WARN "Executable or hidden files in temp dirs (check for malware)" "$(tr '\n' ' ' <<<"$scripts" | cut -c1-300)"
    if [[ -r /var/spool/cron/crontabs ]]; then
        local ct; ct=$(ls -1 /var/spool/cron/crontabs 2>/dev/null | tr '\n' ' ')
        aud INFO "Users with crontabs: ${ct:-none}"
    fi
}

# --- Driver ------------------------------------------------------------------
# security_audit [quick|full] ; returns 0 ok, 1 warnings, 2 failures
security_audit() {
    local mode="${1:-quick}" total score grade col
    AUD_PASS=0 AUD_WARN=0 AUD_FAIL=0 AUD_SKIP=0 AUD_FIXES=()
    ui_header "Security Audit ($mode)" "$(hostname) $S_DOT $(date '+%F %T') $S_DOT srvguard $SG_VERSION"
    sg_is_root || ui_warn "Running without root: several checks will be skipped."
    audit_ssh; audit_firewall; audit_ports; audit_updates; audit_accounts
    audit_perms; audit_kernel; audit_misc
    [[ "$mode" == "full" ]] && audit_fs_scan
    total=$(( AUD_PASS + AUD_WARN + AUD_FAIL ))
    score=$(( total > 0 ? (AUD_PASS * 100 + AUD_WARN * 50) / total : 0 ))
    if   (( score >= 90 )); then grade="A" col=$C_GREEN
    elif (( score >= 80 )); then grade="B" col=$C_GREEN
    elif (( score >= 65 )); then grade="C" col=$C_YELLOW
    elif (( score >= 50 )); then grade="D" col=$C_YELLOW
    else grade="F" col=$C_RED; fi
    ui_section "Result"
    ui_meter "Security score" "$score" "grade ${grade}"
    printf '  %s%s %d passed%s   %s%s %d warnings%s   %s%s %d failed%s   %s%d skipped%s\n' \
        "$C_GREEN" "$S_OK" "$AUD_PASS" "$C_RESET" "$C_YELLOW" "$S_WARN" "$AUD_WARN" "$C_RESET" \
        "$C_RED" "$S_FAIL" "$AUD_FAIL" "$C_RESET" "$C_GRAY" "$AUD_SKIP" "$C_RESET"
    printf '  %sOverall grade:%s %s%s%s\n' "$C_GRAY" "$C_RESET" "$C_BOLD$col" "$grade" "$C_RESET"
    [[ "$mode" == "quick" ]] && ui_hint "Run a full audit to also scan the filesystem (SUID, world-writable, temp dirs)."
    has_cmd lynis && ui_hint "Lynis is installed: Security > Run Lynis for a deeper audit."
    sg_log INFO "audit mode=$mode score=$score pass=$AUD_PASS warn=$AUD_WARN fail=$AUD_FAIL"
    (( AUD_FAIL > 0 )) && return 2
    (( AUD_WARN > 0 )) && return 1
    return 0
}

security_audit_save() {
    local mode="${1:-quick}" f
    f="$SG_REPORT_DIR/audit-$(hostname)-$(date +%Y%m%d-%H%M%S).txt"
    security_audit "$mode" | tee >(ui_strip > "$f")
    sleep 0.2; chmod 600 -- "$f" 2>/dev/null
    ui_ok "Report saved: $f"
}

# --- Hardening: SSH -------------------------------------------------------------
SSH_DROPIN=/etc/ssh/sshd_config.d/00-srvguard-hardening.conf

security_harden_ssh() {
    sg_need_root || return
    sg_need_cmd sshd || return
    if ! grep -qsE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/' /etc/ssh/sshd_config; then
        ui_fail "/etc/ssh/sshd_config has no 'Include /etc/ssh/sshd_config.d/*.conf' line; refusing to continue."
        return 1
    fi
    ui_section "SSH hardening wizard"
    ui_info "Settings go to $SSH_DROPIN (loaded first, so it overrides cloud-init defaults)."
    ui_info "Keep THIS session open and test a new SSH login before logging out."
    local admin="${SUDO_USER:-}" nkeys=0 lines=() pr pa
    if [[ -z "$admin" || "$admin" == "root" ]]; then
        ui_prompt "Admin (sudo) username you log in with" || return
        admin="$UI_INPUT"
    fi
    valid_username "$admin" && id "$admin" >/dev/null 2>&1 || { ui_fail "User '$admin' does not exist"; return; }
    local ahome; ahome=$(getent passwd "$admin" | cut -d: -f6)
    # --- lock-out pre-flight: can this admin really log in AND become root? ---
    # (keys are read with the admin's own privileges: never follow user symlinks as root)
    nkeys=$(usr_as "$admin" cat -- "$ahome/.ssh/authorized_keys" 2>/dev/null | grep -cE '^[^#]*(ssh-(ed25519|rsa)|ecdsa-sha2-|sk-)')
    local pwst pw_set=0 locked=0 sudo_rules nopw=0 can_sudo=0 sudo_ok=0
    pwst=$(passwd -S -- "$admin" 2>/dev/null | awk '{print $2}')
    [[ "$pwst" == P ]] && pw_set=1
    [[ "$pwst" == L ]] && locked=1
    local exp; exp=$(getent shadow "$admin" | cut -d: -f8)
    if valid_int "${exp:-x}" && (( exp > 0 && exp <= $(date +%s) / 86400 )); then locked=1; fi
    sudo_rules=$(sudo -n -l -U "$admin" 2>/dev/null | sed -n '/may run the following/,$p')
    grep -qE '\((ALL|root)' <<<"$sudo_rules" && can_sudo=1
    grep -q 'NOPASSWD' <<<"$sudo_rules" && nopw=1
    (( can_sudo && (pw_set || nopw) )) && sudo_ok=1
    local allowed=1 au; au=$(ssh_eff allowusers)
    if [[ -n "$au" ]]; then SSHD_T=''; grep -qwiE "^allowusers ($admin|$admin@.*)$" <<<"$(sshd -T 2>/dev/null)" || allowed=0; fi

    ui_kv "Admin user" "$admin"
    ui_kv "  SSH keys" "$nkeys"
    ui_kv "  Password" "$( ((pw_set)) && echo set || echo 'NOT set')"
    ui_kv "  sudo" "$( ((sudo_ok)) && echo "works$( ((nopw)) && echo ' (NOPASSWD)')" || { ((can_sudo)) && echo 'rule exists but no password to authenticate' || echo NO; })"
    (( locked )) && { ui_fail "Account '$admin' is locked/expired - fix that first (Users > Unlock)."; return 1; }
    (( allowed )) || ui_warn "AllowUsers does not include '$admin'."

    local can_login=0
    (( allowed && (nkeys > 0 || pw_set) )) && can_login=1
    if (( sudo_ok && can_login )); then
        pr=no
    else
        pr=prohibit-password
        ui_warn "Keeping root key login (prohibit-password): '$admin' could not reliably log in AND use sudo."
        (( nkeys == 0 )) && ui_hint "Add an SSH key: Users > Add SSH key to a user"
        (( sudo_ok )) || ui_hint "Give sudo rights + a password: usermod -aG sudo $admin && passwd $admin"
    fi
    lines+=("PermitRootLogin $pr")
    if (( nkeys > 0 && allowed )); then
        if ui_confirm "Disable password logins (keys only)? Recommended"; then pa=no; else pa=yes; fi
    else
        ui_warn "No usable SSH key for '$admin': password login stays enabled to avoid lock-out."
        ui_hint "Add a key first: Users > Add SSH key, then re-run this wizard."
        pa=yes
    fi
    lines+=("PasswordAuthentication $pa")
    [[ "$pa" == no ]] && lines+=("KbdInteractiveAuthentication no")
    # MaxAuthTries 4: low enough for brute force, high enough for agents holding several keys
    lines+=("PermitEmptyPasswords no" "MaxAuthTries 4" "LoginGraceTime 30" "X11Forwarding no"
            "ClientAliveInterval 300" "ClientAliveCountMax 2" "AllowAgentForwarding no")

    ui_section "Preview"
    printf '  %s%s%s\n' "$C_CYAN" "# Managed by srvguard - $(date '+%F %T')" "$C_RESET"
    printf '  %s\n' "${lines[@]}"
    ui_confirm "Apply this configuration?" || return

    local backup=''
    [[ -f "$SSH_DROPIN" ]] && backup=$(sg_backup_file "$SSH_DROPIN")
    mkdir -p /etc/ssh/sshd_config.d
    { echo "# Managed by srvguard - $(date '+%F %T')"; printf '%s\n' "${lines[@]}"; } | sg_write_file "$SSH_DROPIN" 600
    local err
    if ! err=$(sshd -t 2>&1); then
        ui_fail "sshd config test failed - rolling back:"; sed 's/^/   /' <<<"$err"
        if [[ -n "$backup" ]]; then cp -a -- "$backup" "$SSH_DROPIN"; else rm -f -- "$SSH_DROPIN"; fi
        return 1
    fi
    SSHD_T=''
    if [[ "$(ssh_eff passwordauthentication)" != "$pa" ]]; then
        ui_warn "Effective PasswordAuthentication is '$(ssh_eff passwordauthentication)' - a Match block or other file overrides it."
    fi
    if has_systemd && systemctl is-active --quiet ssh.service; then
        systemctl reload ssh.service && ui_ok "sshd reloaded (existing sessions stay connected)"
    elif has_systemd && systemctl is-active --quiet sshd.service; then
        systemctl reload sshd.service && ui_ok "sshd reloaded"
    elif has_systemd; then
        ui_info "sshd is socket-activated and idle: the next connection uses the new config."
    elif [[ -r /run/sshd.pid ]] && kill -HUP "$(cat /run/sshd.pid)" 2>/dev/null; then
        ui_ok "sshd reloaded (SIGHUP)"
    else
        ui_warn "Could not reload sshd automatically; restart it to apply the settings."
    fi
    sg_audit "ssh hardening applied: ${lines[*]}"
    ui_ok "SSH hardened. Test now in a NEW terminal: ssh $admin@<server>"
}

security_harden_sysctl() {
    sg_need_root || return
    local f=/etc/sysctl.d/99-srvguard-hardening.conf kv k have todo=()
    ui_section "Kernel hardening"
    ui_info "Only non-compliant settings are changed. IP forwarding is NOT touched."
    for kv in "${SYSCTL_BASELINE[@]}"; do
        k="${kv%=*}"; have=$(sysctl_get "$k")
        [[ -z "$have" ]] && continue
        sysctl_ok "$k" "${kv#*=}" "$have" || todo+=("$kv")
    done
    # keep settings written by an earlier run
    if [[ -f "$f" ]]; then
        while IFS= read -r kv; do
            [[ "$kv" =~ ^([a-z0-9_.]+)\ =\ ([0-9]+)$ ]] || continue
            [[ " ${todo[*]} " == *" ${BASH_REMATCH[1]}="* ]] || todo+=("${BASH_REMATCH[1]}=${BASH_REMATCH[2]}")
        done < "$f"
    fi
    if (( ${#todo[@]} == 0 )); then ui_ok "All kernel hardening settings already compliant"; return; fi
    printf '  %s\n' "${todo[@]}"
    ui_confirm "Write $f and apply now?" || return
    [[ -f "$f" ]] && sg_backup_file "$f" >/dev/null
    { echo "# Managed by srvguard - $(date '+%F %T')"
      for kv in "${todo[@]}"; do echo "${kv%=*} = ${kv#*=}"; done
    } | sg_write_file "$f" 644
    if sysctl -p "$f" 2>&1 | sed 's/^/   /'; then ui_ok "Applied (persistent across reboots)"; fi
    sg_audit "sysctl hardening applied ($f): ${todo[*]}"
}

# --- File integrity baseline -------------------------------------------------------
INTEG_DIR() { printf '%s' "$SG_STATE_DIR/integrity"; }

integrity_scan() {  # outputs "sha256  path" for all files in paths
    local p paths=()
    for p in $SG_INTEGRITY_PATHS; do [[ -e "$p" ]] && paths+=("$p"); done
    sg_low find "${paths[@]}" -xdev -type f -print0 2>/dev/null | sort -z | sg_low xargs -0 -r sha256sum 2>/dev/null
}
integrity_meta() {
    local p paths=()
    for p in $SG_INTEGRITY_PATHS; do [[ -e "$p" ]] && paths+=("$p"); done
    find "${paths[@]}" -xdev \( -type f -o -type d \) -printf '%m %U %G %p\n' 2>/dev/null | sort -k4
}

integrity_init() {
    sg_need_root || return
    local d; d=$(INTEG_DIR); mkdir -p -m 700 -- "$d"
    ui_info "Hashing: $SG_INTEGRITY_PATHS"
    ui_info "Building baseline (low priority, may take a minute)..."
    integrity_scan > "$d/baseline.sha256.new" && integrity_meta > "$d/baseline.meta.new"
    mv -f "$d/baseline.sha256.new" "$d/baseline.sha256"; mv -f "$d/baseline.meta.new" "$d/baseline.meta"
    chmod 600 "$d"/baseline.*
    date '+%F %T' > "$d/baseline.date"
    ui_ok "Baseline created: $(wc -l < "$d/baseline.sha256") files"
    ui_hint "Tip: copy $d off the server - an attacker with root could alter it."
    sg_audit "integrity baseline created"
}

# returns 0 = no changes, 2 = changes
integrity_check() {
    sg_need_root || return 1
    local d cur changed added removed meta rc=0
    d=$(INTEG_DIR)
    [[ -f "$d/baseline.sha256" ]] || { ui_warn "No baseline yet. Create one first."; return 1; }
    ui_section "File integrity check (baseline $(cat "$d/baseline.date" 2>/dev/null))"
    cur=$(mktemp); integrity_scan > "$cur"
    changed=$(awk 'NR==FNR{h[substr($0,67)]=$1; next} (substr($0,67) in h) && h[substr($0,67)]!=$1 {print substr($0,67)}' "$d/baseline.sha256" "$cur")
    added=$(comm -13 <(cut -c67- "$d/baseline.sha256" | sort) <(cut -c67- "$cur" | sort))
    removed=$(comm -23 <(cut -c67- "$d/baseline.sha256" | sort) <(cut -c67- "$cur" | sort))
    meta=$(diff <(cat "$d/baseline.meta") <(integrity_meta) 2>/dev/null | grep '^>' | cut -c3- | head -n 30)
    rm -f -- "$cur"
    if [[ -n "$changed" ]]; then rc=2; ui_fail "Modified files ($(grep -c . <<<"$changed")):"; sed 's/^/     /' <<<"$changed" | head -n 50 | sg_clean; fi
    if [[ -n "$added"   ]]; then rc=2; ui_warn "New files ($(grep -c . <<<"$added")):";     sed 's/^/     /' <<<"$added" | head -n 50 | sg_clean; fi
    if [[ -n "$removed" ]]; then rc=2; ui_warn "Removed files ($(grep -c . <<<"$removed")):"; sed 's/^/     /' <<<"$removed" | head -n 50 | sg_clean; fi
    if [[ -n "$meta"    ]]; then rc=2; ui_warn "Permission/ownership changes (mode uid gid path):"; sed 's/^/     /' <<<"$meta" | sg_clean; fi
    if (( rc == 0 )); then ui_ok "No changes since baseline"
    else ui_hint "After legitimate changes (e.g. apt upgrade) re-create the baseline."
         ui_hint "Package files can be verified with: dpkg --verify"; fi
    sg_log INFO "integrity check rc=$rc"
    return "$rc"
}

security_lynis() {
    if ! has_cmd lynis; then
        ui_info "Lynis is a well-known, lightweight, read-only security auditing tool."
        sg_need_root || return
        ui_confirm "Install lynis from Ubuntu repositories?" || return
        sg_lock || return
        apt-get install -y lynis 2>&1 | tail -n 3; sg_unlock
        sg_audit "installed lynis"
    fi
    has_cmd lynis || return
    sg_need_root || return
    local log; log="$SG_LOG_DIR/lynis-$(date +%Y%m%d-%H%M%S).log"
    ui_spin "Running Lynis (quick, low priority)" "$log" sg_low lynis audit system --quick --no-colors || true
    local dat=/var/log/lynis-report.dat
    [[ -r "$dat" ]] || { ui_fail "No Lynis report found"; return; }
    {
        ui_section "Lynis results"
        ui_kv "Hardening index" "$(sed -n 's/^hardening_index=//p' "$dat")"
        echo; printf '  %sWarnings:%s\n' "$C_RED" "$C_RESET"
        sed -n 's/^warning\[\]=//p' "$dat" | awk -F'|' '{printf "   - [%s] %s\n",$1,$2}'
        echo; printf '  %sSuggestions:%s\n' "$C_YELLOW" "$C_RESET"
        sed -n 's/^suggestion\[\]=//p' "$dat" | awk -F'|' '{printf "   - [%s] %s\n",$1,$2}'
        echo; ui_hint "Full output: $log"
    } | ui_page
}

security_rootkit() {
    if has_cmd rkhunter; then sg_need_root && sg_low rkhunter --check --sk --rwo 2>&1 | ui_page
    elif has_cmd chkrootkit; then sg_need_root && sg_low chkrootkit -q 2>&1 | ui_page
    else
        ui_info "No rootkit scanner installed."
        sg_need_root || return
        ui_confirm "Install chkrootkit (lightweight)?" || return
        sg_lock || return; apt-get install -y chkrootkit 2>&1 | tail -n 2; sg_unlock
        sg_audit "installed chkrootkit"
        has_cmd chkrootkit && sg_low chkrootkit -q 2>&1 | ui_page
    fi
}

security_show_fixes() {
    if (( ${#AUD_FIXES[@]} == 0 )); then ui_info "Run an audit first (or nothing to fix)."; return; fi
    ui_section "Recommended fixes from last audit"
    local f; for f in "${AUD_FIXES[@]}"; do printf '  %s\n' "$f"; done
}

security_menu() {
    while true; do
        ui_clear; ui_header "Security" "Audit, hardening and integrity monitoring"
        ui_menu "Security" \
            "1|Quick security audit" "2|Full audit (+ filesystem scan)" "3|Save audit report to file" \
            "4|Show recommended fixes" "5|Harden SSH (wizard)" "6|Apply kernel (sysctl) hardening" \
            "7|Integrity: create baseline" "8|Integrity: check for changes" "9|Verify package files (dpkg --verify)" \
            "10|Run Lynis deep audit" "11|Rootkit scan"
        case "$UI_CHOICE" in
            1) sg_paged security_audit quick ;;
            2) sg_paged security_audit full ;;
            3) ui_prompt "Mode (quick/full)" quick; [[ "$UI_INPUT" == full ]] || UI_INPUT=quick; security_audit_save "$UI_INPUT" ;;
            4) security_show_fixes ;;
            5) security_harden_ssh ;;
            6) security_harden_sysctl ;;
            7) integrity_init ;;
            8) integrity_check ;;
            9) if sg_need_root; then ui_info "Checking package files (this may take a minute)..."
                 sg_low dpkg --verify 2>/dev/null | grep -v ' c /' | head -n 100 | sed 's/^/  /' | ui_page
                 ui_hint "Lines show changed files; '5' = checksum differs. Config files (c) are hidden."; fi ;;
            10) security_lynis ;;
            11) security_rootkit ;;
            0|q|Q) return ;;
            *) ui_warn "Invalid option" ;;
        esac
        ui_pause
    done
}
