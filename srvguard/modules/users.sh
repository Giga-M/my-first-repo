# shellcheck shell=bash
# ---------------------------------------------------------------------------
# srvguard - Users & access: accounts, sudoers, SSH keys, lock/unlock.
# ---------------------------------------------------------------------------

usr_list() {
    ui_section "Login-capable accounts"
    { printf 'USER\tUID\tGROUPS\tSHELL\tPASSWORD\tLAST LOGIN\n'
      awk -F: '($3>=1000 && $3<65534) || $3==0 {print $1":"$3":"$7}' /etc/passwd |
      while IFS=: read -r u uid sh; do
          [[ "$sh" =~ (nologin|false)$ ]] && continue
          local pw="?" ll
          if sg_is_root; then
              case "$(passwd -S -- "$u" 2>/dev/null | awk '{print $2}')" in
                  P) pw="set" ;; L) pw="LOCKED" ;; NP) pw="EMPTY!" ;; *) pw="?" ;;
              esac
          fi
          ll=$(lastlog -u "$u" 2>/dev/null | awk 'NR==2{ if ($0 ~ /Never logged in/) print "never"; else if (NF>=6) print $(NF-4), $(NF-3), $(NF-2), $NF }')
          printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$u" "$uid" "$(id -nG -- "$u" 2>/dev/null | tr ' ' ',' | cut -c1-30)" "${sh##*/}" "$pw" "${ll:--}"
      done
    } | ui_table | sed -e "s/EMPTY!/${C_RED}EMPTY!${C_RESET}/" -e "s/LOCKED/${C_YELLOW}LOCKED${C_RESET}/"
}

