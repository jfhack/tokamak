#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../lib/ports.sh"

PARGS=()
while (( $# )); do
  case "$1" in
    --vm) CHAMBER_VM="${2:?--vm needs a name}"; shift ;;
    --vm=*) CHAMBER_VM="${1#*=}" ;;
    *) PARGS+=("$1") ;;
  esac
  shift
done
set -- ${PARGS[@]+"${PARGS[@]}"}

NAME="${CHAMBER_VM}"
CID=$(vm_cid "$NAME")

ports_scope "$NAME"

usage() {
cat <<'USAGE'
tokamak ports - what crosses the sandbox boundary, and in which direction

  ports                       show the map and what is live
  ports up   [name|port ...]  start the forwards (all, or just these)
  ports down [name|port ...]  stop them
  ports edit                  open the map in $EDITOR
  --vm <name>                 which chamber VM (default: $CHAMBER_NAME). Forwards
                              are per VM: the same rule can be up on two of
                              them at once, and down on one leaves the other.

  ports in  <chamber-port> <host-endpoint> [name]   ad hoc, not saved
  ports out <chamber-port> [host-endpoint] [name]   ad hoc, not saved

directions, read from the chamber's point of view

  in    a host or LAN service becomes 127.0.0.1:<chamber-port> in the chamber
          ports in 8000  127.0.0.1:9000        a service on this host
          ports in 5432  192.168.1.20:5432     a Postgres on your LAN

  out   a service the chamber started becomes reachable on the host
          ports out 8080                       -> host 127.0.0.1:8080
          ports out 8080 127.0.0.1:18080       -> a different host port

Both directions ride vsock. No route to your LAN is created either way, and
the chamber cannot open a forward by itself - only this side can.
USAGE
}

arrow() {
  case "$1" in
    in)  printf 'in   chamber:%s  <-  %s:%s' "$2" "$3" "$4" ;;
    out) printf 'out  chamber:%s  ->  %s:%s' "$2" "$3" "$4" ;;
    *)   printf 'shape not recorded (started by an older run)' ;;
  esac
}

# Pad before colouring: printf counts escape codes as width.
tag() {
  printf '%s%-*s%s' "$2" "$3" "$1" "${C_OFF}"
}

declare -A GSTATE=()
collect_guest() {
  local key val
  vm_running "$NAME" || return 0
  while read -r key val; do
    [[ -n "${key:-}" ]] && GSTATE["$key"]="$val"
  done < <(printf '%s\n' "${SEL[@]}" | ports_guest_apply "$NAME" "$1" || true)
}

guest_leg()  { printf '%s' "${GSTATE[tokamak-port-$1]:--}"; }
guest_serv() { printf '%s' "${GSTATE[$1]:-?}"; }

