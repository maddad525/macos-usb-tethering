#!/bin/bash
# service-tethering.sh
#
# Bring up USB tethering on macOS through TetherKit (a user-space RNDIS driver)
# and route traffic over it.
#
# Background: macOS 27.2.1 ships a DriverKit driver
# (com.apple.DriverKit.AppleUserECM.dext) that tries to claim the phone's
# "RNDIS Ethernet Data" interface and fails to start. TetherKit bypasses it by
# claiming the interface through libusb, but the fake ethernet interface, the
# DHCP lease and the default route then have to be set up in the right order,
# with root.
#
# Usage:
#   sudo bash ./service-tethering.sh
#
# Ctrl-C disconnects and restores the previous default route.
#
# Environment (all optional):
#   IFACE=feth0            interface name used by TetherKit
#   TETHERKIT_CLI=<path>   explicit path to the binary
#   DHCP_TIMEOUT=30        seconds to wait for a lease

set -u

IFACE="${IFACE:-feth0}"
DHCP_TIMEOUT="${DHCP_TIMEOUT:-30}"
TMPBASE="${TMPDIR:-/tmp}"
LOG=""
LIST_OUT=""
ORIG_GW=""
ORIG_IF=""
TK_PID=""
WE_STARTED=0

msg() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()  { printf '\033[1;32m OK \033[0m %s\n' "$*"; }
bad() { printf '\033[1;31mFAIL\033[0m %s\n' "$*" >&2; }
die() { bad "$*"; exit 1; }

cleanup() {
    trap - EXIT INT TERM
    echo
    msg "disconnecting..."
    if [ "$WE_STARTED" = "1" ] && [ -n "$TK_PID" ] && kill -0 "$TK_PID" 2>/dev/null; then
        kill "$TK_PID" 2>/dev/null
        wait "$TK_PID" 2>/dev/null
        ok "tetherkit-cli stopped"
    fi
    if [ -n "$ORIG_GW" ] && [ -n "$ORIG_IF" ] && [ "$ORIG_IF" != "$IFACE" ]; then
        if route -n change default "$ORIG_GW" 2>/dev/null; then
            ok "default route restored: $ORIG_GW via $ORIG_IF"
        fi
    fi
    [ -n "$LIST_OUT" ] && rm -f "$LIST_OUT"
    exit "${1:-0}"
}
trap 'cleanup 0' EXIT
trap 'cleanup 130' INT
trap 'cleanup 143' TERM

[ "$(id -u)" -eq 0 ] || die "run as root:  sudo bash \"$0\""

TK="${TETHERKIT_CLI:-}"
if [ -z "$TK" ]; then
    TK=$(command -v tetherkit-cli 2>/dev/null || true)
fi
[ -n "$TK" ] && [ -x "$TK" ] || die "tetherkit-cli not found in PATH - install with: brew install XiaoMiku01/tap/tetherkit-cli"

LOG=$(mktemp "$TMPBASE/tetherkit.XXXXXX.log") || die "cannot create a temp file in $TMPBASE"
LIST_OUT=$(mktemp "$TMPBASE/tetherkit.XXXXXX.list") || die "cannot create a temp file in $TMPBASE"

# --- 0. remember current default route ---------------------------------------
ORIG_IF=$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')
ORIG_GW=$(route -n get default 2>/dev/null | awk '/gateway:/{print $2}')
[ -n "$ORIG_IF" ] && msg "current default route: ${ORIG_GW:-?} via $ORIG_IF"

# --- 1. is the phone exposing RNDIS? ----------------------------------------
msg "looking for an RNDIS device..."
"$TK" --list >"$LIST_OUT" 2>&1
if ! grep -q "signature" "$LIST_OUT"; then
    sed 's/^/   /' "$LIST_OUT"
    echo "   Check: data-capable USB cable, 'USB tethering' enabled on the phone,"
    echo "          phone unlocked and trusted by this Mac."
    exit 1
fi
grep "signature" "$LIST_OUT" | sed 's/^/   /'
ok "RNDIS device visible"

