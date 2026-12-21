#!/usr/bin/env bash
#
#   tokamak chamber up [--fresh] [--peer] [--trunk <group>] [--project <name>] [name]
#   tokamak chamber down [name]
#   tokamak chamber freeze [name]
#   tokamak chamber console [name]
#
# The chamber VM on its own. `tokamak up` drives this as one of four steps;
# use it directly when you want to recycle the VM without touching the
# gateway, the networks or the forwards.
#
# Every boot is pristine: the root disk is a qcow2 overlay over a read-only
# base, discarded and recreated here, and the domain is transient so libvirt
# never persists or rewrites it. "Restore snapshot" is not an operation in
# this repo - it is a property of starting the VM, in about 5ms.
#
# Exactly one thing survives a boot: /dev/vdb, the raw project disk.
#
# down shuts the VM down cleanly (power off after CHAMBER_STOP_WAIT, 30s)
# and discards the overlay.
#
# freeze saves the running VM to var/frozen/<name>, and the next `up`
# resumes it as it was. `up --fresh` discards it, after asking.
#
# MORE THAN ONE AT A TIME
#
# Everything that could collide is derived from the VM name: MAC, vsock cid,
# overlay, rendered XML, ssh bridge port and forward directory. So a second
# VM is just a second name, and usually a second project disk:
#
#   ./tokamak chamber up --project beta chamber02
#
# They cannot see each other by default: the duct NIC is rendered isolated.
# Two ways to change that, and they are not equivalent:
#
#   --trunk <group>   a SECOND NIC on that group's own network. The duct NIC
#                     stays isolated, so the way out is untouched, and the
#                     group's network has no gateway and no host address -
#                     an island, not a wider door. Prefer this.
#
#   --peer            un-isolates the duct NIC itself. Every --peer chamber
#                     can then reach every other one: one pool, not groups.
#
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../lib/ports.sh"

FRESH=0
ARGS=()
while (( $# )); do
  case "$1" in
    --fresh|--recreate) FRESH=1 ;;
    --peer|--peers) CHAMBER_PEER=1 ;;
    --trunk) CHAMBER_TRUNK="${2:?--trunk needs a group name}"; shift ;;
    --trunk=*) CHAMBER_TRUNK="${1#*=}" ;;
    --project) PROJECT="${2:?--project needs a name}"; shift ;;
    --project=*) PROJECT="${1#*=}" ;;
    --vm) CHAMBER_VM="${2:?--vm needs a name}"; shift ;;
    --vm=*) CHAMBER_VM="${1#*=}" ;;
    -h|--help) sed -n '2,42p' "${BASH_SOURCE[0]}" | sed 's/^# \?//'; exit 0 ;;
    -*) die "unknown option: $1" ;;
    *) ARGS+=("$1") ;;
  esac
  shift
done
set -- ${ARGS[@]+"${ARGS[@]}"}

CMD="${1:-up}"; shift || true
NAME="${1:-${CHAMBER_VM}}"
PROJECT_ASKED="${PROJECT:-}"
PROJECT="${PROJECT:-alpha}"
STOP_WAIT="${CHAMBER_STOP_WAIT:-30}"

ports_scope "$NAME"
SSHPORT=$(vm_sshport "$NAME")

BASE="${DIR_BASE}/chamber.qcow2"
OVERLAY="${DIR_RUN}/${NAME}.qcow2"
DATA="${DIR_DATA}/project-${PROJECT}.raw"
XML="${DIR_RUN}/${NAME}.xml"
BASE_ID="${DIR_RUN}/${NAME}.base"
RESUMED="${DIR_RUN}/${NAME}.resumed"
FROZEN=$(frozen_dir "$NAME")

vmflag() { [[ "$NAME" == "$CHAMBER_NAME" ]] || printf ' --vm %s' "$NAME"; }

# Prints "<vm> running|frozen" for another VM holding this disk.
disk_holder() {
  local img="$1" vm
  for vm in $(chamber_vms); do
    [[ "$vm" == "$NAME" ]] && continue
    vm_running "$vm" || continue
    if virsh domblklist "$vm" 2>/dev/null | grep -qF "$img"; then
      printf '%s running\n' "$vm"; return 0
    fi
  done
  # Frozen counts: the disk is mounted in its saved memory.
  for vm in $(frozen_vms); do
    [[ "$vm" == "$NAME" ]] && continue
    if grep -qF "file='${img}'" "$(frozen_dir "$vm")/domain.xml" 2>/dev/null; then
      printf '%s frozen\n' "$vm"; return 0
    fi
  done
  return 1
}

