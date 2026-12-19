#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

ARGS=()
while (( $# )); do
  case "$1" in
    --vm) CHAMBER_VM="${2:?--vm needs a name}"; shift ;;
    --vm=*) CHAMBER_VM="${1#*=}" ;;
    *) ARGS+=("$1") ;;
  esac
  shift
done
set -- ${ARGS[@]+"${ARGS[@]}"}

NAME="${CHAMBER_VM}"
SSHPORT=$(vm_sshport "$NAME")
CFG="${DIR_RUN}/ssh_config"

case "${1:-}" in
  --config|--bridge)
    mode="$1"; shift || true
    vm_running "$NAME" || warn "${NAME} is not running - the bridge will accept
       connections but nothing will answer until './tokamak up'"
    ssh_bridge "$NAME"
    ok "vsock cid $(vm_cid "$NAME"):22 -> 127.0.0.1:${SSHPORT}"
    [[ "$mode" == --bridge ]] && exit 0
    ssh_config_write "$NAME"
    ok "${CFG}"
    cat <<MSG

  Shortest: let tokamak fill in the -F, wherever TOKAMAK_ROOT is:

      ./tokamak scp   ./file ${NAME}:/data/
      ./tokamak rsync -av ./dir/ ${NAME}:/data/dir/
      ./tokamak sftp  ${NAME}

  Or use it directly, without touching your ssh setup:

      ssh   -F ${CFG} ${NAME}
      scp   -F ${CFG} ./file ${NAME}:/data/
      scp   -F ${CFG} ${NAME}:/data/result.json .
      sftp  -F ${CFG} ${NAME}
      rsync -e "ssh -F ${CFG}" -av ./dir/ ${NAME}:/data/dir/

  rsync needs the binary at BOTH ends. It is in the image from the next
  './tokamak build chamber'; until then this works with no dependencies:

      tar cz -C ./dir . | ssh -F ${CFG} ${NAME} 'mkdir -p /data/dir && tar xz -C /data/dir'
      ssh -F ${CFG} ${NAME} 'tar cz -C /data/dir .' | tar xz -C ./dir

  Or add one line at the TOP of ~/.ssh/config, and drop the -F entirely:

      Include ${CFG}

  then:  ssh ${NAME}   |   scp file ${NAME}:/data/   |   git clone ... 

  /data is the project disk - the only thing that survives './tokamak stop'
  or a reboot of the VM. Anything written elsewhere in the guest is
  discarded on the next boot.
MSG
    exit 0 ;;
esac

vm_running "$NAME" || die "$NAME is not running.  ./tokamak up"
say "vsock cid $(vm_cid "$NAME"):22 -> 127.0.0.1:${SSHPORT}"
ssh_bridge "$NAME"
exec ssh -p "$SSHPORT" -i "$SSHKEY" \
  -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
  "${SSH_CRYPTO[@]}" plasma@127.0.0.1 "$@"