# --- 2. reuse a live interface, otherwise start the driver ------------------
if ipconfig getifaddr "$IFACE" >/dev/null 2>&1; then
    ok "$IFACE already up ($(ipconfig getifaddr "$IFACE")) - reusing it"
elif ifconfig "$IFACE" >/dev/null 2>&1; then
    msg "$IFACE exists without an address - keeping the running driver"
else
    msg "starting tetherkit-cli (log: $LOG)..."
    "$TK" --log info >"$LOG" 2>&1 &
    TK_PID=$!
    WE_STARTED=1
    for _ in $(seq 1 20); do
        ifconfig "$IFACE" >/dev/null 2>&1 && break
        if ! kill -0 "$TK_PID" 2>/dev/null; then
            bad "tetherkit-cli exited before creating $IFACE:"
            tail -n 15 "$LOG" | sed 's/^/   /'
            grep -qi "busy" "$LOG" && echo "   -> interface busy: unplug the phone, wait 3 s, plug it back in."
            exit 1
        fi
        sleep 1
    done
    ifconfig "$IFACE" >/dev/null 2>&1 || { tail -n 15 "$LOG" | sed 's/^/   /'; die "$IFACE did not appear within 20 s"; }
    ok "$IFACE created"
fi

# --- 3. DHCP: request ONCE, then only poll ----------------------------------
# Calling `ipconfig set ... DHCP` repeatedly restarts the negotiation and can
# prevent it from ever completing.
if ! ipconfig getifaddr "$IFACE" >/dev/null 2>&1; then
    msg "requesting a lease (up to ${DHCP_TIMEOUT}s)..."
    ipconfig set "$IFACE" DHCP >/dev/null 2>&1
fi
for _ in $(seq 1 "$DHCP_TIMEOUT"); do
    [ -n "$(ipconfig getifaddr "$IFACE" 2>/dev/null)" ] && break
    sleep 1
done

IP=$(ipconfig getifaddr "$IFACE" 2>/dev/null)
[ -n "${IP:-}" ] || {
    bad "no lease after ${DHCP_TIMEOUT}s."
    echo "   Most common cause: 'USB tethering' is off on the phone (or no mobile data)."
    echo "   Details: ipconfig getsummary $IFACE"
    [ -s "$LOG" ] && tail -n 10 "$LOG" | sed 's/^/   /'
    exit 1
}
GW=$(ipconfig getoption "$IFACE" router 2>/dev/null)
[ -n "${GW:-}" ] || die "the phone did not hand out a gateway address"
ok "address $IP, gateway $GW"

# --- 4. default route -------------------------------------------------------
msg "making $IFACE the default route..."
route -n change default "$GW" 2>/dev/null || route -n add default "$GW" 2>/dev/null
NOW_IF=$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')
[ "$NOW_IF" = "$IFACE" ] || die "could not switch the default route (now: ${NOW_IF:-none})"
ok "default route -> $GW ($IFACE)"

# --- 5. verify: ICMP, DNS, public IP ---------------------------------------
msg "testing connectivity..."
if ! ping -c 2 -t 5 -q 1.1.1.1 >/dev/null 2>&1; then
    bad "address is up but ICMP fails - does the phone have mobile data?"
    exit 1
fi
ok "ping 1.1.1.1 ok"

DNS=$(ipconfig getoption "$IFACE" domain_name_server 2>/dev/null)
[ -n "${DNS:-}" ] && ok "DNS server: $DNS"

if dscacheutil -q host -a name cloudflare.com >/dev/null 2>&1; then
    ok "DNS resolution ok"
else
    bad "DNS resolution failed"
fi

EXT=$(curl -s --max-time 8 https://api.ipify.org 2>/dev/null)
[ -n "${EXT:-}" ] && ok "public IP: $EXT"

echo
echo "Tethering is up. Ctrl-C disconnects and restores the previous route."
if [ "$WE_STARTED" = "1" ]; then
    wait "$TK_PID"
else
    # Borrowed from an already running driver: stay in the foreground so that
    # Ctrl-C still restores the route.
    while :; do sleep 86400; done
fi
