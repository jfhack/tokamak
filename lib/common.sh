#!/usr/bin/env bash
set -euo pipefail

TOKAMAK_REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"

# shellcheck disable=SC1091
[[ -f "${TOKAMAK_REPO}/tokamak.conf" ]] && source "${TOKAMAK_REPO}/tokamak.conf"

TOKAMAK_ROOT="${TOKAMAK_ROOT:-${TOKAMAK_REPO}/var}"

DIR_BASE="${TOKAMAK_ROOT}/base"
DIR_RUN="${TOKAMAK_ROOT}/run"
DIR_DATA="${TOKAMAK_ROOT}/data"
DIR_LOGS="${TOKAMAK_ROOT}/logs"
DIR_FROZEN="${TOKAMAK_ROOT}/frozen"
DIR_PORTS="${DIR_RUN}/ports"

SSHKEY="${SSHKEY:-${HOME}/.ssh/tokamak}"
SSHKEY_PUB="${SSHKEY}.pub"
SSHKEY_GEN="ssh-keygen -t ecdsa -b 384 -f ${SSHKEY} -C tokamak -N ''"

# Both ends: post-quantum key exchange only, AES-256, P-384 keys.
SSH_KEX='-curve25519-*,ecdh-*,diffie-hellman-*'
SSH_CIPHERS=aes256-gcm@openssh.com
SSH_KEYALG=ecdsa-sha2-nistp384
SSH_CRYPTO=(
  -o "KexAlgorithms=${SSH_KEX}"
  -o "Ciphers=${SSH_CIPHERS}"
  -o "HostKeyAlgorithms=${SSH_KEYALG}"
  -o "PubkeyAcceptedAlgorithms=${SSH_KEYALG}"
)

sshkey_ok() {
  [[ "$(ssh-keygen -l -f "${SSHKEY_PUB}" 2>/dev/null | awk '{print $1, $NF}')" == "384 (ECDSA)" ]]
}

OSVER="${OSVER:-debian-13}"
DUCT_NET="${DUCT_NET:-10.200.0}"
WAN_NET="${WAN_NET:-10.100.0}"

CHAMBER_NAME="${CHAMBER_NAME:-chamber01}"

# --vm sets this, never CHAMBER_NAME, which would make that VM the primary.
CHAMBER_VM="${CHAMBER_VM:-${CHAMBER_NAME}}"

GATEWAY_NAME="${GATEWAY_NAME:-gateway}"
SSH_LOCAL_PORT="${SSH_LOCAL_PORT:-2222}"

# Blunt: every peered chamber reaches every other. Prefer a trunk, which
# leaves the duct NIC isolated.
CHAMBER_PEER="${CHAMBER_PEER:-0}"

CHAMBER_TRUNK="${CHAMBER_TRUNK:-}"

# The ports that leave uninspected (80/443 go to mitmproxy). Keep it short.
EGRESS_TCP="${EGRESS_TCP:-80,443}"
EGRESS_UDP="${EGRESS_UDP:-123}"    # NTP; without it the clock drifts and TLS breaks

# Larger bodies are recorded by size, not content.
MITM_STREAM_LARGE_BODIES="${MITM_STREAM_LARGE_BODIES:-8m}"

export LIBVIRT_DEFAULT_URI="${LIBVIRT_DEFAULT_URI:-qemu:///system}"

if [[ -t 1 ]]; then
  C_OK=$'\033[32m'; C_BAD=$'\033[31m'; C_WARN=$'\033[33m'
  C_DIM=$'\033[2m'; C_OFF=$'\033[0m'
else
  C_OK=''; C_BAD=''; C_WARN=''; C_DIM=''; C_OFF=''
fi
say()  { printf '%s==>%s %s\n' "${C_DIM}" "${C_OFF}" "$*"; }
ok()   { printf '  %sok%s   %s\n' "${C_OK}" "${C_OFF}" "$*"; }
warn() { printf '  %swarn%s %s\n' "${C_WARN}" "${C_OFF}" "$*"; }
bad()  { printf '  %sFAIL%s %s\n' "${C_BAD}" "${C_OFF}" "$*"; }
die()  { printf '%s!!%s %s\n' "${C_BAD}" "${C_OFF}" "$*" >&2; exit 1; }

