#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

NAME="${GATEWAY_NAME:-gateway}"
DEST="${TOKAMAK_REPO}/files/chamber/usr/local/share/ca-certificates/mitmproxy.crt"

ip=$(virsh domifaddr "$NAME" --source lease 2>/dev/null \
     | awk '/ipv4/{split($4,a,"/"); print a[1]; exit}')
[[ -n "$ip" ]] || die "gateway has no lease. ./tokamak up gateway"

say "fetching CA from ${ip}"
tmp=$(mktemp); trap 'rm -f "$tmp"' EXIT
mapfile -t opts < <(gw_ssh_opts)
scp -q "${opts[@]}" "gw@${ip}:.mitmproxy/mitmproxy-ca-cert.pem" "$tmp" \
  || die "scp failed. Has mitmproxy started? ./tokamak gateway ssh -- systemctl status mitmproxy"

openssl x509 -in "$tmp" -noout -subject >/dev/null 2>&1 \
  || die "fetched file is not a valid certificate"

cp "$tmp" "$DEST"
ok "$DEST"
openssl x509 -in "$DEST" -noout -subject -enddate
echo
echo "  ./tokamak build chamber"
