#!/usr/bin/env bash
# Read-only, and never opens ssh, so it still works when a VM is wedged.
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../lib/ports.sh"

BRIEF=0
[[ "${1:-}" == --brief ]] && BRIEF=1

NAME="${CHAMBER_VM}"
PROJECT="${PROJECT:-alpha}"

row() {
  printf '    %-9s %s%-9s%s %s\n' "$1" "$3" "$2" "$C_OFF" "${4:-}"
}

net_state() {
  local defined=0 active=0 net
  for net in wan duct; do
    virsh net-info "$net" >/dev/null 2>&1 && defined=$(( defined + 1 ))
    virsh net-info "$net" 2>/dev/null | grep -q 'Active:.*yes' && active=$(( active + 1 ))
  done
  local detail="wan + duct"
  if ip link show virbr-duct >/dev/null 2>&1; then
    if [[ -n "$(ip -4 -brief addr show virbr-duct 2>/dev/null | awk '{print $3}')" ]]; then
      detail="${C_BAD}virbr-duct HAS a host address - isolation broken${C_OFF}"
    else
      detail="wan + duct   ${C_DIM}virbr-duct has no host address${C_OFF}"
    fi
  fi
  if   (( active == 2 ));  then row net up      "$C_OK"   "$detail"
  elif (( defined == 0 )); then row net "-"     "$C_DIM"  "not defined   ${C_DIM}./tokamak up${C_OFF}"
  else                          row net partial "$C_WARN" "${active}/2 active"
  fi
}

gw_state() {
  if vm_running "$GATEWAY_NAME"; then
    local ip
    ip=$(virsh domifaddr "$GATEWAY_NAME" --source lease 2>/dev/null \
         | awk '/ipv4/{split($4,a,"/"); print a[1]; exit}')
    row gateway up "$C_OK" "${ip:-no lease yet}   ${C_DIM}persistent; holds the record${C_OFF}"
  elif [[ ! -f "${DIR_BASE}/gateway.qcow2" ]]; then
    row gateway "-" "$C_DIM" "no image   ${C_DIM}./tokamak setup${C_OFF}"
  elif vm_defined "$GATEWAY_NAME"; then
    row gateway down "$C_DIM" "defined, not running"
  else
    row gateway down "$C_DIM" "image present, not defined"
  fi
}

vms() { { printf '%s\n' "$NAME"; chamber_vms; frozen_vms; } | awk '!seen[$0]++'; }

chamber_state() {
  if [[ ! -f "${DIR_BASE}/chamber.qcow2" ]]; then
    row chamber "-" "$C_DIM" "no image   ${C_DIM}./tokamak setup${C_OFF}"
    return
  fi

  local vm disk proj peer tg first=1 label vmf
  for vm in $(vms); do
    label=chamber; (( first )) || label=""
    first=0
    if vm_running "$vm"; then
      # Ask the live domain: $PROJECT and the rendered XML describe the next launch.
      disk=$(virsh domblklist "$vm" 2>/dev/null | awk '/project-/{print $2; exit}')
      proj="${disk##*/}"; proj="${proj%.raw}"; proj="${proj#project-}"
      if virsh dumpxml "$vm" 2>/dev/null | grep -q "isolated='yes'"; then
        peer="isolated"
      else
        peer="${C_WARN}peer${C_OFF}"
      fi
      tg=$(virsh domiflist "$vm" 2>/dev/null | awk 'NR>2 && $3 ~ /^trunk-/ {print $3; exit}')
      [[ -n "$tg" ]] && peer+="  ${C_OK}${tg}${C_OFF}"
      row "$label" up "$C_OK" \
        "${vm}  cid $(vm_cid "$vm")  ssh ${C_DIM}:$(vm_sshport "$vm")${C_OFF}  ${peer}  ${C_DIM}project ${proj:-?}${C_OFF}"
      if [[ -f "${DIR_RUN}/${vm}.resumed" ]]; then
        row "" "" "" "${C_DIM}resumed, not a fresh boot: frozen $(cat "${DIR_RUN}/${vm}.resumed")${C_OFF}"
      fi
    elif vm_frozen "$vm"; then
      vmf=""; [[ "$vm" == "$CHAMBER_NAME" ]] || vmf=" --vm ${vm}"
      row "$label" frozen "" "${vm}   $(frozen_desc "$vm")   ${C_DIM}./tokamak up${vmf} resumes it${C_OFF}"
    else
      row "$label" down "$C_DIM" "${vm}   ${C_DIM}every boot is a fresh overlay${C_OFF}"
    fi
  done
}