vm_mac() {
  local h; h=$(printf '%s#%s' "$1" "$2" | md5sum | cut -c1-6)
  printf '52:54:00:%s:%s:%s' "${h:0:2}" "${h:2:2}" "${h:4:2}"
}

vm_cid() {
  local n; n=$(printf '%s' "$1" | cksum | cut -d' ' -f1)
  printf '%d' $(( (n % 60000) + 100 ))
}

vm_sshport() {
  [[ "$1" == "$CHAMBER_NAME" ]] && { printf '%s' "$SSH_LOCAL_PORT"; return; }
  local n base
  n=$(printf '%s' "$1" | cksum | cut -d' ' -f1)
  base="$SSH_LOCAL_PORT"; (( base > 64000 )) && base=64000
  printf '%d' $(( base + (n % 900) + 1 ))
}

ports_scope() {
  PORTS_VM="$1"
  DIR_PORTS="${DIR_RUN}/ports/${1}"
  [[ -d "$DIR_PORTS" ]] || mkdir -p "$DIR_PORTS"
}

# The bridge is a kernel interface: IFNAMSIZ caps its name at 15 chars.
trunk_net()    { printf 'trunk-%s' "$1"; }
trunk_bridge() { printf 'vt-%s' "$1"; }

trunk_check_name() {
  local g="$1"
  [[ "$g" =~ ^[a-z0-9][a-z0-9-]*$ ]] \
    || die "trunk group '${g}' must be lower-case letters, digits and dashes"
  (( ${#g} <= 12 )) \
    || die "trunk group '${g}' is ${#g} characters; 12 is the limit.
  The bridge is vt-${g}, and a kernel interface name cannot exceed 15."
}

trunk_groups() {
  virsh net-list --all --name 2>/dev/null \
    | sed -n 's/^trunk-//p' | grep -v '^$' || true
}

# From our rendered XML, not `virsh list`: other guests are not ours.
chamber_vms() {
  local f n
  for f in "${DIR_RUN}"/*.xml; do
    [[ -e "$f" ]] || continue
    n=$(basename "$f" .xml)
    [[ "$n" == "$GATEWAY_NAME" ]] && continue
    printf '%s\n' "$n"
  done
}

# Holds state (saved memory), root.qcow2, domain.xml and base.
frozen_dir() { printf '%s/%s' "$DIR_FROZEN" "$1"; }
vm_frozen()  { [[ -f "$(frozen_dir "$1")/state" ]]; }

frozen_vms() {
  local d
  for d in "${DIR_FROZEN}"/*/; do
    if [[ -f "${d}state" ]]; then basename "$d"; fi
  done
}

frozen_desc() {
  local d; d=$(frozen_dir "$1")
  printf 'frozen %s, %s' \
    "$(date -r "${d}/state" '+%Y-%m-%d %H:%M')" \
    "$(du -sh "$d" 2>/dev/null | cut -f1)"
}

# An overlay read over any base but its own is a corrupt disk.
base_id() { stat -c '%i %s %Y' "${DIR_BASE}/chamber.qcow2" 2>/dev/null || true; }

confirm_word() {
  if [[ ! -t 0 ]]; then
    warn "not a terminal - kept ${2} (${3:-re-run with --yes})"
    return 1
  fi
  local a
  printf '  %stype %s to remove %s:%s ' "$C_WARN" "$1" "$2" "$C_OFF"
  read -r a
  [[ "$a" == "$1" ]] || { say "kept ${2}"; return 1; }
}

qemu_machine() {
  local m
  m=$(qemu-system-x86_64 -machine help 2>/dev/null \
      | grep -oE '^pc-q35-[0-9]+\.[0-9]+' \
      | sort -V | tail -1)
  [[ -n "$m" ]] || m=q35
  printf '%s' "$m"
}

render() {
  local tpl="$1" out="$2"; shift 2
  local tmp; tmp=$(mktemp)
  cp "$tpl" "$tmp"
  local kv k v
  for kv in "$@"; do
    k="${kv%%=*}"; v="${kv#*=}"
    sed -i "s|@${k}@|${v}|g" "$tmp"
  done
  if grep -q '@[A-Z_]*@' "$tmp"; then
    grep -o '@[A-Z_]*@' "$tmp" | sort -u >&2
    rm -f "$tmp"; die "unsubstituted placeholders in $(basename "$tpl")"
  fi
  mv "$tmp" "$out"
  chmod 0644 "$out"
}

need() { command -v "$1" >/dev/null 2>&1 || die "missing command: $1  (${2:-})"; }

sub() { "${TOKAMAK_REPO}/scripts/${1}.sh" "${@:2}"; }

ensure_dirs() {
  local d
  for d in "${DIR_BASE}" "${DIR_RUN}" "${DIR_DATA}" "${DIR_LOGS}" "${DIR_PORTS}"; do
    [[ -d "$d" ]] || mkdir -p "$d"
  done
  # libguestfs uses /var/tmp if this is missing.
  [[ -z "${LIBGUESTFS_CACHEDIR:-}" ]] || mkdir -p "${LIBGUESTFS_CACHEDIR}"
}

nft_set() {
  local s="${1//[[:space:]]/}"
  [[ -n "$s" ]] || { printf '{ 0 }'; return; }   # nft rejects an empty set; port 0 matches nothing
  printf '{ %s }' "${s//,/, }"
}

overlay_vars() {
  printf '%s\n' \
    "DUCT=${DUCT_NET}" \
    "WAN=${WAN_NET}" \
    "EGRESS_TCP=$(nft_set "${EGRESS_TCP}")" \
    "EGRESS_UDP=$(nft_set "${EGRESS_UDP}")" \
    "MITM_STREAM_LARGE_BODIES=${MITM_STREAM_LARGE_BODIES}"
}

# A held body costs ~2x its size, in half the gateway's memory; allow four.
mitm_check() {
  local gw_mib="${1:-${GATEWAY_MEM:-1024}}" v="$MITM_STREAM_LARGE_BODIES" n max
  [[ "$v" =~ ^([0-9]{1,9})([kmg]?)$ ]] \
    || die "MITM_STREAM_LARGE_BODIES=${v}: give a size, such as 8m"
  n="${BASH_REMATCH[1]}"
  case "${BASH_REMATCH[2]}" in
    k) n=$(( n * 1024 )) ;;
    m) n=$(( n * 1048576 )) ;;
    g) n=$(( n * 1073741824 )) ;;
  esac
  max=$(( (gw_mib / 2 - 100) / 8 ))
  (( n <= max * 1048576 )) || die "MITM_STREAM_LARGE_BODIES=${v} is more than this gateway can hold.
  The proxy holds about twice each body under the limit, within half the
  gateway's ${gw_mib}m, with room for four at once: at most ${max}m here.
  Lower it, or raise GATEWAY_MEM, which takes effect after
      ./tokamak down && ./tokamak up"
}

