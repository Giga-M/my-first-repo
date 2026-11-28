#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# srvguard test-suite: lint, syntax, unit tests, security tests, smoke tests.
# Usage: bash tests/run_tests.sh        (run as root for full coverage)
# ---------------------------------------------------------------------------
set -o nounset -o pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
FIX="$ROOT/tests/fixtures"
TMPD="$(mktemp -d)"
trap 'rm -rf -- "$TMPD"' EXIT
PASS=0 FAIL=0

ok()   { PASS=$((PASS+1)); printf '  \e[32mPASS\e[0m %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  \e[31mFAIL\e[0m %s\n' "$1"; [[ -n "${2:-}" ]] && printf '       %s\n' "$2"; }
check(){ local name="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name"; fi; }
check_not(){ local name="$1"; shift; if "$@" >/dev/null 2>&1; then bad "$name"; else ok "$name"; fi; }
eq()   { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "expected [$3] got [$2]"; fi; }
section(){ printf '\n\e[1m== %s ==\e[0m\n' "$1"; }

export SG_DEV=1 NO_COLOR=1 SG_NO_CLEAR=1 SG_NO_PAGER=1 LANG=C.UTF-8 COLUMNS=100
export SG_LOG_DIR_OVERRIDE="$TMPD/log" SG_STATE_DIR_OVERRIDE="$TMPD/state" SG_CONFIG="$TMPD/none.conf"
SG="${SG_BIN:-$ROOT/srvguard}"   # set SG_BIN=dist/srvguard to test the single-file build