show() {
  local r name dir gport hhost hport rule w=4 rw=4
  say "port map   ${C_DIM}${PORTS_FILE}${C_OFF}"
  if [[ ! -f "$PORTS_FILE" ]]; then
    echo
    echo "    No map yet. Start from the annotated example:"
    echo "      cp tokamak.ports.example tokamak.ports"
    echo
    echo "    Or open one without saving it:"
    echo "      ./tokamak ports in 8000 127.0.0.1:9000"
  fi

  # Orphans too: with an empty map they are the only thing open.
  local -a orphans=()
  local lline lname
  while IFS= read -r lline; do
    lname="${lline%%|*}"
    [[ -n "$lname" ]] || continue
    (( ${#SEL[@]} )) && printf '%s\n' "${SEL[@]}" | grep -q "^${lname}|" && continue
    orphans+=( "$lline" )
  done < <(ports_live_rules)

  if (( ${#SEL[@]} == 0 && ${#orphans[@]} == 0 )); then
    [[ -f "$PORTS_FILE" ]] && echo "    (empty - nothing crosses the boundary)"
    return
  fi

  for r in ${SEL[@]+"${SEL[@]}"} ${orphans[@]+"${orphans[@]}"}; do
    IFS='|' read -r name dir gport hhost hport <<<"$r"
    (( ${#name} > w )) && w=${#name}
    rule=$(arrow "$dir" "$gport" "$hhost" "$hport")
    (( ${#rule} > rw )) && rw=${#rule}
  done

  echo
  printf "    %-${w}s  %-${rw}s  %-6s  %s\n" "NAME" "RULE" "HOST" "CHAMBER"
  for r in ${SEL[@]+"${SEL[@]}"}; do
    IFS='|' read -r name dir gport hhost hport <<<"$r"
    rule=$(arrow "$dir" "$gport" "$hhost" "$hport")
    local hs gs
    if ports_host_live "$name"; then hs=$(tag up "$C_OK" 6)
    else                            hs=$(tag down "$C_DIM" 6); fi
    case "$(guest_leg "$name")" in
      live|held) gs=$(tag up   "$C_OK"   4) ;;
      fail)      gs=$(tag fail "$C_BAD"  4) ;;
      down)      gs=$(tag down "$C_DIM"  4) ;;
      *)         gs=$(tag "-"  "$C_DIM"  4) ;;
    esac
    printf "    %-${w}s  %-${rw}s  %s  %s\n" "$name" "$rule" "$hs" "$gs"
    if [[ "$dir" == out && "$(guest_serv "$gport")" == no ]]; then
      printf "    %-${w}s  %s\n" "" "${C_WARN}nothing is listening on ${gport} inside the chamber yet${C_OFF}"
    fi
    if [[ "$dir" == in ]] && ports_target_is_lan "$hhost"; then
      printf "    %-${w}s  %s\n" "" "${C_WARN}reaches ${hhost} on your LAN, via the host${C_OFF}"
    fi
  done

  if (( ${#orphans[@]} )); then
    echo
    echo "    ${C_WARN}live, but not in the map:${C_OFF}"
    for r in "${orphans[@]}"; do
      IFS='|' read -r name dir gport hhost hport <<<"$r"
      printf "    %-${w}s  %-${rw}s  %s  %s\n" "$name" \
        "$(arrow "$dir" "$gport" "$hhost" "$hport")" "$(tag up "$C_OK" 6)" "$(tag "-" "$C_DIM" 4)"
    done
    echo "    ${C_DIM}./tokamak ports down <name>, or bare 'down' to close everything${C_OFF}"
  fi

  vm_running "$NAME" || { echo; echo "    ${C_DIM}(chamber not running - CHAMBER column unknown)${C_OFF}"; }
}

do_up() {
  local r name dir gport hhost hport
  if (( ${#SEL[@]} == 0 )); then
    say "nothing to open - the map is empty"
    return 0
  fi

  for r in "${SEL[@]}"; do
    IFS='|' read -r name dir gport hhost hport <<<"$r"
    ports_check_bind "$name" "$dir" "$hhost"
    ports_check_target "$name" "$dir" "$hhost"
    ports_check_loop "$name" "$dir" "$hhost" "$hport" "$gport"
  done

  local failed=0
  say "host side"
  for r in "${SEL[@]}"; do
    IFS='|' read -r name dir gport hhost hport <<<"$r"
    if ports_host_live "$name"; then
      ok "${name}  already up"
    elif ! ports_host_start "$name" "$dir" "$gport" "$hhost" "$hport" "$CID"; then
      failed=1
    else
      ok "${name}  $(arrow "$dir" "$gport" "$hhost" "$hport")"
      if [[ "$dir" == in ]]; then
        if ! timeout 3 bash -c "exec 3<>/dev/tcp/${hhost}/${hport}" 2>/dev/null; then
          warn "${name}  nothing is answering on ${hhost}:${hport} yet"
        fi
        # `if`, not `X && warn`: a false last test would fail the function under set -e.
        if ports_target_is_lan "$hhost"; then
          warn "${name}  the chamber can now reach ${hhost} through this host"
        fi
      fi
    fi
  done

  if ! vm_running "$NAME"; then
    echo
    warn "${NAME} is not running - the chamber side is not wired up yet."
    warn "run './tokamak up', or './tokamak ports up' again once it is."
    return "$failed"
  fi

  say "chamber side"
  collect_guest up
  for r in "${SEL[@]}"; do
    IFS='|' read -r name dir gport hhost hport <<<"$r"
    case "$(guest_leg "$name")" in
      up|live) ok   "${name}  127.0.0.1:${gport} in the chamber" ;;
      held)    ok   "${name}  127.0.0.1:${gport} in the chamber  (served by a unit in the image)" ;;
      fail)    bad  "${name}  could not start the chamber-side leg"; failed=1 ;;
      *)       warn "${name}  no answer from the chamber"; failed=1 ;;
    esac
    if [[ "$dir" == out && "$(guest_serv "$gport")" == no ]]; then
      warn "${name}  nothing is listening on ${gport} inside the chamber yet"
    fi
  done
  return "$failed"
}

do_down() {
  local r name dir gport
  if (( ${#ARGV[@]} == 0 )); then
    local lname lline
    while IFS= read -r lline; do
      lname="${lline%%|*}"
      [[ -n "$lname" ]] || continue
      printf '%s\n' "${SEL[@]}" | grep -q "^${lname}|" && continue
      SEL+=( "$lline" )
    done < <(ports_live_rules)
  fi
  (( ${#SEL[@]} )) || return 0
  say "host side"
  for r in "${SEL[@]}"; do
    IFS='|' read -r name _ _ _ _ <<<"$r"
    ports_host_stop "$name" && ok "${name}  stopped" || say "${name}  not running"
  done
  if vm_running "$NAME"; then
    say "chamber side"
    if (( ${#ARGV[@]} == 0 )); then collect_guest down_all
    else                            collect_guest down; fi
    for r in "${SEL[@]}"; do
      IFS='|' read -r name _ _ _ _ <<<"$r"
      ok "${name}  stopped"
    done
  fi
  return 0
}

cmd="${1:-list}"; shift || true
SEL=()

case "$cmd" in
  in|out)
    gport="${1:?usage: tokamak ports ${cmd} <chamber-port> [host-endpoint] [name]}"
    if [[ "$cmd" == out ]]; then hep="${2:-$gport}"; else
      hep="${2:?usage: tokamak ports in <chamber-port> <host-endpoint> [name]}"; fi
    ports_add_rule "$cmd" "$gport" "$hep" "${3:-}"
    mapfile -t SEL < <(ports_select)
    do_up
    echo
    echo "  Ad hoc - this is not in ${PORTS_FILE##*/}. To keep it:"
    IFS='|' read -r aname _ _ _ _ <<<"${PORT_RULES[0]}"
    echo "      echo '${cmd}  ${gport}  $( [[ $cmd == in ]] && echo '<-' || echo '->' )  ${hep}  ${aname}' >> ${PORTS_FILE##*/}"
    ;;
  up|down|list|status)
    ports_load
    ARGV=( "$@" )
    if [[ "$cmd" == down ]]; then
      while IFS= read -r lline; do
        lname="${lline%%|*}"
        [[ -n "$lname" ]] || continue
        printf '%s\n' ${PORT_RULES[@]+"${PORT_RULES[@]}"} | grep -q "^${lname}|" && continue
        PORT_RULES+=( "$lline" )
      done < <(ports_live_rules)
    fi
    mapfile -t SEL < <(ports_select "$@")
    if (( $# )) && (( ${#SEL[@]} == 0 )); then die "no rule matches: $*"; fi
    case "$cmd" in
      up)   do_up ;;
      down) do_down ;;
      *)    collect_guest status; show ;;
    esac
    ;;
  edit)
    [[ -f "$PORTS_FILE" ]] || cp "${TOKAMAK_REPO}/tokamak.ports.example" "$PORTS_FILE"
    exec "${EDITOR:-vi}" "$PORTS_FILE"
    ;;
  help|-h|--help) usage ;;
  *) echo "unknown: ports $cmd"; echo; usage; exit 1 ;;
esac