usr_sudoers() {
    ui_section "Administrators"
    local g; for g in sudo admin wheel; do
        getent group "$g" >/dev/null && ui_kv "group $g" "$(getent group "$g" | cut -d: -f4 | tr ',' ' ')"
    done
    if sg_is_root; then
        ui_section "sudoers rules"
        grep -hvE '^\s*(#|$|Defaults)' /etc/sudoers /etc/sudoers.d/* 2>/dev/null | sed 's/^/  /' |
            sed "s/NOPASSWD/${C_YELLOW}NOPASSWD${C_RESET}/"
        visudo -c >/dev/null 2>&1 && ui_ok "sudoers syntax valid" || ui_fail "sudoers syntax errors! (visudo -c)"
    fi
}

usr_ask() {
    ui_prompt "Username" || return 1
    valid_username "$UI_INPUT" && id -- "$UI_INPUT" >/dev/null 2>&1 || { ui_fail "No such user"; return 1; }
    USR_NAME="$UI_INPUT"
}

usr_keys() {
    usr_ask || return
    local home f; home=$(getent passwd "$USR_NAME" | cut -d: -f6); f="$home/.ssh/authorized_keys"
    if [[ ! -r "$f" ]]; then ui_info "No readable $f"; return; fi
    ui_section "Authorized keys for $USR_NAME"
    local n=0 line fp
    while IFS= read -r line; do
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        n=$((n+1))
        fp=$(ssh-keygen -lf /dev/stdin <<<"$line" 2>/dev/null) || fp="(unparseable entry)"
        printf '  %s%2d)%s %s\n' "$C_CYAN" "$n" "$C_RESET" "$fp"
        [[ "$line" == *'command="'* || "$line" == *'from="'* ]] && printf '      %soptions: %s%s\n' "$C_GRAY" "${line%% ssh-*}" "$C_RESET"
    done < "$f"
    (( n == 0 )) && ui_info "File is empty"
    ui_kv "Permissions" "$(stat -c '%a %U:%G' -- "$home/.ssh") (.ssh)  $(stat -c '%a %U:%G' -- "$f") (authorized_keys)"
}

usr_add_key() {
    sg_need_root || return
    usr_ask || return
    ui_prompt "Paste the PUBLIC key (ssh-ed25519 AAAA... comment)" || return
    local key="$UI_INPUT" home grp
    [[ "$key" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com)\ [A-Za-z0-9+/=]+(\ .*)?$ ]] ||
        { ui_fail "That does not look like an OpenSSH public key"; return; }
    [[ "$key" == *PRIVATE* ]] && { ui_fail "Never paste private keys!"; return; }
    ssh-keygen -lf /dev/stdin <<<"$key" >/dev/null 2>&1 || { ui_fail "Invalid key"; return; }
    [[ "$key" == ssh-rsa* ]] && (( $(ssh-keygen -lf /dev/stdin <<<"$key" | awk '{print $1}') < 3072 )) && ui_warn "RSA key shorter than 3072 bits; ed25519 recommended."
    home=$(getent passwd "$USR_NAME" | cut -d: -f6); grp=$(id -gn -- "$USR_NAME")
    install -d -m 700 -o "$USR_NAME" -g "$grp" -- "$home/.ssh"
    if [[ -f "$home/.ssh/authorized_keys" ]] && grep -qF -- "$(awk '{print $2}' <<<"$key")" "$home/.ssh/authorized_keys"; then
        ui_info "Key already present"; return
    fi
    printf '%s\n' "$key" >> "$home/.ssh/authorized_keys"
    chown "$USR_NAME:$grp" -- "$home/.ssh/authorized_keys"; chmod 600 -- "$home/.ssh/authorized_keys"
    ui_ok "Key added for $USR_NAME: $(ssh-keygen -lf /dev/stdin <<<"$key")"
    sg_audit "ssh key added user=$USR_NAME fp=$(ssh-keygen -lf /dev/stdin <<<"$key" | awk '{print $2}')"
}

usr_lock() {
    sg_need_root || return
    usr_ask || return
    local u="$USR_NAME"
    [[ "$u" == root ]] && { ui_fail "Refusing to lock root (use SSH hardening instead)"; return; }
    [[ "$u" == "$(sg_actor)" ]] && { ui_fail "Refusing to lock your own account"; return; }
    ui_info "Locking disables the password AND sets the account expired (also blocks SSH keys)."
    ui_confirm "Lock account '$u'?" || return
    usermod -L -e 1 -- "$u" && ui_ok "Account $u locked" && sg_audit "user locked: $u"
    if who | awk '{print $1}' | grep -qxF -- "$u"; then
        ui_warn "$u is logged in right now."
        ui_confirm "Terminate their sessions?" && pkill -KILL -u "$u" && sg_audit "sessions killed: $u"
    fi
}

usr_unlock() {
    sg_need_root || return
    usr_ask || return
    ui_confirm "Unlock account '$USR_NAME'?" || return
    usermod -U -e '' -- "$USR_NAME" 2>/dev/null || usermod -e '' -- "$USR_NAME"
    ui_ok "Account $USR_NAME unlocked"; sg_audit "user unlocked: $USR_NAME"
    passwd -S -- "$USR_NAME" 2>/dev/null | grep -q ' NP ' && ui_warn "User has no password set (key login only)."
}

usr_add_admin() {
    sg_need_root || return
    ui_section "Create an administrator account"
    ui_prompt "New username" || return
    local u="$UI_INPUT"
    valid_username "$u" || { ui_fail "Invalid username (lowercase letters, digits, - _)"; return; }
    id -- "$u" >/dev/null 2>&1 && { ui_fail "User exists"; return; }
    ui_confirm "Create '$u' and add to the sudo group?" || return
    useradd -m -s /bin/bash -G sudo -- "$u" || { ui_fail "useradd failed"; return; }
    chmod 750 -- "/home/$u" 2>/dev/null
    sg_audit "admin user created: $u"
    ui_ok "User $u created"
    if ui_confirm "Set a password now (needed for sudo)?"; then passwd -- "$u"; fi
    ui_info "Now add their SSH public key (next step)."
    USR_NAME="$u"
    ui_prompt "Paste PUBLIC key (or leave empty to skip)" "" || return
    if [[ -n "$UI_INPUT" ]]; then
        local key="$UI_INPUT"
        if ssh-keygen -lf /dev/stdin <<<"$key" >/dev/null 2>&1 && [[ "$key" != *PRIVATE* ]]; then
            install -d -m 700 -o "$u" -g "$u" -- "/home/$u/.ssh"
            printf '%s\n' "$key" > "/home/$u/.ssh/authorized_keys"
            chown "$u:$u" "/home/$u/.ssh/authorized_keys"; chmod 600 "/home/$u/.ssh/authorized_keys"
            ui_ok "Key installed"; sg_audit "ssh key added user=$u"
        else
            ui_fail "Invalid public key - add it later via 'Add SSH key'"
        fi
    fi
}

usr_aging() {
    usr_ask || return
    sg_need_root || return
    chage -l -- "$USR_NAME" | sed 's/^/  /'
}

usr_menu() {
    while true; do
        ui_clear; ui_header "Users & Access" "Accounts, sudo rights and SSH keys"
        ui_menu "Users" \
            "1|List accounts" "2|Administrators & sudoers" "3|Who is logged in" "4|Show a user's SSH keys" \
            "5|Add SSH key to a user" "6|Lock a user" "7|Unlock a user" "8|Create admin user" "9|Password aging info"
        case "$UI_CHOICE" in
            1) usr_list ;;
            2) usr_sudoers | ui_page ;;
            3) w 2>/dev/null | sed 's/^/  /' ;;
            4) usr_keys ;;
            5) usr_add_key ;;
            6) usr_lock ;;
            7) usr_unlock ;;
            8) usr_add_admin ;;
            9) usr_aging ;;
            0|q|Q) return ;;
            *) ui_warn "Invalid option" ;;
        esac
        ui_pause
    done
}
