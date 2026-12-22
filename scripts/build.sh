#!/usr/bin/env bash
# No cloud-init: the template has none, so a seed ISO would be silently ignored.
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

WHICH="${1:-}"
case "${WHICH}" in
  gateway) SIZE="${GATEWAY_SIZE:-10G}"; USERNAME=gw ;;
  chamber)   SIZE="${CHAMBER_SIZE:-20G}";   USERNAME=plasma ;;
  *) die "usage: tokamak build [gateway|chamber]" ;;
esac

need virt-builder "apt install libguestfs-tools"
ensure_dirs

OUT="${DIR_BASE}/${WHICH}.qcow2"
FILES="${TOKAMAK_REPO}/files/${WHICH}"

[[ -d "${FILES}" ]] || die "${FILES} missing"
[[ -e "${OUT}"   ]] && die "${OUT} exists. Remove it first to rebuild."
[[ -f "${SSHKEY_PUB}" ]] || die "no ssh key at ${SSHKEY_PUB}
   ${SSHKEY_GEN}"
sshkey_ok || die "${SSHKEY_PUB} is not an ECDSA P-384 key, the only kind the images accept
   rm ${SSHKEY} ${SSHKEY_PUB}
   ${SSHKEY_GEN}"
[[ -w "${DIR_BASE}" ]] || die "${DIR_BASE} not writable by $(id -un). Run bootstrap.sh."

STAGE=$(mktemp -d); trap 'rm -rf "${STAGE}"' EXIT
cp -a "${FILES}/." "${STAGE}/"
if [[ "${WHICH}" == gateway ]]; then mitm_check; fi
subst_tree "${STAGE}"
if grep -rl '@[A-Z0-9_]*@' "${STAGE}" 2>/dev/null; then
  die "unsubstituted placeholder in the overlay"
fi
FILES="${STAGE}"

CA="${FILES}/usr/local/share/ca-certificates/mitmproxy.crt"
if [[ "${WHICH}" == chamber ]]; then
  grep -q PLACEHOLDER "${CA}" 2>/dev/null && die "${CA} is still the placeholder.
   Build and boot the gateway first, then:
     ./tokamak ca-fetch"
  openssl x509 -in "${CA}" -noout -subject >/dev/null 2>&1 \
    || die "${CA} is not a valid PEM certificate"
fi

# --copy-in keeps the repo's uid, and logrotate silently ignores a config
# root does not own.
CHOWN_PATHS=$(cd "${FILES}" && find . -mindepth 2 -maxdepth 2 -printf '/%P ')
[[ -n "${CHOWN_PATHS}" ]] || die "overlay staged empty"

[[ -w /dev/kvm ]] || warn "/dev/kvm not writable - build will be slow (TCG)"

say "building ${WHICH}  (${OSVER}, ${SIZE})"
echo "    overlay : ${FILES}"
echo "    key     : ${SSHKEY_PUB}"
echo "    output  : ${OUT}"
echo