# Two VMs on one raw disk corrupt it, and it is the one thing that survives
# a reset.
refuse_shared_disk() {
  local img="$1" proj="$2" holder state
  read -r holder state < <(disk_holder "$img") || return 0
  if [[ "$state" == frozen ]]; then
    die "project disk '${proj}' belongs to ${holder}, which is frozen with it mounted.

  Writing it from another VM corrupts it under ${holder} when it resumes.
  Give this VM its own:
      ./tokamak project ${NAME} 100G
      ./tokamak chamber up --project ${NAME} ${NAME}

  Or resume ${holder} and stop it first:
      ./tokamak up --vm ${holder}
      ./tokamak stop --vm ${holder}"
  fi
  die "project disk '${proj}' is already attached to ${holder}, which is running.

  Mounting one raw disk from two VMs corrupts it. Give this VM its own:
      ./tokamak project ${NAME} 100G
      ./tokamak chamber up --project ${NAME} ${NAME}

  Or stop the other one first:
      ./tokamak chamber down ${holder}"
}

shutdown_vm() {
  echo "    ${C_DIM}asking ${NAME} to shut down; up to ${STOP_WAIT}s${C_OFF}"
  if vm_shutdown "$NAME" "$STOP_WAIT"; then
    ok "${NAME} shut down"
  else
    warn "${NAME} did not shut down within ${STOP_WAIT}s - powered it off"
  fi
}

# A socat left on a vsock port blocks the next launch.
forwards_stop() {
  ports_load
  local r rname pf
  for r in ${PORT_RULES[@]+"${PORT_RULES[@]}"}; do
    IFS='|' read -r rname _ _ _ _ <<<"$r"
    ports_host_stop "$rname" && ok "forward ${rname} stopped" || true
  done
  for pf in "${DIR_PORTS}"/*.pid; do
    [[ -e "$pf" ]] || continue
    rname=$(basename "$pf" .pid)
    ports_host_stop "$rname" && ok "forward ${rname} stopped" || true
  done
}

wait_for_sshd() {
  local secs="$1" cid; cid=$(vm_cid "$NAME")
  say "waiting for sshd (up to ${secs}s)"
  if guest_wait "$NAME" "$secs"; then
    ok "${NAME} is up   ${C_DIM}cid ${cid} -> 127.0.0.1:${SSHPORT}${C_OFF}"
  else
    warn "no sshd after ${secs}s"
    warn "look at the console:  virsh console ${NAME}"
    return 1
  fi
}

discard_frozen() {
  warn "${NAME} is $(frozen_desc "$NAME"); --fresh throws that away"
  confirm_word frozen "${NAME}'s frozen state" "run it from a terminal to confirm" \
    || die "kept. ./tokamak up$(vmflag) resumes it"
  rm -rf "${FROZEN:?}"
  ok "frozen state discarded"
}

chamber_resume() {
  local xml="${FROZEN}/domain.xml" data proj trunk when desc differs=0

  # Finish a freeze interrupted after its save.
  [[ -f "${FROZEN}/root.qcow2" || ! -f "$OVERLAY" ]] || mv "$OVERLAY" "${FROZEN}/root.qcow2"
  [[ -f "$xml" || ! -f "$XML" ]] || mv "$XML" "$xml"
  [[ -f "${FROZEN}/root.qcow2" && -f "$xml" ]] \
    || die "${FROZEN} is incomplete: it needs state, root.qcow2 and domain.xml.
  ./tokamak up --fresh$(vmflag)    discard it and boot clean"

  if [[ -f "${FROZEN}/base" && "$(cat "${FROZEN}/base")" != "$(base_id)" ]]; then
    die "the chamber base image was rebuilt after ${NAME} was frozen.

  Its disk is a layer over the base it was made from. Over any other base it
  reads as corrupt, so it cannot resume.
      ./tokamak up --fresh$(vmflag)    discard it and boot clean"
  fi

  data=$(sed -n "s|.*<source file='\([^']*\.raw\)'.*|\1|p" "$xml" | head -1)
  proj="${data##*/project-}"; proj="${proj%.raw}"
  [[ -n "$data" && -f "$data" ]] \
    || die "${NAME} was frozen with ${data:-a project disk} attached, and it is not there."
  refuse_shared_disk "$data" "$proj"

  trunk=$(sed -n "s|.*<source network='trunk-\([^']*\)'.*|\1|p" "$xml" | head -1)
  [[ -n "$PROJECT_ASKED" && "$PROJECT_ASKED" != "$proj" ]] && differs=1
  [[ -n "$CHAMBER_TRUNK" && "$CHAMBER_TRUNK" != "$trunk" ]] && differs=1
  (( CHAMBER_PEER )) && ! grep -q "isolated='no'" "$xml" && differs=1
  if (( differs )); then
    warn "resuming ${NAME} as it was frozen: project ${proj}${trunk:+, trunk ${trunk}}"
    warn "--project, --trunk and --peer apply to a fresh boot:  ./tokamak up --fresh$(vmflag)"
  fi

  ensure_dirs
  vm_running "$GATEWAY_NAME" \
    || warn "the gateway is not running - this VM will have no DNS and no way out
       ./tokamak up gateway"
  if [[ -n "$trunk" ]]; then sub net trunk up "$trunk"; fi

  when=$(date -r "${FROZEN}/state" '+%Y-%m-%d %H:%M')
  desc=$(frozen_desc "$NAME")
  say "resuming ${NAME}   ${C_DIM}${desc}${C_OFF}"
  mv "${FROZEN}/root.qcow2" "$OVERLAY"
  mv "$xml" "$XML"
  if ! virsh restore --running "${FROZEN}/state" >/dev/null; then
    mv "$OVERLAY" "${FROZEN}/root.qcow2"
    mv "$XML" "$xml"
    die "could not resume ${NAME}; libvirt's reason is above.
  The frozen state is untouched in ${FROZEN}: fix that and run up again, or
      ./tokamak up --fresh$(vmflag)    discard it and boot clean"
  fi
  if [[ -f "${FROZEN}/base" ]]; then mv "${FROZEN}/base" "$BASE_ID"; fi
  rm -rf "${FROZEN:?}"
  printf '%s\n' "$when" > "$RESUMED"
  ok "${NAME} resumed   ${C_DIM}memory, processes and disk as they were at ${when}${C_OFF}"

  ssh_bridge "$NAME"
  wait_for_sshd 60 || return 1
  # The clock stood still while frozen, and TLS needs it right.
  if guest_ssh "$NAME" "sudo -n date -u -s @$(date -u +%s)" </dev/null >/dev/null 2>&1; then
    ok "clock set from the host"
  else
    warn "could not set the clock in ${NAME} - TLS may fail until NTP corrects it"
  fi
}