ports_state_one() {
  local vm="$1" label="$2"
  ports_scope "$vm"
  local declared=${#PORT_RULES[@]} live=0 orphan=0 r name lline lname
  for r in ${PORT_RULES[@]+"${PORT_RULES[@]}"}; do
    IFS='|' read -r name _ _ _ _ <<<"$r"
    ports_host_live "$name" && live=$(( live + 1 )) || true
  done
  while IFS= read -r lline; do
    lname="${lline%%|*}"; [[ -n "$lname" ]] || continue
    printf '%s\n' ${PORT_RULES[@]+"${PORT_RULES[@]}"} | grep -q "^${lname}|" \
      || orphan=$(( orphan + 1 ))
  done < <(ports_live_rules)

  local detail="${C_DIM}${vm}${C_OFF}"
  (( orphan )) && detail="${C_WARN}${orphan} live but not in the map${C_OFF}   ${detail}"

  if   (( declared == 0 && orphan == 0 )); then
    row "$label" shut "$C_DIM" "nothing crosses the boundary   ${detail}"
  elif (( declared == 0 )); then
    row "$label" "ad hoc" "$C_WARN" "$detail"
  elif (( live == declared && declared > 0 )); then
    row "$label" "${live}/${declared}" "$C_OK" "$detail"
  elif (( live == 0 )); then
    row "$label" "0/${declared}" "$C_DIM" "$detail"
  else
    row "$label" "${live}/${declared}" "$C_WARN" "$detail"
  fi
}

ports_state() {
  ports_load
  local vm first=1 label
  for vm in $(vms); do
    if vm_frozen "$vm" && ! vm_running "$vm"; then continue; fi
    label=ports; (( first )) || label=""
    first=0
    ports_state_one "$vm" "$label"
  done
  if (( first )); then
    row ports "-" "$C_DIM" "${C_DIM}none while frozen; up wires them when it resumes${C_OFF}"
  fi
  echo "    ${C_DIM}          ./tokamak ports [--vm <name>]${C_OFF}"
}

say "tokamak   ${C_DIM}${TOKAMAK_REPO}${C_OFF}"
(( BRIEF )) || echo "    tokamak dir   ${TOKAMAK_ROOT}"
echo
net_state
gw_state
chamber_state
ports_state

if (( ! BRIEF )); then
  echo
  say "disks"
  for i in gateway chamber; do
    f="${DIR_BASE}/${i}.qcow2"
    if [[ -f "$f" ]]; then
      note=""
      [[ "$i" == chamber && "$(stat -c %a "$f")" == 444 ]] && note="${C_DIM}read-only base${C_OFF}"
      printf '    %-9s %s  %s\n' "$i" "$(du -h "$f" | cut -f1)" "$note"
    else
      printf '    %-9s %s\n' "$i" "${C_DIM}not built${C_OFF}"
    fi
  done
  if compgen -G "${DIR_DATA}/*.raw" >/dev/null; then
    for f in "${DIR_DATA}"/*.raw; do
      n=$(basename "$f" .raw); n="${n#project-}"
      printf '    %-9s %s used of %s  %s\n' "project" \
        "$(du -h "$f" | cut -f1)" "$(du -h --apparent-size "$f" | cut -f1)" \
        "${C_DIM}${n}${C_OFF}"
    done
  else
    printf '    %-9s %s\n' "project" "${C_DIM}none   ./tokamak project alpha 100G${C_OFF}"
  fi
  if compgen -G "${DIR_LOGS}/gateway-*" >/dev/null; then
    last=$(ls -1dt "${DIR_LOGS}"/gateway-* 2>/dev/null | head -1 || true)
    printf '    %-9s %s\n' "record" "${C_DIM}last save: ${last##*/}${C_OFF}"
  fi
fi

echo
any_running() { local v; for v in $(vms); do vm_running "$v" && return 0; done; return 1; }

if [[ ! -f "${DIR_BASE}/gateway.qcow2" || ! -f "${DIR_BASE}/chamber.qcow2" ]]; then
  echo "    next   ./tokamak setup     first run: checks, images, project disk"
elif any_running; then
  echo "    next   ./tokamak ssh       a shell in the chamber"
  echo "           ./tokamak logs      what it is asking the network for"
  echo "           ./tokamak stop      when you are done for the day"
  echo "           ./tokamak freeze    or this, to resume tomorrow where you left off"
else
  echo "    next   ./tokamak up        networks, gateway, chamber, forwards"
fi
