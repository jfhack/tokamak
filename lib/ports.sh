#!/usr/bin/env bash
# The port map. Every forward rides AF_VSOCK, and only the host side can
# create one: nothing here adds an IP route.

PORTS_FILE="${TOKAMAK_PORTS:-${TOKAMAK_REPO}/tokamak.ports}"

# Parsed rules, one per element:  name|dir|gport|hhost|hport
PORT_RULES=()

_is_port() { [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 65535 )); }

_ports_die() {
  die "${PORTS_FILE}:$1: $2

  Each line is:   <in|out>  <chamber-port>  [<-|->]  <host-endpoint>  [name]
  For example:    in   8000   <-  127.0.0.1:9000   inference
                  out  8080   ->  127.0.0.1:18080  web"
}

ports_load() {
  PORT_RULES=()
  [[ -f "$PORTS_FILE" ]] || return 0

  local lineno=0 line tok dir gport hep name hhost hport seen=" "
  local -a f
  while IFS= read -r line || [[ -n "$line" ]]; do
    lineno=$(( lineno + 1 ))
    line="${line%%#*}"
    f=()
    for tok in $line; do
      case "$tok" in '->'|'<-'|'-->'|'<--'|'=>'|'<=') continue ;; esac
      f+=("$tok")
    done
    (( ${#f[@]} == 0 )) && continue
    (( ${#f[@]} >= 3 )) || _ports_die "$lineno" "not enough fields"
    (( ${#f[@]} <= 4 )) || _ports_die "$lineno" "too many fields: ${f[*]}"

    dir="${f[0]}"; gport="${f[1]}"; hep="${f[2]}"; name="${f[3]:-}"

    case "$dir" in
      in|out) ;;
      *) _ports_die "$lineno" "direction must be 'in' or 'out', got '${dir}'" ;;
    esac
    _is_port "$gport" || _ports_die "$lineno" "'${gport}' is not a port number"

    if [[ "$hep" == *:* ]]; then
      hhost="${hep%:*}"; hport="${hep##*:}"
    else
      hhost="127.0.0.1"; hport="$hep"
    fi
    _is_port "$hport" || _ports_die "$lineno" "'${hep}' is not a host endpoint"

    [[ -n "$name" ]] || name="${dir}-${gport}"
    [[ "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] \
      || _ports_die "$lineno" "'${name}' is not a usable name"
    [[ "$seen" == *" ${name} "* ]] && _ports_die "$lineno" "duplicate name '${name}'"
    [[ "$seen" == *" ${dir}/${gport} "* ]] \
      && _ports_die "$lineno" "chamber port ${gport} already has an '${dir}' rule"
    seen+="${name} ${dir}/${gport} "

    PORT_RULES+=( "${name}|${dir}|${gport}|${hhost}|${hport}" )
  done < "$PORTS_FILE"
}

ports_add_rule() {
  local dir="$1" gport="$2" hep="$3" name="${4:-}" hhost hport
  case "$dir" in in|out) ;; *) die "direction must be 'in' or 'out'" ;; esac
  _is_port "$gport" || die "'${gport}' is not a port number"
  if [[ "$hep" == *:* ]]; then hhost="${hep%:*}"; hport="${hep##*:}"
  else hhost="127.0.0.1"; hport="$hep"; fi
  _is_port "$hport" || die "'${hep}' is not a host endpoint"
  [[ -n "$name" ]] || name="${dir}-${gport}"
  PORT_RULES+=( "${name}|${dir}|${gport}|${hhost}|${hport}" )
}

ports_select() {
  local r name dir gport sel
  for r in "${PORT_RULES[@]}"; do
    IFS='|' read -r name dir gport _ _ <<<"$r"
    if (( $# == 0 )); then printf '%s\n' "$r"; continue; fi
    for sel in "$@"; do
      if [[ "$sel" == "$name" || "$sel" == "$gport" || "$sel" == "$dir" \
            || "$sel" == "${dir}-${gport}" ]]; then
        printf '%s\n' "$r"; break
      fi
    done
  done
}

ports_check_bind() {
  [[ "$2" == out ]] || return 0
  case "$3" in 127.0.0.1|localhost|::1) return 0 ;; esac
  [[ "${PORTS_ALLOW_LAN_BIND:-0}" == 1 ]] && return 0
  die "rule '${1}' binds ${3}, which publishes a chamber service beyond this host.

  If that is what you want, put this in tokamak.conf:
      PORTS_ALLOW_LAN_BIND=1
  Otherwise bind 127.0.0.1 and reach it through an ssh tunnel."
}

ports_target_is_lan() {
  case "$1" in 127.0.0.1|localhost|::1|0.0.0.0) return 1 ;; esac
  return 0
}

ports_check_target() {
  [[ "$2" == in ]] || return 0
  ports_target_is_lan "$3" || return 0
  [[ "${PORTS_ALLOW_LAN_TARGET:-0}" == 1 ]] && return 0
  die "rule '${1}' points at ${3}, which is not on this host.

  That suspends a stated invariant: the chamber cannot reach your LAN.
  It is narrower than a route - the host dials exactly ${3} and nothing
  else - but it is still reach the chamber would not otherwise have, and
  './tokamak check' will report it as a suspended invariant for as long
  as the rule exists.

  If you mean it, put this in tokamak.conf:
      PORTS_ALLOW_LAN_TARGET=1"
}

ports_pidfile()  { printf '%s/%s.pid'  "$DIR_PORTS" "$1"; }
ports_rulefile() { printf '%s/%s.rule' "$DIR_PORTS" "$1"; }
ports_logfile()  { printf '%s/port-%s-%s.log' "$DIR_LOGS" "${PORTS_VM:-${CHAMBER_NAME}}" "$1"; }

ports_live_rules() {
  local pf name rf
  for pf in "${DIR_PORTS}"/*.pid; do
    [[ -e "$pf" ]] || continue
    name=$(basename "$pf" .pid)
    ports_host_live "$name" || continue
    rf=$(ports_rulefile "$name")
    # Pid files, not rule files: an unrecorded forward is the one to report.
    if [[ -s "$rf" ]]; then cat "$rf"
    else printf '%s|?|?|?|?\n' "$name"; fi
  done
}

# The map and every live forward, ad hoc ones included.
ports_known_rules() {
  { printf '%s\n' ${PORT_RULES[@]+"${PORT_RULES[@]}"}; ports_live_rules; } | sort -u
}

# Other rules on the same host endpoint, one name|dir per line. Two `in`
# rules dialing one service do not clash.
ports_endpoint_clashes() {
  local name="$1" dir="$2" hhost="$3" hport="$4"
  local rname rdir rhhost rhport
  while IFS='|' read -r rname rdir _ rhhost rhport; do
    [[ -n "${rname:-}" && "$rname" != "$name" ]] || continue
    [[ "${rhhost}:${rhport}" == "${hhost}:${hport}" ]] || continue
    [[ "$dir" == in && "$rdir" == in ]] && continue
    printf '%s|%s\n' "$rname" "$rdir"
  done < <(ports_known_rules)
}

ports_check_loop() {
  local name="$1" dir="$2" hhost="$3" hport="$4" rname rdir
  IFS='|' read -r rname rdir < <(ports_endpoint_clashes "$name" "$dir" "$hhost" "$hport") \
    || return 0

  if [[ "$dir" == out && "$rdir" == in ]]; then
    die "rule '${name}' would bind ${hhost}:${hport}, which rule '${rname}' dials.

  '${rname}' is an 'in' rule: it reaches out to ${hhost}:${hport} expecting a
  service on this host. Binding the same endpoint here puts '${name}' there
  instead, so '${rname}' loops straight back into the chamber. Both forwards
  report up and neither does what it says.

  Give '${name}' a different host port:
      ./tokamak ports out ${5:-<chamber-port>} 127.0.0.1:1${hport}"
  elif [[ "$dir" == in && "$rdir" == out ]]; then
    die "rule '${name}' dials ${hhost}:${hport}, which rule '${rname}' binds.

  '${rname}' is an 'out' rule holding that endpoint, so '${name}' would reach
  the chamber instead of a service on this host. Move '${rname}' to another
  host port, or point '${name}' somewhere else."
  else
    die "rules '${name}' and '${rname}' both bind ${hhost}:${hport}."
  fi
}

ports_host_live() {
  local pf; pf=$(ports_pidfile "$1")
  [[ -f "$pf" ]] || return 1
  kill -0 "$(cat "$pf" 2>/dev/null)" 2>/dev/null
}

ports_host_start() {
  local name="$1" dir="$2" gport="$3" hhost="$4" hport="$5" cid="$6"
  local log pf pid
  log=$(ports_logfile "$name"); pf=$(ports_pidfile "$name")
  ensure_dirs

  ports_host_live "$name" && return 0

  printf '%s|%s|%s|%s|%s\n' "$name" "$dir" "$gport" "$hhost" "$hport" \
    > "$(ports_rulefile "$name")"

  if [[ "$dir" == in ]]; then
    setsid socat VSOCK-LISTEN:"${gport}",fork,reuseaddr \
                 TCP:"${hhost}":"${hport}" >>"$log" 2>&1 &
  else
    setsid socat TCP-LISTEN:"${hport}",fork,reuseaddr,bind="${hhost}" \
                 VSOCK-CONNECT:"${cid}":"${gport}" >>"$log" 2>&1 &
  fi
  pid=$!
  echo "$pid" > "$pf"

  # socat dies at once on a bind clash; check before reporting it up.
  sleep 0.4
  if ! kill -0 "$pid" 2>/dev/null; then
    rm -f "$pf" "$(ports_rulefile "$name")"
    bad "${name}: host leg died on startup"
    [[ -s "$log" ]] && sed 's/^/       /' <(tail -3 "$log")
    if [[ "$dir" == out ]] && (( hport < 1024 )) && (( EUID != 0 )); then
      printf '       %s\n' \
        "Host port ${hport} is privileged (<1024) and binding it needs root," \
        "which nothing in tokamak requires. Use a port above 1024 instead:" \
        "    ./tokamak ports out ${gport} 127.0.0.1:1${hport}"
    fi
    return 1
  fi
  return 0
}

ports_host_stop() {
  local pf; pf=$(ports_pidfile "$1")
  [[ -f "$pf" ]] || return 1
  kill "$(cat "$pf")" 2>/dev/null || true
  rm -f "$pf" "$(ports_rulefile "$1")"
  return 0
}

ports_guest_script() {
  local verb="$1" r name dir gport
  cat <<'PRELUDE'
set -u
vsock_served() {
  ps -eo args= 2>/dev/null | grep -v grep | grep -q "VSOCK-LISTEN:$1,"
}
unit_up() {
  local u="$1" tcheck="$2" vcheck="$3"; shift 3
  if systemctl is-active --quiet "$u"; then echo "$u live"; return; fi
  if [ -n "$tcheck" ] && ss -ltnH "sport = :$tcheck" 2>/dev/null | grep -q .; then
    echo "$u held"; return
  fi
  if [ -n "$vcheck" ] && vsock_served "$vcheck"; then
    echo "$u held"; return
  fi
  sudo systemd-run --quiet --collect --unit="$u" "$@" >/dev/null 2>&1
  # systemd-run succeeds once the unit starts; check socat is still alive.
  sleep 0.3
  if systemctl is-active --quiet "$u"; then echo "$u up"; else echo "$u fail"; fi
}
unit_down() { sudo systemctl stop "$1" >/dev/null 2>&1; echo "$1 down"; }
unit_down_all() {
  for u in $(systemctl list-units --all --plain --no-legend 'tokamak-port-*' \
             2>/dev/null | awk '{print $1}'); do
    sudo systemctl stop "$u" >/dev/null 2>&1
    echo "${u%.service} down"
  done
}
unit_stat() {
  if systemctl is-active --quiet "$1"; then echo "$1 live"
  elif [ -n "$2" ] && ss -ltnH "sport = :$2" 2>/dev/null | grep -q .; then echo "$1 held"
  else echo "$1 down"; fi
}
serving() { ss -ltnH "sport = :$1" 2>/dev/null | grep -q . && echo "$1 yes" || echo "$1 no"; }

PROFILE=/etc/profile.d/tokamak-ports.sh
prof_new() { printf '' | sudo tee "$PROFILE" >/dev/null; sudo chmod 0644 "$PROFILE"; }
prof_add() { printf '%s\n' "$1" | sudo tee -a "$PROFILE" >/dev/null; }
PRELUDE

  local envl="" inl="" outl="" ev
  while IFS='|' read -r name dir gport _ _; do
    [[ -n "$name" ]] || continue
    ev="${name^^}"; ev="${ev//[^A-Z0-9]/_}"
    if [[ "$dir" == in ]]; then
      inl+="${name}=${gport} "
      envl+="prof_add 'export TOKAMAK_PORT_${ev}=127.0.0.1:${gport}'"$'\n'
    else
      outl+="${name}=${gport} "
    fi
    case "$verb" in
      up)
        if [[ "$dir" == in ]]; then
          printf 'unit_up tokamak-port-%s %s "" socat TCP-LISTEN:%s,fork,reuseaddr,bind=127.0.0.1 VSOCK-CONNECT:2:%s\n' \
                 "$name" "$gport" "$gport" "$gport"
        else
          printf 'unit_up tokamak-port-%s "" %s socat VSOCK-LISTEN:%s,fork,reuseaddr TCP:127.0.0.1:%s\n' \
                 "$name" "$gport" "$gport" "$gport"
          printf 'serving %s\n' "$gport"
        fi ;;
      down)   printf 'unit_down tokamak-port-%s\n' "$name" ;;
      status)
        if [[ "$dir" == in ]]; then
          printf 'unit_stat tokamak-port-%s %s\n' "$name" "$gport"
        else
          printf 'unit_stat tokamak-port-%s ""\n' "$name"
          printf 'serving %s\n' "$gport"
        fi ;;
    esac
  done

  case "$verb" in
    up)
      printf 'prof_new\n'
      printf "prof_add '# generated by tokamak ports - regenerated every run, do not edit'\n"
      printf "prof_add 'export TOKAMAK_PORTS_IN=\"%s\"'\n"  "${inl%% }"
      printf "prof_add 'export TOKAMAK_PORTS_OUT=\"%s\"'\n" "${outl%% }"
      printf '%s' "$envl"
      printf "echo 'profile written'\n" ;;
    down)
      printf 'sudo rm -f /etc/profile.d/tokamak-ports.sh\n' ;;
    down_all)
      printf 'unit_down_all\n'
      printf 'sudo rm -f /etc/profile.d/tokamak-ports.sh\n' ;;
  esac
}

ports_guest_apply() {
  local vm="$1" verb="$2"
  vm_running "$vm" || return 1
  ssh_bridge "$vm"
  ports_guest_script "$verb" | guest_ssh "$vm" 'bash -s' 2>/dev/null
}