chamber_up() {
  [[ -f "$BASE" ]] || die "no chamber image yet.
  ./tokamak setup            first run: checks, images, project disk
  ./tokamak build chamber    just this image"

  if ! vm_running "$NAME" && vm_frozen "$NAME"; then
    if (( FRESH )); then
      discard_frozen
    else
      chamber_resume
      return
    fi
  fi

  [[ -f "$DATA" ]] || die "no project disk '${PROJECT}'.
  ./tokamak project ${PROJECT} 100G"
  refuse_shared_disk "$DATA" "$PROJECT"
  ensure_dirs

  vm_running "$GATEWAY_NAME" \
    || warn "the gateway is not running - this VM will have no DNS and no way out
       ./tokamak up gateway"

  if vm_running "$NAME"; then
    if (( ! FRESH )); then
      ok "${NAME} already running   ${C_DIM}(--fresh for a clean boot)${C_OFF}"
      ssh_bridge "$NAME"
      return 0
    fi
    say "recreating ${NAME}"
    shutdown_vm
    sleep 1
  fi

  # the base must never be written to
  [[ $(stat -c %a "$BASE") == 444 ]] || chmod 0444 "$BASE" 2>/dev/null || true

  say "fresh overlay"
  rm -f "$OVERLAY" "$RESUMED"
  qemu-img create -f qcow2 -b "$BASE" -F qcow2 "$OVERLAY" >/dev/null
  base_id > "$BASE_ID"

  local cid isolated tpl
  cid=$(vm_cid "$NAME")
  isolated=yes; (( CHAMBER_PEER )) && isolated=no

  tpl=$(mktemp)
  if [[ -n "$CHAMBER_TRUNK" ]]; then
    trunk_check_name "$CHAMBER_TRUNK"
    sub net trunk up "$CHAMBER_TRUNK"
    sed -e "/@TRUNK_NIC@/r ${TOKAMAK_REPO}/templates/trunk-nic.xml.in" \
        -e "/@TRUNK_NIC@/d" \
        "${TOKAMAK_REPO}/templates/chamber.xml.in" > "$tpl"
  else
    sed "/@TRUNK_NIC@/d" "${TOKAMAK_REPO}/templates/chamber.xml.in" > "$tpl"
  fi

  render "$tpl" "$XML" \
    "NAME=${NAME}" "MEM=${CHAMBER_MEM:-8192}" "VCPU=${CHAMBER_VCPU:-4}" \
    "MACHINE=$(qemu_machine)" "EMULATOR=$(command -v qemu-system-x86_64)" \
    "OVERLAY=${OVERLAY}" "DATA=${DATA}" "ISOLATED=${isolated}" \
    "TRUNK=${CHAMBER_TRUNK}" "MAC1=$(vm_mac "$NAME" 1)" \
    "MAC0=$(vm_mac "$NAME" 0)" "CID=${cid}"
  rm -f "$tpl"
  xmllint --noout "$XML" || die "rendered XML is malformed: $XML"

  say "starting transient domain (cid ${cid}, project ${PROJECT})"
  virsh create "$XML" >/dev/null
  ok "${NAME} created"
  if (( CHAMBER_PEER )); then
    warn "--peer: this VM is NOT isolated from other --peer VMs on virbr-duct"
  else
    ok "isolated   ${C_DIM}no L2 path to another chamber VM${C_OFF}"
  fi
  if [[ -n "$CHAMBER_TRUNK" ]]; then
    ok "trunk ${CHAMBER_TRUNK}   ${C_DIM}trk0 on $(trunk_bridge "$CHAMBER_TRUNK"); reaches this group only${C_OFF}"
  fi
  sleep 2

  ps -o user=,label=,comm= -C qemu-system-x86_64 2>/dev/null | grep -q unconfined \
    && warn "an unconfined qemu is running - check apparmor"

  ssh_bridge "$NAME"
  wait_for_sshd "${CHAMBER_BOOT_WAIT:-120}"
}

