#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../lib/ports.sh"

fails=0
chk(){ if eval "$2" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fails=$((fails+1)); fi; }

say "paths"
echo "    repo : ${TOKAMAK_REPO}"
echo "    tokamak : ${TOKAMAK_ROOT}"
echo "    uri  : ${LIBVIRT_DEFAULT_URI}"

say "commands"
for c in virsh qemu-img qemu-system-x86_64 virt-builder socat xmllint; do
  chk "$c" "command -v $c"
done

say "access"
chk "in kvm group"          "id -nG | tr ' ' '\n' | grep -qx kvm"
chk "in libvirt group"      "id -nG | tr ' ' '\n' | grep -qx libvirt"
chk "/dev/kvm writable"     "test -w /dev/kvm"
chk "/dev/vhost-vsock"      "test -e /dev/vhost-vsock"
chk "libvirt reachable"     "virsh version"
chk "uri is qemu:///system" "test \"\$(virsh uri)\" = qemu:///system"

say "tokamak dirs"
for d in "$DIR_BASE" "$DIR_RUN" "$DIR_DATA" "$DIR_LOGS"; do
  chk "writable $(basename "$d")/" "test -w '$d'"
done
p="$TOKAMAK_ROOT"; trav=1
while [[ "$p" != "/" ]]; do
  [[ $(stat -c '%A' "$p" 2>/dev/null) == *x ]] || { trav=0; echo "    no o+x on: $p"; }
  p=$(dirname "$p")
done
[[ $trav == 1 ]] && ok "traverse path to tokamak dir" || { bad "traverse path"; fails=$((fails+1)); }

say "host"
n=$(cat /sys/module/kvm_intel/parameters/nested 2>/dev/null || cat /sys/module/kvm_amd/parameters/nested 2>/dev/null || echo '?')
case "$n" in 0|N) ok "nested virt off ($n)";; *) bad "nested virt is '$n'"; fails=$((fails+1));; esac
ok "machine type: $(qemu_machine)"
ok "emulator: $(command -v qemu-system-x86_64)"

say "libguestfs appliance"
kver=$(uname -r)
if [[ -z "${SUPERMIN_MODULES:-}" ]]; then
  if find "/lib/modules/${kver}" -name '*.ko.zst' -print -quit 2>/dev/null | grep -q .; then
    bad "host modules are zstd-compressed and SUPERMIN_MODULES is unset"
    echo "    ./tokamak appliance    then re-check"
    fails=$((fails+1))
  else
    ok "host modules are loadable as-is"
  fi
elif [[ "$SUPERMIN_MODULES" != *"$kver"* ]]; then
  bad "SUPERMIN_MODULES is for another kernel than ${kver}"
  echo "    ${SUPERMIN_MODULES}"
  echo "    ./tokamak appliance    rebuilds it for the running kernel"
  fails=$((fails+1))
elif [[ ! -f "${SUPERMIN_MODULES}/modules.dep" ]]; then
  bad "no module tree at ${SUPERMIN_MODULES}"
  echo "    ./tokamak appliance"
  fails=$((fails+1))
elif find "$SUPERMIN_MODULES" -name '*.ko.zst' -print -quit 2>/dev/null | grep -q .; then
  bad "compressed modules remain in ${SUPERMIN_MODULES}"
  echo "    ./tokamak appliance --force"
  fails=$((fails+1))
else
  ok "appliance modules ready for ${kver}"
fi
[[ -n "${LIBGUESTFS_CACHEDIR:-}" ]] \
  && ok "appliance cache: ${LIBGUESTFS_CACHEDIR}" \
  || warn "LIBGUESTFS_CACHEDIR unset - the appliance is cached in /var/tmp"

say "ssh key"
chk "$SSHKEY_PUB" "test -f '$SSHKEY_PUB'"
if [[ ! -f "$SSHKEY_PUB" ]]; then
  echo "    ${SSHKEY_GEN}"
