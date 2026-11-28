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
    [[ -L "$f" || -L "$home/.ssh" ]] && ui_warn "SECURITY: $f (or ~/.ssh) is a symlink"
    if ! usr_as "$USR_NAME" test -r "$f" 2>/dev/null; then ui_info "No readable $f"; return; fi
    ui_section "Authorized keys for $USR_NAME"
    local n=0 line fp
    while IFS= read -r line; do
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        n=$((n+1))
        fp=$(ssh-keygen -lf /dev/stdin <<<"$line" 2>/dev/null) || fp="(unparseable entry)"
        printf '  %s%2d)%s %s\n' "$C_CYAN" "$n" "$C_RESET" "$(sg_cleanstr "$fp")"
        [[ "$line" == *'command="'* || "$line" == *'from="'* ]] && printf '      %soptions: %s%s\n' "$C_GRAY" "$(sg_cleanstr "${line%% ssh-*}")" "$C_RESET"
    done < <(usr_as "$USR_NAME" cat -- "$f" 2>/dev/null)
    (( n == 0 )) && ui_info "File is empty"
    ui_kv "Permissions" "$(stat -c '%a %U:%G' -- "$home/.ssh") (.ssh)  $(stat -c '%a %U:%G' -- "$f") (authorized_keys)"
}

# Validate an OpenSSH public key. Echoes its fingerprint on success.
usr_valid_pubkey() {
    local key="$1"
    [[ "$key" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com)\ [A-Za-z0-9+/=]+(\ [^[:cntrl:]]*)?$ ]] || return 1
    [[ "$key" == *PRIVATE* ]] && return 1
    ssh-keygen -lf /dev/stdin <<<"$key" 2>/dev/null
}

# Run a command as another user (never write into user-owned paths as root:
# a symlink planted by the user could redirect the write to /etc/shadow etc.)
usr_as() {
    local u="$1"; shift
    if has_cmd runuser; then runuser -u "$u" -- "$@"
    elif has_cmd setpriv; then setpriv --reuid="$u" --regid="$(id -g -- "$u")" --init-groups -- "$@"
    else ui_fail "runuser/setpriv not available"; return 1; fi
}

# usr_install_key <user> <key>   - safe against symlink/ownership attacks
usr_install_key() {
    local u="$1" key="$2" home fp
    fp=$(usr_valid_pubkey "$key") || { ui_fail "That is not a valid OpenSSH PUBLIC key"; return 1; }
    home=$(getent passwd "$u" | cut -d: -f6)
    [[ -n "$home" && -d "$home" ]] || { ui_fail "Home directory of $u not found"; return 1; }
    local p
    for p in "$home/.ssh" "$home/.ssh/authorized_keys"; do
        if [[ -L "$p" ]]; then ui_fail "SECURITY: $p is a symlink - refusing (possible attack)"; sg_audit "refused key install, symlink: $p"; return 1; fi
        if [[ -e "$p" && "$(stat -c %U -- "$p")" != "$u" ]]; then ui_fail "SECURITY: $p is not owned by $u - refusing"; return 1; fi
    done
    if [[ "$key" == ssh-rsa* ]] && (( $(awk '{print $1}' <<<"$fp") < 3072 )); then
        ui_warn "RSA key shorter than 3072 bits; ed25519 is recommended."
    fi
    if usr_as "$u" grep -qsF -- "$(awk '{print $2}' <<<"$key")" "$home/.ssh/authorized_keys"; then
        ui_info "Key already present for $u"; return 0
    fi
    # The write happens with the user's own privileges.
    if printf '%s\n' "$key" | usr_as "$u" sh -c 'umask 077; mkdir -p -- "$1" && chmod 700 -- "$1" && cat >> "$1/authorized_keys" && chmod 600 -- "$1/authorized_keys"' _ "$home/.ssh"; then
        ui_ok "Key added for $u: $fp"
        sg_audit "ssh key added user=$u fp=$(awk '{print $2}' <<<"$fp")"
    else
        ui_fail "Could not write $home/.ssh/authorized_keys"; return 1
    fi
}

usr_add_key() {
    sg_need_root || return
    usr_ask || return
    ui_prompt "Paste the PUBLIC key (ssh-ed25519 AAAA... comment)" || return
    usr_install_key "$USR_NAME" "$UI_INPUT"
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
        usr_install_key "$u" "$UI_INPUT" || ui_hint "Add it later via 'Add SSH key to a user'."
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
            3) w 2>/dev/null | sg_clean | sed 's/^/  /' ;;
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
