#!/usr/bin/env bash
# Opens every option of every menu with empty answers (= cancel / defaults)
# and fails if any error message appears.  Usage: bash tests/menu_sweep.sh [srvguard-file]
SG="${1:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/srvguard}"
export SG_DEV=1 NO_COLOR=1 SG_NO_CLEAR=1 SG_NO_PAGER=1 LANG=C.UTF-8 COLUMNS=100
T=$(mktemp -d); export SG_LOG_DIR_OVERRIDE="$T/log" SG_STATE_DIR_OVERRIDE="$T/state"
declare -A MENUS=([sys_menu_dashboard]="1 3" [security_menu]="1 2 3 4 5 6 7 8 9 10 11" [ssh_menu]="1 2 3 4 5 6 7 8 9"
  [f2b_menu]="1 2 3 4 5 6 7 8 9" [upd_menu]="1 2 3 4 5 6 8 9 10 11 12" [fs_menu]="1 2 3 4 5 6 7 8 9"
  [svc_menu]="1 2 3 4 5 6 7 8" [sys_menu_processes]="1 2 3 4 5 6 7" [net_menu]="1 2 3 4 5 6 7 8 9 10 11"
  [usr_menu]="1 2 3 4 5 6 7 8 9" [log_menu]="1 2 3 4 6 7 8" [src_menu]="1 2 3 4 5 6" [report_menu]="1 2 3 4")
fails=0; n=0
for m in "${!MENUS[@]}"; do for o in ${MENUS[$m]}; do
    n=$((n+1))
    out=$( { printf '%s\n' "$o"; for i in $(seq 1 25); do echo; done; printf '0\n0\n0\n0\n'; } |
           timeout 240 bash -c "source '$SG'; sg_harden_env; ui_init; sg_init_dirs; $m" 2>&1 )
    rc=$?
    bad=$(grep -aiE 'awk:|gawk: |fatal|syntax error|unbound variable|command not found|bad substitution|invalid (collation|character|regular)|integer expression expected|unexpected token' <<<"$out" | head -n 2)
    if [[ -n "$bad" || $rc -ne 0 ]]; then fails=$((fails+1)); echo "FAIL $m option $o (rc=$rc): $bad"; fi
done; done
rm -rf "$T"; echo "sweep: $n menu options, $fails failures"
(( fails == 0 ))
