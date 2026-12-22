#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

NAME="${GATEWAY_NAME}"
IMAGE="${DIR_BASE}/gateway.qcow2"
XML="${DIR_RUN}/${NAME}.xml"

gw_ip() {
  local ip
  ip=$(virsh domifaddr "$NAME" --source lease 2>/dev/null \
       | awk '/ipv4/{split($4,a,"/"); print a[1]; exit}')
  [[ -n "$ip" ]] && { printf '%s' "$ip"; return; }
  local mac; mac=$(vm_mac "$NAME" 0)
  ip neigh show dev virbr-wan 2>/dev/null \
    | awk -v m="$mac" 'tolower($5)==tolower(m){print $1; exit}'
}

gw_ssh() {
  local ip; ip=$(gw_ip)
  [[ -n "$ip" ]] || die "no lease. ./tokamak gateway start"
  mapfile -t opts < <(gw_ssh_opts)
  ssh "${opts[@]}" "gw@${ip}" "$@"
}

DROP_LEGEND='  DUCT-PRIVATE-DROP   chamber -> an RFC1918 address (your LAN, the transit net, the host)
  DUCT-DNS-BYPASS     chamber -> a resolver other than the gateway
  DUCT-DOT-DROP       chamber -> DNS-over-TLS, which would dodge the query log
  DUCT-EGRESS-DROP    chamber -> a port that is not on the egress allowlist
  DUCT-INPUT-DROP     chamber -> a service on the gateway it may not use
  GW-PRIVATE-DROP     the gateway itself -> your LAN (should never appear)
  FWD-DROP            anything else that reached the end of the forward chain'
DROP_GREP='DUCT-|GW-|FWD-DROP'