ARGS=(
  --hostname "${WHICH}"

  # grub-pc's postinst fails in the build appliance without this.
  --run-command 'echo "grub-pc grub-pc/install_devices_empty boolean true" | debconf-set-selections'
  --run-command 'apt-mark hold grub-pc grub-pc-bin grub2-common grub-common'
  --update
  --run-command 'apt-mark unhold grub-pc grub-pc-bin grub2-common grub-common'

  --run-command 'systemctl enable serial-getty@ttyS0.service'
  --edit '/etc/default/grub:s/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="console=tty0 console=ttyS0,115200n8"/'
  --run-command 'update-grub'

  # networkd, not ifupdown: the template's interfaces file names a missing NIC.
  --run-command 'systemctl disable networking || true'
  --run-command 'rm -f /etc/network/interfaces.d/*'
  --write '/etc/network/interfaces:# managed by systemd-networkd'
  # systemctl enable can fail silently in a chroot, so link the wants directly.
  # The template's resolv.conf points at slirp's 10.0.2.3, which resolves nothing.
  --run-command "rm -f /etc/resolv.conf"
  --write '/etc/resolv.conf:nameserver 1.1.1.1
nameserver 9.9.9.9'

  --run-command 'systemctl unmask systemd-networkd systemd-resolved || true'
  --run-command 'mkdir -p /etc/systemd/system/multi-user.target.wants'
  --link '/lib/systemd/system/systemd-networkd.service:/etc/systemd/system/multi-user.target.wants/systemd-networkd.service'
  --run-command 'systemctl enable systemd-networkd systemd-resolved || true'
  --run-command 'test -L /etc/systemd/system/multi-user.target.wants/systemd-networkd.service'

  # Empty both machine-ids, or every VM adopts the template's D-Bus id.
  --truncate /etc/machine-id
  --truncate /var/lib/dbus/machine-id

  --run-command "useradd -m -s /bin/bash -G sudo ${USERNAME}"
  --run-command "passwd -l ${USERNAME}"
  --ssh-inject "${USERNAME}:file:${SSHKEY_PUB}"

  # Serial console only: sshd allows no root or password login.
  --root-password "password:${ROOT_PASSWORD:-tokamak}"

  # systemd 256+ would take vsock:22 from ssh-vsock.
  --run-command 'mkdir -p /etc/systemd/system-generators && ln -sf /dev/null /etc/systemd/system-generators/systemd-ssh-generator'

  --run-command 'sed -i "s/^#*PermitRootLogin.*/PermitRootLogin no/" /etc/ssh/sshd_config'
  --run-command 'sed -i "s/^#*PasswordAuthentication.*/PasswordAuthentication no/" /etc/ssh/sshd_config'

  # Only lib/common.sh's algorithms, one P-384 host key. First file read wins.
  --run-command 'rm -f /etc/ssh/ssh_host_*'
  --run-command 'ssh-keygen -q -t ecdsa -b 384 -N "" -C "" -f /etc/ssh/ssh_host_ecdsa384_key'
  --write "/etc/ssh/sshd_config.d/00-tokamak.conf:HostKey /etc/ssh/ssh_host_ecdsa384_key
HostKeyAlgorithms ${SSH_KEYALG}
PubkeyAcceptedAlgorithms ${SSH_KEYALG}
KexAlgorithms ${SSH_KEX}
Ciphers ${SSH_CIPHERS}
"
  --run-command 'grep -q "^Include /etc/ssh/sshd_config.d/" /etc/ssh/sshd_config'
  --run-command 'mkdir -p /run/sshd && sshd -t'
)

if [[ "${WHICH}" == gateway ]]; then
  ARGS+=(
    # Without logrotate and psmisc the logs grow until the disk fills.
    --install 'sudo,dnsmasq,nftables,python3-pip,python3-venv,tcpdump,socat,curl,ca-certificates,qemu-guest-agent,logrotate,psmisc'
    # sudo ignores a sudoers file that is not 0440.
    --run-command 'mkdir -p /etc/sudoers.d && chmod 0750 /etc/sudoers.d'
    --write "/etc/sudoers.d/${USERNAME}:${USERNAME} ALL=(ALL) NOPASSWD:ALL"
    --run-command "chmod 0440 /etc/sudoers.d/${USERNAME}"
    --copy-in "${FILES}/etc:/"
    --run-command "chown -R root:root ${CHOWN_PATHS}"
    --run-command 'mkdir -p /var/log/tokamak && chown gw:gw /var/log/tokamak'
    --run-command 'sudo -u gw python3 -m venv /home/gw/.local'
    --run-command 'sudo -u gw /home/gw/.local/bin/pip install --quiet mitmproxy'
    --run-command 'sudo -u gw HOME=/home/gw /home/gw/.local/bin/mitmdump --version >/dev/null 2>&1 || true'
    --run-command 'systemctl enable nftables dnsmasq mitmproxy'
    --run-command 'systemctl is-enabled nftables dnsmasq mitmproxy'
    --run-command 'mkdir -p /var/log/journal && systemd-tmpfiles --create --prefix /var/log/journal || true'
    # logrotate silently ignores a group-writable config.
    --run-command 'chmod 0644 /etc/logrotate.d/tokamak'
    --run-command 'logrotate -d /etc/logrotate.d/tokamak 2>&1 | grep -qi "^error" && { echo "logrotate rejected its config"; exit 1; } || true'
  )
