#!/usr/bin/env bash
#
#   tokamak setup [--project <name>] [--size 300G] [--no-up]
#
# Day zero, in one command. Every step checks first and is skipped if it is
# already done, so this is also what to run after an interrupted first run,
# or after `down --images` when you want the lot rebuilt.
#
#   1  doctor          preflight. Stops here if the host is not ready
#   2  ssh key         tokamak-only, created if missing
#   3  networks
#   4  gateway image   ~10 min
#   5  gateway start   it has to be running before the chamber image exists:
#                      the chamber trusts the gateway's mitmproxy CA, and that
#                      CA is generated on the gateway's first boot
#   6  ca-fetch        copy it into files/chamber/
#   7  chamber image     ~15 min
#   8  project disk    the one writable surface that survives a reset
#   9  tokamak.ports  from the example; every line in it is commented out,
#                      so the boundary starts shut
#  10  up
#
# The only step this cannot do is the one that needs root:
#   sudo ./bootstrap.sh
#
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

PROJECT="${PROJECT:-alpha}"
SIZE="${PROJECT_SIZE:-100G}"
RUN_UP=1
while (( $# )); do
  case "$1" in
    --project) PROJECT="${2:?--project needs a name}"; shift ;;
    --size)    SIZE="${2:?--size needs a value, e.g. 300G}"; shift ;;
    --no-up)   RUN_UP=0 ;;
    -h|--help) sed -n '2,26p' "${BASH_SOURCE[0]}" | sed 's/^# \?//'; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
  shift
done

step=0
STEP() { step=$(( step + 1 )); printf '\n%s[%d/9]%s %s\n' "${C_DIM}" "$step" "${C_OFF}" "$1"; }

STEP "preflight"
if ! sub doctor; then
  echo
  die "the host is not ready. Most of it is one command:
      sudo ./bootstrap.sh
  then log out and back in if it added you to the kvm/libvirt groups,
  and run ./tokamak setup again."
fi

STEP "ssh key"
if [[ -f "$SSHKEY_PUB" ]]; then
  sshkey_ok || die "${SSHKEY_PUB} is not an ECDSA P-384 key, the only kind the images accept.
      rm ${SSHKEY} ${SSHKEY_PUB}
  then run ./tokamak setup again."
  ok "${SSHKEY_PUB}"
else
  ssh-keygen -t ecdsa -b 384 -f "$SSHKEY" -C tokamak -N '' >/dev/null
  ok "created ${SSHKEY}   ${C_DIM}tokamak only; it goes into both images${C_OFF}"
fi

STEP "networks"
sub net up --quiet

STEP "gateway image"
if [[ -f "${DIR_BASE}/gateway.qcow2" ]]; then
  ok "already built   ${C_DIM}remove it and re-run to rebuild${C_OFF}"
else
  say "this takes about ten minutes"
  sub build gateway
fi

STEP "gateway"
if vm_running "$GATEWAY_NAME"; then
  ok "already running   ${C_DIM}$(sub gateway ip)${C_OFF}"
else
  sub gateway start
fi

STEP "mitmproxy CA"
if [[ -f "${DIR_BASE}/chamber.qcow2" ]]; then
  ok "the chamber image is already built, with the CA of the gateway it was built against"
else
  # Always re-fetch: a rebuilt gateway has a new CA.
  sub ca-fetch
fi

STEP "chamber image"
if [[ -f "${DIR_BASE}/chamber.qcow2" ]]; then
  ok "already built"
else
  say "this takes about fifteen minutes"
  sub build chamber
fi

STEP "project disk"
NEW_DISK=0
if [[ -f "${DIR_DATA}/project-${PROJECT}.raw" ]]; then
  ok "project ${PROJECT} exists"
else
  sub project "$PROJECT" "$SIZE"
  NEW_DISK=1
fi

STEP "port map"
PORTS="${TOKAMAK_PORTS:-${TOKAMAK_REPO}/tokamak.ports}"
if [[ -f "$PORTS" ]]; then
  ok "${PORTS##*/} exists"
else
  cp "${TOKAMAK_REPO}/tokamak.ports.example" "$PORTS"
  ok "${PORTS##*/} created   ${C_DIM}every line commented out - nothing crosses yet${C_OFF}"
fi

echo
say "setup done"

format_hint() {
  (( NEW_DISK )) || return 0
  echo
  say "one more thing: /dev/vdb is a raw disk with no filesystem yet"
  echo "    ./tokamak ssh -- 'sudo mkfs.ext4 -L ${PROJECT} /dev/vdb &&"
  echo "                       sudo systemctl start data.mount &&"
  echo "                       sudo chown plasma:plasma /data'"
}

if (( RUN_UP )); then
  echo
  sub up
  format_hint
  exit 0
fi
format_hint
echo
echo "    next   ./tokamak up"
