#!/bin/bash
# Runs on the Mac, for practice and for the show: starts the machine, opens the charts, runs the four tests.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
exec > >(tee "$HERE/demo-log.txt") 2>&1
trap 'echo "FAILED at line $LINENO"' ERR
NO_OPEN=1 bash "$HERE/run-screen.sh"
vm() {
  ssh -i "$HOME/.ssh/5g_lab_key" -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o LogLevel=ERROR -o ConnectTimeout=5 -o BatchMode=yes -o ServerAliveInterval=30 lab@127.0.0.1 "$@"
}
[ "${NO_OPEN:-}" = 1 ] || open "http://127.0.0.1:3333/d/lab5g?orgId=1&refresh=2s&kiosk"
sleep 5
vm 'sudo systemctl stop lab-screen' </dev/null    # its extra data would change the numbers
OK=yes; vm 'sudo lab-demo' </dev/null || OK=no
vm 'sudo systemctl start lab-screen' </dev/null
[ "$OK" = yes ] || { echo "FAILED: the tests did not finish."; exit 1; }
echo "== DEMO DONE =="
