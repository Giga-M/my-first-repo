# shellcheck shell=bash
# ---------------------------------------------------------------------------
# srvguard - Filesystem & disk management, cleanup assistant, /etc backups.
# Scans run with low CPU/IO priority and never cross filesystems (-xdev).
# ---------------------------------------------------------------------------

fs_ask_dir() {  # fs_ask_dir "prompt" default -> FS_DIR
    ui_prompt "$1" "${2:-/}" || return 1
    FS_DIR=$(valid_dir "$UI_INPUT") || { ui_fail "Not a valid directory (or a virtual fs like /proc)"; return 1; }
}

fs_usage() {
    ui_section "Disk usage"
    df -P -T -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null | awk 'NR>1{gsub(/%/,"",$6); print $7, $6, $2, $3, $4, $5, $1}' |
    while read -r mnt pct type size used avail dev; do
        ui_meter "$mnt" "$pct" "$(human_bytes $(( used * 1024 )))/$(human_bytes $(( size * 1024 ))) $type $dev"
    done
    ui_section "Inode usage"
    df -P -i -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null | awk 'NR>1 && $2>0{gsub(/%/,"",$5); print $6, $5, $3, $2}' |
    while read -r mnt pct used total; do ui_meter "$mnt" "$pct" "$used / $total inodes"; done
    local ro; ro=$(findmnt -rno TARGET,OPTIONS -t ext4,xfs,btrfs 2>/dev/null | awk '$2 ~ /(^|,)ro(,|$)/{print $1}')
    [[ -n "$ro" ]] && ui_fail "Read-only filesystems (possible disk errors!): $ro"
}

fs_big_dirs() {
    fs_ask_dir "Directory to analyse" "/" || return
    ui_info "Scanning $FS_DIR (same filesystem only, low priority)..."
    ui_section "Largest directories in $FS_DIR"
    { printf 'SIZE\tDIRECTORY\n'
      sg_low du -x -h --max-depth=1 -- "$FS_DIR" 2>/dev/null | sort -rh | head -n 20 | awk -F'\t' '{print $1"\t"$2}'
    } | ui_table
}

fs_big_files() {
    fs_ask_dir "Directory to search" "/" || return
    ui_prompt "Minimum size in MB" 100; local min="$UI_INPUT"
    valid_int "$min" || min=100
    ui_section "Files larger than ${min}MB in $FS_DIR"
    { printf 'SIZE\tMODIFIED\tFILE\n'
      sg_low find "$FS_DIR" -xdev -type f -size +"${min}"M -printf '%s\t%TY-%Tm-%Td\t%p\n' 2>/dev/null |
        sort -t$'\t' -k1,1rn | head -n 30 |
        while IFS=$'\t' read -r s d p; do printf '%s\t%s\t%s\n' "$(human_bytes "$s")" "$d" "$p"; done
    } | ui_table
}

fs_recent() {
    fs_ask_dir "Directory" "/etc" || return
    ui_prompt "Modified within last N minutes" 60; local m="$UI_INPUT"
    valid_int "$m" || m=60
    ui_section "Files modified in the last $m minutes under $FS_DIR"
    { printf 'MODIFIED\tOWNER\tMODE\tFILE\n'
      sg_low find "$FS_DIR" -xdev -type f -mmin -"$m" -printf '%TY-%Tm-%Td %TH:%TM\t%u\t%m\t%p\n' 2>/dev/null |
        sort -r | head -n "$SG_MAX_RESULTS"
    } | ui_table | ui_page
}

fs_inspect() {
    ui_prompt "File or directory path" || return
    local p="$UI_INPUT"
    [[ -e "$p" && "$p" != *$'\n'* ]] || { ui_fail "Path not found"; return; }
    ui_section "$(sg_cleanstr "$p")"
    stat -- "$p" | sg_clean | sed 's/^/  /'
    has_cmd getfacl && getfacl -p -- "$p" 2>/dev/null | grep -vE '^#|^$' | sg_clean | sed 's/^/  acl: /'
    has_cmd lsattr && [[ -f "$p" || -d "$p" ]] && lsattr -d -- "$p" 2>/dev/null | sg_clean | sed 's/^/  attr: /'
    [[ -f "$p" ]] && has_cmd file && ui_kv "Type" "$(file -b -- "$p")"
    [[ -f "$p" ]] && has_cmd dpkg && ui_kv "Package" "$(dpkg -S -- "$p" 2>/dev/null | cut -d: -f1 || echo 'not from a package')"
    if [[ -d "$p" ]]; then ui_section "Contents"; ls -lah --group-directories-first -- "$p" | head -n 40 | sg_clean | sed 's/^/  /'; fi
}

