#!/bin/bash
# Runs on the Mac, for practice and for the show: starts the machine and opens the live screen.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
exec > >(tee "$HERE/screen-log.txt") 2>&1
trap 'echo "FAILED at line $LINENO"' ERR
echo "== Run started $(date) =="
KEY="$HOME/.ssh/5g_lab_key"
VM="5g-lab"
VBOX=/usr/local/bin/VBoxManage
[ -x "$VBOX" ] || VBOX=/Applications/VirtualBox.app/Contents/MacOS/VBoxManage
vm() {
  ssh -i "$KEY" -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o LogLevel=ERROR -o ConnectTimeout=5 -o BatchMode=yes -o ServerAliveInterval=30 lab@127.0.0.1 "$@"
}
FRESH=no
if ! "$VBOX" list runningvms | grep -q "\"$VM\""; then
  FRESH=yes
  "$VBOX" modifyvm "$VM" --rtcuseutc on || true   # else the machine starts with a clock that is 3 hours wrong
  if ! "$VBOX" startvm "$VM" --type headless; then
    sleep 3; "$VBOX" discardstate "$VM"; "$VBOX" startvm "$VM" --type headless
  fi
fi
echo "Waiting for the virtual machine."
READY=no
for i in $(seq 1 90); do
  if vm true </dev/null 2>/dev/null; then READY=yes; break; fi
  sleep 3
done
[ "$READY" = yes ] || { echo "FAILED: the virtual machine did not answer."; exit 1; }

vm "sudo date -s @$(date +%s)" </dev/null >/dev/null   # same clock as the Mac, also without internet
[ "${1:-}" = start ] && { echo "The virtual machine runs."; exit 0; }

if [ "${1:-}" = install ]; then
  [ -f "$HERE/live-screen/server.js" ] || { echo "FAILED: the folder live-screen is missing."; exit 1; }
  COPYFILE_DISABLE=1 tar -C "$HERE" -cf - install-screen.sh live-screen/server.js live-screen/public | vm 'rm -rf live-screen && tar -xf -'
  vm 'sudo bash install-screen.sh' </dev/null
fi
[ "$FRESH" = yes ] && sleep 40   # let the 5G services start after a fresh boot
vm 'sudo lab-ready' </dev/null
vm 'sudo systemctl start lab-screen' </dev/null   # a stopped test can leave it off

"$VBOX" controlvm "$VM" natpf1 "charts,tcp,127.0.0.1,3333,,3000" >/dev/null 2>&1 || true
"$VBOX" controlvm "$VM" natpf1 "screen,tcp,127.0.0.1,3334,,8080" >/dev/null 2>&1 || true
curl -fs --retry 10 --retry-delay 2 --retry-all-errors http://127.0.0.1:3334/ >/dev/null ||
  { echo "FAILED: the live screen does not open on this Mac."; exit 1; }
[ "${NO_OPEN:-}" = 1 ] || open "http://127.0.0.1:3334/"
echo "== The live screen is ready: http://127.0.0.1:3334 =="
