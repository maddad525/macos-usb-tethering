# USB tethering on macOS 27.2.1 — what broke and how it was fixed

_Report written 2026-11-15 from logs and commands run on the affected machine.
Addresses, hostnames and lease times are from that day._

## TL;DR

* After the **macOS 27.2.1 update (installed 2026-11-15, 02:27)** the phone's CDC
  data interface was matched by Apple's DriverKit driver
  `com.apple.DriverKit.AppleUserECM`. Its user-space server **exited before
  `start()` was instantiated**, so `::start(...)` failed, `launchd` removed the
  service, and the USB interface was left with no driver at all. Result: no
  network interface, no tethering.
* TetherKit 0.1.5 (a user-space RNDIS driver over libusb) is the workaround. It
  can claim the interface precisely *because* Apple's driver failed and released
  it. Root is required for `feth0` and `/dev/bpf*`.
* The `No RNDIS device found` error was misleading: those runs happened while the
  phone was not enumerated on USB at all, so there was nothing for libusb to
  report.
* Working state: `feth0` = `10.34.81.151`, gateway/DNS `10.34.81.156`, default
  route switched to `feth0`, ICMP and DNS verified.

## Confidence: verified, inferred, unknown

I want to keep these separate, because the earlier version of this report stated
some inferences as facts.