elif ! sshkey_ok; then
  warn "not an ECDSA P-384 key - the images accept no other"
  echo "    rm ${SSHKEY} ${SSHKEY_PUB} && ${SSHKEY_GEN}"
fi
chk "OpenSSH has a post-quantum key exchange" \
  "ssh -F /dev/null -G -o 'KexAlgorithms=${SSH_KEX}' x | grep -E '^kexalgorithms (mlkem|sntrup)'"

say "networks"
for net in wan duct; do
  if virsh net-info "$net" >/dev/null 2>&1; then
    virsh net-info "$net" | grep -q 'Active:.*yes' && ok "net $net active" || warn "net $net defined but inactive"
  else
    warn "net $net not defined  (./tokamak up, or ./tokamak net up)"
  fi
done
if ip link show virbr-duct >/dev/null 2>&1; then
  if [[ -z "$(ip -4 -brief addr show virbr-duct | awk '{print $3}')" ]]; then
    ok "virbr-duct has no host IP"
  else
    bad "virbr-duct HAS an IP - isolation broken"; fails=$((fails+1))
  fi
fi

say "guest overlays"
for i in gateway chamber; do
  d="$TOKAMAK_REPO/files/$i/etc/systemd/network"
  n=$(ls "$d"/*.link 2>/dev/null | wc -l || true)
  [[ "$n" -gt 0 ]] && ok "$i: $n .link file(s) - interfaces renamed by PCI path" \
                   || warn "$i: no .link files - interface naming may be unstable"
done

say "port map"
echo "    file : ${PORTS_FILE}"
if [[ ! -f "$PORTS_FILE" ]]; then
  warn "no map - nothing will cross the boundary  (cp tokamak.ports.example tokamak.ports)"
else
  ports_load
  if (( ${#PORT_RULES[@]} == 0 )); then
    ok "map is empty - the boundary is shut"
  else
    for r in "${PORT_RULES[@]}"; do
      IFS='|' read -r rname rdir rgport rhhost rhport <<<"$r"
      if [[ "$rdir" == in ]]; then
        if ports_target_is_lan "$rhhost"; then
          warn "${rname}: chamber -> ${rhhost}:${rhport}  (reaches your LAN, via this host)"
        else
          ok "${rname}: chamber:${rgport} <- ${rhhost}:${rhport}"
        fi
      else
        case "$rhhost" in
          127.0.0.1|localhost|::1) ok "${rname}: chamber:${rgport} -> ${rhhost}:${rhport}" ;;
          *) if [[ "${PORTS_ALLOW_LAN_BIND:-0}" == 1 ]]; then
               warn "${rname}: chamber:${rgport} -> ${rhhost}:${rhport}  (published beyond this host)"
             else
               bad "${rname}: binds ${rhhost}; needs PORTS_ALLOW_LAN_BIND=1"; fails=$((fails+1))
             fi ;;
        esac
      fi
    done
  fi
fi
echo "    egress out of the duct, uninspected:  tcp $(nft_set "${EGRESS_TCP}")  udp $(nft_set "${EGRESS_UDP}")"

say "images"
for i in gateway chamber; do
  [[ -f "$DIR_BASE/$i.qcow2" ]] && ok "base/$i.qcow2" || warn "base/$i.qcow2 not built yet"
done

say "running qemu"
if pgrep -x qemu-system-x86_64 >/dev/null 2>&1; then
  ps -o user=,label=,comm= -C qemu-system-x86_64 | while read -r u l c; do
    case "$l" in
      libvirt-*) ok "$u  $l" ;;
      unconfined) warn "$u  UNCONFINED (outside libvirt, or apparmor gap)" ;;
      *) echo "    ?    $u  $l" ;;
    esac
  done
else
  echo "    none"
fi

echo
[[ $fails -eq 0 ]] && echo "${C_OK}ready${C_OFF}" || echo "${C_BAD}${fails} blocking issue(s)${C_OFF} - see bootstrap.sh"
exit $(( fails > 0 ))