subst_tree() {
  local dir="$1" kv k v
  while IFS= read -r kv; do
    k="${kv%%=*}"; v="${kv#*=}"
    # grep exits 1 on no match, which would abort under pipefail.
    grep -rlZ -- "@${k}@" "$dir" 2>/dev/null \
      | xargs -0 -r sed -i "s|@${k}@|${v}|g" || true
  done < <(overlay_vars)
}

KNOWN_HOSTS="${DIR_RUN}/known_hosts"

gw_ssh_opts() {
  printf '%s\n' \
    -i "$SSHKEY" \
    -o "UserKnownHostsFile=${KNOWN_HOSTS}" \
    -o StrictHostKeyChecking=accept-new \
    -o ConnectTimeout=10 \
    "${SSH_CRYPTO[@]}"
}

vm_running() { virsh domstate "$1" 2>/dev/null | grep -q running; }
vm_defined() { virsh dominfo "$1" >/dev/null 2>&1; }

vm_shutdown() {
  local name="$1" secs="${2:-60}" i=0
  vm_running "$name" || return 0
  virsh shutdown "$name" >/dev/null 2>&1 || true
  while (( i < secs )); do
    vm_running "$name" || return 0
    sleep 2; i=$(( i + 2 ))
  done
  virsh destroy "$name" >/dev/null 2>&1 || true
  return 1
}

