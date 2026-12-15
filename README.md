# macOS USB tethering workaround (Android RNDIS + TetherKit)

**Symptom:** Android USB tethering stopped working after a macOS update.
`tetherkit-cli` reports `No RNDIS device found`, and `ipconfig set feth0 DHCP`
fails with `interface doesn't exist`. The cable, the phone and the Homebrew
install are fine.

**Cause:** on macOS 26/27 Apple ships a DriverKit driver
(`com.apple.DriverKit.AppleUserECM.dext`) that matches the phone's CDC data
interface and fails to start, leaving the interface with no driver and no
network interface behind it.

**Workaround:** claim the USB interface from user space with
[TetherKit](https://github.com/XiaoMiku01/TetherKit) and wire up `feth0` by hand.
This repository contains a script that does it in the right order and cleans up
afterwards.

Contents: `README.md` (this file), `TETHERING-FIX.md`, `service-tethering.sh`,
`fix-usb-tethering.sh`, `napraw-tethering.sh`, `net-auto.sh` and `LICENSE`.

---

## Root cause

Every time the phone is attached, the following happens (kernel log, `DK` =
DriverKit):

```
kernelmanagerd: Picked matching dext for bundle identifier com.apple.DriverKit.AppleUserECM:
                Dext com.apple.DriverKit.AppleUserECM v1 at
                /System/Library/DriverExtensions/com.apple.DriverKit.AppleUserECM.dext
launchd:        Successfully spawned com.apple.DriverKit.AppleUserECM[<pid>]
kernel:         (Sandbox) /System/Library/DriverExtensions/... ==> com.apple.dext
kernel:         Found class: AppleUserECMData
kernel:         Found class: AppleUserECM
DK:             AppleUserECMData-<id> server launched, validating
DK:             IOUserServer(com.apple.DriverKit.AppleUserECM.data-<id>)-<id>
                ::terminate(AppleUserECMData-<id>) server exit before start() instantiated 1
DK:             AppleUserECMData-<id>::start(RNDIS Ethernet Data-<id>) fail
launchd:        service inactive: com.apple.DriverKit.AppleUserECM.data-<id>
launchd:        removing service: com.apple.DriverKit.AppleUserECM.data-<id>
```

So:

1. the kernel matches the personality `AppleUserECMData` against the phone's
   `RNDIS Ethernet Data` interface (CDC data, interface class `0x0A`),
2. `kernelmanagerd` picks Apple's dext and `launchd` starts its user-space server
   inside the `com.apple.dext` sandbox,
3. the server **exits before `start()` is instantiated**, so `::start(...)` fails
   and `launchd` removes the service,
4. the interface is released, **no network interface is created**, and nothing is
   reported to the user.

The end state is visible in `ioreg` — the phone's interfaces exist, but neither
has a driver attached:

```
+-o RNDIS Communications Control@0   <class IOUSBHostInterface>   (bInterfaceClass 224)
+-o RNDIS Ethernet Data@1            <class IOUSBHostInterface>   (bInterfaceClass 10)
```

Note: the dext that fails is Apple's **ECM** driver (`AppleUserECM`). Whether it
would handle a given RNDIS device correctly if it started is not established by
the logs.

## Why the "No RNDIS device found" message is misleading

It is a scan of the currently attached USB devices. If macOS is still busy
enumerating/dropping the phone (which is exactly what the failing driver causes),
the scan legitimately finds nothing:

```console
$ ioreg -r -c IOUSBHostDevice -l | grep -c "USB Product Name"
0
```

As soon as the device stays up, the same tool sees it without any problem:

```console
$ tetherkit-cli --list
RNDIS devices found:
  Bus 001 Device 001: 22b8:2e24  control interface 0 / data interface 1  signature e0/01/03
```

`signature e0/01/03` = vendor-specific class / RNDIS subclass / RNDIS-over-802.3
protocol — a correctly configured RNDIS device. Note that an empty `adb devices`
proves nothing here; USB debugging is usually off in this mode.

## Why TetherKit still works

TetherKit uses no kernel extension. It claims the USB interfaces from user space
with libusb and moves frames through a `feth` (fake ethernet) interface plus BPF.
Because Apple's driver fails and releases the interfaces, libusb can claim them.
Root is required only for `feth0` creation and `/dev/bpf*`.

## Quick start

```bash
brew install XiaoMiku01/tap/tetherkit-cli

git clone https://github.com/maddad525/macos-usb-tethering.git
cd macos-usb-tethering

sudo bash ./service-tethering.sh
```

With USB tethering enabled on the phone you should end up with:

```
==> looking for an RNDIS device...
   Bus 001 Device 001: 22b8:2e24  control interface 0 / data interface 1  signature e0/01/03
 OK  RNDIS device visible
==> starting tetherkit-cli...
 OK  feth0 created
==> requesting a lease...
 OK  address 10.34.81.151, gateway 10.34.81.156
==> making feth0 the default route...
 OK  default route -> 10.34.81.156 (feth0)
==> testing connectivity...
 OK  ping 1.1.1.1 ok
 OK  DNS server: 10.34.81.156
 OK  DNS resolution ok
```

Ctrl-C stops the driver and restores the previous default route.

The whole fix in two commands, if you prefer to do it by hand:

```bash
sudo ipconfig set feth0 DHCP            # the phone runs its own DHCP server
sudo route -n change default <gateway>  # gateway from: ipconfig getoption feth0 router
```

## What the script does

1. records the current default route so it can be restored,
2. verifies an RNDIS device is present (`--list`, looking for `signature`),
3. reuses an already working `feth0`, otherwise starts `tetherkit-cli`,
4. requests DHCP **once**, then only polls (up to `DHCP_TIMEOUT`, default 30 s),
5. switches the default route to the phone's gateway and verifies it took effect,
6. checks ICMP, DNS and public IP, then stays in the foreground,
7. on Ctrl-C / SIGTERM: stops the driver and restores the previous default route.

Environment overrides:

| variable | default | meaning |
|---|---|---|
| `IFACE` | `feth0` | interface name created by TetherKit |
| `DHCP_TIMEOUT` | `30` | seconds to wait for a lease |
| `TETHERKIT_CLI` | from `PATH` | explicit path to the binary |

```bash
sudo IFACE=feth0 DHCP_TIMEOUT=45 bash ./service-tethering.sh
```

## Auto-reconnect mode (net-auto.sh)

`net-auto.sh` is a watchdog for the same workaround. It waits until the phone
is in USB tethering mode — matched in `ioreg` by product name and USB
`idProduct` (defaults `moto g06` and `11812`, the Moto g06 power) — starts
`tetherkit-cli`, requests DHCP on `feth0`, and sets the default route to that
gateway. Every 3 seconds it restarts TetherKit if the process has exited,
puts the default route back on `feth0` if it moved, and after 60 seconds
without internet restarts tethering. That recovers from the phone dropping
off USB (`LIBUSB_ERROR_NO_DEVICE`) or losing mobile data. On 2026-12-15,
replugging the cable reconnected on its own in about 30 seconds.

```bash
sudo bash ./net-auto.sh
```

A shell alias that runs the same command works too; if the script is not
already root it re-execs itself with `sudo`. It logs to `/tmp/net-auto.log`.
Turn Wi-Fi off so traffic goes over the cable.

`DEVICE_NAME` and `ID_PRODUCT` override the phone match:

```bash
sudo DEVICE_NAME="moto g06" ID_PRODUCT=11812 bash ./net-auto.sh
```

## Troubleshooting

| symptom | likely cause | action |
|---|---|---|
| `No RNDIS device found` | phone not enumerated / tethering off / charge-only cable | `ioreg -r -c IOUSBHostDevice -l \| grep "USB Product Name"`, then re-plug; enable *USB tethering*; unlock the phone |
| `feth0 did not appear within 20 s` | TetherKit exited; interface stuck | see the log path printed by the script; replug the phone |
| `interface busy` in the log | Apple's dext still holds the interface | unplug, wait ~3 s, plug back in |
| `no lease after 30 s` | tethering toggle off, or no mobile data | enable *USB tethering*; `ipconfig getsummary feth0` |
| lease OK, `ping` fails | no mobile data on the phone | check the phone's connectivity |
| works, but dies after a while | `ipconfig set` creates a **temporary** service that is dropped on any network configuration change | re-run the script |

## How to diagnose it yourself

```bash
sw_vers                                          # macOS build
kmutil showloaded | grep -iE 'ecm|ncm|cdc|rndis' # loaded drivers
ls /System/Library/DriverExtensions              # installed dexts

ioreg -r -c IOUSBHostDevice -l | grep -E 'USB Product Name|idVendor|idProduct'
ioreg -r -c IOUSBHostInterface -l | grep -E 'bInterface|IOClass'
ioreg -r -n "RNDIS Ethernet Data" -l             # anything bound to it?

log show --start "<time>" --predicate 'process == "kernel" AND eventMessage CONTAINS "DK"'
log show --start "<time>" --predicate 'eventMessage CONTAINS "AppleUserECM"'

tetherkit-cli --list                             # no root needed
ipconfig getsummary feth0                        # lease + raw DHCP packet
ipconfig getoption feth0 router
ipconfig getoption feth0 domain_name_server
```

The decisive line is `server exit before start() instantiated` followed by
`::start(...) fail` — that is the OS failing to bring up its own driver, not a
problem with the phone.

## Known / inferred / unknown

| status | claim |
|---|---|
| **known** | macOS 27.2.1 ships `com.apple.DriverKit.AppleUserECM.dext`; it is selected for this device; its server terminates before `start()` is instantiated; `::start(...)` fails; both phone interfaces end up with no driver child; TetherKit sees the device as `signature e0/01/03`; the workaround yields a working lease, default route, ICMP and DNS |
| **inferred** | the failed dext is why tethering stopped: strong circumstantial evidence (it matches the exact interface and fails on every attach), not a controlled experiment |
| **unknown** | why the dext exits — no error code and no crash report in the log, only "exit before start() instantiated"; whether Apple's dext would work on this build if it did start |

## Tested on

| macOS | hardware | result |
|---|---|---|
| 27.2.1 (build 26B131) | Apple Silicon, `moto g06 power` (`22b8:2e24`) | works with the workaround; native path broken |

Reports from other macOS versions and phones are welcome — open an issue with the
`ioreg` / `log show` output above.

## Caveats

* `ipconfig set` creates a **temporary** network service: it is gone after a
  reboot, a cable unplug, or any network configuration change (e.g. toggling
  Wi-Fi). Re-run the script after such an event.
* `feth0` exists only while `tetherkit-cli` runs; killing the process drops the
  link.
* While the phone is the default route, Wi-Fi stays connected but unused.
* This is a workaround, not a fix. The real fix has to come from Apple — the
  failing component is a system dext, and the practical thing to do is report it
  via Feedback Assistant with the log excerpt above.

## Notes for contributors

Two details in the script exist because the obvious versions fail:

* **DHCP is requested once, then polled.** Calling `ipconfig set ... DHCP`
  repeatedly restarts the negotiation and can prevent it from ever completing —
  the lease may land seconds after you gave up.
* **`EXIT` is trapped, not just `INT`/`TERM`.** Otherwise any early `exit 1`
  leaves `tetherkit-cli` running unsupervised, holding `feth0` in the background.

## License

MIT — see [`LICENSE`](LICENSE). TetherKit itself is MIT as well.
