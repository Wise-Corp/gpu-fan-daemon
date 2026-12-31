# gpu-fan-daemon

Quiet the fans on an HPE server whose iLO 5 can't see the temperature of a
non-HPE GPU, without giving up the safety net.

When you PCI-passthrough an AMD Radeon AI Pro (or any non-HPE-qualified) GPU
to a Proxmox guest, iLO 5's fail-safe cooling policy can't read that card's
temperature, so it pins **all fans at 60% duty** — the safe default, but loud.
This project lets the fans drop to **30%** while the GPU is actually cool, and
rams them back to **60%** as it heats up, by driving iLO 5's Redfish
`Oem.Hpe.FanPercentAdjust` property.

```
duty% = 60 - 0.6 * value          value 0 -> 60% (iLO default), value 50 -> 30%
```

The one safety guarantee, everywhere: **if anything is unknown, the fans go to
60%.** There is no quieter state that isn't backed by a fresh temperature
reading.

## Architecture — two daemons

The daemon is split into two systemd services on the Proxmox host. The split
is the point: the complicated part can crash or hang without ever leaving the
fans in an unsafe state, because the safety-critical part is deliberately tiny
and holds the watchdog.

```
                     Proxmox host                        guest VM(s)
 ┌──────────────────────────────────┐              ┌──────────────────────────┐
 │  gpu-fan-decider  (policy)       │  virtio-vsock│  producer (qemu-ga exec)  │
 │  · discovers passthrough guests  │◄────────────►│  · reads every GPU's      │
 │  · computes conservative value   │  (CID=VMID)  │    junction/edge/memory   │
 │    writes /run/gpu-fan/desired   │              │    from hwmon sysfs       │
 │  · on value change, logs fan     │              │                           │
 │    speeds + air temps (read-only │              │                           │
 │    GET of iLO Thermal)           │              │                           │
 └───────────────┬──────────────────┘              └──────────────────────────┘
                 ▼
 ┌────────────────────────────────────────────────────────────┐
 │  gpu-fan-setter  (actuator / WATCHDOG)                     │
 │  · the ONLY process that PATCHes iLO                        │
 │  · re-applies "desired", reverts to 0 if it goes stale      │
 │      PATCH /redfish/v1/Chassis/1/Thermal {FanPercentAdjust} │
 └────────────────────────────────────────────────────────────┘
                 ▼
            iLO 5 (Redfish)
```

(The decider's iLO access is **read-only** and used only for the change-time
log; the setter stays the only process that ever writes to iLO.)

### `gpu-fan-setter` — the actuator and watchdog

This is *the* component responsible for setting the fan speed. It never reads
a temperature and never talks to a VM. It only:

1. reads the latest `desired` value (a single integer in
   `/run/gpu-fan/desired`, written atomically by the decider) and how old it
   is;
2. PATCHes that value into iLO;
3. if the value is older than `LEASE` seconds — i.e. the decider has *stopped
   telling it what to do* — reverts to **0 = 60%**.

So the watchdog is the setter's own fallback, not a separate timer: the fans
default to 60% and only move off 60% while a fresh instruction keeps arriving.
Kill the decider and the fans return to 60% within `LEASE` seconds.

### `gpu-fan-decider` — the policy daemon

The complex part. It has four jobs:

1. **Discover** every Proxmox guest that has a PCI-passthrough device, by
   reading the *active* section of each `/etc/pve/qemu-server/*.conf` (no
   `qm` subprocess per VM, no hardcoded VMIDs).
2. **Read** each such guest's GPU temperatures.
3. **Decide** one fan value with a conservative rule (below), and write it to
   `/run/gpu-fan/desired`.
4. **Log** — whenever the fan value *changes*, measure the fan speeds and the
   inlet/outlet air temperatures (a read-only iLO GET) and log them with the
   change line (below).

#### How the temperature travels (no guest install beyond qemu-guest-agent)

Reading a temperature over SSH/guest-exec every second would pay
process-spawn overhead every time. Instead the channel is **virtio-vsock**:

1. The decider opens an `AF_VSOCK` listener on the host.
2. For each passthrough guest it launches a tiny in-guest **producer** once,
   via `qm guest exec` (the qemu guest agent). The producer reads the AMD
   hwmon sensors from sysfs and streams one line per second to the host over
   vsock, reconnecting if the connection drops. It is a throwaway
   `python3 -c` one-liner — nothing is installed on the guest.
3. The host identifies each stream by the connection's **vsock CID**, using
   the convention `guest-cid == VMID`, so mapping a stream back to a VM is
   trivial and can't be spoofed by the guest.

