#!/bin/bash
# Runs INSIDE the virtual machine, after install-slices.sh. Use: sudo bash install-charts.sh
# 1) Adds one shared radio limit for all slices. It stands in for the radio, which is simulated.
# 2) Adds live charts: Prometheus collects numbers, Grafana draws them (port 3000).
# Safe to run again.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1 LC_ALL=C

RADIO=20   # Mbit per second shared by all devices
APT="apt-get -y -q -o DPkg::Lock::Timeout=600"

say()  { echo; echo "== $* =="; }
diag() {
  for s in lab-radio lab-exporter prometheus grafana-server lab-ue1 lab-ue2 lab-ue3; do
    echo "--- $s ---"; journalctl -u "$s" -n 20 --no-pager 2>/dev/null || true
  done
}
fail() { echo "FAILED: $*"; diag; exit 1; }
trap 'echo "FAILED at line $LINENO"' ERR
update_lists() { for i in $(seq 1 30); do $APT update && return 0; sleep 10; done; fail "Cannot update the package lists."; }

[ "$(id -u)" = 0 ] || { echo "Run with sudo."; exit 1; }
[ -x /usr/local/sbin/lab-limit ] && [ -f /etc/systemd/system/lab-ue3.service ] ||
  { echo "FAILED: run setup-three-slices.sh first."; exit 1; }

say "1. Shared radio limit ($RADIO Mbit per second)"
for m in sch_prio sch_tbf cls_u32; do
  if ! modprobe "$m"; then update_lists; $APT install "linux-modules-extra-$(uname -r)"; modprobe "$m"; fi
done
cat > /usr/local/sbin/lab-radio <<RADIOSH
#!/bin/sh
# lab-radio on [Mbit] | off | status
# Only the antenna-to-device packets (UDP from port 4997) share this limit.
case "\$1" in
  on)
    tc qdisc del dev lo root 2>/dev/null
    tc qdisc add dev lo root handle 1: prio bands 4
    tc qdisc add dev lo parent 1:4 handle 40: tbf rate "\${2:-$RADIO}mbit" burst 32k latency 100ms
    # The antenna's "I am still here" reply (message type 5) goes first, so a full queue cannot drop the link.
    tc filter add dev lo parent 1: protocol ip prio 1 u32 match ip protocol 17 0xff match ip sport 4997 0xffff match u8 0x05 0xff at 32 flowid 1:1
    tc filter add dev lo parent 1: protocol ip prio 2 u32 match ip protocol 17 0xff match ip sport 4997 0xffff flowid 1:4 ;;
  off) tc qdisc del dev lo root 2>/dev/null; true ;;
  status) tc qdisc show dev lo ;;
  *) echo "Use: lab-radio on [Mbit] | off | status"; exit 1 ;;
esac
RADIOSH
chmod +x /usr/local/sbin/lab-radio
cat > /etc/systemd/system/lab-radio.service <<'UNIT'
[Unit]
Description=5G lab shared radio limit
After=network.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/lab-radio on
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable lab-radio
systemctl restart lab-radio

say "2. Number collector"
cat > /usr/local/sbin/lab-exporter.py <<'PY'
#!/usr/bin/env python3
"""Measures the three fake devices and offers the numbers to Prometheus on 127.0.0.1:9101."""
import json, os, re, subprocess, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DEVICES = (('heart monitor', 'dev1-', '10.45.'), ('staff tablet', 'dev3-', '10.47.'), ('visitor phone', 'dev2-', '10.46.'))
state = {'text': ''}
delays = {}  # device name: (delay in ms, time when it was heard)

def run(*cmd):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=10).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ''

def namespace(prefix):
    try:
        return next((n for n in sorted(os.listdir('/run/netns')) if n.startswith(prefix)), None)
    except OSError:
        return None