case "${1:-start}" in
  start)
    [[ -f "$IMAGE" ]] || die "no gateway image.  ./tokamak setup   (or ./tokamak build gateway)"
    ensure_dirs
    render "${TOKAMAK_REPO}/templates/gateway.xml.in" "$XML" \
      "NAME=${NAME}" "MEM=${GATEWAY_MEM:-1024}" "VCPU=${GATEWAY_VCPU:-1}" \
      "MACHINE=$(qemu_machine)" "EMULATOR=$(command -v qemu-system-x86_64)" \
      "IMAGE=${IMAGE}" \
      "MAC0=$(vm_mac "$NAME" 0)" "MAC1=$(vm_mac "$NAME" 1)"
    xmllint --noout "$XML" || die "rendered XML is malformed: $XML"

    if virsh dominfo "$NAME" >/dev/null 2>&1; then
      virsh domstate "$NAME" | grep -q running && { say "already running"; exit 0; }
      virsh start "$NAME"
    else
      virsh define "$XML" >/dev/null
      virsh start "$NAME"
    fi
    say "waiting for a DHCP lease (up to 120s)"
    for _ in $(seq 1 60); do ip=$(gw_ip); [[ -n "$ip" ]] && break; sleep 2; done
    if [[ -n "${ip:-}" ]]; then
      ok "gateway at $ip"
    else
      warn "no lease after 120s"
      echo
      echo "  Debug from the host:"
      echo "    virsh domiflist $NAME"
      echo "    virsh net-dhcp-leases wan"
      echo
      echo "  Debug from the guest (serial console, root / \${ROOT_PASSWORD:-tokamak}):"
      echo "    virsh console $NAME"
      echo "    ip link                       # expect wan0 and duct0"
      echo "    networkctl status"
      echo "    ls -l /etc/systemd/network/   # expect the .link and .network files"
      echo
      echo "  If the interfaces are still enp1s0/ens1 rather than wan0/duct0,"
      echo "  the .link files did not apply - check 'udevadm test-builtin"
      echo "  net_setup_link /sys/class/net/<iface>'."
    fi
    ;;
  fw)
    # nft -c first: a ruleset that fails to load would cut the ssh session
    # applying it.
    ip=$(gw_ip); [[ -n "$ip" ]] || die "no lease. ./tokamak gateway start"
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
    cp "${TOKAMAK_REPO}/files/gateway/etc/nftables.conf" "${tmp}/nftables.conf"
    subst_tree "$tmp"
    grep -q '@[A-Z0-9_]*@' "${tmp}/nftables.conf" \
      && die "unsubstituted placeholder in nftables.conf"

    say "egress tcp $(nft_set "${EGRESS_TCP}")   udp $(nft_set "${EGRESS_UDP}")"
    mapfile -t opts < <(gw_ssh_opts)
    scp -q "${opts[@]}" "${tmp}/nftables.conf" "gw@${ip}:/tmp/nftables.conf" \
      || die "scp failed"
    ssh "${opts[@]}" "gw@${ip}" '
      set -e
      sudo nft -c -f /tmp/nftables.conf
      sudo cp /etc/nftables.conf /etc/nftables.conf.prev
      sudo install -m 0755 /tmp/nftables.conf /etc/nftables.conf
      sudo nft -f /etc/nftables.conf
      rm -f /tmp/nftables.conf' \
      || die "ruleset rejected - the gateway kept the rules it had"
    ok "applied; previous ruleset saved as /etc/nftables.conf.prev"
    echo "    verify:  ./tokamak gateway ssh -- sudo nft list chain inet filter forward"
    echo "    logs:    ./tokamak gateway ssh -- journalctl -k -g DUCT-EGRESS-DROP"
    ;;
  mitm)
    # In place: a rebuilt gateway has a new CA.
    ip=$(gw_ip); [[ -n "$ip" ]] || die "no lease. ./tokamak gateway start"
    # The running gateway's memory, not GATEWAY_MEM.
    mitm_check "$(virsh dominfo "$NAME" 2>/dev/null | awk '/^Max memory/{print int($3 / 1024)}')"
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
    cp "${TOKAMAK_REPO}/files/gateway/etc/systemd/system/mitmproxy.service" "${tmp}/"
    cp "${TOKAMAK_REPO}/files/gateway/etc/logrotate.d/tokamak" "${tmp}/logrotate"
    subst_tree "$tmp"
    grep -q '@[A-Z0-9_]*@' "$tmp"/* && die "unsubstituted placeholder in the proxy's files"

    say "proxy   ${C_DIM}bodies over ${MITM_STREAM_LARGE_BODIES} are recorded by size, not content${C_OFF}"
    echo "    ${C_DIM}restarting it drops the chamber's open http and https connections${C_OFF}"
    mapfile -t opts < <(gw_ssh_opts)
    scp -q "${opts[@]}" "${tmp}/mitmproxy.service" "${tmp}/logrotate" "gw@${ip}:/tmp/" \
      || die "scp failed"
    ssh "${opts[@]}" "gw@${ip}" '
      set -e
      sudo install -m 0644 /tmp/mitmproxy.service /etc/systemd/system/mitmproxy.service
      sudo install -m 0644 /tmp/logrotate /etc/logrotate.d/tokamak
      rm -f /tmp/mitmproxy.service /tmp/logrotate
      sudo systemctl daemon-reload
      sudo systemctl enable --quiet mitmproxy
      sudo systemctl restart mitmproxy
      for _ in $(seq 20); do
        sudo ss -Hltnp "sport = :8080" | grep -q mitmdump && exit 0
        sleep 0.5
      done
      exit 1' \
      || die "the proxy is not listening on :8080, so the chamber has no web.
  ./tokamak gateway ssh -- journalctl -u mitmproxy -n 20"
    ok "applied   ${C_DIM}flows append to /var/log/tokamak/flows.mitm${C_OFF}"
    ;;
  stop)
    if ! vm_running "$NAME"; then say "not running"; exit 0; fi
    say "shutting down (up to 60s)"
    vm_shutdown "$NAME" 60 && ok "gateway down" \
      || warn "no response to acpi shutdown - destroyed it"
    ;;
  kill)     virsh destroy "$NAME" ;;
  ip)       gw_ip ;;
  console)  virsh console "$NAME" ;;
  ssh)      shift || true; gw_ssh "$@"; exit $? ;;
  logs)
    shift || true
    case "${1:-dns}" in
      dns)
        gw_ssh -t 'sudo tail -f /var/log/tokamak/dns.log'; exit $? ;;
      blocked)
        printf '%s\n\n' "$DROP_LEGEND"
        gw_ssh -t "sudo journalctl -kf --no-hostname --grep='${DROP_GREP}'"; exit $? ;;
      mitm)
        gw_ssh -t 'sudo journalctl -fu mitmproxy --no-hostname'; exit $? ;;
      all)
        printf '%s\n\n' "$DROP_LEGEND"
        gw_ssh -t "
          trap 'kill 0' EXIT INT TERM
          sudo tail -f /var/log/tokamak/dns.log | sed 's/^/dns   /' &
          sudo journalctl -kf --no-hostname --grep='${DROP_GREP}' | sed 's/^/drop  /' &
          wait"; exit $? ;;
      *) die "usage: tokamak gateway logs [dns|blocked|mitm|all]" ;;
    esac ;;

  save)
    shift || true
    dest="${DIR_LOGS}/gateway-$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$dest"
    say "collecting to ${dest}"

    gw_ssh 'sudo cat /var/log/tokamak/dns.log'   > "${dest}/dns.log"   2>/dev/null || true
    gw_ssh 'sudo cat /var/log/tokamak/flows.mitm' > "${dest}/flows.mitm" 2>/dev/null || true
    gw_ssh "sudo journalctl -k --no-pager --no-hostname --grep='${DROP_GREP}'" \
      > "${dest}/blocked.log" 2>/dev/null || true
    gw_ssh 'sudo nft list ruleset' > "${dest}/nftables.rules" 2>/dev/null || true

    for f in dns.log flows.mitm blocked.log nftables.rules; do
      [[ -s "${dest}/${f}" ]] && ok "$(du -h "${dest}/${f}" | cut -f1)  ${f}" \
                             || warn "${f} is empty"
    done
    printf '  %s%s%s\n' "${C_DIM}" "  blocked attempts: $(grep -c . "${dest}/blocked.log" 2>/dev/null || echo 0)" "${C_OFF}"

    if [[ "${1:-}" == --rotate ]]; then
      say "starting a fresh record on the gateway"
      gw_ssh '
        set -e
        sudo systemctl stop mitmproxy
        sudo rm -f /var/log/tokamak/flows.mitm
        sudo mv /var/log/tokamak/dns.log /var/log/tokamak/dns.log.rotated
        sudo killall -s USR2 dnsmasq 2>/dev/null || true
        sudo rm -f /var/log/tokamak/dns.log.rotated
        sudo systemctl start mitmproxy'
      ok "rotated - the next run starts from empty"
    else
      echo "    --rotate to start the next run from an empty record"
    fi
    echo
    echo "    read the flows:  mitmweb --rfile ${dest}/flows.mitm"
    ;;
  ui)
    # Capped, and OOM-killed before the proxy.
    echo "mitmweb on the record so far: open the URL it prints. Ctrl-C closes it;"
    echo "run ui again for newer flows."
    gw_ssh -t -L 8081:127.0.0.1:8081 \
      'sudo systemd-run --quiet --scope -p MemoryMax=40% -- choom -n 1000 -- \
         sudo -u gw -H /home/gw/.local/bin/mitmweb -n --set web_open_browser=false \
           -r /var/log/tokamak/flows.mitm'
    exit $? ;;
  *) die "usage: tokamak gateway [start|stop|kill|ip|ssh|console|logs|save|ui|fw|mitm]" ;;
esac
