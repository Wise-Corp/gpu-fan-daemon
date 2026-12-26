# gpu-fan-daemon

Let HPE iLO 5 fans run quiet on a server with one or more *non-HPE* GPUs,
while keeping the hardware fail-safe (60% duty) as the default whenever
anything is uncertain.

Tested on an HPE ProLiant Gen10+ server with iLO 5.

HPE iLO 5's fail-safe cooling policy only reads the temperature of
HPE-qualified PCIe cards. For any other high-power card it can't see a
temperature, so it pins every fan at 60% — loud, but safe. This daemon reads
the GPU temperature itself and drives the one software lever that moves the
fans, `Oem.Hpe.FanPercentAdjust`, so they go quiet only when every GPU is
actually cool.

## How it works

Two small processes, split so the safety-critical part stays tiny:

- **`gpu-fan-decider`** — the policy. Discovers every Proxmox guest with a
  PCI-passthrough device, reads each GPU junction temperature over
  virtio-vsock (an in-guest "producer" launched once via the qemu guest
  agent — nothing is installed on the guest), and writes one conservative
  fan value.
- **`gpu-fan-setter`** — the actuator and watchdog. The *only* process that
  writes to iLO. It re-applies the decider's value, and if the decider stops
  telling it what to do, it reverts to 0 (60%).

The value is `Oem.Hpe.FanPercentAdjust`, an integer bias whose effect on
iLO 5 is `duty% = 60 - 0.6 * value`:

```
value 0  -> 60% duty (default, safe)
value 50 -> 30% duty (quietest)
```

The fans only leave 60% when *every* passthrough guest is answering with a
fresh temperature, and the hottest GPU decides the value. Any guest missing,
silent, or dead → 60%. **If any doubt, 60%.**

## Temperature → value

The junction temperature drives a linear ramp, one unit at a time (0..50):

```
≤ 45 °C       -> 50  (30% duty)
≥ 75 °C       -> 0   (60% duty)
in between    -> round(50 * (75 - T) / 30)
```

75 °C is deliberately below the point where a GPU gets hot, so the fans ramp
to full well before trouble. Both edges are configurable (`T_QUIET`, `T_MAX`).

## Requirements

- A Proxmox VE host (the daemons run there, as root).
- One or more guests with a GPU passed through (PCI passthrough).
- The stock `qemu-guest-agent` and `python3` inside each guest — nothing else.
- HPE iLO 5 (or an iLO whose `FanPercentAdjust` maps the same way — verify
  per model).
- The `vhost_vsock` kernel module on the host.

## Install

Host side:

```sh
modprobe vhost_vsock
echo vhost_vsock > /etc/modules-load.d/gpu-fan-vsock.conf
cd gpu-fan-daemon
ILO_ADDR=... ILO_USER=... ILO_PASS=... ./install.sh
```

`install.sh` copies the two scripts to `/usr/local/sbin`, installs the
systemd units, and writes `/etc/gpu-fan/ilo.env` (0600) from the environment
variables you pass — credentials never live in the scripts.

Per-guest vsock device (requires a guest restart):

```sh
qm set <VMID> --args '-device vhost-vsock-pci,guest-cid=<VMID>'
qm reboot <VMID>
```

The guest kernel auto-loads the virtio-vsock transport when the device
appears; the convention is `guest-cid == VMID`.

## Configuration

Everything is via environment variables (systemd injects them from
`/etc/gpu-fan/ilo.env`):

| var | default | meaning |
|---|---|---|
| `ILO_ADDR` / `ILO_USER` / `ILO_PASS` | — | iLO Redfish endpoint + credentials (setter) |
| `T_QUIET` | 45 | junction °C at/below which fans are quietest |
| `T_MAX` | 75 | junction °C at/above which fans are loudest |
| `VSOCK_PORT` | 1234 | host vsock port shared by all guests |
| `LEASE` | 5 | setter: seconds of silence before reverting to 60% |

## Safety model

- **60% is always the default.** The setter reverts to it the moment the
  decider stops commanding (watchdog), and iLO reverts to it on its own if
  the setter is stopped.
- A single silent guest forces 60% for the whole server, so multiple GPUs
  can't lull the controller into under-cooling one of them.

## Limitations

- The `duty = 60 - 0.6 * value` bias is iLO 5 specific — re-verify on other
  iLO generations.
- The producer assumes the AMD `hwmon` layout (`temp1/2/3_input` = edge /
  junction / memory under `card*/device/hwmon/*`); other vendors may need a
  tweak to the `PRODUCER` string in `gpu-fan-decider`.
- vsock is an unauthenticated local hypervisor channel — fine inside one
  host, don't expose it beyond the host.