def ping_loop(name, prefix, start):
    # One long running ping costs far less than starting a new one every second.
    while True:
        ns = namespace(prefix)
        if ns:
            p = subprocess.Popen(['ip', 'netns', 'exec', ns, 'ping', '-i', '1', start + '0.1'],
                                 stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
            for line in p.stdout:
                found = re.search(r'time=([\d.]+)', line)
                if found:
                    delays[name] = (float(found.group(1)), time.monotonic())
            p.wait()
        time.sleep(2)

def collect():
    lines = []
    for name, prefix, start in DEVICES:
        ns = namespace(prefix)
        connected = 0
        if ns:
            try:
                for link in json.loads(run('ip', '-n', ns, '-s', '-j', 'addr', 'show')):
                    if link.get('ifname', '').startswith('uesimtun'):
                        connected = int(any(a.get('local', '').startswith(start) for a in link['addr_info']))
                        lines.append('lab_download_bytes_total{device="%s"} %d' % (name, link['stats64']['rx']['bytes']))
            except (ValueError, KeyError):
                pass
        lines.append('lab_device_connected{device="%s"} %d' % (name, connected))
        delay, heard = delays.get(name, (0, 0))
        if heard and time.monotonic() - heard < 4:
            lines.append('lab_delay_ms{device="%s"} %s' % (name, delay))
    lines.append('lab_visitor_limit_on %d' % ('tbf' in run('tc', 'qdisc', 'show', 'dev', 'ogstun2')))
    return '\n'.join(lines) + '\n'

def collect_loop():
    while True:
        state['text'] = collect()
        time.sleep(2)

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        body = state['text'].encode()
        self.send_response(200)
        self.send_header('Content-Type', 'text/plain; version=0.0.4')
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass

for device in DEVICES[:2]:  # heart monitor and staff tablet
    threading.Thread(target=ping_loop, args=device, daemon=True).start()
threading.Thread(target=collect_loop, daemon=True).start()
ThreadingHTTPServer(('127.0.0.1', 9101), Handler).serve_forever()
PY
cat > /etc/systemd/system/lab-exporter.service <<'UNIT'
[Unit]
Description=5G lab number collector
After=lab-ue3.service
[Service]
ExecStart=/usr/bin/python3 /usr/local/sbin/lab-exporter.py
Restart=always
RestartSec=3
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable lab-exporter
systemctl restart lab-exporter

say "3. Prometheus"
if ! command -v prometheus >/dev/null; then update_lists; $APT install --no-install-recommends prometheus; fi
cat > /etc/prometheus/prometheus.yml <<'YML'
global:
  scrape_interval: 2s
scrape_configs:
  - job_name: lab
    static_configs: [{targets: ['127.0.0.1:9101']}]
  - job_name: core
    static_configs: [{targets: ['127.0.0.5:9090', '127.0.0.4:9090', '127.0.0.24:9090', '127.0.0.34:9090']}]
YML
# The 5G core already uses port 9090, so Prometheus gets 9095.
echo 'ARGS="--web.listen-address=127.0.0.1:9095"' > /etc/default/prometheus
systemctl enable prometheus
systemctl restart prometheus

say "4. Grafana"
if [ ! -x /usr/sbin/grafana-server ] && ! command -v grafana >/dev/null; then
  mkdir -p /etc/apt/keyrings
  curl -fsSL --retry 5 --retry-delay 3 --retry-all-errors https://apt.grafana.com/gpg-full.key -o /etc/apt/keyrings/grafana.asc
  chmod 644 /etc/apt/keyrings/grafana.asc
  echo "deb [signed-by=/etc/apt/keyrings/grafana.asc] https://apt.grafana.com stable main" > /etc/apt/sources.list.d/grafana.list
  update_lists
  $APT install grafana
fi
mkdir -p /etc/grafana/provisioning/datasources /etc/grafana/provisioning/dashboards /var/lib/grafana/dashboards \
  /etc/systemd/system/grafana-server.service.d
cat > /etc/grafana/provisioning/datasources/lab.yaml <<'YML'
apiVersion: 1
datasources:
  - name: Lab numbers
    uid: lab-prom
    type: prometheus
    access: proxy
    url: http://127.0.0.1:9095
    isDefault: true
    jsonData:
      timeInterval: 2s
YML
cat > /etc/grafana/provisioning/dashboards/lab.yaml <<'YML'
apiVersion: 1
providers:
  - name: lab
    type: file
    options:
      path: /var/lib/grafana/dashboards
YML
python3 - <<'PY'
import json
source = {'type': 'prometheus', 'uid': 'lab-prom'}

def target(expr, legend):
    return {'refId': 'A', 'datasource': source, 'expr': expr, 'legendFormat': legend, 'range': True}

# The same colors as on the live screen.
colors = [{'matcher': {'id': 'byName', 'options': name},
           'properties': [{'id': 'color', 'value': {'mode': 'fixed', 'fixedColor': color}}]}
          for name, color in (('heart monitor', '#5794f2'), ('staff tablet', '#1fb5a0'), ('visitor phone', '#ff7a45'))]

def panel(number, kind, title, expr, legend, x, y, w, h, unit=None, mappings=None, whole=False):
    defaults = {'decimals': 0 if whole else 1}
    if unit:
        defaults['unit'] = unit
    if mappings:
        defaults['mappings'] = mappings
        defaults['decimals'] = 0
    if kind == 'timeseries':
        defaults['custom'] = {'lineWidth': 2, 'fillOpacity': 10, 'showPoints': 'never'}
        defaults['min'] = 0
        options = {'legend': {'displayMode': 'list', 'placement': 'bottom'}, 'tooltip': {'mode': 'multi'}}
    else:
        options = {'reduceOptions': {'calcs': ['lastNotNull']}, 'graphMode': 'none', 'colorMode': 'value'}
    return {'id': number, 'type': kind, 'title': title, 'datasource': source,
            'gridPos': {'x': x, 'y': y, 'w': w, 'h': h}, 'targets': [target(expr, legend)],
            'fieldConfig': {'defaults': defaults, 'overrides': colors if kind == 'timeseries' else []}, 'options': options}

on_off = [{'type': 'value', 'options': {'0': {'text': 'OFF', 'color': 'red'}, '1': {'text': 'ON', 'color': 'green'}}}]
board = {
    'uid': 'lab5g', 'title': 'Smart hospital private 5G', 'refresh': '2s', 'schemaVersion': 39,
    'time': {'from': 'now-3m', 'to': 'now'},
    'panels': [
        panel(1, 'stat', 'Devices connected', 'sum(lab_device_connected)', 'devices', 0, 0, 8, 4, whole=True),
        panel(2, 'stat', 'Heart monitor delay now', 'lab_delay_ms{device="heart monitor"}', 'delay', 8, 0, 8, 4, unit='ms'),
        panel(3, 'stat', 'Visitor speed limit', 'lab_visitor_limit_on', 'limit', 16, 0, 8, 4, mappings=on_off),
        panel(4, 'timeseries', 'Download speed of each slice (Mbit/s)',
              'rate(lab_download_bytes_total[8s]) * 8 / 1000000', '{{device}}', 0, 4, 24, 9),
        panel(5, 'timeseries', 'Delay of the hospital devices (ms)', 'lab_delay_ms', '{{device}}', 0, 13, 24, 9, unit='ms'),
    ],
}
with open('/var/lib/grafana/dashboards/lab.json', 'w') as f:
    json.dump(board, f, indent=1)
PY
chmod -R a+rX /var/lib/grafana/dashboards /etc/grafana/provisioning
# Anyone on this Mac may view the charts without logging in. They cannot change them.
cat > /etc/systemd/system/grafana-server.service.d/lab.conf <<'UNIT'
[Service]
Environment=GF_AUTH_ANONYMOUS_ENABLED=true
Environment=GF_AUTH_ANONYMOUS_ORG_ROLE=Viewer
Environment=GF_DASHBOARDS_DEFAULT_HOME_DASHBOARD_PATH=/var/lib/grafana/dashboards/lab.json
Environment=GF_DASHBOARDS_MIN_REFRESH_INTERVAL=2s
Environment=GF_ANALYTICS_REPORTING_ENABLED=false
Environment=GF_ANALYTICS_CHECK_FOR_UPDATES=false
UNIT
systemctl daemon-reload
systemctl enable grafana-server
systemctl restart grafana-server
for i in $(seq 1 90); do
  curl -fs http://127.0.0.1:3000/api/health >/dev/null 2>&1 && break
  [ "$i" = 90 ] && fail "Grafana did not start."
  sleep 2
done

for i in $(seq 1 30); do
  curl -fs http://127.0.0.1:3000/api/dashboards/uid/lab5g >/dev/null 2>&1 && break
  [ "$i" = 30 ] && fail "Grafana did not load the chart page."
  sleep 2
done

cat > /usr/local/sbin/lab-charts-fix <<'FIX'
#!/bin/bash
# If the clock jumped back, Prometheus refuses all new numbers. Then it gets a fresh store.
# The old store is kept next to it, not deleted.
fresh() {
  curl -s -m 5 'http://127.0.0.1:9095/api/v1/query?query=time()-timestamp(lab_visitor_limit_on)' |
    python3 -c 'import json,sys; r=json.load(sys.stdin)["data"]["result"]; sys.exit(not (r and -5 < float(r[0]["value"][1]) < 10))' 2>/dev/null
}
wait_fresh() { for i in $(seq 1 15); do fresh && return 0; sleep 2; done; return 1; }
if ! wait_fresh; then
  echo "The charts get no new numbers. Giving them a fresh store."
  systemctl stop prometheus
  D=/var/lib/prometheus
  if [ -d "$D/metrics2" ]; then mv "$D/metrics2" "$D/old-$(date +%Y%m%d-%H%M%S)"; fi
  install -d -o prometheus -g prometheus "$D/metrics2"
  systemctl reset-failed prometheus 2>/dev/null; systemctl start prometheus
  wait_fresh || { echo "FAILED: the charts get no numbers."; journalctl -u prometheus -n 30 --no-pager; exit 1; }
fi
echo "The charts get new numbers."
FIX
chmod +x /usr/local/sbin/lab-charts-fix
/usr/local/sbin/lab-charts-fix

say "5. The demo command"
cat > /usr/local/sbin/lab-reset <<'RESET'
#!/bin/bash
# Restarts the whole 5G network in the right order and waits until all three devices get data again.
export LC_ALL=C
for try in 1 2; do
  systemctl stop lab-ue3 lab-ue2 lab-ue1 lab-gnb
  systemctl restart mongod
  for i in $(seq 1 45); do (exec 3<>/dev/tcp/127.0.0.1/27017) 2>/dev/null && break; sleep 2; done
  systemctl restart open5gs-nrfd; sleep 2
  systemctl restart open5gs-scpd open5gs-udrd open5gs-udmd open5gs-ausfd open5gs-pcfd open5gs-nssfd open5gs-bsfd
  sleep 2
  systemctl restart open5gs-upfd lab-upf2 lab-upf3; sleep 2
  systemctl restart open5gs-smfd lab-smf2 lab-smf3; sleep 2
  systemctl restart open5gs-amfd; sleep 4
  systemctl restart lab-gnb; sleep 3
  systemctl restart lab-ue1 lab-ue2 lab-ue3
  for i in $(seq 1 30); do
    if /usr/local/sbin/lab-alive; then
      systemctl restart lab-iperf{1,2,3,4,5,6}
      systemctl restart lab-exporter 2>/dev/null
      sleep 3
      exit 0
    fi
    sleep 2
  done
done
echo "FAILED: the devices did not come back."
journalctl -u lab-gnb -u lab-ue1 -u lab-ue2 -u lab-ue3 -u open5gs-amfd -n 40 --no-pager
exit 1
RESET
chmod +x /usr/local/sbin/lab-reset
cat > /usr/local/sbin/lab-demo <<'DEMO'
#!/bin/bash
# Four tests, one after another. Watch the charts while it runs (about 3 minutes).
set -euo pipefail
export LC_ALL=C
if ! /usr/local/sbin/lab-alive; then
  echo "The devices lost the network. Restarting it (about 1 minute)."
  /usr/local/sbin/lab-reset
fi
name() { ip netns list | awk -v p="^$1-" '$1 ~ p {print $1; exit}'; }
HEART=$(name dev1); GUEST=$(name dev2); STAFF=$(name dev3)
/usr/local/sbin/lab-radio on
/usr/local/sbin/lab-limit staff
systemctl restart lab-iperf1 lab-iperf2 lab-iperf5; sleep 2
# A real heart monitor has a small steady flow of data. This copies that, so the charts show it.
ip netns exec "$HEART" iperf3 -c 10.45.0.1 -p 5201 -R -b 1M --pacing-timer 50000 -t 900 >/dev/null 2>&1 &
STREAM=$!
trap 'kill $STREAM 2>/dev/null || true; /usr/local/sbin/lab-limit on' EXIT

load() {  # device, server, port, result file: download as fast as possible for 30 s
  ip netns exec "$1" timeout 90 iperf3 -c "$2" -p "$3" -R -t 30 -J > "$4"
}
rate() {  # result file: download speed in Mbit/s
  python3 -c 'import json,sys; print("%.1f" % (json.load(open(sys.argv[1]))["end"]["sum_received"]["bits_per_second"]/1e6))' "$1"
}
average() { awk -F/ '/^rtt/ {printf "%.1f", $5}' "$1"; }
row() { printf '%-34s %-9s %-7s %-12s %-12s %s\n' "$@"; }

run_test() {  # row name, visitors busy (yes or no), staff busy (yes or no)
  local g="" s="" gs=0 ss=0
  if [ "$2" = yes ]; then load "$GUEST" 10.46.0.1 5202 /tmp/lab-guest.json & g=$!; fi
  if [ "$3" = yes ]; then load "$STAFF" 10.47.0.1 5205 /tmp/lab-staff.json & s=$!; fi
  sleep 6
  ip netns exec "$STAFF" ping -i 0.2 -c 100 -W 2 10.47.0.1 > /tmp/lab-staff-ping & local p=$!
  ip netns exec "$HEART" ping -i 0.2 -c 100 -W 2 10.45.0.1 > /tmp/lab-heart-ping || true
  wait "$p" || true
  for job in $g $s; do
    if ! wait "$job"; then
      echo "FAILED: a download did not run."
      grep -h '"error"' /tmp/lab-guest.json /tmp/lab-staff.json 2>/dev/null || true
      journalctl -u lab-gnb -u lab-ue1 -u lab-ue2 -u lab-ue3 --since "-10 min" --no-pager |
        grep -i "lost\|failure\|discard" | tail -n 8 || true
      exit 1
    fi
  done
  if [ -n "$g" ]; then gs=$(rate /tmp/lab-guest.json); fi
  if [ -n "$s" ]; then ss=$(rate /tmp/lab-staff.json); fi
  DELAY=$(average /tmp/lab-heart-ping)
  LOSS=$(grep -o '[0-9.]*% packet loss' /tmp/lab-heart-ping | cut -d' ' -f1)
  row "$1" "$gs" "$ss" "$DELAY ms" "$(average /tmp/lab-staff-ping) ms" "$LOSS" >> /tmp/lab-table
}

: > /tmp/lab-table
row "Test" "Visitors" "Staff" "Heart delay" "Staff delay" "Heart lost" >> /tmp/lab-table
echo "Test 1 of 4: quiet network"; lab-limit on; sleep 5
run_test "Quiet network" no no
echo "Test 2 of 4: visitors flood, visitor limit OFF"; lab-limit off; sleep 3
run_test "Visitors flood, limit off" yes no; OFF=$DELAY
sleep 8
echo "Test 3 of 4: visitors flood, visitor limit ON"; lab-limit on; sleep 3
run_test "Visitors flood, limit on" yes no; ON=$DELAY
sleep 8
echo "Test 4 of 4: visitors and staff both busy, both limits ON"
run_test "Visitors and staff busy, limits on" yes yes; ALL=$DELAY
echo
tee /var/log/lab-tests.txt < /tmp/lab-table
echo "(Visitors and Staff: download speed in Mbit/s)"
if awk -v a="$OFF" -v b="$ON" -v c="$ALL" 'BEGIN { exit !(a > 2 * b && a > 2 * c) }'; then
  echo "RESULT: the limits keep the heart monitor fast."
else
  echo "RESULT: the difference in delay is small. Do not claim it."
fi
DEMO
chmod +x /usr/local/sbin/lab-demo
/usr/local/sbin/lab-reset
for i in $(seq 1 45); do
  curl -fs 'http://127.0.0.1:9095/api/v1/query?query=sum(lab_device_connected)' | grep -q '"3"' && break
  [ "$i" = 45 ] && fail "The charts do not see all three devices."
  sleep 2
done

say "DONE. The live charts run. Demo command inside the machine: sudo lab-demo"