| status | claim |
|---|---|
| **verified** | macOS 27.2.1 build 26B131; `/System/Library/DriverExtensions/com.apple.DriverKit.AppleUserECM.dext` exists; `kernelmanagerd` picked it for this device; the server terminated before `start()` was instantiated; `::start(RNDIS Ethernet Data-…)` failed; both phone interfaces present in `ioreg` with **no** driver child; `tetherkit-cli --list` reports `22b8:2e24 … signature e0/01/03`; DHCP lease `10.34.81.151` from `10.34.81.156`; default route on `feth0`; `ping 1.1.1.1` 2/2; DNS resolves |
| **inferred** | the phone was repeatedly re-enumerating (absence of any `IOUSBHostDevice` at 12:27, Apple's dext failures at 12:28, device present again at 12:34); Apple's failed dext is the reason tethering stopped — strong circumstantial evidence, not a controlled experiment |
| **unknown** | **why** the dext exits: the log contains no error code and no crash report, only `server exit before start() instantiated`; whether Apple's driver would work at all on this build if it did start |
| **user report, not verifiable from logs** | that tethering worked before 27.2.1 |

So: "crashed" is shorthand. The observable fact is *exit before instantiation*,
which is consistent with a crash but is not proof of one.

## Environment (verified)

| item | value |
|---|---|
| Mac | Apple Silicon (`arm64`), macOS **27.2.1** (build 26B131) |
| phone | **moto g06 power**, USB `22b8:2e24` |
| phone interfaces | control `224/1/3` (class `0xE0`, subclass `1`, protocol `3` — RNDIS over 802.3), data `0x0A` (CDC data) |
| driver | `tetherkit-cli` 0.1.5 (tap `XiaoMiku01/tap`), libusb 1.0.30 |
| network before the fix | `en0` Wi-Fi, default gateway `10.86.139.173` |

## Timeline

| when | what |
|---|---|
| 2026-10-28 12:54 | macOS 27.2 installed |
| 2026-11-13 10:16 | `tetherkit-cli 0.1.5` built and installed from the tap |
| 2026-11-13/14 | manual use (`sudo tetherkit-cli`) and a `net` alias added to `.zshrc` — per shell history; no log proves a successful link on those days |
| **2026-11-15 02:27** | **macOS 27.2.1 installed** |
| 2026-11-15 11:44 | first recorded failure: `No RNDIS device found` |
| 2026-11-15 12:15 | same failure, plus `ipconfig_set feth0 DHCP failed: interface doesn't exist` |
| 2026-11-15 12:27 | `ioreg -c IOUSBHostDevice` → no USB devices; `adb devices` → empty |
| 2026-11-15 12:28 | kernel log shows Apple's DriverKit failure (see below) |
| 2026-11-15 12:34 | phone enumerated; `tetherkit-cli --list` finds it |
| 2026-11-15 12:43 | `feth0` created, lease `10.34.81.151`, default route switched, ping OK |

## The misleading error messages

```
ERROR runtime.cc:414  No RNDIS device found. Check that:
  1. the device is connected with a USB data cable (not a charge-only one);
  2. "USB tethering" is enabled on the device;
  3. the phone is unlocked and trusts this Mac
```

The hints are reasonable in general but pointed in the wrong direction here:

* at 12:27 the Mac had **no** USB devices at all (`ioreg` empty, `adb` empty) —
  so libusb had nothing to report, and the message was literally true while still
  being useless;
* once the device stayed connected, the very same tool found it instantly:

```
RNDIS devices found:
  Bus 001 Device 001: 22b8:2e24  control interface 0 / data interface 1  signature e0/01/03
```

`signature e0/01/03` = vendor-specific class / RNDIS subclass / RNDIS-over-802.3
protocol, i.e. a correctly configured RNDIS device. Note that `adb devices` being
empty is *expected* here and proves nothing: USB debugging is not enabled.

## Root cause (kernel log evidence)

```
kernelmanagerd: Picked matching dext for bundle identifier com.apple.DriverKit.AppleUserECM:
                Dext com.apple.DriverKit.AppleUserECM v1 at
                /System/Library/DriverExtensions/com.apple.DriverKit.AppleUserECM.dext
launchd:        Successfully spawned com.apple.DriverKit.AppleUserECM[1346]
kernel:         (Sandbox) /System/Library/DriverExtensions/... ==> com.apple.dext
kernel:         Found class: AppleUserECMData
kernel:         Found class: AppleUserECM
kernel:         Found class: OSAction_AppleUserECM_*   (Tx/RxPacketsAvailable, Tx/RxComplete, InterruptRead*)
DK:             AppleUserECMData-0x100000f39 server launched, validating
DK:             IOUserServer(com.apple.DriverKit.AppleUserECM.data-0x100000f39)-0x100000f3d
                ::terminate(AppleUserECMData-0x100000f39) server exit before start() instantiated 1
DK:             AppleUserECMData-0x100000f39::start(RNDIS Ethernet Data-0x100000f38) fail
launchd:        service inactive: com.apple.DriverKit.AppleUserECM.data-0x100000f39
launchd:        removing service: com.apple.DriverKit.AppleUserECM.data-0x100000f39
```

The sequence on each attach:

1. the kernel matches the personality `AppleUserECMData` against the phone's
   `RNDIS Ethernet Data` interface (interface #1, class `0x0A`),
2. `kernelmanagerd` picks Apple's dext; `launchd` starts its user-space server in
   the `com.apple.dext` sandbox,
3. the server **exits before `start()` is instantiated** → `::start(...)` fails →
   `launchd` removes the service,
4. the interface is released, no network interface is created, and nothing is
   reported to the user.

End state in `ioreg` — both phone interfaces exist, neither has a driver child:

```
+-o RNDIS Communications Control@0   <class IOUSBHostInterface>   (bInterfaceClass 224)
+-o RNDIS Ethernet Data@1            <class IOUSBHostInterface>   (bInterfaceClass 10)
```

Note the name of the dext: `AppleUserECM` is Apple's user-space **ECM** driver.
It is what matched and what failed; whether that dext would handle this RNDIS
device correctly if it started is **not** established by these logs.

## Why TetherKit is the way around it

TetherKit uses no kernel extension: it claims the USB interfaces from user space
with libusb and moves frames through a `feth` (fake ethernet) interface plus BPF.
Since Apple's driver fails and releases the interfaces, libusb can claim them.
Root is needed only for `feth0` creation and `/dev/bpf*`.

## The fix

```bash
sudo bash ./service-tethering.sh
```

The script depends on nothing from the machine it was written on: the binary is
resolved through `PATH` (override with `TETHERKIT_CLI`), temp files come from
`mktemp` in `$TMPDIR`, the previous default route is read from `route`, and its
own name is taken from `$0`. It can be run from any directory; if the executable
bit is missing, prefixing with `bash` is enough (or `chmod +x` it once).

What it does, in order:

1. records the current default route so it can be restored,
2. verifies an RNDIS device is present (`--list`, looking for `signature`),
3. reuses an already working `feth0`, otherwise starts `tetherkit-cli`,
4. requests DHCP **once**, then only polls (up to `DHCP_TIMEOUT`, default 30 s),
5. switches the default route to the phone's gateway and verifies it took effect,
6. checks ICMP, DNS and public IP, then stays in the foreground,
7. on Ctrl-C: stops the driver and restores the previous default route.

Overrides:

```bash
sudo IFACE=feth0 DHCP_TIMEOUT=45 bash ./service-tethering.sh
sudo TETHERKIT_CLI=/path/to/tetherkit-cli bash ./service-tethering.sh
```

The two privileged steps the whole fix boils down to:

```bash
sudo ipconfig set feth0 DHCP            # phone runs its own DHCP server
sudo route -n change default <gateway>  # e.g. 10.34.81.156
```

Note: `ipconfig set` creates a **temporary** service, so this does not survive a
network configuration change.

## Verification

```
feth0            10.34.81.151   (DHCP ACK from 10.34.81.156, lease 0xe0f)
default route    10.34.81.156 via feth0  ("change net default: gateway 10.34.81.156")
ping 1.1.1.1     2/2 packets, 0.0% loss, 43.7 / 182.5 ms (cellular latency)
DNS              10.34.81.156  -> cloudflare.com resolves (A + AAAA)
```

## Bugs in my first script version

The first version reported `no IP address on feth0` although DHCP was about to
succeed. Both causes are fixed in `service-tethering.sh`:

1. **DHCP restarted in a loop.** It called `ipconfig set ... DHCP` on every
   iteration, which cancels the in-flight negotiation. The lease landed at
   12:43:12, seconds after the script had already given up. Now the request is
   sent once and the script only polls.
2. **No cleanup on `exit`.** Only `INT`/`TERM` were trapped, so an early `exit 1`
   left `tetherkit-cli` running unsupervised — which accidentally kept `feth0`
   alive and allowed the lease to complete. `EXIT` is trapped now.

## Caveats

* `ipconfig set` creates a **temporary** network service: gone after reboot,
  cable unplug or any network configuration change (e.g. Wi-Fi toggle). Re-run
  the script after such an event.
* `feth0` exists only while `tetherkit-cli` runs; killing the process drops the
  link.
* While the phone is the default route, Wi-Fi stays connected but unused. Ctrl-C
  (or `sudo route -n change default <wifi-gw>`) reverts it.
* *Speculation:* if a later macOS build fixes `AppleUserECM`, tethering may work
  natively and TetherKit becomes unnecessary — but the dext could then hold the
  interface, in which case TetherKit would report it as busy.
* First check after any future regression: `tetherkit-cli --list`. Seeing
  `signature e0/01/03` means the hardware side is fine and the problem is in the
  host stack.

## Appendix: commands used

```bash
sw_vers                                              # macOS build
kmutil showloaded | grep -iE 'ecm|ncm|cdc|rndis'     # loaded drivers
ls /System/Library/DriverExtensions                  # dexts present
ioreg -r -c IOUSBHostDevice -l | grep -E 'USB Product Name|idVendor|idProduct'
ioreg -r -c IOUSBHostInterface -l | grep -E 'bInterface|IOClass'
ioreg -r -n "RNDIS Ethernet Data" -l                 # is anything bound to it?
system_profiler SPInstallHistoryDataType             # when the update landed
/usr/bin/log show --last 3h --predicate \
  'eventMessage CONTAINS[c] "rndis" OR eventMessage CONTAINS[c] "feth"'
/usr/bin/log show --start "<time>" --predicate 'process == "kernel" AND eventMessage CONTAINS "DK"'
/usr/bin/log show --start "<time>" --predicate 'eventMessage CONTAINS "AppleUserECM"'
tetherkit-cli --list                                 # no root needed
ipconfig getsummary feth0                            # lease details, DHCP packet
ipconfig getoption feth0 router
ipconfig getoption feth0 domain_name_server
```

(The shell tool used for the investigation blocks `sudo`, `chmod`, `rm` and some
read-only system tools such as `ifconfig`, hence a few checks were done with
`ioreg`/`ipconfig` instead.)