else
  ARGS+=(
    --install 'sudo,podman,buildah,skopeo,uidmap,slirp4netns,fuse-overlayfs,socat,python3,python3-pip,git,jq,curl,ca-certificates,gnupg,qemu-guest-agent,rsync'
    # sudo ignores a sudoers file that is not 0440.
    --run-command 'mkdir -p /etc/sudoers.d && chmod 0750 /etc/sudoers.d'
    --write "/etc/sudoers.d/${USERNAME}:${USERNAME} ALL=(ALL) NOPASSWD:ALL"
    --run-command "chmod 0440 /etc/sudoers.d/${USERNAME}"
    --copy-in "${FILES}/etc:/"
    --copy-in "${FILES}/usr:/"
    --run-command "chown -R root:root ${CHOWN_PATHS}"

    # gVisor must use systrap: the kvm platform needs nested virt, which stays off.
    --run-command 'curl -fsSL https://gvisor.dev/archive.key | gpg --dearmor -o /usr/share/keyrings/gvisor-archive-keyring.gpg'
    --run-command 'echo "deb [arch=amd64 signed-by=/usr/share/keyrings/gvisor-archive-keyring.gpg] https://storage.googleapis.com/gvisor/releases release main" > /etc/apt/sources.list.d/gvisor.list'
    --run-command 'apt-get update && apt-get install -y runsc'
    --run-command 'mkdir -p /etc/gvisor && printf "platform = \"systrap\"\n" > /etc/gvisor/runsc.toml'

    --run-command 'loginctl enable-linger plasma || true'
    --run-command 'echo "plasma:100000:65536" > /etc/subuid'
    --run-command 'echo "plasma:100000:65536" > /etc/subgid'

    --run-command "rm -f /etc/resolv.conf"
    --write "/etc/resolv.conf:nameserver ${DUCT_NET}.1"

    --run-command 'update-ca-certificates'
    # ssh-vsock is the only way in: assert it, rather than ship an unreachable image.
    --run-command 'systemctl enable ssh-vsock data.mount'
    --run-command 'systemctl is-enabled ssh-vsock'
    # sshd on loopback only; vsock carries it to the host
    --run-command 'echo "ListenAddress 127.0.0.1" >> /etc/ssh/sshd_config'
  )
fi

# A new gateway has new host keys.
[[ "${WHICH}" == gateway ]] && rm -f "${KNOWN_HOSTS}"

old_e2fsprogs() {
  local v
  v=$(PATH="${PATH}:/usr/sbin:/sbin" e2fsck -V 2>&1 | awk 'NR == 1 {print $2}') || true
  [[ -n "$v" && "$(printf '%s\n' 1.47.0 "$v" | sort -V | head -1)" != 1.47.0 ]]
}

if old_e2fsprogs; then
  # Host e2fsprogs < 1.47 can't resize Debian 13's ext4; the guest's own does.
  warn "host e2fsprogs is older than 1.47 - the guest grows its own filesystem"
  UNSIZED="${DIR_BASE}/.${WHICH}.unsized.qcow2"
  trap 'rm -rf "${STAGE}" "${UNSIZED}" "${OUT}"' EXIT
  virt-builder "${OSVER}" --format qcow2 --output "${UNSIZED}"
  qemu-img create -q -f qcow2 "${OUT}" "${SIZE}"
  virt-resize --format qcow2 --output-format qcow2 \
    --expand /dev/sda1 --no-expand-content "${UNSIZED}" "${OUT}"
  rm -f "${UNSIZED}"
  virt-customize --format qcow2 -a "${OUT}" \
    --run-command 'resize2fs /dev/sda1' "${ARGS[@]}"
  trap 'rm -rf "${STAGE}"' EXIT
else
  virt-builder "${OSVER}" --format qcow2 --size "${SIZE}" --output "${OUT}" "${ARGS[@]}"
fi

echo
say "${OUT}"
sha256sum "${OUT}"

if [[ "${WHICH}" == chamber ]]; then
  cat /proc/sys/kernel/random/uuid > "${DIR_BASE}/chamber.id"
  chmod 0444 "${OUT}"
  ok "base marked read-only"
  echo
  echo "  ./tokamak project alpha 300G     (once)"
  echo "  cp tokamak.ports.example tokamak.ports"
  echo "  ./tokamak up"
else
  echo
  echo "  ./tokamak up gateway"
  echo "  ./tokamak ca-fetch"
  echo "  ./tokamak build chamber"
  echo
  echo "  or ./tokamak setup, which does all of that in order"
fi
