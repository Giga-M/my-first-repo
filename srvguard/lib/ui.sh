# shellcheck shell=bash
# ---------------------------------------------------------------------------
# srvguard - UI helpers: colors, boxes, bars, tables, menus and prompts.
# Pure Bash + coreutils. Degrades gracefully to ASCII / no colour when the
# output is not a terminal, NO_COLOR is set, or the locale is not UTF-8.
# ---------------------------------------------------------------------------

ui_init() {
    C_RESET='' C_BOLD='' C_DIM='' C_RED='' C_GREEN='' C_YELLOW=''
    C_BLUE='' C_MAGENTA='' C_CYAN='' C_WHITE='' C_GRAY='' C_INV=''
    if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-dumb}" != "dumb" && "${SG_COLOR:-auto}" != "never" ]] \
        || [[ "${SG_COLOR:-auto}" == "always" ]]; then
        C_RESET=$'\e[0m'  C_BOLD=$'\e[1m'   C_DIM=$'\e[2m'
        C_RED=$'\e[31m'   C_GREEN=$'\e[32m' C_YELLOW=$'\e[33m'
        C_BLUE=$'\e[34m'  C_MAGENTA=$'\e[35m' C_CYAN=$'\e[36m'
        C_WHITE=$'\e[97m' C_GRAY=$'\e[90m'  C_INV=$'\e[7m'
    fi

    local cs="${SG_LOCALE_ORIG-${LC_ALL:-${LC_CTYPE:-${LANG:-}}}}"
    if [[ "${SG_ASCII:-0}" != "1" && "$cs" =~ [Uu][Tt][Ff]-?8 ]]; then
        S_OK='✔' S_WARN='⚠' S_FAIL='✘' S_INFO='ℹ' S_ARROW='›' S_DOT='·'
        B_H='─' B_V='│' B_TL='╭' B_TR='╮' B_BL='╰' B_BR='╯'
        BAR_FULL='█' BAR_EMPTY='░'
    else
        S_OK='[OK]' S_WARN='[!!]' S_FAIL='[XX]' S_INFO='[i]' S_ARROW='>' S_DOT='-'
        B_H='-' B_V='|' B_TL='+' B_TR='+' B_BL='+' B_BR='+'
        BAR_FULL='#' BAR_EMPTY='.'
    fi
}

# Terminal width, clamped to a readable range.
ui_width() {
    local w="${COLUMNS:-}"
    if [[ -z "$w" ]] && [[ -t 1 ]] && command -v tput >/dev/null 2>&1; then
        w=$(tput cols 2>/dev/null)
    fi
    [[ "$w" =~ ^[0-9]+$ ]] || w=80
    (( w > 100 )) && w=100
    (( w < 50 )) && w=50
    printf '%s' "$w"
}

# Repeat a string N times.
ui_repeat() {
    local s="$1" n="$2" out=''
    (( n <= 0 )) && return 0
    printf -v out '%*s' "$n" ''
    printf '%s' "${out// /$s}"
}

# Visible length of a string (ignores ANSI colour codes).
ui_vlen() {
    local s="$1"
    s=$(printf '%s' "$s" | sed 's/\x1b\[[0-9;]*m//g')
    printf '%s' "${#s}"
}

ui_strip() { sed 's/\x1b\[[0-9;]*m//g' | sg_clean; }

ui_clear() {
    if [[ -t 1 && "${SG_NO_CLEAR:-0}" != "1" ]]; then printf '\e[H\e[2J'; fi
}

ui_line() {
    local w; w=$(ui_width)
    printf '%s%s%s\n' "$C_GRAY" "$(ui_repeat "${1:-$B_H}" "$w")" "$C_RESET"
}

# Boxed header:  ui_header "Title" "subtitle"
ui_header() {
    local title="$1" sub="${2:-}" w inner tl sl
    w=$(ui_width); inner=$(( w - 2 ))
    tl=$(ui_vlen "$title"); sl=$(ui_vlen "$sub")
    printf '%s%s%s%s%s\n' "$C_CYAN" "$B_TL" "$(ui_repeat "$B_H" "$inner")" "$B_TR" "$C_RESET"
    printf '%s%s%s %s%s%s%*s%s%s%s\n' "$C_CYAN" "$B_V" "$C_RESET" "$C_BOLD$C_WHITE" "$title" "$C_RESET" \
        $(( inner - tl - 1 )) '' "$C_CYAN" "$B_V" "$C_RESET"
    if [[ -n "$sub" ]]; then
        printf '%s%s%s %s%s%s%*s%s%s%s\n' "$C_CYAN" "$B_V" "$C_RESET" "$C_GRAY" "$sub" "$C_RESET" \
            $(( inner - sl - 1 )) '' "$C_CYAN" "$B_V" "$C_RESET"
    fi
    printf '%s%s%s%s%s\n' "$C_CYAN" "$B_BL" "$(ui_repeat "$B_H" "$inner")" "$B_BR" "$C_RESET"
}

