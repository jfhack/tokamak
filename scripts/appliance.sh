#!/usr/bin/env bash
# supermin 5.2.1 (Ubuntu 22.04) cannot load zstd-compressed modules, so the
# libguestfs appliance gets a decompressed copy via SUPERMIN_MODULES.
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

KVER="$(uname -r)"
SRC="/lib/modules/${KVER}"
BASE="${TOKAMAK_ROOT}/supermin"
DEST="${BASE}/lib/modules/${KVER}"

[[ "${1:-}" == --force ]] && rm -rf "$DEST"

if [[ -f "${DEST}/modules.dep" ]] && ! find "$DEST" -name '*.ko.zst' -print -quit | grep -q .; then
  ok "appliance modules ready for ${KVER}"
  echo "    ${DEST}"
  exit 0
fi

[[ -d "$SRC" ]] || die "no module tree at ${SRC}"
need unzstd "apt install zstd"
need depmod

say "decompressing modules for ${KVER}"
echo "    from : ${SRC}"
echo "    to   : ${DEST}"
mkdir -p "$DEST"
cp -a "${SRC}/." "${DEST}/"

n=$(find "$DEST" -name '*.ko.zst' | wc -l)
if (( n )); then
  echo "    ${n} compressed modules"
  find "$DEST" -name '*.ko.zst' -print0 | xargs -0 -P "$(nproc)" -n 64 unzstd -q --rm
fi
left=$(find "$DEST" -name '*.ko.zst' | wc -l)
(( left == 0 )) || die "${left} modules still compressed"

# modules.dep must name the decompressed files.
say "rebuilding modules.dep"
depmod -b "$BASE" "$KVER" 2>&1 | grep -v 'System.map' | sed 's/^/    /' || true
grep -q '\.ko$' "${DEST}/modules.dep" || die "modules.dep still refers to compressed modules"

ok "$(du -sh "$DEST" | cut -f1)  ${DEST}"
cat <<MSG

  Point libguestfs at it (tokamak.conf already does this if you have not
  changed it):

      export SUPERMIN_KERNEL=/boot/vmlinuz-\$(uname -r)
      export SUPERMIN_MODULES=${BASE}/lib/modules/\$(uname -r)

  Then: ./tokamak build gateway
MSG