# ---------------------------------------------------------------------------
section "Lint & syntax"
for f in "$SG" "$ROOT"/lib/*.sh "$ROOT"/modules/*.sh "$ROOT"/../install.sh; do
    [[ -f "$f" ]] || continue
    check "bash -n $(basename "$f")" bash -n "$f"
done
if command -v shellcheck >/dev/null; then
    if out=$(cd "$ROOT" && shellcheck -x -s bash -S warning srvguard lib/*.sh modules/*.sh ../install.sh 2>&1); then ok "shellcheck (warning level)"
    else bad "shellcheck" "$(head -n 20 <<<"$out")"; fi
else
    printf '  SKIP shellcheck not installed\n'
fi

# ---------------------------------------------------------------------------
section "Load libraries"
# shellcheck source=/dev/null
source "$SG"
trap 'rm -rf -- "$TMPD"' EXIT   # sourcing srvguard replaced our cleanup trap
sg_harden_env; ui_init; sg_init_dirs
check "state dir created" test -d "$SG_STATE_DIR"
eq "state dir mode 700" "$(stat -c %a "$SG_STATE_DIR")" "700"

# ---------------------------------------------------------------------------
section "Input validation"
check     "ipv4 valid"            valid_ip 192.168.1.10
check_not "ipv4 octet > 255"      valid_ip 192.168.1.256
check_not "ipv4 injection"        valid_ip '1.2.3.4;rm -rf /'
check     "ipv6 valid"            valid_ip 2001:db8::1
check_not "ipv6 garbage"          valid_ip 'zz::1'
check     "cidr v4"               valid_cidr 10.0.0.0/8
check_not "cidr v4 /33"           valid_cidr 10.0.0.0/33
check     "port 22"               valid_port 22
check_not "port 0"                valid_port 0
check_not "port 70000"            valid_port 70000
check_not "port with text"        valid_port '22 && id'
check     "unit nginx.service"    valid_unit nginx.service
check     "unit getty@tty1"       valid_unit getty@tty1.service
check_not "unit option injection" valid_unit '--now'
check_not "unit with space"       valid_unit 'ssh; reboot'
check     "username alice"        valid_username alice
check_not "username with slash"   valid_username '../root'
check_not "username uppercase"    valid_username Root
check_not "dir /proc refused"     valid_dir /proc
check     "dir /etc ok"           valid_dir /etc
check_not "dir missing"           valid_dir /nonexistent-dir
check_not "pattern newline"       valid_pattern $'a\nb'
check_not "pattern empty"         valid_pattern ''
check     "hostname ok"           valid_hostname example.com
check_not "hostname injection"    valid_hostname 'a.com;id'
check     "jail ok"               valid_jail sshd
check_not "jail injection"        valid_jail 'sshd $(id)'

# ---------------------------------------------------------------------------
section "Config loader security"
cfg="$TMPD/test.conf"
cat > "$cfg" <<'EOF'
WARN_PCT=70
CRIT_PCT=$(touch /tmp/srvguard-pwned)
MAX_RESULTS=50 # comment
UNKNOWN_KEY=1
LOW_PRIORITY=7
COLOR=never
EOF
chmod 600 "$cfg"; rm -f /tmp/srvguard-pwned
SG_CONFIG_FILE="$cfg" sg_load_config
eq "WARN_PCT parsed" "$SG_WARN_PCT" "70"
eq "MAX_RESULTS parsed w/ comment" "$SG_MAX_RESULTS" "50"
eq "CRIT_PCT command rejected" "$SG_CRIT_PCT" "90"
check_not "no code executed from config" test -e /tmp/srvguard-pwned
eq "invalid LOW_PRIORITY ignored" "$SG_LOW_PRIORITY" "1"
chmod 666 "$cfg"; SG_WARN_PCT=80
SG_CONFIG_FILE="$cfg" sg_load_config >/dev/null 2>&1
eq "world-writable config ignored" "$SG_WARN_PCT" "80"

# ---------------------------------------------------------------------------
section "SSH log parser (fixture)"
export SG_AUTH_LOG="$FIX/auth.log"
ssh_reset; ssh_parse
eq "successful logins"      "$(awk -F'\t' '$1=="ok"' "$SSH_PARSED" | wc -l)" "3"
eq "attempts (dedup+repeat)" "$(ssh_attempts | awk -F'\t' '{s+=$4} END{print s}')" "9"
eq "unique attacker IPs"    "$(ssh_attempts | cut -f3 | sort -u | wc -l)" "4"
eq "top IP"                 "$(ssh_attempts | awk -F'\t' '{c[$3]+=$4} END{for(i in c) print c[i], i}' | sort -rn | head -1)" "6 203.0.113.10"
eq "empty invalid user"     "$(awk -F'\t' '$4=="198.51.100.20"{print $3}' "$SSH_PARSED")" "(empty)"
eq "ipv6 parsed"            "$(awk -F'\t' '$3=="git"{print $4}' "$SSH_PARSED")" "2001:db8::7"
eq "sshd-session supported" "$(awk -F'\t' '$1=="ok" && $5=="password"{print $3}' "$SSH_PARSED")" "deploy"
eq "legacy timestamp"       "$(awk -F'\t' '$3=="oracle"{print $2}' "$SSH_PARSED")" "Nov 22 11:00:00"
summary=$(ssh_summary)
grep -q "203.0.113.10 (user deploy, 6 failures)" <<<"$summary" && ok "brute-force-success alert" || bad "brute-force-success alert" "$summary"
grep -q "Direct root logins: 1" <<<"$summary" && ok "root login warning" || bad "root login warning"
check "ssh cli summary"  "$SG" ssh summary
check "ssh cli ips"      "$SG" ssh ips
check "ssh cli days"     "$SG" ssh days
eq "ssh cli bad subcmd exit 64" "$("$SG" ssh bogus >/dev/null 2>&1; echo $?)" "64"
ssh_reset
# malicious usernames are sanitised
printf '2026-01-01T00:00:00+00:00 h sshd[1]: Invalid user \e[31mx$(id) from 1.2.3.4 port 1\n' > "$TMPD/evil.log"
SG_AUTH_LOG="$TMPD/evil.log" ssh_parse
eq "escape/shell chars sanitised" "$(cut -f3 "$SSH_PARSED")" "??31mx??id?"
ssh_reset; unset SG_AUTH_LOG

# ---------------------------------------------------------------------------
section "Hardening regressions"
# user input with '*' must not be glob-expanded into file names
_w=(); ( cd /etc && sg_words _w '* nginx' && [[ "${_w[0]}" == '*' && ${#_w[@]} == 2 ]] ) && ok "no glob expansion of user input" || bad "glob expansion of user input"
# terminal escape sequences from untrusted data are neutralised
eq "sg_clean strips ESC/BEL"    "$(printf 'a\e]0;x\ab\n' | sg_clean)" "a?]0;x?b"
eq "sg_cleanstr strips newline" "$(sg_cleanstr $'a\nb\e')" "a?b?"
eq "ui_table strips ESC"        "$(printf 'H\n\e[2Jx\n' | ui_table | tail -n1 | grep -c $'\e\\[2J')" "0"
touch "$TMPD/"$'evil\e]0;T\a.txt'
"$SG" find 'evil*' "$TMPD" > "$TMPD/f.out"
check_not "CLI find output has no raw ESC" grep -q $'\e' "$TMPD/f.out"
# exported shell functions must not hijack commands
out=$(env 'BASH_FUNC_grep%%=() { echo HIJACKED; }' "$SG" find passwd /etc 2>&1)
[[ "$out" != *HIJACKED* && "$out" == *"/etc/passwd"* ]] && ok "exported functions cannot hijack commands" || bad "exported function hijack" "$out"
# code-injection environment variables are removed
check "LD_PRELOAD/PYTHONPATH/LESSOPEN cleared" bash -c "export LD_PRELOAD=/x.so PYTHONPATH=/x LESSOPEN='|/x %s'; source '$SG'; sg_harden_env; [[ -z \${LD_PRELOAD:-}\${PYTHONPATH:-}\${LESSOPEN:-} && \$LESSSECURE == 1 && \$PAGER == cat ]]"
# config inside a group/world-writable directory is ignored
mkdir -m 777 "$TMPD/wwdir"; printf 'WARN_PCT=11\n' > "$TMPD/wwdir/c.conf"; chmod 644 "$TMPD/wwdir/c.conf"
SG_WARN_PCT=80; SG_CONFIG_FILE="$TMPD/wwdir/c.conf" sg_load_config >/dev/null 2>&1
eq "config in world-writable dir ignored" "$SG_WARN_PCT" "80"
SG_WARN_PCT=80

# ---------------------------------------------------------------------------
section "UI helpers"
tbl=$(printf 'A\tBB\n1\t2\nlong-value\t3\n' | ui_table)
eq "table aligned col 2" "$(sed -n 3p <<<"$tbl" | awk '{print index($0,"2")}')" "$(sed -n 4p <<<"$tbl" | awk '{print index($0,"3")}')"
eq "bar width" "$(ui_bar 50 10 | wc -m)" "10"
eq "vlen ignores ansi" "$(ui_vlen $'\e[31mabc\e[0m')" "3"
check "confirm yes"   bash -c "source '$SG'; ui_init; ui_confirm q <<<'y'"
check_not "confirm default no" bash -c "source '$SG'; ui_init; ui_confirm q <<<''"
check_not "confirm_word wrong" bash -c "source '$SG'; ui_init; ui_confirm_word q yes <<<'y'"

# Ubuntu ships mawk, but many servers have gawk as "awk": test both.
for impl in mawk gawk; do
    command -v "$impl" >/dev/null || { printf '  SKIP %s not installed\n' "$impl"; continue; }
    shim="$TMPD/awk-$impl"; mkdir -p "$shim"; ln -sf "$(command -v "$impl")" "$shim/awk"
    out=$(PATH="$shim:$PATH"; printf 'SVC\tMEM\n\u2588x\t5M\nssh.service\t31M\n' | ui_table 2>&1)
    l3=$(sed -n 3p <<<"$out"); l4=$(sed -n 4p <<<"$out"); p3=${l3%%5M*}; p4=${l4%%31M*}   # character positions
    if [[ "$out" != *"awk:"* && -n "$l3" && ${#p3} -eq ${#p4} ]]; then
        ok "ui_table works with $impl (UTF-8 aware alignment)"
    else bad "ui_table with $impl" "$out"; fi
    out=$(PATH="$shim:$PATH"; SG_AUTH_LOG="$FIX/auth.log"; ssh_reset; ssh_parse; ssh_attempts | awk -F'\t' '{s+=$4} END{print s}'; ssh_reset)
    eq "ssh parser with $impl" "$out" "9"
done

# ---------------------------------------------------------------------------
section "CLI smoke tests"
for c in "status" "audit quick" "disk" "ports" "updates list" "version" "help" "f2b status" "find passwd /etc" "grep root /etc"; do
    # shellcheck disable=SC2086
    out=$(timeout 120 "$SG" $c 2>&1); rc=$?
    if (( rc <= 2 )) && [[ -n "$out" ]] && ! grep -qiE 'syntax error|unbound variable|command not found' <<<"$out"; then ok "srvguard $c (rc=$rc)"
    else bad "srvguard $c (rc=$rc)" "$(grep -iE 'error|unbound|not found' <<<"$out" | head -n 3)"; fi
done
eq "unknown command exits 64" "$("$SG" nope >/dev/null 2>&1; echo $?)" "64"
eq "unban rejects bad ip"     "$("$SG" unban '1.2.3.4;id' >/dev/null 2>&1; echo $?)" "64"
eq "find rejects /proc"       "$("$SG" find x /proc >/dev/null 2>&1; echo $?)" "64"
eq "non-tty without command exits 64" "$("$SG" </dev/null >/dev/null 2>&1; echo $?)" "64"
"$SG" find passwd /etc > "$TMPD/find.out"; grep -qx /etc/passwd "$TMPD/find.out" && ok "find returns /etc/passwd" || bad "find returns /etc/passwd"

# ---------------------------------------------------------------------------
section "Interactive menu smoke tests (scripted input)"
menu_test() {  # name input function
    local name="$1" input="$2"; shift 2
    local out rc
    out=$(printf '%b' "$input" | timeout 120 bash -c "source '$SG'; sg_harden_env; ui_init; sg_init_dirs; $*" 2>&1); rc=$?
    if (( rc == 0 )) && ! grep -qiE 'syntax error|unbound variable|command not found|bad substitution|awk: |fatal:|invalid collation' <<<"$out"; then ok "$name"
    else bad "$name (rc=$rc)" "$(grep -iE 'error|unbound|not found|substitution' <<<"$out" | head -n 3)"; fi
}
menu_test "main menu quit"         '0\n' sg_main_menu
menu_test "dashboard menu"         '1\n0\n' sys_menu_dashboard
menu_test "security menu"          '1\n\n4\n\n0\n' security_menu
menu_test "ssh menu"               '0\n' ssh_menu
menu_test "fail2ban menu"          '1\n\n6\n\n0\n' f2b_menu
menu_test "updates menu"           '6\n\n8\n\n0\n' upd_menu
menu_test "filesystem menu"        '1\n\n2\n/etc\n\n3\n/usr\n1\n\n7\n\n9\n\n0\n' fs_menu
menu_test "services menu"          '1\n\n2\n\n0\n' svc_menu
menu_test "processes menu"         '1\n\n2\n\n6\n\n7\n\n0\n' sys_menu_processes
menu_test "network menu"           '1\n\n2\n\n3\n\n6\n\n0\n' net_menu
menu_test "users menu"             '1\n\n2\n\n3\n\n0\n' usr_menu
menu_test "logs menu"              '1\n\n2\n\n3\n\n7\n\n8\n\n0\n' log_menu
menu_test "search menu"            '1\n*.conf\n/etc/ssh\n\n2\nPort\n/etc/ssh\nn\nn\n\n6\n2\nbash\n\n0\n' src_menu
menu_test "reports menu"           '2\n\n0\n' report_menu
menu_test "process kill refuses 1" '1\n' proc_kill
menu_test "invalid option handled" 'zzz\n\n0\n' net_menu

# ---------------------------------------------------------------------------
if [[ $EUID -eq 0 ]]; then
    section "Root-only features"
    SG_INTEGRITY_PATHS="$TMPD/integ"
    mkdir -p "$TMPD/integ"; echo a > "$TMPD/integ/f1"; echo b > "$TMPD/integ/f2"
    integrity_init >/dev/null 2>&1
    check "integrity baseline created" test -s "$SG_STATE_DIR/integrity/baseline.sha256"
    eq "baseline mode 600" "$(stat -c %a "$SG_STATE_DIR/integrity/baseline.sha256")" "600"
    integrity_check >/dev/null 2>&1; eq "integrity clean" "$?" "0"
    echo changed > "$TMPD/integ/f1"; echo new > "$TMPD/integ/f3"; rm "$TMPD/integ/f2"; chmod 777 "$TMPD/integ/f3"
    out=$(integrity_check 2>&1); rc=$?
    eq "integrity detects changes rc" "$rc" "2"
    grep -q "Modified files (1)" <<<"$out" && ok "detects modified" || bad "detects modified" "$out"
    grep -q "New files (1)" <<<"$out" && ok "detects new" || bad "detects new"
    grep -q "Removed files (1)" <<<"$out" && ok "detects removed" || bad "detects removed"
    out=$(report_generate --quiet 2>&1); rc=$?
    grep -q "srvguard report" <<<"$out" && ok "report generated (rc=$rc)" || bad "report generated" "$out"
    f=$(ls -1t "$SG_REPORT_DIR"/report-*.txt | head -n1)
    eq "report mode 600" "$(stat -c %a "$f")" "600"
    check_not "report has no ANSI codes" grep -q $'\e\[' "$f"
    check "sg_write_file atomic" bash -c "source '$SG'; echo hi | sg_write_file '$TMPD/w.txt' 640 && [[ \$(stat -c %a '$TMPD/w.txt') == 640 ]]"
    check "lock prevents parallel run" bash -c "source '$SG'; SG_LOCK_FILE='$TMPD/l'; ui_init; sg_lock; ( source '$SG'; SG_LOCK_FILE='$TMPD/l'; ui_init; sg_lock ) && exit 1 || exit 0"
    out=$(fs_backup_etc 2>&1)
    bk=$(ls -1t "$SG_BACKUP_DIR"/etc-*.tar.gz 2>/dev/null | head -n1)
    [[ -n "$bk" ]] && tar tzf "$bk" > "$TMPD/bk.list" && grep -q '^etc/passwd$' "$TMPD/bk.list" && ok "/etc backup created & readable" || bad "/etc backup" "$out"
    [[ -n "$bk" ]] && eq "backup mode 600" "$(stat -c %a "$bk")" "600"
    # symlink attack on key installation (CVE-class: root writes through user symlink)
    tu=sgtest$$
    if useradd -m -s /bin/bash "$tu" 2>/dev/null; then
        tk="$TMPD/tk"; ssh-keygen -q -t ed25519 -N '' -f "$tk" </dev/null >/dev/null
        echo rootsecret > "$TMPD/victim"; chmod 600 "$TMPD/victim"
        runuser -u "$tu" -- sh -c "mkdir -m700 ~/.ssh && ln -s '$TMPD/victim' ~/.ssh/authorized_keys"
        usr_install_key "$tu" "$(cat "$tk.pub")" >/dev/null 2>&1
        eq "symlinked authorized_keys refused (victim untouched)" "$(cat "$TMPD/victim")" "rootsecret"
        eq "victim ownership unchanged" "$(stat -c %U "$TMPD/victim")" "root"
        runuser -u "$tu" -- sh -c 'rm ~/.ssh/authorized_keys'
        usr_install_key "$tu" "$(cat "$tk.pub")" >/dev/null 2>&1
        eq "normal key install works" "$(stat -c '%U %a' "/home/$tu/.ssh/authorized_keys")" "$tu 600"
        check_not "invalid key rejected" usr_install_key "$tu" "ssh-ed25519 notakey"
        check_not "private key rejected" usr_valid_pubkey "-----BEGIN OPENSSH PRIVATE KEY-----"
        userdel -r "$tu" >/dev/null 2>&1
    else
        printf '  SKIP key-install tests (useradd failed)\n'
    fi
    # root refuses code owned by a non-root user
    if [[ -n "${SG_BIN:-}" ]]; then
        cp "$SG" "$TMPD/sguser"; chown nobody "$TMPD/sguser"; chmod 755 "$TMPD/sguser"
        out=$(SG_DEV=0 bash "$TMPD/sguser" version 2>&1); rc=$?
        [[ $rc -ne 0 && "$out" == *"not root-owned"* ]] && ok "refuses non-root-owned code as root" || bad "refuses non-root-owned code" "$out"
    fi
    # test hooks are ignored for root outside dev mode
    check "root ignores SG_AUTH_LOG override" bash -c "export SG_AUTH_LOG=/etc/shadow; source '$SG'; SG_DEV=0 sg_harden_env; [[ -z \${SG_AUTH_LOG:-} ]]"
    # self-check refuses world-writable code when root
    if [[ -n "${SG_BIN:-}" ]]; then
        cp "$SG" "$TMPD/sgcopy"; chmod 777 "$TMPD/sgcopy"; out=$(SG_DEV=0 "$TMPD/sgcopy" version 2>&1); rc=$?
    else
        cp -a "$ROOT" "$TMPD/copy"; chmod o+w "$TMPD/copy/modules/system.sh"
        out=$(SG_DEV=0 "$TMPD/copy/srvguard" version 2>&1); rc=$?
    fi
    [[ $rc -ne 0 && "$out" == *"world-writable"* ]] && ok "refuses world-writable code as root" || bad "refuses world-writable code" "$out"
fi

# ---------------------------------------------------------------------------
printf '\n\e[1mResult: %d passed, %d failed\e[0m\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
