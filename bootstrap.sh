#!/usr/bin/env bash
# The only step that needs root; run once per machine.
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "run with sudo"; exit 1; }

REAL_USER="${SUDO_USER:-}"
[[ -n "${REAL_USER}" ]] || { echo "run via sudo, not as root directly"; exit 1; }

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck disable=SC1091
[[ -f "${REPO}/tokamak.conf" ]] && source "${REPO}/tokamak.conf"
ROOT="${TOKAMAK_ROOT:-${REPO}/var}"

echo "==> repo : ${REPO}"
echo "==> tokamak : ${ROOT}"
echo "==> user : ${REAL_USER}"
echo

echo "==> packages"
MISSING=()
for pkg in libvirt-daemon-system libvirt-clients qemu-system-x86 qemu-utils \
           libguestfs-tools socat libxml2-utils bridge-utils; do
  dpkg -s "$pkg" >/dev/null 2>&1 || MISSING+=("$pkg")
done
if [[ ${#MISSING[@]} -gt 0 ]]; then
  echo "    installing: ${MISSING[*]}"
  apt-get update -qq
  apt-get install -y "${MISSING[@]}"
else
  echo "    all present"
fi

echo "==> groups"
for g in kvm libvirt; do
  getent group "$g" >/dev/null || { echo "    no such group: $g"; continue; }
  if id -nG "${REAL_USER}" | tr ' ' '\n' | grep -qx "$g"; then
    echo "    ${REAL_USER} already in ${g}"
  else
    usermod -aG "$g" "${REAL_USER}"
    echo "    added ${REAL_USER} to ${g}   (log out and back in for this to apply)"
  fi
done

echo "==> vsock"
modprobe vhost_vsock
echo vhost_vsock > /etc/modules-load.d/tokamak-vsock.conf
if [[ -e /dev/vhost-vsock ]]; then
  echo "    /dev/vhost-vsock present"
else
  echo "    !! /dev/vhost-vsock missing - vsock will not work"
fi

echo "==> tokamak directories"
install -d -m 0755 -o "${REAL_USER}" -g "${REAL_USER}" \
  "${ROOT}" "${ROOT}/base" "${ROOT}/run" "${ROOT}/data" "${ROOT}/logs"

# libvirt-qemu needs +x (not read) on every parent of the images.
p="${ROOT}"
while [[ "$p" != "/" ]]; do
  chmod o+x "$p" 2>/dev/null || true
  p="$(dirname "$p")"
done
echo "    traverse bits set on the path to ${ROOT}"

echo "==> libvirt dynamic ownership"
if grep -qE '^\s*dynamic_ownership\s*=\s*0' /etc/libvirt/qemu.conf 2>/dev/null; then
  echo "    !! dynamic_ownership is DISABLED in /etc/libvirt/qemu.conf"
  echo "       Either re-enable it, or you will need sudo to chown images."
else
  echo "    enabled (default)"
fi

echo "==> apparmor"
if aa-status --enabled 2>/dev/null; then
  if [[ -L /etc/apparmor.d/disable/usr.sbin.libvirtd ]]; then
    echo "    !! the libvirtd profile is DISABLED"
    echo "       Per-VM confinement will not be generated. To fix:"
    echo "         mkdir -p /var/lib/snapd/apparmor/snap-confine"
    echo "         rm /etc/apparmor.d/disable/usr.sbin.libvirtd"
    echo "         apparmor_parser -r /etc/apparmor.d/usr.sbin.libvirtd"
    echo "         systemctl restart libvirtd"
  else
    echo "    libvirtd profile not disabled"
  fi
else
  echo "    apparmor not enabled on this host"
fi

echo "==> nested virtualisation"
n=$(cat /sys/module/kvm_intel/parameters/nested 2>/dev/null \
    || cat /sys/module/kvm_amd/parameters/nested 2>/dev/null || echo '?')
case "$n" in
  0|N) echo "    disabled ($n) - good" ;;
  *)   echo "    !! nested virt is '$n'. This tokamak assumes it is OFF."
       echo "       Add to /etc/modprobe.d/: options kvm_intel nested=0" ;;
esac

echo
echo "Done. Now, as ${REAL_USER} (log out and in first if groups changed):"
echo "    ./tokamak doctor"