chamber_down() {
  if ! vm_running "$NAME" && vm_frozen "$NAME"; then
    ok "${NAME} is frozen - kept   ${C_DIM}./tokamak up$(vmflag) resumes it${C_OFF}"
    return 0
  fi

  forwards_stop
  if vm_running "$NAME"; then
    shutdown_vm
  else
    echo "    ${C_DIM}${NAME} was not running${C_OFF}"
  fi

  ssh_bridge_stop "$NAME" || true
  rm -f "$BASE_ID" "$RESUMED"
  if [[ -f "$OVERLAY" ]]; then
    rm -f "$OVERLAY"
    ok "overlay discarded   ${C_DIM}/data is untouched${C_OFF}"
  fi
}

chamber_freeze() {
  if ! vm_running "$NAME"; then
    if vm_frozen "$NAME"; then
      ok "${NAME} is already $(frozen_desc "$NAME")"
    else
      echo "    ${C_DIM}${NAME} was not running - nothing to freeze${C_OFF}"
    fi
    return 0
  fi

  if [[ -f "$BASE_ID" && "$(cat "$BASE_ID")" != "$(base_id)" ]]; then
    die "the chamber base image was rebuilt while ${NAME} was running.

  ${NAME}'s disk is a layer over the base it was made from, so a frozen copy
  could never resume. Shut it down instead:
      ./tokamak stop$(vmflag)"
  fi

  # Guest legs too: up rewires both on resume.
  forwards_stop
  # It reads rules from stdin; down_all needs none, so not the terminal.
  ( ports_guest_apply "$NAME" down_all ) </dev/null >/dev/null 2>&1 || true
  ssh_bridge_stop "$NAME" || true

  mkdir -p "$FROZEN"
  echo "    ${C_DIM}saving memory and device state: about the size of the memory in use${C_OFF}"
  if ! virsh save --verbose "$NAME" "${FROZEN}/state" >/dev/null; then
    rm -rf "${FROZEN:?}"
    die "could not freeze ${NAME}; libvirt's reason is above.
  If it is still running, nothing else changed:
      ./tokamak up$(vmflag)    puts its ssh bridge and forwards back"
  fi
  mv "$OVERLAY" "${FROZEN}/root.qcow2"
  mv "$XML" "${FROZEN}/domain.xml"
  if [[ -f "$BASE_ID" ]]; then mv "$BASE_ID" "${FROZEN}/base"
  else base_id > "${FROZEN}/base"; fi
  rm -f "$RESUMED"
  ok "${NAME} $(frozen_desc "$NAME")"
}

case "$CMD" in
  up)      chamber_up ;;
  down)    chamber_down ;;
  freeze)  chamber_freeze ;;
  console) exec virsh console "$NAME" ;;
  *) die "usage: tokamak chamber [up|down|freeze|console] [name]" ;;
esac
