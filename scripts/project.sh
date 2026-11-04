#!/usr/bin/env bash
# Raw and sparse: the guest formats it, and the host never mounts it.
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
ensure_dirs
NAME="${1:?usage: tokamak project <name> <size, e.g. 300G>}"
SIZE="${2:?usage: tokamak project <name> <size, e.g. 300G>}"
IMG="${DIR_DATA}/project-${NAME}.raw"
[[ -e "$IMG" ]] && die "$IMG exists"
qemu-img create -f raw "$IMG" "$SIZE" >/dev/null
ok "$IMG"
cat <<MSG

  Use it:   ./tokamak up --project ${NAME}

  First time, inside the guest:
    sudo mkfs.ext4 -L ${NAME} /dev/vdb
    sudo systemctl start data.mount
    sudo chown plasma:plasma /data
MSG