#### Dual-GPU monitoring

A guest can have **more than one** passthrough GPU. The producer finds *every*
GPU hwmon directory that exposes a junction sensor (`temp2_input`) — not just
the first — and streams all of them, one sample per line with a per-card
index and a card count:

```
n=2 j0=45000 e0=41000 m0=55000 j1=68000 e1=62000 m1=72000
```

`j` is junction, `e` is edge, `m` is memory (all millidegrees C); the index is
the card number; `n` is how many cards the guest sees. The decider parses
every card's junction and takes the **hottest**. A single-card guest simply
streams `n=1 j0=… e0=… m0=…` — backward compatible.

#### Conservative policy ("if any doubt, 60%")

* If **any** passthrough guest is missing, not responding, or its stream dies
  mid-flight → value **0** (60%).
* If a guest reports a card count `n` but any of its cards `0..n-1` is missing
  from the sample → the whole guest is treated as silent → **60%**.
* Only when **every** passthrough guest is answering with a *fresh*
  temperature for **every** card does the fan value leave 0, driven by the
  **hottest** GPU across all guests.
* 60% is always the default state.

#### Thermal log on every value or temperature change

Each time the decider changes the fan value — **or** the hottest junction
moves by ≥ `T_LOG_STEP` (default 1 °C) while the fan value stays put — it
measures the current cooling state and logs it in one line, in the daemon's
normal log (journald):

```
gpu-fan-decider: fan value -> 50 (1 guest(s)) | gpus: 192254126:j=45.0/38.0 | fans%: 35/35/35/35/35/35 | inlet=16°C outlet=24°C
gpu-fan-decider: junction -> 46.3 (1 guest(s)) | gpus: 192254126:j=46.3/45.1 | fans%: 35/35/35/35/35/35 | inlet=16°C outlet=24°C
```

The first line is a fan-value change; the second is a pure temperature step.
Both carry the full snapshot, so the junction trace is visible in the logs
even between fan-value changes.

* `gpus:` — the measured GPU junction temperatures, per guest per card
  (`j=45.0/38.0` = card 0 / card 1, °C); `j=?` while a guest has no sample.
* `fans%:` — the fan readings in iLO's `Fans[]` order, compacted to `A/B/C…`
  when every fan reports Percent (the iLO 5 case). Non-Percent readings fall
  back to the verbose `fans: Fan 1=34% Fan 2=…` form so a failing fan stays
  identifiable.
* `inlet=…` — the first `Temperatures[]` entry whose `PhysicalContext` is
  `Intake`.
* `outlet=…` — the first Exhaust-context sensor. Platforms that expose none
  (some iLO 5s only report an inlet air sensor) log the sensor named by
  `OUTLET_SENSOR` from `/etc/gpu-fan/ilo.env` instead.
* The measurement is a **read-only GET** that runs in a **background thread**
  so a slow or dead iLO can never stall the decision loop (a stalled loop
  would age `desired` past the setter's lease and briefly force 60% for no
  reason).
* The `ILO_*` variables are optional for the decider: without them it logs
  the bare change line; if iLO is unreachable it logs
  `thermals: read failed: <reason>`. Fan control is unaffected either way.

#### Temperature → fan value

One integer step at a time (`0..50`, never quantised), linear between two
edges:

```
junction ≤ 45 °C  ->  value 50   (30% duty, quietest)
junction ≥ 75 °C  ->  value 0    (60% duty, loudest/safe)
45 < junction < 75 -> value = round(50 * (75 - T) / 30)
```

Both edges are env-tunable (`T_QUIET`, `T_MAX`).

## Credentials — none in the code or the package

The scripts contain **no credentials**. Both daemons read
`ILO_ADDR` / `ILO_USER` / `ILO_PASS` from the environment only (systemd
injects them from `/etc/gpu-fan/ilo.env`, which never leaves the host and is
`chmod 600`). The repo ships only `ilo.env.example` as a template. The setter
needs the credentials to PATCH; the decider only uses them for the read-only
thermal GET at value-change time and runs fine without them.

## Requirements

* An HPE server with iLO 5 (the `duty = 60 - 0.6 * value` bias is iLO 5;
  re-verify the mapping on other iLO generations by reading
  `/redfish/v1/Chassis/1/Thermal` while setting a test value).
* Proxmox VE (the decider reads `/etc/pve/qemu-server/` and uses `qm`).
* `python3` on the host and on each guest (stdlib only — `socket`, `urllib`,
  `subprocess`, `selectors`; no pip dependencies).
* Root on the host. Each guest needs only the stock `qemu-guest-agent` and a
  kernel (≥ 5.x) that auto-loads virtio-vsock.