# Section divider:  ── Title ─────────
ui_section() {
    local title="$1" w tl
    w=$(ui_width); tl=$(ui_vlen "$title")
    printf '\n%s%s%s %s%s%s %s%s%s\n' "$C_BLUE" "$(ui_repeat "$B_H" 2)" "$C_RESET" \
        "$C_BOLD" "$title" "$C_RESET" "$C_BLUE" "$(ui_repeat "$B_H" $(( w - tl - 4 )))" "$C_RESET"
}

ui_ok()   { printf ' %s%s%s %s\n' "$C_GREEN"  "$S_OK"   "$C_RESET" "$*"; }
ui_warn() { printf ' %s%s%s %s\n' "$C_YELLOW" "$S_WARN" "$C_RESET" "$*"; }
ui_fail() { printf ' %s%s%s %s\n' "$C_RED"    "$S_FAIL" "$C_RESET" "$*"; }
ui_info() { printf ' %s%s%s %s\n' "$C_CYAN"   "$S_INFO" "$C_RESET" "$*"; }
ui_err()  { printf ' %s%s%s %s\n' "$C_RED"    "$S_FAIL" "$C_RESET" "$*" >&2; }
ui_hint() { printf '   %s%s %s%s\n' "$C_GRAY" "$S_ARROW" "$*" "$C_RESET"; }

# Key/value line with aligned key.
ui_kv() {
    printf '  %s%-18s%s %s\n' "$C_GRAY" "$1" "$C_RESET" "$2"
}

# Colour for a percentage, using warn/crit thresholds.
ui_pct_color() {
    local p="${1%%.*}" warn="${2:-${SG_WARN_PCT:-80}}" crit="${3:-${SG_CRIT_PCT:-90}}"
    [[ "$p" =~ ^[0-9]+$ ]] || p=0
    if   (( p >= crit )); then printf '%s' "$C_RED"
    elif (( p >= warn )); then printf '%s' "$C_YELLOW"
    else printf '%s' "$C_GREEN"; fi
}

# Progress bar: ui_bar <percent> [width]
ui_bar() {
    local p="${1%%.*}" width="${2:-24}" fill col
    [[ "$p" =~ ^[0-9]+$ ]] || p=0
    (( p > 100 )) && p=100
    fill=$(( p * width / 100 ))
    col=$(ui_pct_color "$p")
    printf '%s%s%s%s%s' "$col" "$(ui_repeat "$BAR_FULL" "$fill")" "$C_GRAY" \
        "$(ui_repeat "$BAR_EMPTY" $(( width - fill )))" "$C_RESET"
}

