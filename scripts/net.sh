#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

QUIET=0
ARGS=()
for a in "$@"; do
  case "$a" in
    --quiet|-q) QUIET=1 ;;
    *) ARGS+=("$a") ;;
  esac
done
set -- ${ARGS[@]+"${ARGS[@]}"}

TPL="${TOKAMAK_REPO}/templates"

net_up() {
  ensure_dirs
  local tmp; tmp=$(mktemp -d); trap 'rm -rf "'"$tmp"'"' EXIT

  cp "${TPL}/net-duct.xml" "${tmp}/duct.xml"
  render "${TPL}/net-wan.xml.in" "${tmp}/wan.xml" "WAN=${WAN_NET}"

  local net
  for net in wan duct; do
    if ! virsh net-info "$net" >/dev/null 2>&1; then
      virsh net-define "${tmp}/${net}.xml" >/dev/null
      virsh net-autostart "$net" >/dev/null
      ok "${net} defined"
    fi
    if virsh net-info "$net" 2>/dev/null | grep -q 'Active:.*yes'; then
      (( QUIET )) || ok "${net} active"
    else
      virsh net-start "$net" >/dev/null 2>&1 && ok "${net} started" \
        || bad "${net} would not start"
    fi
  done

  # If virbr-duct ever gets an address, the host is on the chamber's segment.
  if ip link show virbr-duct >/dev/null 2>&1; then
    if [[ -n "$(ip -4 -brief addr show virbr-duct 2>/dev/null | awk '{print $3}')" ]]; then
      bad "virbr-duct HAS a host address - isolation broken"
    else
      (( QUIET )) || ok "virbr-duct has no host address"
    fi
  fi
}

trunk_up() {
  local g="$1" net br tmp
  trunk_check_name "$g"
  net=$(trunk_net "$g"); br=$(trunk_bridge "$g")
  if virsh net-info "$net" >/dev/null 2>&1; then
    if virsh net-info "$net" 2>/dev/null | grep -q 'Active:.*yes'; then
      ok "${net} active"
    else
      virsh net-start "$net" >/dev/null 2>&1 && ok "${net} started" \
        || bad "${net} would not start"
    fi
    return 0
  fi
  ensure_dirs
  local tmp2; tmp2=$(mktemp -d)
  render "${TPL}/net-trunk.xml.in" "${tmp2}/${net}.xml" "GROUP=${g}"
  xmllint --noout "${tmp2}/${net}.xml" \
    || die "rendered network XML is malformed: ${tmp2}/${net}.xml"
  virsh net-define "${tmp2}/${net}.xml" >/dev/null
  virsh net-autostart "$net" >/dev/null
  virsh net-start "$net" >/dev/null 2>&1 || bad "${net} would not start"
  rm -rf "$tmp2"
  ok "${net} defined   ${C_DIM}bridge ${br}; no gateway, no host address${C_OFF}"
}

trunk_down() {
  local groups=() g net users vm
  if (( $# )); then groups=("$@"); else mapfile -t groups < <(trunk_groups); fi
  (( ${#groups[@]} )) || return 0
  for g in "${groups[@]}"; do
    [[ -n "$g" ]] || continue
    net=$(trunk_net "$g")
    users=""
    for vm in $(chamber_vms); do
      vm_running "$vm" || continue
      virsh domiflist "$vm" 2>/dev/null | awk -v n="$net" '$3==n{f=1} END{exit !f}' \
        && users+="${vm} "
    done
    if [[ -n "$users" ]]; then
      warn "${net} still in use by: ${users}"
      continue
    fi
    virsh net-destroy  "$net" >/dev/null 2>&1 && ok "${net} stopped"   || true
    virsh net-undefine "$net" >/dev/null 2>&1 && ok "${net} undefined" || true
  done
}

net_down() {
  local net
  trunk_down
  for net in duct wan; do
    virsh net-destroy  "$net" >/dev/null 2>&1 && ok "${net} stopped"   || true
    virsh net-undefine "$net" >/dev/null 2>&1 && ok "${net} undefined" || true
  done
}

case "${1:-up}" in
  up)     say "networks"; net_up ;;
  down)   say "networks"; net_down ;;
  trunk)  shift || true
          case "${1:-list}" in
            up)   shift; say "trunk"; trunk_up "${1:?usage: net trunk up <group>}" ;;
            down) shift; say "trunk"; trunk_down "$@" ;;
            *)    trunk_groups | sed 's/^/  /' ;;
          esac ;;
  status) virsh net-list --all
          echo
          echo -n "virbr-duct (must show no address): "
          ip -brief addr show virbr-duct 2>/dev/null \
            || echo "not up yet - normal until a VM attaches" ;;
  *) die "usage: tokamak net [up|down|status|trunk [up|down] <group>]" ;;
esac