port_busy() {
  ss -ltn "sport = :$1" 2>/dev/null | grep -q ":$1"
}

ssh_bridge_pidfile() { printf '%s/%s.sshbridge.pid' "$DIR_RUN" "$1"; }

# Ours and alive, which is not the same as "port in use".
ssh_bridge_live() {
  local pf; pf=$(ssh_bridge_pidfile "$1")
  [[ -f "$pf" ]] || return 1
  kill -0 "$(cat "$pf" 2>/dev/null)" 2>/dev/null
}

ssh_bridge() {
  local name="$1" cid port pf
  port=$(vm_sshport "$name")
  pf=$(ssh_bridge_pidfile "$name")
  mkdir -p "$DIR_RUN"

  ssh_bridge_live "$name" && return 0
  rm -f "$pf"

  if port_busy "$port"; then
    die "127.0.0.1:${port} is busy, and no bridge of ours for '${name}' owns it.
  ${name} would otherwise reach whatever is on that port - possibly another
  chamber VM's sshd - and every ssh, scp and check would go there instead.

  What has it:   ss -ltnp 'sport = :${port}'
  Pin a port:    SSH_LOCAL_PORT=<free-port> in tokamak.conf  (for ${CHAMBER_NAME})
  Or rename:     this VM's port derives from its name"
  fi

  need socat
  cid=$(vm_cid "$name")
  setsid socat TCP-LISTEN:"${port}",fork,reuseaddr,bind=127.0.0.1 \
                VSOCK-CONNECT:"${cid}":22 >/dev/null 2>&1 &
  echo $! > "$pf"
  sleep 1
}

ssh_bridge_stop() {
  local pf; pf=$(ssh_bridge_pidfile "$1")
  [[ -f "$pf" ]] || return 1
  kill "$(cat "$pf" 2>/dev/null)" 2>/dev/null || true
  rm -f "$pf"
  return 0
}

ssh_config_write() {
  local cfg="${DIR_RUN}/ssh_config" vm alias
  ensure_dirs
  cat > "$cfg" <<CFGEOF
# Generated by 'tokamak ssh --config'; do not edit.
# No host key checking: every boot has a fresh key, and vsock has no middle.
CFGEOF

  for vm in $( { printf '%s\n' "$1"; chamber_vms; } | awk '!seen[$0]++' ); do
    alias=""; [[ "$vm" == "$CHAMBER_NAME" ]] && alias=" tokamak"
    cat >> "$cfg" <<CFGEOF

Host ${vm}${alias}
    HostName 127.0.0.1
    Port $(vm_sshport "$vm")
    User plasma
    IdentityFile ${SSHKEY}
    IdentitiesOnly yes
    StrictHostKeyChecking no
    UserKnownHostsFile /dev/null
    LogLevel ERROR
    KexAlgorithms ${SSH_KEX}
    Ciphers ${SSH_CIPHERS}
    HostKeyAlgorithms ${SSH_KEYALG}
    PubkeyAcceptedAlgorithms ${SSH_KEYALG}
CFGEOF
  done
  chmod 0600 "$cfg"
}

guest_ssh() {
  local name="$1"; shift
  ssh -p "$(vm_sshport "$name")" -i "$SSHKEY" \
      -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o LogLevel=ERROR -o ConnectTimeout=5 -o BatchMode=yes \
      "${SSH_CRYPTO[@]}" plasma@127.0.0.1 "$@"
}

guest_wait() {
  local name="$1" secs="${2:-120}" i=0
  ssh_bridge "$name"
  while (( i < secs )); do
    guest_ssh "$name" true >/dev/null 2>&1 && return 0
    sleep 3; i=$(( i + 3 ))
  done
  return 1
}
