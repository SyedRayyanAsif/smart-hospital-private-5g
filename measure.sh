#!/bin/bash
# Runs on the Mac (about 25 minutes). Measures the three slices for the report.
# Rule, fixed before the run: a round starts only when the quiet network answers in under 5 ms on average.
# Every finished round is kept in the results, good or bad. If a device loses the antenna, the tests stop
# in the middle. That round has no result: it is counted as aborted, the network is repaired, and it runs again.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
exec > >(tee "$HERE/measure-log.txt") 2>&1
trap 'echo "FAILED at line $LINENO"' ERR
URL=http://127.0.0.1:3334
ROUNDS=5
vm() {
  ssh -i "$HOME/.ssh/5g_lab_key" -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o LogLevel=ERROR -o ConnectTimeout=5 -o BatchMode=yes -o ServerAliveInterval=30 lab@127.0.0.1 "$@"
}
press() { curl -fsS -m 20 -X POST -H 'Content-Type: application/json' -d "{\"on\":$2}" "$URL/api/$1" >/dev/null; }
quiet_delay() {   # average delay of the heart monitor over 40 messages, in ms
  vm 'sudo bash -c "ip netns exec \$(ip netns list | awk \"/^dev1-/{print \\\$1; exit}\") ping -i 0.2 -c 40 -W 2 10.45.0.1"' </dev/null |
    awk -F/ '/^rtt/ {printf "%.1f", $5}'
}
settle() {
  local d
  for i in $(seq 1 40); do
    d=$(quiet_delay)
    if awk -v d="${d:-99}" 'BEGIN { exit !(d < 5) }'; then echo "Quiet network: $d ms. Starting."; return 0; fi
    echo "Quiet network: ${d:-no answer} ms. The Mac or the machine is busy. Waiting."
    echo "  Mac: $(uptime | sed 's/.*load/load/')  $(ps -Aceo pcpu,comm -r | sed -n '2,5p' | tr '\n' ';')"
    echo "  Machine: $(vm "ps -eo pcpu,comm --sort=-pcpu | sed -n '2,5p' | tr '\n' ';'" </dev/null)"
    sleep 15
  done
  echo "FAILED: the network did not get quiet in time."; exit 1
}
echo "== Run started $(date) =="
caffeinate -i -w $$ &
trap 'vm "sudo systemctl start lab-screen" </dev/null 2>/dev/null || true' EXIT   # also after a failure
echo; echo "== PART 1 of 3. Make the simulated antenna more patient (up to 10 minutes, once) =="
NO_OPEN=1 bash "$HERE/run-screen.sh" start
COPYFILE_DISABLE=1 tar -C "$HERE" -cf - install-antenna-fix.sh install-charts.sh | vm 'tar -xf -'
vm 'sudo bash install-antenna-fix.sh && sudo bash install-charts.sh' </dev/null
NO_OPEN=1 bash "$HERE/run-screen.sh"
[ -f "$HERE/final-results.txt" ] && cp "$HERE/final-results.txt" "$HERE/first-results-$(date +%d-%m-%H%M).txt"

echo; echo "== PART 2 of 3. Record the live screen (about 2 minutes) =="
vm 'sudo systemctl stop lab-screen' </dev/null; sleep 3
settle
vm 'sudo systemctl start lab-screen' </dev/null; sleep 8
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

echo; echo "== PART 3 of 3. The four tests, $ROUNDS times =="
vm 'sudo systemctl stop lab-screen' </dev/null; sleep 3
: > "$HERE/final-results.txt"
ABORTED=0
for n in $(seq 1 $ROUNDS); do
  echo "--- Round $n ---" | tee -a "$HERE/final-results.txt"
  settle
  until vm 'sudo lab-demo' </dev/null > "$HERE/.round.txt"; do
    cat "$HERE/.round.txt"
    ABORTED=$((ABORTED + 1))
    echo "Round $n aborted. Repairing the network and trying again."
    [ "$ABORTED" -lt 4 ] || { echo "FAILED: too many aborted rounds."; exit 1; }
    vm 'sudo lab-reset' </dev/null
    settle
  done
  tee -a "$HERE/final-results.txt" < "$HERE/.round.txt"
  sleep 5
done
echo "Aborted rounds: $ABORTED" | tee -a "$HERE/final-results.txt"
rm -f "$HERE/.round.txt"
vm 'sudo systemctl start lab-screen' </dev/null
echo "== MEASURING DONE =="
