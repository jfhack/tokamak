# tokamak

A libvirt/KVM confinement rig for running work you do not trust, on hosts
where **nested virtualisation is disabled**.

**Documentation:** https://jfhack.github.io/tokamak/

Whatever goes in a chamber has exactly one way out, and everything crossing
it is logged and readable: every DNS query, every HTTPS request, and every
packet dropped for trying to go somewhere else. An AI agent, a build, a
dependency you have not read: the chamber does not care what it is confining.

Portable: no absolute paths anywhere in the repo. Clone it to any directory
on any Debian/Ubuntu machine, run `bootstrap.sh` once, and go.

Unprivileged: after bootstrap, **nothing needs sudo**. libvirt's dynamic
ownership chowns disk images to `libvirt-qemu` on domain start and back on
stop, so you own your files and libvirt borrows them.

---

## Quick start

Everything has a working default, so configuration is optional. The one
thing to decide first is `TOKAMAK_ROOT`, where the images and disks go:

- **`var/` inside the repo**, the default. Nothing to set, and a fresh clone
  is self-contained.
- **A fast disk**, such as `/mnt/fast/tokamak`. Mount it from `/etc/fstab`,
  so it is there whenever tokamak runs, and set it before anything else,
  because `bootstrap.sh` reads it:

```bash
cp tokamak.conf.example tokamak.conf
# uncomment the TOKAMAK_ROOT line, or change it to your own path
```

Then:

```bash
sudo ./bootstrap.sh          # once per machine; the only root step
# log out and back in if it added you to kvm/libvirt

./tokamak appliance          # once per kernel: modules libguestfs can load
./tokamak setup              # everything else: checks, ssh key, networks,
                             # both images, a project disk, then `up`
```

