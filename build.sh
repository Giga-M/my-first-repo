#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Build the single-file version of srvguard:  dist/srvguard (+ .sha256)
#   ./build.sh
# Upload dist/srvguard to the server, then:  sudo bash srvguard install
# ---------------------------------------------------------------------------
set -o errexit -o nounset -o pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
SRC=srvguard
OUT=dist/srvguard
MODULES=(system security sshlog fail2ban updates services network users filesystem search logs report)

mkdir -p dist
tmp=$(mktemp dist/.build.XXXXXX)
trap 'rm -f -- "$tmp"' EXIT

strip() { grep -v -E '^# shellcheck shell=bash$' -- "$1"; }

{
    awk '/^# @@SOURCES_BEGIN/{exit} {print} NR==1{print "# shellcheck disable=SC2034,SC2119,SC2120,SC2015,SC2174  # shared globals across inlined modules"}' "$SRC/srvguard"
    echo "# ===== single-file build $(date -u '+%Y-%m-%d %H:%M UTC') (commit $(git rev-parse --short HEAD 2>/dev/null || echo unknown)) ====="
    echo "SG_BUNDLED=1"
    for f in lib/ui.sh lib/core.sh; do
        echo; echo "# ===== $f ====="; strip "$SRC/$f"
    done
    for m in "${MODULES[@]}"; do
        echo; echo "# ===== modules/$m.sh ====="; strip "$SRC/modules/$m.sh"
    done
    echo; echo "# ===== default config ====="
    echo "sg_default_config() {"
    echo "    cat <<'__SRVGUARD_CONF__'"
    cat "$SRC/conf/srvguard.conf"
    echo "__SRVGUARD_CONF__"
    echo "}"
    echo "# ===== main ====="
    awk 'f{print} /^# @@SOURCES_END/{f=1}' "$SRC/srvguard"
} > "$tmp"

# every module must be inlined
for m in "${MODULES[@]}"; do grep -q "^# ===== modules/$m.sh =====" "$tmp" || { echo "missing $m" >&2; exit 1; }; done
[[ $(ls "$SRC"/modules/*.sh | wc -l) -eq ${#MODULES[@]} ]] || { echo "module list in build.sh is out of date" >&2; exit 1; }
bash -n "$tmp"
chmod 755 "$tmp"
mv -f -- "$tmp" "$OUT"
trap - EXIT
(cd dist && sha256sum srvguard > srvguard.sha256)
echo "Built $OUT ($(du -h "$OUT" | cut -f1), $(wc -l < "$OUT") lines)"
cat dist/srvguard.sha256