# Labeled bar line: ui_meter "Label" pct "extra text"
ui_meter() {
    local label="$1" p="$2" extra="${3:-}" col bw
    (( ${#label} > 14 )) && label="~${label: -13}"
    col=$(ui_pct_color "$p")
    bw=$(( $(ui_width) - 48 )); (( bw < 10 )) && bw=10; (( bw > 30 )) && bw=30
    printf '  %s%-14s%s %s %s%3s%%%s  %s%s%s\n' "$C_GRAY" "$label" "$C_RESET" \
        "$(ui_bar "$p" "$bw")" "$col" "$p" "$C_RESET" "$C_GRAY" "$extra" "$C_RESET"
}

# Render tab-separated stdin as an aligned table. First line = header.
# Pure awk (no dependency on `column`); ANSI codes are ignored for widths.
ui_table() {
    # LC_ALL=C: byte semantics, so the UTF-8 width trick in vlen() works with
    # both mawk and gawk (gawk rejects byte ranges in a UTF-8 locale).
    sg_clean | LC_ALL=C awk -F'\t' -v H="$C_BOLD$C_CYAN" -v R="$C_RESET" -v G="$C_GRAY" -v maxw="$(( $(ui_width) - 2 ))" '
        function vlen(s) { gsub(/\033\[[0-9;]*m/, "", s); gsub(/[\200-\277]/, "", s); return length(s) }
        { rows[NR] = $0; if (NF > nf) nf = NF
          for (i = 1; i <= NF; i++) { l = vlen($i); if (l > w[i]) w[i] = l } }
        END {
            if (NR == 0) exit
            for (r = 1; r <= NR; r++) {
                n = split(rows[r], c, "\t"); line = ""
                for (i = 1; i <= n; i++) {
                    cell = c[i]; pad = (i < n) ? w[i] - vlen(cell) + 2 : 0
                    line = line cell sprintf("%" (pad > 0 ? pad : 0) "s", "")
                }
                if (r == 1) printf "  %s%s%s\n", H, line, R
                else printf "  %s\n", line
                if (r == 1 && NR > 1) {
                    tot = 0; for (i = 1; i <= nf; i++) tot += w[i] + 2
                    if (tot > maxw) tot = maxw
                    s = sprintf("%" (tot - 2) "s", ""); gsub(/ /, "-", s); printf "  %s%s%s\n", G, s, R
                }
            }
        }'
}

# Indent and optionally page long output.
ui_page() {
    local tmp lines rows
    tmp=$(mktemp "${TMPDIR:-/tmp}/srvguard.XXXXXX") || { cat; return; }
    cat > "$tmp"
    lines=$(wc -l < "$tmp")
    rows=$(tput lines 2>/dev/null || echo 40)
    if [[ -t 1 ]] && (( lines > rows - 4 )) && command -v less >/dev/null 2>&1 && [[ "${SG_NO_PAGER:-0}" != "1" ]]; then
        LESSSECURE=1 less -RFX "$tmp"
    else
        cat "$tmp"
    fi
    rm -f -- "$tmp"
}

# Read a line from the user into UI_INPUT. ui_prompt "Question" [default]
UI_INPUT=''
ui_prompt() {
    local q="$1" def="${2:-}" hint=''
    [[ -n "$def" ]] && hint=" ${C_GRAY}[${def}]${C_RESET}"
    printf ' %s%s%s %s%s: ' "$C_MAGENTA" "$S_ARROW" "$C_RESET" "$q" "$hint"
    if ! IFS= read -r UI_INPUT; then UI_INPUT=''; echo; return 1; fi
    # strip control characters
    UI_INPUT=$(printf '%s' "$UI_INPUT" | tr -d '\000-\010\013-\037\177')
    [[ -z "$UI_INPUT" ]] && UI_INPUT="$def"
    return 0
}

# Yes/No confirmation, default No.
ui_confirm() {
    local ans
    printf ' %s%s%s %s %s[y/N]%s: ' "$C_YELLOW" "$S_WARN" "$C_RESET" "$1" "$C_GRAY" "$C_RESET"
    IFS= read -r ans || return 1
    [[ "$ans" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# Strong confirmation for dangerous actions: user must type a word.
ui_confirm_word() {
    local msg="$1" word="${2:-yes}" ans
    printf ' %s%s%s %s\n' "$C_RED" "$S_WARN" "$C_RESET" "$msg"
    printf '   Type %s%s%s to continue: ' "$C_BOLD" "$word" "$C_RESET"
    IFS= read -r ans || return 1
    [[ "$ans" == "$word" ]]
}

ui_pause() {
    [[ -t 0 ]] || return 0
    printf '\n %sPress Enter to continue...%s' "$C_GRAY" "$C_RESET"
    IFS= read -r _ || true
}

# Menu: ui_menu "Title" "key|Label" "key|Label" ...   -> UI_CHOICE
# Items whose key is "-" render as a separator/group heading.
UI_CHOICE=''
ui_menu() {
    local title="$1"; shift
    local item key label w cols=1 i=0 n
    local -a keys=() labels=()
    for item in "$@"; do keys+=("${item%%|*}"); labels+=("${item#*|}"); done
    n=${#keys[@]}
    w=$(ui_width)
    (( w >= 84 && n > 8 )) && cols=2
    ui_section "$title"
    if (( cols == 2 )); then
        local half=$(( (n + 1) / 2 )) colw=$(( (w - 4) / 2 )) left right
        for (( i = 0; i < half; i++ )); do
            left=$(ui_menu_fmt "${keys[i]}" "${labels[i]}")
            right=''
            (( i + half < n )) && right=$(ui_menu_fmt "${keys[i+half]}" "${labels[i+half]}")
            printf '  %s%*s%s\n' "$left" $(( colw - $(ui_vlen "$left") )) '' "$right"
        done
    else
        for (( i = 0; i < n; i++ )); do
            printf '  %s\n' "$(ui_menu_fmt "${keys[i]}" "${labels[i]}")"
        done
    fi
    printf '  %s\n' "$(ui_menu_fmt 0 'Back / Quit')"
    echo
    ui_prompt "Select option" || { UI_CHOICE='0'; return; }
    UI_CHOICE="$UI_INPUT"
}

ui_menu_fmt() {
    local key="$1" label="$2"
    if [[ "$key" == "-" ]]; then
        printf '%s%s%s' "$C_GRAY" "$label" "$C_RESET"
    else
        printf '%s%3s%s %s' "$C_BOLD$C_CYAN" "$key)" "$C_RESET" "$label"
    fi
}

# Run a command with a spinner; output captured to a file.
# ui_spin "message" logfile cmd args...
ui_spin() {
    local msg="$1" log="$2"; shift 2
    local frames='|/-\' i=0 pid rc
    [[ "$S_OK" == '✔' ]] && frames='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
    "$@" >"$log" 2>&1 &
    pid=$!
    if [[ -t 1 ]]; then
        while kill -0 "$pid" 2>/dev/null; do
            printf '\r %s%s%s %s ' "$C_CYAN" "${frames:i++%${#frames}:1}" "$C_RESET" "$msg"
            sleep 0.15
        done
        printf '\r\e[K'
    fi
    wait "$pid"; rc=$?
    if (( rc == 0 )); then ui_ok "$msg"; else ui_fail "$msg (exit $rc, see $log)"; fi
    return "$rc"
}

# Run a function in the CURRENT shell (so its globals persist), then page output.
sg_paged() {
    local tmp
    tmp=$(mktemp "${TMPDIR:-/tmp}/srvguard.XXXXXX") || { "$@"; return; }
    "$@" > "$tmp"
    local rc=$?
    ui_page < "$tmp"
    rm -f -- "$tmp"
    return "$rc"
}
