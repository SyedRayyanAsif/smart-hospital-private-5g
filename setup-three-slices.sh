#!/bin/bash
# Runs on the Mac, once (about 25 minutes). Safe to run again.
# 1) keeps a copy of the working two-slice machine, 2) adds the hospital staff slice, 3) updates the
# charts and the live screen, 4) restarts the machine, 5) records the live screen, 6) runs all tests.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
exec > >(tee "$HERE/three-slices-log.txt") 2>&1
trap 'echo "FAILED at line $LINENO"' ERR
VM="5g-lab"
SAFE="two-slices-working"
VBOX=/usr/local/bin/VBoxManage
[ -x "$VBOX" ] || VBOX=/Applications/VirtualBox.app/Contents/MacOS/VBoxManage
URL=http://127.0.0.1:3334
export NO_OPEN=1
vm() {
  ssh -i "$HOME/.ssh/5g_lab_key" -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o LogLevel=ERROR -o ConnectTimeout=5 -o BatchMode=yes -o ServerAliveInterval=30 lab@127.0.0.1 "$@"
}
running() { "$VBOX" list runningvms | grep -q "\"$VM\""; }
stop_vm() {
  running || return 0
  vm 'sudo poweroff' </dev/null 2>/dev/null || "$VBOX" controlvm "$VM" acpipowerbutton || true
  for i in $(seq 1 90); do running || { sleep 5; return 0; }; sleep 2; done
  echo "FAILED: the virtual machine did not stop."; exit 1
}
press() { curl -fsS -m 20 -X POST -H 'Content-Type: application/json' -d "{\"on\":$2}" "$URL/api/$1" >/dev/null; }
for f in install-antenna-fix.sh install-slices.sh install-charts.sh install-screen.sh run-screen.sh live-screen/server.js live-screen/public/main.js; do
  [ -f "$HERE/$f" ] || { echo "FAILED: $f is missing from this folder."; exit 1; }
done
echo "== Run started $(date) =="
caffeinate -i -w $$ &

echo; echo "== PART 1 of 6. Keep a copy of the two-slice machine =="
if "$VBOX" snapshot "$VM" list 2>/dev/null | grep -q "$SAFE"; then
  echo "The copy exists already."
else
  stop_vm
  "$VBOX" snapshot "$VM" take "$SAFE" --description "Before the hospital staff slice"
fi

echo; echo "== PART 2 of 6. Add the hospital staff slice =="
bash "$HERE/run-screen.sh" start
COPYFILE_DISABLE=1 tar -C "$HERE" -cf - install-antenna-fix.sh install-slices.sh install-charts.sh | vm 'tar -xf -'
vm 'sudo systemctl stop lab-screen 2>/dev/null; sudo bash install-antenna-fix.sh && sudo bash install-slices.sh' </dev/null

echo; echo "== PART 3 of 6. Update the charts and the live screen =="
vm 'sudo bash install-charts.sh' </dev/null
bash "$HERE/run-screen.sh" install

echo; echo "== PART 4 of 6. Restart the machine and check it =="
stop_vm
bash "$HERE/run-screen.sh"
vm 'sudo lab-apart' </dev/null
echo "RESTART: passed"

echo; echo "== PART 5 of 6. Record the live screen (about 2 minutes) =="
curl -sN "$URL/events" > "$HERE/screen-recording.txt" 2>/dev/null &
REC=$!
sleep 15; press limit false
sleep 5;  press flood true
sleep 22; press limit true
sleep 22; press staff true
sleep 22; press staff false; press flood false
sleep 12
kill $REC 2>/dev/null || true
wait $REC 2>/dev/null || true
echo "Recorded $(grep -c '^data:' "$HERE/screen-recording.txt") seconds."

echo; echo "== PART 6 of 6. The four tests, three times (about 10 minutes) =="
vm 'sudo systemctl stop lab-screen' </dev/null   # its extra data would change the numbers
: > "$HERE/final-results.txt"
for n in 1 2 3; do
  echo "--- Round $n ---" | tee -a "$HERE/final-results.txt"
  vm 'sudo lab-demo' </dev/null | tee -a "$HERE/final-results.txt"
  sleep 5
done
vm 'sudo systemctl start lab-screen' </dev/null
echo "== ALL DONE. Three slices work and all tests ran. =="
