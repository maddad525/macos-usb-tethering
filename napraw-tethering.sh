#!/bin/bash
# napraw-tethering.sh - podnosi tethering USB (TetherKit) jako domyslna trase.
# Uzycie:  sudo bash ./napraw-tethering.sh
# Ctrl-C rozlacza tethering i przywraca poprzednia trase domyslna.

set -u

IFACE="feth0"
TK="/opt/homebrew/bin/tetherkit-cli"
LOG="/tmp/tetherkit-run.log"
ORIG_GW=""
ORIG_IF=""
TK_PID=""
WE_STARTED=0
DHCP_TIMEOUT=30

msg() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()  { printf '\033[1;32m OK \033[0m %s\n' "$*"; }
bad() { printf '\033[1;31mBLAD\033[0m %s\n' "$*" >&2; }

cleanup() {
    trap - EXIT INT TERM
    echo
    msg "rozlaczam..."
    if [ "$WE_STARTED" = "1" ] && [ -n "$TK_PID" ] && kill -0 "$TK_PID" 2>/dev/null; then
        kill "$TK_PID" 2>/dev/null
        wait "$TK_PID" 2>/dev/null
        ok "zatrzymano tetherkit-cli"
    fi
    if [ -n "$ORIG_GW" ] && [ -n "$ORIG_IF" ] && [ "$ORIG_IF" != "$IFACE" ]; then
        if route -n change default "$ORIG_GW" 2>/dev/null; then
            ok "przywrocono trase domyslna: $ORIG_GW ($ORIG_IF)"
        fi
    fi
    exit "${1:-0}"
}
trap 'cleanup 0' EXIT
trap 'cleanup 130' INT
trap 'cleanup 143' TERM

die() { bad "$*"; exit 1; }

[ "$(id -u)" -eq 0 ] || die "uruchom jako root:  sudo bash \"$0\""
command -v "$TK" >/dev/null || die "brak $TK - zainstaluj: brew install XiaoMiku01/tap/tetherkit-cli"

# --- 0. stan wyjsciowy -------------------------------------------------------
ORIG_IF=$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')
ORIG_GW=$(route -n get default 2>/dev/null | awk '/gateway:/{print $2}')
[ -n "$ORIG_IF" ] && msg "obecna trasa domyslna: ${ORIG_GW:-?} przez $ORIG_IF"

# --- 1. urzadzenie RNDIS -----------------------------------------------------
msg "szukam urzadzenia RNDIS..."
"$TK" --list >/tmp/tk-list.txt 2>&1
if ! grep -q "signature" /tmp/tk-list.txt; then
    sed 's/^/   /' /tmp/tk-list.txt
    echo "   Sprawdz: kabel danych, Tethering USB = WL. na telefonie, telefon odblokowany."
    exit 1
fi
grep "signature" /tmp/tk-list.txt | sed 's/^/   /'
ok "urzadzenie RNDIS widoczne"

# --- 2. interfejs: uzyj istniejacego albo wystartuj sterownik ----------------
if ipconfig getifaddr "$IFACE" >/dev/null 2>&1; then
    ok "$IFACE juz dziala (adres $(ipconfig getifaddr "$IFACE")) - uzywam go"
elif ifconfig "$IFACE" >/dev/null 2>&1; then
    msg "$IFACE istnieje bez adresu - zostawiam dzialajacy sterownik"
else
    msg "startuje tetherkit-cli (log: $LOG)..."
    "$TK" --log info >"$LOG" 2>&1 &
    TK_PID=$!
    WE_STARTED=1
    for _ in $(seq 1 20); do
        ifconfig "$IFACE" >/dev/null 2>&1 && break
        if ! kill -0 "$TK_PID" 2>/dev/null; then
            bad "tetherkit-cli zakonczyl prace przed utworzeniem $IFACE:"
            tail -n 15 "$LOG" | sed 's/^/   /'
            grep -qi "busy" "$LOG" && echo "   -> interfejs zajety: odlacz telefon, odczekaj 3 s, podlacz ponownie."
            exit 1
        fi
        sleep 1
    done
    ifconfig "$IFACE" >/dev/null 2>&1 || { tail -n 15 "$LOG" | sed 's/^/   /'; die "$IFACE nie powstal w 20 s"; }
    ok "$IFACE istnieje"
fi

# --- 3. DHCP: ustaw RAZ, potem tylko czekaj ----------------------------------
if ! ipconfig getifaddr "$IFACE" >/dev/null 2>&1; then
    msg "DHCP (jeden raz, potem czekam do ${DHCP_TIMEOUT}s)..."
    ipconfig set "$IFACE" DHCP >/dev/null 2>&1
fi
for i in $(seq 1 "$DHCP_TIMEOUT"); do
    [ -n "$(ipconfig getifaddr "$IFACE" 2>/dev/null)" ] && break
    sleep 1
done

IP=$(ipconfig getifaddr "$IFACE" 2>/dev/null)
[ -n "${IP:-}" ] || {
    bad "brak lease po ${DHCP_TIMEOUT}s."
    echo "   Najczestsza przyczyna: na telefonie wylaczony 'Tethering USB'"
    echo "   (albo telefon nie ma danych mobilnych). Sprawdz tez: ipconfig getsummary $IFACE"
    [ -f "$LOG" ] && tail -n 10 "$LOG" | sed 's/^/   /'
    exit 1
}
GW=$(ipconfig getoption "$IFACE" router 2>/dev/null)
[ -n "${GW:-}" ] || GW=$(echo "$IP" | awk -F. '{print $1"."$2"."$3".1"}')
ok "adres $IP, brama $GW"

# --- 4. trasa domyslna -------------------------------------------------------
msg "ustawiam $IFACE jako trase domyslna..."
route -n change default "$GW" 2>/dev/null || route -n add default "$GW" 2>/dev/null
NOW_IF=$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')
[ "$NOW_IF" = "$IFACE" ] || die "nie udalo sie przelaczyc trasy domyslnej (jest: ${NOW_IF:-brak})"
ok "trasa domyslna -> $GW ($IFACE)"

# --- 5. test ----------------------------------------------------------------
msg "test lacznosci..."
if ping -c 2 -t 5 -q 1.1.1.1 >/dev/null 2>&1; then
    ok "ping 1.1.1.1 dziala"
    EXT=$(curl -s --max-time 8 https://api.ipify.org 2>/dev/null)
    [ -n "${EXT:-}" ] && ok "publiczne IP: $EXT"
    echo
    echo "Tethering dziala. Ctrl-C rozlaczy i przywroci poprzednia trase."
    if [ "$WE_STARTED" = "1" ]; then wait "$TK_PID"; else sleep 86400; fi
else
    bad "jest adres, ale brak ping - dane mobilne na telefonie?"
    exit 1
fi
