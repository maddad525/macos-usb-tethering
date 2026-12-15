#!/bin/bash
# net-auto: TetherKit (moto g06 power) z automatycznym wznawianiem po zerwaniu
[ "$(id -u)" = 0 ] || exec sudo bash "$0" "$@"
# Dopasowanie telefonu w ioreg. Domyslnie Moto g06 power.
DEVICE_NAME="${DEVICE_NAME:-moto g06}"
ID_PRODUCT="${ID_PRODUCT:-11812}"
TK=/opt/homebrew/bin/tetherkit-cli
LOG=/tmp/net-auto.log
log(){ echo "$(date +%H:%M:%S) $*" | tee -a "$LOG"; }
TK_PID=""
cleanup(){ log "koniec"; [ -n "$TK_PID" ] && kill "$TK_PID" 2>/dev/null; pkill -x tetherkit-cli; exit 0; }
trap cleanup INT TERM
phone_ok(){ ioreg -p IOUSB -l -w0 | grep -A40 "$DEVICE_NAME" | grep -q "\"idProduct\" = ${ID_PRODUCT}"; }
set_route(){
  GW=$(ipconfig getoption feth0 router 2>/dev/null)
  [ -z "$GW" ] && return 1
  route -n change default "$GW" >/dev/null 2>&1 || route -n add default "$GW" >/dev/null 2>&1
}
start(){
  [ -n "$TK_PID" ] && kill "$TK_PID" 2>/dev/null; pkill -x tetherkit-cli; sleep 1
  until phone_ok; do log "czekam na telefon w trybie Tethering USB..."; sleep 3; done
  "$TK" >>"$LOG" 2>&1 & TK_PID=$!
  for i in $(seq 1 15); do ifconfig feth0 >/dev/null 2>&1 && break; sleep 1; done
  ipconfig set feth0 DHCP
  for i in $(seq 1 20); do set_route && break; sleep 1; done
  if set_route; then log "polaczono przez feth0, brama $GW"; else log "brak bramy z DHCP, sprobuje ponownie"; fi
}
if [ "$(ifconfig en0 | awk '/status:/{print $2}')" = active ]; then log "UWAGA: Wi-Fi wlaczone - ruch moze isc przez Wi-Fi"; fi
log "start"; start; FAIL=0
while true; do
  sleep 3
  if ! kill -0 "$TK_PID" 2>/dev/null; then log "tetherkit sie zamknal - wznawiam"; start; FAIL=0; continue; fi
  CUR=$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')
  if [ "$CUR" != feth0 ] && set_route; then log "przywrocono trase na feth0"; fi
  if ping -c1 -t2 1.1.1.1 >/dev/null 2>&1; then FAIL=0; else FAIL=$((FAIL+1)); fi
  if [ "$FAIL" -ge 20 ]; then log "60 s bez internetu - restart tetheringu"; start; FAIL=0; fi
done
