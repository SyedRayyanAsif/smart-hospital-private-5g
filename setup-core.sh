#!/bin/bash
# Runs on the Mac. Starts the 5g-lab virtual machine and runs install-5g.sh inside it.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
LOG="$HERE/core-log.txt"
KEY="$HOME/.ssh/5g_lab_key"
VM="5g-lab"
VBOX=/usr/local/bin/VBoxManage
[ -x "$VBOX" ] || VBOX=/Applications/VirtualBox.app/Contents/MacOS/VBoxManage

exec > >(tee "$LOG") 2>&1
trap 'echo "FAILED at line $LINENO"' ERR
echo "== Run started $(date) =="

[ -f "$HERE/install-5g.sh" ] || { echo "FAILED: install-5g.sh is missing from this folder."; exit 1; }
[ -f "$KEY" ] || { echo "FAILED: run setup-vm.sh first."; exit 1; }

if ! "$VBOX" list runningvms | grep -q "\"$VM\""; then
  if ! "$VBOX" startvm "$VM" --type headless; then
    # A saved memory state that will not load. Drop it and start fresh. The disk is not touched.
    echo "The saved state will not load. Removing it and starting fresh."
    sleep 3
    "$VBOX" discardstate "$VM"
    "$VBOX" startvm "$VM" --type headless
  fi
fi

vm() {
  ssh -i "$KEY" -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o LogLevel=ERROR -o ConnectTimeout=5 -o BatchMode=yes -o ServerAliveInterval=30 lab@127.0.0.1 "$@"
}

echo "Waiting for the virtual machine."
READY=no
for i in $(seq 1 60); do
  if vm true </dev/null 2>/dev/null; then READY=yes; break; fi
  sleep 5
done
[ "$READY" = yes ] || { echo "FAILED: the virtual machine did not answer."; exit 1; }

vm 'cat > install-5g.sh' < "$HERE/install-5g.sh"
# caffeinate keeps the Mac awake while the install runs.
caffeinate -i ssh -i "$KEY" -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  -o LogLevel=ERROR -o BatchMode=yes -o ServerAliveInterval=30 lab@127.0.0.1 'sudo bash install-5g.sh' </dev/null