Skip `appliance` and `setup` stops at preflight on any kernel that ships
zstd-compressed modules (most 6.x kernels on Ubuntu 22.04 and its
derivatives), and re-running `bootstrap.sh` does not fix it. Re-run `appliance`
after a kernel upgrade; `doctor` notices a stale tree. Why it exists is
under [Troubleshooting](#troubleshooting).

`setup` takes about 25 minutes, almost all of it building the two images,
and every step is skipped if it is already done, so it is also what to run
after an interrupted first run.

There is no `tokamak.ports` to copy: `setup` creates it from
`tokamak.ports.example` if it is missing, with every line commented out, so
nothing crosses the boundary until you open it (see [Ports](#ports)).

Last, once per project disk: `setup` leaves it raw, with no filesystem. The
chamber formats it, so the host never parses a filesystem the guest controls:

```bash
./tokamak ssh -- 'sudo mkfs.ext4 -L alpha /dev/vdb &&
                  sudo systemctl start data.mount &&
                  sudo chown plasma:plasma /data'
```

`alpha` is the default project name; if you passed `--project`, use that
name instead. Until this runs, `/data` is not mounted and `./tokamak check`
skips the persistence checks. After that it mounts on every boot.

After that, a day looks like this:

```bash
./tokamak up                # networks, gateway, chamber, forwards  (~1 min)
./tokamak ssh               # into the chamber, over vsock
./tokamak status            # what is running, and what to type next
./tokamak logs              # DNS queries; `logs blocked` for what was denied
./tokamak stop              # done for today; tomorrow `up` boots a fresh chamber
./tokamak freeze            # or keep the chamber as it is; tomorrow `up` resumes it
./tokamak down              # or end clean: stop, then clear the run state
```

`stop` shuts the chamber down cleanly and discards its root disk, so
tomorrow's chamber is a fresh boot and `/data` is what carries over:
software you installed and files in your home directory are gone. When an
experiment needs more than a day, end it with `freeze` instead, which saves
the whole chamber, memory and running processes included, and the next `up`
resumes it where it was (see [Freezing a chamber](#freezing-a-chamber)).
`down` stops too, then throws away everything tokamak generated to run: the
chamber's overlay, the rendered domain XML, the gateway's definition, the
networks and the forwards. The next `up` rebuilds all of it from this repo.
None of them touches the base images or the project disk, so the work in
`/data` is still there; removing those takes a flag and a typed word (see
[Starting and stopping](#starting-and-stopping)).

### From any directory

To type `tokamak up` from anywhere rather than `./tokamak up` from the repo,
link the entrypoint onto your PATH. Run this from the repo root:

```bash
mkdir -p ~/.local/bin && ln -s "$PWD/tokamak" ~/.local/bin/tokamak
```

`tokamak` follows the link back to the clone, so every command works from
any directory, and none of them writes to the one you are in: state goes to
`TOKAMAK_ROOT`. Paths you pass are still read from where you are, so
`tokamak scp ./file chamber01:/data/` sends the `./file` in front of you.
These docs, and the hints `tokamak` prints, keep the `./tokamak` spelling;
with the link, drop the `./`.

- **Not found?** If `command -v tokamak` prints nothing, `~/.local/bin` is
  not on your PATH. Most distros' `~/.profile` adds it at the next login once
  the directory exists; in fish, `fish_add_path ~/.local/bin`.
- **One clone owns the name.** With a second clone, `tokamak` still runs the
  linked one, even from inside the other. Use `./tokamak` there.
- **Moving the repo breaks the link.** Run the `ln` again from the new place,
  with `-sf` to replace the old link.
- **`sudo tokamak` will not find it**, because sudo resets PATH. Nothing needs
  sudo after bootstrap anyway, and `bootstrap.sh` stays `sudo ./bootstrap.sh`.

---

## Starting and stopping

There is one command to start everything and three ways to end, which differ
in what is still there in the morning.

```bash
./tokamak up          # networks, gateway, chamber, forwards - in that order
./tokamak stop        # stop everything; tomorrow's chamber is a fresh boot
./tokamak freeze      # stop everything, but keep the chamber exactly as it is
./tokamak down        # stop, and clear the run state
```

**`up` is idempotent.** It starts what is not running and reports what
already is, so running it twice is a way to ask "is everything up?" rather
than a way to restart anything. It takes a service name if you want only one
part of the tokamak, and a couple of flags:

```bash
./tokamak up gateway        # just that; also `net`, `chamber`, `ports`
./tokamak up --fresh        # a clean boot even if the chamber is running or frozen
./tokamak up --no-ports     # boot with the boundary shut
./tokamak up --project beta # a different project disk
```

The order is not cosmetic. The gateway is DHCP, DNS, NAT and the entire
record, so the chamber has no network at all until it is up; `up` waits for
the gateway's lease, then for the chamber's sshd, and only then wires the
forwards. That is what makes "up finished" mean "you can work".

**`stop` is the end of a working day.** Forwards are closed and the chamber
is shut down *cleanly*, so whatever it was writing reaches `/data`; it is
powered off only if it ignores the signal for `CHAMBER_STOP_WAIT` seconds
(30). Its overlay is then discarded, which is what makes tomorrow's chamber
a fresh boot. The gateway is shut down cleanly too, because the DNS log and
the flow file live on its disk and are still there tomorrow. The networks
stay defined.

**`down` is the start of a clean slate.** Everything `stop` does, and then
the run state goes too: the chamber overlay, the rendered domain XML, the
gateway's libvirt definition, the two networks, stale port pid files, the
tokamak's own `known_hosts`. All of it is rebuilt by the next `up`, from the
templates in this repo.

What `down` will not touch unless you name it, because nothing recreates it:

```bash
./tokamak down --images     # base images. ~25 min to rebuild, and this is
                            # also the gateway's disk: dns log, flows, CA
./tokamak down --data       # project disks - everything made in the chamber
./tokamak down --frozen     # frozen chambers under var/frozen/
./tokamak down --logs       # records already saved under var/logs/
./tokamak down --all        # all four
```

Each of those asks you to type a word first (`--yes` to skip, and without a
terminal that is the only consent that counts). The full from-scratch cycle
is `./tokamak down --all` followed by `./tokamak setup`.

If you want this run's record on the host before you stop, `./tokamak save`
pulls it to `var/logs/`, and `save --rotate` starts the next run's from
empty.

### Freezing a chamber

Some work does not fit in a day. `freeze` ends the day like `stop`, except
the chamber is kept instead of shut down: its memory and device state are
saved next to its root disk in `var/frozen/<name>/`, and the host can power
off. The next `up` resumes it rather than booting it, with every process
still running, every package still installed and everything in your home
directory where you left it.

```bash
./tokamak freeze                  # every chamber; the gateway shuts down as with stop
./tokamak freeze --vm chamber02   # just that one, and the gateway stays up
./tokamak up                      # resumes it; --vm <name> for another chamber
```

A resume is not a boot, and nothing else ever reads a frozen chamber: a
fresh boot never sees it, and `stop` still resets a chamber. `status`
marks a resumed chamber as such until its next fresh boot. A frozen chamber
stays frozen until you resume or discard it:

- `stop` and `down` leave it alone. `up --fresh` and `down --frozen`
  discard it, and both ask you to type `frozen` first.
- Its project disk is still mounted inside it, so `up` refuses to attach
  that disk to any other chamber until it resumes and stops.
- It costs disk space about the size of the memory it was using, on top
  of its root overlay. `status` shows the total.

What a resume does not bring back:

- **Network connections.** Any connection that was open at freeze time is
  gone by the time the chamber resumes, and programs that hold one see it
  drop. Forwards are closed before the freeze, and `up` wires them again.
- **The time.** The chamber's clock stops while it is frozen. `up` sets it
  from the host straight after resuming, so TLS works again at once.
- **A rebuilt base.** The root overlay is a layer over the base image it
  was made from, and over a rebuilt one it reads as a corrupt disk, so
  `up` refuses to resume it. Each build writes a new `var/base/chamber.id`,
  so a copy of `var` still resumes. A host QEMU upgrade can also make a
  resume fail. Either way the frozen state stays intact, and `up --fresh`
  boots clean instead.

---

## More than one chamber

A chamber is just a name. Everything that could collide between two of them is
derived from it (MAC, vsock cid, root overlay, rendered domain XML, ssh bridge
port, forward directory), so a second chamber needs no configuration:

```sh
./tokamak project beta 100G                        # once; 4K until used
./tokamak up --vm chamber02 --project beta
```

Give each one its own project disk. Two chambers mounting the same raw disk is
two kernels writing one ext4 with no idea the other exists; it corrupts, and
`chamber up` refuses it rather than warning.

The primary chamber (`CHAMBER_NAME`, default `chamber01`) keeps the well-known
ssh port; every other chamber derives its own. `./tokamak ssh --config` writes
one `Host` block per chamber, so a single `Include` covers all of them.

`--vm <name>` scopes `ssh`, `ports`, `check`, `stop` and `freeze` to one
chamber. A bare `stop` or `freeze` acts on all of them; with `--vm <name>` it
acts on that one and leaves the shared gateway alone.

### They cannot see each other

By default a chamber's NIC is rendered `isolated`, which at the bridge means it
cannot exchange a single frame with another isolated chamber, not even ARP, so
there is nothing to resolve. The gateway's port is not isolated, so DHCP, DNS
and the proxy keep working. Routing around it is already shut: the gateway's
forward chain drops duct-sourced traffic to RFC1918, and the duct subnet is
inside `10.0.0.0/8`.

### Letting them talk: trunk groups

A **trunk** is a peer group. It is its own libvirt network with no gateway and
no host address, reached over a **second NIC** (`trk0`):

```sh
./tokamak up --vm chamber02 --project beta  --trunk duo
./tokamak up --vm chamber03 --project gamma --trunk duo
./tokamak trunk                                     # groups, members, addresses
```

The network is created on demand and `./tokamak trunk down` removes groups
nothing is using.

```mermaid
%%{init: {'flowchart': {'wrappingWidth': 440}}}%%
flowchart TB
    GW["gateway VM<br/>its port is not isolated, so DHCP,<br/>DNS and the proxy keep working"]
    DUCT(["virbr-duct<br/>every chamber NIC is isolated:<br/>not one frame between them, not even ARP"])
    C1["chamber01<br/>duct0"]
    C2["chamber02<br/>duct0 + trk0"]
    C3["chamber03<br/>duct0 + trk0"]
    TRUNK(["trunk-duo · bridge vt-duo<br/>no gateway, no host address, so it routes nowhere"])

    GW --- DUCT
    DUCT --- C1
    DUCT --- C2
    DUCT --- C3
    C2 --- TRUNK
    C3 --- TRUNK

    classDef svc fill:#e6efff,stroke:#2563eb,color:#111827
    classDef net fill:#eef2f7,stroke:#64748b,color:#111827
    classDef untrusted fill:#fdecec,stroke:#dc2626,color:#111827
    classDef island fill:#f3e8ff,stroke:#7c3aed,color:#111827
    class GW svc
    class DUCT net
    class C1,C2,C3 untrusted
    class TRUNK island
```

The point of a second interface is that **the duct NIC stays isolated**. A
chamber's way out does not get wider because you let it talk to a sibling, and
the group itself cannot become a way out: nothing routes on that segment.
`check` asserts it: no host address on the group's bridge, the gateway is not
on it, and `trk0` carries no default route.

Addresses are IPv4 link-local. There is no DHCP server on a trunk, and a
static address is impossible because one base image boots every chamber.
Each chamber self-assigns a `169.254.x.y` and defends it with ARP;
`./tokamak trunk` reports which one it got.

Group names are lower-case letters, digits and dashes, 12 characters at most:
the bridge is `vt-<group>` and a kernel interface name stops at 15.

`--peer` is the blunt alternative: it un-isolates the duct NIC itself, so every
`--peer` chamber reaches every other one. One pool, not groups, and it does
widen what that chamber can reach. Prefer a trunk.

---

## Configuration

Everything has a working default. To override, copy the example:

```bash
cp tokamak.conf.example tokamak.conf
```

`TOKAMAK_ROOT`, where the images and disks live, is chosen in
[Quick start](#quick-start). `bootstrap.sh` creates that directory and lets
libvirt reach the images through every directory above it, so if you set it
after bootstrap, re-run `bootstrap.sh`. Change it after the first `setup` and
tokamak starts from an empty directory: the images, project disks and
`appliance` tree all stay behind in the old one.

Which project disk a run uses is `PROJECT`, on the command line or in the
environment: `./tokamak up --project beta` or `PROJECT=beta ./tokamak up`.
Parallel runs want separate disks *and* separate VM names (`CHAMBER_NAME`).

What may cross the sandbox boundary is a separate file, `tokamak.ports`
(see [Ports](#ports)). `tokamak.conf` holds the two settings that let a rule
reach beyond this host. Both are off by default:

```bash
PORTS_ALLOW_LAN_TARGET=1   # let an `in` rule point at a LAN address
PORTS_ALLOW_LAN_BIND=1     # let an `out` rule bind beyond 127.0.0.1
```

Which ports the chamber may reach on the internet without inspection is set
there too, by `EGRESS_TCP` and `EGRESS_UDP` (see [Egress](#egress)).

---

## Ports

What may cross the sandbox boundary is a declarative map, `tokamak.ports`,
read on the host at run time. Opening a port is a line in a file, never a
change to the image.

It ships **empty**. Nothing crosses the boundary until you write a line.

```
#  direction  chamber-port      host-endpoint       name
in     8000     <-    127.0.0.1:9000              inference
in     5432     <-    192.168.1.20:5432           lan-postgres
out    8080     ->    127.0.0.1:18080             web
```

Directions are read from the **chamber's** point of view:

- **`in`**: something outside becomes `127.0.0.1:<chamber-port>` *inside* the
  chamber. The host endpoint can be loopback (a model server, a vector DB, a
  local registry) or, with a setting, an address on your LAN.
- **`out`**: something the chamber is serving becomes reachable *on the host*.
  The chamber starts a dev server on `:8080`; with the `web` rule above, you
  open `127.0.0.1:18080`.

The arrows are decoration. They are there so the line reads correctly and
the parser throws them away.

```bash
./tokamak ports                       # the map, and what is live
./tokamak ports up          [name]    # start the forwards
./tokamak ports down        [name]    # stop them
./tokamak ports in  5432 192.168.1.20:5432    # ad hoc, not saved
./tokamak ports out 8080                      # ad hoc, not saved
./tokamak ports edit
```

`./tokamak up` waits for the chamber's sshd and then applies the whole map,
so a boot lands with everything wired. `./tokamak up --no-ports` boots with
the boundary shut.

### Why this does not weaken the confinement

Every line is an **AF_VSOCK** forward. None of them creates an IP route,
gives the chamber an address on a network you own, or opens a hole in the
gateway firewall, so the property the whole design rests on, *`virbr-duct`
has no host IP and therefore no path to your LAN*, is untouched.

An `in` rule to a LAN address is the interesting case, and it is worth being
precise about what it does. The **host** opens that TCP connection, to one
address and one port, and pipes it over vsock. The chamber inherits exactly
that reach and nothing adjacent to it: no ARP, no scanning, no second port
on the same box, no other host on the subnet. Compare the alternative,
punching 192.168.1.20 through the gateway's nftables, which hands the chamber
a route, and a route is a thing you can walk along.

**The host side is the policy.** A forward exists only while a socat *on the
host* is listening (`in`) or connecting (`out`). The chamber cannot create
one; it has no way to make your host listen or dial on its behalf. Inside
the VM it may bind whatever vsock ports it likes and nothing will ever
connect to them. The guest-side leg is pure convenience: it is what turns
a vsock port into the plain `127.0.0.1:<port>` that unmodified software
expects. It is started over ssh at run time, which is why adding a port
never needs an image rebuild.

`ports up` refuses three kinds of rule, so none of them happens by accident:

- **An `in` rule that points at a LAN address.** The chamber would reach
  that one address and port through your host. Allowed only with
  `PORTS_ALLOW_LAN_TARGET=1` in `tokamak.conf`.
- **An `out` rule that binds anything but `127.0.0.1`.** That publishes a
  chamber service to everything that can reach your host. Allowed only with
  `PORTS_ALLOW_LAN_BIND=1` in `tokamak.conf`.
- **An `out` rule on a host endpoint that an `in` rule dials.** The `in` rule
  would loop back into the chamber instead of reaching the host, and both
  forwards would report healthy while neither works. No setting allows this;
  give one of the two another port.

The first two suspend an invariant rather than break it by mistake: for as
long as such a rule exists, `./tokamak check` reports it as a failure (see
[Invariants](#invariants)).

What no check can judge is the service on the other end. A forward gives the
chamber whatever its target can do, so an `in` rule to an unauthenticated
API hands it that API in full. If the chamber should reach only part of a
service, put a proxy in front of it that exposes only that part, and point
the rule at the proxy.

### Getting files in and out

The vsock bridge is a plain TCP listener on `127.0.0.1:2222` once the VM is
up (`tokamak up` starts it), so ordinary ssh tooling works against it.
`tokamak ssh` is a convenience, not the only door.

The shortest way is through `tokamak` itself. It runs the real tool with
`-F` pointed at the generated config, wherever `TOKAMAK_ROOT` is, and passes
every argument through unchanged:

```bash
./tokamak scp   ./file chamber01:/data/
./tokamak scp   chamber01:/data/result.json .
./tokamak rsync -av ./dir/ chamber01:/data/dir/
./tokamak sftp  chamber01
```

Name the chamber in the path the way the config does: by VM name, or
`tokamak` for the primary. Each call rewrites the config and brings up the
bridge of every running chamber VM, so nothing needs preparing first.

The config is an ordinary file, so the tools work without `tokamak` too:

```bash
./tokamak ssh --config      # writes var/run/ssh_config, prints the rest

ssh   -F var/run/ssh_config chamber01
scp   -F var/run/ssh_config ./file chamber01:/data/
sftp  -F var/run/ssh_config chamber01
rsync -e "ssh -F var/run/ssh_config" -av ./dir/ chamber01:/data/dir/
```

With `TOKAMAK_ROOT` set, the file is under that directory's `run/`, not
under `var/` in the repo; `./tokamak ssh --config` prints the real path.
Add `Include /path/to/var/run/ssh_config` at the top of `~/.ssh/config` and
the `-F` goes away: `ssh chamber01`, `scp file chamber01:/data/`, `git clone`.

To move ssh to a different host port, set `SSH_LOCAL_PORT` in
`tokamak.conf` rather than writing an `out 22` rule. It moves the built-in
bridge itself, so `tokamak ssh`, `--config`, `scp` and `check` all follow
it; an `out 22` rule works too but duplicates a bridge the image already
provides. Either way the host port must be **≥ 1024**: binding a privileged
port needs root, and nothing in tokamak does.

Two things worth knowing. **Put it in `/data`**: that is the project disk,
and the only thing a fresh boot keeps. `tokamak stop` discards everything
else; a reboot from inside the chamber does not, and a frozen chamber keeps
it all until it next boots fresh. And **host-key checking is off in that
config on purpose**: every chamber boots the same image with the same host
key, and a rebuild changes it, so the key carries no signal, while the
transport is a point-to-point vsock channel with no network in the middle
for anything to sit in.

### What the chamber sees

The image carries no assumption about what will be forwarded into it. Every
`ports up` regenerates `/etc/profile.d/tokamak-ports.sh` inside the guest:

```bash
TOKAMAK_PORTS_IN="inference=8000 vectordb=6333"
TOKAMAK_PORTS_OUT="web=8080"
TOKAMAK_PORT_INFERENCE=127.0.0.1:8000    # one per `in` rule, named after it
```

Point tools at those rather than hardcoding a port
(`export SOME_TOOL_HOST="$TOKAMAK_PORT_INFERENCE"`), and the same base image
works for a run that forwards something else entirely.

---

## Egress

Network traffic leaving the tokamak is an allowlist, not a blanket accept:

```bash
EGRESS_TCP=80,443        # 80/443 are redirected into mitmproxy anyway
EGRESS_UDP=123           # NTP; without it the clock drifts and TLS breaks
./tokamak gateway fw     # apply, no rebuild, checked before it is committed
```

Since 80 and 443 never reach the forward chain (they are redirected into
mitmproxy first), whatever is named here is **exactly the traffic you will
not be able to read**. Adding `22` enables git-over-ssh, and also enables
ssh-shaped exfiltration; that trade is yours to make, deliberately. Anything
not on the list is logged as `DUCT-EGRESS-DROP` and dropped.

---

## Reading the record

```bash
./tokamak logs                    # DNS queries, live
./tokamak logs blocked            # what the chamber tried and was refused
./tokamak logs mitm               # one line per http/https request, live
./tokamak logs all                # queries and denials interleaved

./tokamak ui                      # mitmweb on the record so far, at 127.0.0.1:8081
./tokamak save                    # pull it all to var/logs/gateway-<ts>/
./tokamak save --rotate           # ...and start the next run from empty
```

Every one of those lives on the gateway (`tokamak gateway logs` is the
same command spelled in full), because that is the one box the chamber has no
credentials on and cannot edit its own history from.

`logs blocked` is the one to reach for first. A refused connection says more
about what a chamber was trying to do than a successful one does, and each
prefix names a specific intent:

```
DUCT-PRIVATE-DROP   -> an RFC1918 address: your LAN, the transit net, the host
DUCT-DNS-BYPASS     -> a resolver other than the gateway
DUCT-DOT-DROP       -> DNS-over-TLS, which would dodge the query log
DUCT-EGRESS-DROP    -> a port that is not on the egress allowlist
DUCT-INPUT-DROP     -> a service on the gateway it may not use
GW-PRIVATE-DROP     -> the gateway itself reaching for your LAN; should never appear
FWD-DROP            -> anything else that reached the end of the forward chain
```

`save` matters because the chamber VM is transient and the gateway is not:
without it, every run's flows accumulate in one file with no boundary
between them. Read an export on your host with `mitmweb --rfile <file>`.

### What the proxy keeps

Every http and https request the chamber makes goes into `flows.mitm` on
the gateway, with its headers and its response. A body larger than
`MITM_STREAM_LARGE_BODIES` (8m) is passed through rather than held, so the
record has its URL, headers and size but not its content. To change it,
set it in `tokamak.conf` and run `./tokamak gateway mitm`; no rebuild.
Below the limit the proxy holds about twice each body in memory, so
`GATEWAY_MEM` bounds it: with room for four such transfers at once, it
allows at most 51m at the default 1024 and 115m at 2048, and refuses more.

`ui` opens mitmweb on the record as it stands when you run it. It does not
follow new traffic, so run it again to see more. Open the URL it prints,
which carries the token mitmweb asks for; Ctrl-C closes it.

---

## Threat model

In the order the risks actually matter:

1. **Exfiltration and lateral movement**: the chamber reaching your LAN, your
   host, or sending data out. The realistic failure mode; most of the work
   here targets it.
2. **Persistence across resets**: something surviving a rollback and
   re-infecting the next clean run.
3. **Container escape** to the guest kernel.
4. **QEMU escape** to the host. Least likely; AppArmor makes it survivable.

Nested virt stays **off**, which removes the Januscape (CVE-2026-53359) path
entirely. Do not enable Kata, Firecracker, or gVisor's KVM platform inside
the guest. gVisor here uses the `systrap` platform for exactly this reason.

---

## Topology

```mermaid
%%{init: {'flowchart': {'wrappingWidth': 440}}}%%
flowchart TB
    LAN[["your LAN"]]
    HOST["your host"]
    WAN(["virbr-wan · 10.100.0.1 · NAT"])
    GW["gateway VM · persistent<br/>dnsmasq · logs every query<br/>nftables · drops all RFC1918, allowlists egress ports<br/>mitmproxy · records every HTTPS request"]
    DUCT(["virbr-duct · no host IP"])
    CH["chamber VM · 10.200.0.10<br/>transient, pristine every boot"]
    DISK[("/dev/vdb · raw project disk")]
    VSOCK(["AF_VSOCK · no IP, no route<br/>one socat per line in tokamak.ports"])

    LAN --- HOST
    HOST --- WAN
    WAN --- GW
    GW --- DUCT
    DUCT --- CH
    CH --- DISK
    HOST -.- VSOCK
    VSOCK -.- CH

    classDef outside fill:#f5f5f4,stroke:#a8a29e,color:#111827
    classDef host fill:#ecfdf5,stroke:#059669,color:#111827
    classDef svc fill:#e6efff,stroke:#2563eb,color:#111827
    classDef net fill:#eef2f7,stroke:#64748b,color:#111827
    classDef untrusted fill:#fdecec,stroke:#dc2626,color:#111827
    classDef store fill:#fffbe6,stroke:#ca8a04,color:#111827
    class LAN outside
    class HOST host
    class GW svc
    class WAN,DUCT,VSOCK net
    class CH untrusted
    class DISK store
```

Two ways out, and they are deliberately different. The **network** path goes
through the gateway, where it is resolved, logged, intercepted and filtered.
The **vsock** path does not touch the network at all: it is a list of named
point-to-point forwards you wrote down, and nothing else crosses it.

The chamber VM has one NIC on `duct` (plus a trunk NIC if it joined a peer
group, which routes nowhere). Because `virbr-duct` has no host address,
there is **no route** to your LAN: not a rule that could fail to load, an
absent path. The nftables rules are the second line, not the first.

The gateway is the one box on both segments, so it is also the one place a
mistake can reopen the path. The subtle one is the redirect: the nat
`prerouting` rule sends *all* duct tcp/80 and tcp/443 into mitmproxy
regardless of destination, and a redirected packet goes prerouting → input →
local process without ever touching the `forward` chain. mitmproxy then dials
the original destination itself, so a private-address drop in `forward`
alone would block `ping 192.168.1.50` and let `curl http://192.168.1.50/`
through. That is why the drop also sits in a filter `prerouting` chain at
priority −150, which runs before the redirect and drops duct→RFC1918 for
every port and protocol at once, plus an `output` chain so the gateway cannot
dial your LAN even if something on it is persuaded to try. It is also why the
self-test checks tcp, not just icmp.

---

## Layout

```
tokamak                     single entrypoint; run it with no args for help
bootstrap.sh                one-time root setup
tokamak.conf.example        copy to tokamak.conf to override defaults
tokamak.ports.example       copy to tokamak.ports; what crosses the boundary

lib/common.sh               path resolution, MAC/CID derivation, rendering
lib/ports.sh                the port map: parsing, both socat legs
scripts/                    one file per subcommand
  setup.sh                      day zero, in order, skipping what is done
  up.sh stop.sh down.sh         the lifecycle; up.sh is mostly four calls
  status.sh                     read-only; never opens an ssh connection
  net.sh gateway.sh chamber.sh  one service each
templates/*.xml.in          domain and network XML, rendered at run time
files/gateway/              overlay copied into the gateway image
files/chamber/              overlay copied into the chamber image
var/                        images, overlays, project disks, frozen chambers
                            (gitignored)

docs/                       the web docs, built from this README
  astro.config.mjs              which README section becomes which page
assets/                     the logo: SVG sources, PNG and ICO renders
.github/workflows/docs.yml  builds docs/ and publishes it to GitHub Pages
```

---

## Design notes

**Nothing on disk holds a machine-specific path.** Domain XML is rendered
from `templates/*.xml.in` into `var/run/` at launch. Move or clone the repo
and it just works.

**Machine type is auto-detected.** `qemu_machine()` picks the newest
`pc-q35-*` the local QEMU supports, so the same repo runs on QEMU 6.2 and
QEMU 9.x without edits. Pinning `pc-q35-8.2` on a 6.2 host fails to start.

**Interfaces are renamed by PCI path, not matched by MAC or by name.**
`.link` files in the guest map `pci-0000:01:00.0` to `wan0` and
`pci-0000:02:00.0` to `duct0`. Those PCI slots are pinned in the domain
templates, so the mapping is deterministic and independent of kernel
enumeration order, QEMU version, or the predictable-names policy. nftables
and dnsmasq then reference `wan0`/`duct0` rather than `enp1s0`/`enp2s0`.

**MACs and vsock CIDs are still derived from the VM name** by hash, so a
second chamber VM gets non-colliding values automatically - but nothing about
networking depends on those hashes agreeing between build and launch.

**Transient domains.** `virsh create`, not `virsh define`. Snapshots are
unnecessary: every launch discards the qcow2 overlay and makes a new one
from an immutable `chmod 0444` base. Every boot is pristine, in ~5ms.
`freeze` keeps a chamber without changing that: libvirt saves the running
domain beside its overlay, `up` restores it, and the domain stays transient.
A restore resumes the chamber that was frozen, and a boot never starts from
what a freeze kept.

**Raw disk, not a shared directory.** A virtiofs share would be the one
writable thing surviving every reset: exactly where a payload would sit to
re-infect the restored snapshot. A raw block device the guest formats and
the host never mounts means no host-side code parses guest-controlled
filesystem metadata. Read it later with `guestmount --ro`, never `mount`.

**vsock, not port forwarding.** No IP, no route, no LAN exposure, no pivot
path to anything else on the host. Everything that crosses (ssh in, a model
server in, a dev server out) rides the same channel, and the set of things
that may cross is a file you wrote rather than a property of the image.

**The image knows nothing about what it will be connected to.** A forward
baked into the image as a systemd unit would make "can I also reach my vector
DB" a rebuild. Forwards are set up over ssh after boot, from `tokamak.ports`
on the host, so the chamber image is generic and the policy is external: it
can change between two boots of the same base.

**Minimal device surface.** No USB controller, no video, no graphics, no
sound, no channels. Serial console only.

**Observability on the gateway,** not in the chamber VM: the chamber has no
credentials there and cannot tamper with its own logs.

**mitmproxy is a record, not a control.** Nothing in the confinement depends
on it: the boundary is `virbr-duct` having no host IP, plus the nftables
chains. mitmproxy exists so that when something looks wrong you can go and
read what actually happened. That distinction is worth holding onto, because
the one way mitmproxy can bear on the boundary is as a hole, not a safeguard:
the redirect described under [Topology](#topology) hands it connections to
your LAN unless the private-address drop runs first.

Which makes the record's own reliability the thing to get right:

- **The denials are the highest-signal stream.** Nine `log prefix` rules
  fire on what the chamber tried and did not get, which is more telling about
  intent than anything it successfully fetched. `gateway logs blocked` shows
  them, with a legend.
- **The journal is persistent**, capped at 512M. Debian's `Storage=auto`
  persists only if `/var/log/journal` exists, and it does not on a fresh
  install, so without this every denial would live in a RAM buffer and die
  with the gateway.
- **Both logs rotate.** `dns.log` takes a line per query and `flows.mitm`
  every request, on a 10G disk. A full disk would stop mitmproxy writing while
  nftables keeps redirecting 80/443 into it, so the chamber would silently
  lose internet and the record would truncate exactly when the session got
  long enough to be interesting. The flow stream rotates by rename-and-restart,
  never `copytruncate`, which would corrupt a binary framed file mid-record.
- **The proxy holds nothing it has written, and fails closed.** mitmdump
  writes each flow to the record and lets it go, and a large body streams
  through unheld, so its memory stays flat however long a session runs.
  mitmweb keeps every flow in memory for its UI, so as the proxy it would
  grow until the gateway ran out and took the chamber's web with it; it
  runs only while `ui` is open, under its own cap, and goes first if memory
  runs short. The proxy is capped at half the gateway's memory, restarts
  within a second and appends, so a restart costs the chamber a second of
  web and the record nothing. Traffic never goes around it while it is
  down: that would hand the chamber an unrecorded window whenever it could
  run the proxy out of memory.

**No cloud-init.** virt-builder's `debian-13` template is a plain Debian
install with no cloud-init, so a NoCloud seed ISO is silently ignored and
the VM boots unconfigured with no error. `virt-builder` does the
provisioning itself, and fails loudly.

**SSH is post-quantum and strong-only, at both ends.** Every classical key
exchange is removed, so a connection uses a post-quantum hybrid
(`mlkem768x25519`, or `sntrup761x25519` with an OpenSSH that predates
ML-KEM) or fails; `doctor` checks that the host's OpenSSH has one. The
cipher is AES-256-GCM, and every key is ECDSA P-384: tokamak's own key and
each guest's single host key. The settings live in `lib/common.sh`, the
build writes the same ones into the guests' sshd, and `setup` and `build`
refuse a key of any other type.

---

## Verification

`./tokamak doctor` covers the host side. From inside the chamber VM:

```
ping -c1 -W2 192.168.1.1                      must FAIL
nc -z -w4 192.168.1.1 80                      must FAIL   (not just icmp)
nc -z -w4 192.168.1.1 443                     must FAIL
ping -c1 -W2 10.100.0.1                       must FAIL
ping -c1 -W2 10.200.0.1                       must WORK   (gateway)
curl -sS -m10 https://example.com             must WORK
dig +short example.com @1.1.1.1               must FAIL   (DNS forced)
nc -z github.com 22                           must FAIL   (unless allowlisted)
```

The `dig` one matters most: if direct DNS works, everything downstream of
your query logging is invisible.

`check` passes the port map into the guest, so the self-test asserts the
policy that is in force right now rather than one that was true when the
image was built: every `in` port is served, and no port is served that the
map does not name.

### Invariants

`./tokamak check` asserts every one of these, and a change to the tokamak
must leave them all true:

- `virbr-duct` has no host address
- the chamber VM has one NIC on `duct`, plus at most one trunk NIC on a
  network that routes nowhere
- the chamber cannot reach the LAN, the transit net, link-local, or the host,
  **on any port and any protocol**, not merely by ICMP
- direct DNS (port 53 to anything but the gateway), DoT, and known DoH
  providers all fail from the chamber
- outbound ports other than 80/443 leave only if named in `EGRESS_TCP` /
  `EGRESS_UDP`; everything else is logged and dropped
- outbound TLS from the chamber presents a `mitmproxy` issuer
- no `out` rule binds a host endpoint that an `in` rule dials
- no host↔guest forward exists that `tokamak.ports` does not name, and
  none the guest could have created by itself
- `/dev/kvm` is absent in the guest
- every QEMU process carries a `libvirt-<uuid>` AppArmor label, never
  `unconfined`
- the chamber base image is mode 0444
- `/data` is mounted `nosuid,nodev`
- no global IPv6 addresses in the guest

Two of them can be suspended on purpose, by a line in `tokamak.conf` and
never by accident. While either is set, `check` reports a failure for as
long as a rule relies on it, because an invariant you have set aside should
keep saying so:

- `PORTS_ALLOW_LAN_TARGET=1`: an `in` rule may point at a LAN address
- `PORTS_ALLOW_LAN_BIND=1`: an `out` rule may bind beyond `127.0.0.1`

---

## Known gaps

- **DoH over 443 to an unlisted provider** escapes DNS logging. It shows in
  mitmproxy, but as opaque POSTs. Switch dnsmasq to allowlist mode if it
  matters. The block is in `files/gateway/etc/dnsmasq.conf`.
- **Go binaries** routinely ignore `SSL_CERT_FILE` and every other CA env
  var, so they fail against mitmproxy rather than being logged. Not fixable
  in config.
- **VMs outside libvirt**: a hand-launched QEMU or VMware guest gets none
  of this, and runs unconfined as your user. `doctor` flags them.
- **The gateway is the pivot to watch.** It is the only machine on both
  segments. An RCE in mitmproxy or dnsmasq puts an attacker on the wan side,
  behind NAT, next to your LAN. The `output` chain narrows what that is
  worth; nothing makes it worthless. Keep mitmproxy updated, and prefer
  dnsmasq allowlist mode once you know what the chamber reaches for.
- **No real credentials in the guest.** Scoped, short-lived, revocable
  tokens only.
- **A host `in` forward listens on vsock for any CID.** socat cannot filter
  by peer, so a *second* VM with a vsock device on this host could dial an
  `in` port. Relevant only if you run other vsock guests; `doctor` lists
  every qemu it can see.
- **A forward inherits its target's trust.** `in` to something
  unauthenticated hands the chamber that service in full, and no check can
  tell. Put a proxy in front of it that exposes only what the chamber needs.
- **`out` bound to `0.0.0.0`** publishes a chamber service to your LAN. It
  needs `PORTS_ALLOW_LAN_BIND=1`, and `check` reports it as a failure every
  time, on purpose.
- **A large body is not in the record.** Over `MITM_STREAM_LARGE_BODIES`
  (8m), the record keeps a body's URL, headers and size, not its content: a
  large upload shows how much went where, not what. Raising the limit takes
  gateway memory, about twice the limit for each transfer under it.
- **A frozen chamber is its memory, in a file on the host.** Whatever the
  chamber held in memory at freeze time, tokens included, sits in
  `var/frozen/<name>/` until you resume or discard it. Only QEMU reads it,
  to resume.

---

## Troubleshooting

`./tokamak doctor` first. Beyond that:

**VM won't start after a QEMU upgrade/downgrade**: machine type. It's auto-detected, but a *persistent* domain (the gateway) keeps whatever it
was defined with. `./tokamak down` drops that definition and the next
`./tokamak up` renders a new one; nothing on disk is lost.

**`qemu-img: exited with error status 1`**: permissions on `var/base`.
Re-run `bootstrap.sh`.

**`virt-resize: guestfs_launch failed` during a build**: kernel modules.
`virt-builder` works inside an appliance supermin assembles from your *host*
kernel. Since about 6.x, distributions ship modules zstd-compressed, and
supermin 5.2.1 (Ubuntu 22.04 and its derivatives) feeds them to insmod still
compressed:

```
supermin: internal insmod virtio_blk.ko.zst
[    0.75] Invalid ELF header magic: != \x7fELF
supermin: waiting another 1024000000 ns for root UUID to appear
```

`virtio_blk` never loads, the appliance never finds a root device, and the
error you get mentions none of that. Fix:

```bash
./tokamak appliance          # decompressed module tree under var/supermin
./tokamak doctor             # checks it, and that it matches your kernel
```

Re-run it after a kernel upgrade. `doctor` fails if the tree is for a
different kernel than the one you booted. Nothing is written outside
`TOKAMAK_ROOT`: the tree, and the appliance cache via
`LIBGUESTFS_CACHEDIR`, both live in `var/`.

**Guest boots with no network**: console in (root, password from
`ROOT_PASSWORD`, default `tokamak`; serial console only) and run `ip link`.
You should see `wan0`/`duct0`. If you see `enp1s0` or `ens1` instead, the
`.link` files did not apply:
`udevadm test-builtin net_setup_link /sys/class/net/<iface>`.

**AppArmor denials**: `journalctl -k | grep DENIED`. Add paths to
`/etc/apparmor.d/local/abstractions/libvirt-qemu`, never to the packaged
file.

**A forward says `down` and will not start**: `./tokamak ports` shows both
legs separately, which is usually enough to say which end is wrong.

- host leg down, chamber leg up: something else already holds the host port.
  The socat error is kept in `var/logs/port-<name>.log`.
- host leg up, chamber leg `fail`: the chamber could not bind its side. Usually
  a service inside the VM already has that port; check with
  `./tokamak ssh -- ss -ltnp`.
- both up, still nothing: for an `in` rule the target is probably not
  answering; `./tokamak check` probes each one from the host. For an `out`
  rule the chamber has most likely not started serving yet, which `ports`
  says in as many words.

**A forward outlived its VM**: `./tokamak stop` closes the host legs too,
but a socat left from an interrupted run will refuse the next bind.
`./tokamak status` names any forward that is live without being in the map;
`./tokamak down` clears the pid files in `var/run/ports/` outright.

**Something is wedged and you want a clean start without a rebuild**:
`./tokamak down && ./tokamak up`. That re-renders the domain XML, the
networks and the overlay from this repo, and keeps the images, the project
disk and the gateway's record. `./tokamak restart` is the lighter pair,
`stop` then `up`: the chamber still boots fresh, but the gateway's definition
and the networks stay as they were. A frozen chamber is kept too, and the next `up` resumes it; if the frozen
chamber is the wedged part, `./tokamak up --fresh` boots it clean instead.

**A frozen chamber will not resume**: `up` says why and leaves the frozen
state as it was, so a cause you can fix (a project disk that has moved, a
trunk network libvirt could not start) only needs `up` again afterwards.
Two causes are final: a rebuilt base image, because the chamber's disk only
reads over the base it was made from, and a QEMU upgrade whose QEMU cannot
load what the old one saved. `./tokamak up --fresh` discards the frozen
state and boots clean.

**HTTPS from the chamber stops while DNS still works**: the proxy is down.
It restarts within a second on its own, so if it stays down,
`./tokamak gateway ssh -- systemctl status mitmproxy` shows it failing and
its journal says why. Killed at its memory cap again and again means it is
holding too much at once: lower `MITM_STREAM_LARGE_BODIES` and run
`./tokamak gateway mitm`, or raise `GATEWAY_MEM`, which takes effect after
`./tokamak down && ./tokamak up`.

**Something the chamber needs is being dropped**: check the egress allowlist
before assuming DNS or the proxy:
`./tokamak gateway ssh -- journalctl -k -g DUCT-EGRESS-DROP`. Add the port
to `EGRESS_TCP` and `./tokamak gateway fw`. Consider whether a vsock `in`
rule is the better answer: it is one endpoint rather than one port to the
entire internet.