fs_cleanup() {
    sg_need_root || return
    ui_section "Cleanup assistant - reclaimable space"
    local apt_c jr old_logs old_tmp
    apt_c=$(du -sb /var/cache/apt/archives 2>/dev/null | cut -f1)
    jr=$(journalctl --disk-usage 2>/dev/null | grep -oE '[0-9.]+[KMGT]?B?' | head -n1)
    old_logs=$(find /var/log -xdev -type f \( -name '*.gz' -o -name '*.[0-9]' -o -name '*.old' \) -printf '%s\n' 2>/dev/null | awk '{s+=$1} END{print s+0}')
    old_tmp=$(find /tmp /var/tmp -xdev -type f -atime +10 -printf '%s\n' 2>/dev/null | awk '{s+=$1} END{print s+0}')
    ui_kv "1) APT cache" "$(human_bytes "${apt_c:-0}")"
    ui_kv "2) Journal logs" "${jr:-n/a}"
    ui_kv "3) Rotated logs" "$(human_bytes "$old_logs")"
    ui_kv "4) Old temp files" "$(human_bytes "$old_tmp") (not accessed for 10+ days)"
    ui_kv "5) Unused packages" "$(apt-get -s autoremove 2>/dev/null | grep -c '^Remv') package(s)"
    has_cmd snap && ui_kv "6) Old snap revisions" "$(snap list --all 2>/dev/null | awk '/disabled/' | grep -c .) revision(s)"
    has_cmd docker && ui_kv "7) Docker" "$(docker system df 2>/dev/null | awk 'NR>1{print $1": "$NF}' | tr '\n' ' ')"
    ui_prompt "Clean which items (e.g. 1 2 3, empty = none)" "" || return
    local i items=(); sg_words items "$UI_INPUT"
    for i in "${items[@]}"; do
        case "$i" in
            1) apt-get clean && ui_ok "APT cache cleaned" ;;
            2) ui_prompt "Keep journal size" "200M"; [[ "$UI_INPUT" =~ ^[0-9]+[KMG]$ ]] || UI_INPUT=200M
               journalctl --vacuum-size="$UI_INPUT" 2>&1 | tail -n1 | sed 's/^/  /' ;;
            3) ui_confirm "Delete rotated/compressed logs in /var/log?" &&
               find /var/log -xdev -type f \( -name '*.gz' -o -name '*.[0-9]' -o -name '*.old' \) -delete && ui_ok "Rotated logs removed" ;;
            4) ui_confirm "Delete files in /tmp and /var/tmp not accessed for 10+ days?" &&
               { find /tmp /var/tmp -xdev -type f -atime +10 ! -name '.X*' ! -path '*/systemd-private-*' -delete 2>/dev/null; ui_ok "Old temp files removed"; } ;;
            5) apt-get -y autoremove --purge 2>&1 | tail -n 2 | sed 's/^/  /' ;;
            6) has_cmd snap && snap list --all | awk '/disabled/{print $1, $3}' | while read -r n r; do snap remove "$n" --revision="$r"; done ;;
            7) has_cmd docker && ui_confirm "Run 'docker system prune' (stopped containers, dangling images, unused networks)?" && docker system prune -f ;;
            *) ui_warn "Unknown item $i" ;;
        esac
        sg_audit "cleanup item=$i"
    done
}

fs_mounts() {
    ui_section "Mounted filesystems"
    findmnt -rno TARGET,SOURCE,FSTYPE,OPTIONS -t nosysfs,noproc,nodevtmpfs,nocgroup2,nocgroup,nosecurityfs,nodebugfs,notracefs,nobpf,nopstore,noconfigfs,nofusectl,nomqueue,nohugetlbfs,noautofs,nobinfmt_misc,nosquashfs 2>/dev/null |
        awk '{printf "%s\t%s\t%s\t%s\n", $1, $2, $3, substr($4,1,50)}' | { printf 'MOUNT\tSOURCE\tTYPE\tOPTIONS\n'; cat; } | ui_table
    ui_section "Block devices"
    lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT 2>/dev/null | sed 's/^/  /'
    if [[ -r /var/log/kern.log ]] || has_cmd journalctl; then
        local e; e=$(journalctl -k -p err --no-pager -q 2>/dev/null | grep -iE 'I/O error|EXT4-fs error|XFS.*(error|corrupt)|blk_update_request' | tail -n 5)
        [[ -n "$e" ]] && { ui_fail "Disk errors in kernel log:"; sed 's/^/   /' <<<"$e"; }
    fi
}

fs_backup_etc() {
    sg_need_root || return
    local f; f="$SG_BACKUP_DIR/etc-$(hostname)-$(date +%Y%m%d-%H%M%S).tar.gz"
    local free; free=$(df -k --output=avail "$SG_BACKUP_DIR" | tail -n1 | tr -d " ")
    (( free < 102400 )) && { ui_fail "Less than 100MB free; not creating backup"; return; }
    ui_spin "Backing up /etc" "$SG_LOG_DIR/backup.log" sg_low tar --one-file-system -czf "$f" -C / etc || return
    chmod 600 -- "$f"
    ui_ok "Saved $f ($(du -h -- "$f" | cut -f1))"
    sg_audit "etc backup $f"
    # retention
    ls -1t "$SG_BACKUP_DIR"/etc-*.tar.gz 2>/dev/null | tail -n +"$(( SG_BACKUP_KEEP + 1 ))" | while read -r old; do rm -f -- "$old"; done
    ui_hint "Keeping the newest $SG_BACKUP_KEEP backups. Copy them off-server for real disaster recovery."
}

fs_list_backups() {
    ui_section "Backups in $SG_BACKUP_DIR"
    ls -lh "$SG_BACKUP_DIR" 2>/dev/null | tail -n +2 | sed 's/^/  /'
}

fs_menu() {
    while true; do
        ui_clear; ui_header "Filesystem & Disk" "Usage, cleanup and backups"
        ui_menu "Filesystem" \
            "1|Disk & inode usage" "2|Largest directories" "3|Largest files" "4|Recently modified files" \
            "5|Inspect file/dir (perms, owner, package)" "6|Cleanup assistant" "7|Mounts, block devices, disk errors" \
            "8|Backup /etc now" "9|List backups"
        case "$UI_CHOICE" in
            1) fs_usage ;;
            2) fs_big_dirs ;;
            3) fs_big_files ;;
            4) fs_recent ;;
            5) fs_inspect ;;
            6) fs_cleanup ;;
            7) fs_mounts | ui_page ;;
            8) fs_backup_etc ;;
            9) fs_list_backups ;;
            0|q|Q) return ;;
            *) ui_warn "Invalid option" ;;
        esac
        ui_pause
    done
}