## Install (`.deb`)

The repo builds a `.deb` that installs everything with `dpkg -i`. It puts the
scripts in `/usr/local/sbin`, the units in `/etc/systemd/system`, ships
`ilo.env.example`, and its `postinst`:

* creates `/etc/gpu-fan/ilo.env` (mode 0600, populated from `ILO_*` env, only
  if absent);
* loads `vhost_vsock` and makes it persistent
  (`/etc/modules-load.d/gpu-fan-vsock.conf`);
* runs `systemctl daemon-reload`.

```bash
# build (plain dpkg-deb, no debhelper needed)
./build-deb.sh          # -> gpu-fan-daemon_1.0.3_all.deb

# install on the Proxmox host (root); provide credentials via env
ILO_ADDR=ilo.example.com ILO_USER=admin ILO_PASS='…' dpkg -i gpu-fan-daemon_1.0.3_all.deb

# the package does NOT auto-start the services (the setter would crash-loop
# until ilo.env exists). After the credentials file is in place:
systemctl enable --now gpu-fan-setter
systemctl enable --now gpu-fan-decider
```

`install.sh` is an equivalent no-package installer (copies the same files and
runs the same setup steps); it is superseded by the `.deb`.

## Per-guest vsock device

Each passthrough guest needs a virtio-vsock device with `guest-cid == VMID`.
This is a QEMU `args` change and takes effect only after the guest restarts:

```bash
qm set <VMID> --args '-device vhost-vsock-pci,guest-cid=<VMID>'
qm reboot <VMID>
```

The guest kernel auto-loads the virtio-vsock transport when the device
appears; no guest-side config is needed.

## Verify

```bash
systemctl status gpu-fan-setter gpu-fan-decider
ss --vsock -l                 # host is listening on the vsock port
cat /run/gpu-fan/desired      # 0 = 60%, 50 = 30%
curl -sku "$ILO_USER:$ILO_PASS" "https://$ILO_ADDR/redfish/v1/Chassis/1/Thermal" \
  | jq '.Fans[] | {Name, Reading, ReadingUnits}'
journalctl -u gpu-fan-decider -n 20 | grep "fan value"   # change lines carry fans + air temps
```

Idle GPUs → `desired` is 50 and fans ~30%; under load the value drops toward 0
and the fans ramp back to 60% as the hottest junction approaches 75 °C.

Fail-safe checks:

* `systemctl stop gpu-fan-decider` → within `LEASE` seconds `desired` goes
  stale and the setter PATCHes 0 → fans back to 60%.
* `systemctl stop gpu-fan-setter` → iLO reverts to its own default 60% (the
  hardware fail-safe is independent of this project).

## Limitations

* The `60 - 0.6 * value` bias is iLO 5 specific.
* vsock is an unauthenticated local hypervisor channel — fine inside one host,
  but don't expose it beyond the host.
* The producer assumes the AMD hwmon exposes `temp1/2/3_input`
  (edge/junction/memory) under a `card*/device/hwmon/*` path; other vendors'
  naming may need a tweak to the `PRODUCER` string.
* If both daemons are stopped, fans simply sit at iLO's default 60% — the safe
  fallback, just loud.

## Configuration (env)

| Variable         | Default         | Meaning                                            |
|------------------|-----------------|----------------------------------------------------|
| `ILO_ADDR`       | (setter: required) | iLO hostname/IP (decider: optional, thermal log) |
| `ILO_USER`       | (setter: required) | iLO user with Redfish permission                 |
| `ILO_PASS`       | (setter: required) | its password                                     |
| `STATE_DIR`      | `/run/gpu-fan`  | where the decider writes `desired`                 |
| `VSOCK_PORT`     | `1234`          | vsock port shared by all guests                    |
| `T_QUIET`        | `45`            | junction (°C) at/below which fans go quietest      |
| `T_MAX`          | `75`            | junction (°C) at/above which fans go loudest       |
| `FRESH`          | `3`             | temp older than this (s) = "not responding"        |
| `LEASE`          | `5`             | stale `desired` older than this (s) = fall back    |
| `REASSERT`       | `30`            | re-PATCH interval (s), even if unchanged           |
| `THERMO_TIMEOUT` | `10`            | iLO thermal GET timeout (s), decider log only      |
| `OUTLET_SENSOR`  | (none)          | sensor NAME logged as `outlet=` when iLO exposes no Exhaust-context sensor |
| `T_LOG_STEP`     | `1.0`           | log a `junction ->` line per this many °C of movement |

## License

MIT — see [LICENSE](LICENSE).
