#!/bin/bash
# Runs INSIDE the virtual machine, after install-5g.sh. Use: sudo bash install-slices.sh
# Makes three network slices and tests them. Safe to run again, also over the older two-slice version.
#
#   Slice          Device          Slice type        Core port  Addresses      Speed limit
#   patient care   heart monitor   2 (low delay)     ogstun     10.45.0.0/16   none
#   guest          visitor phone   1 (internet), B   ogstun2    10.46.0.0/16   5 Mbit/s, on or off
#   staff          staff tablet    1 (internet), A   ogstun3    10.47.0.0/16   10 Mbit/s, always on
#
# Slice types follow the 3GPP standard: 2 = very reliable, low delay. 1 = mobile broadband.
# Staff and guests have the same type, so a second number (SD) tells them apart: A = 1, B = 2.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1 LC_ALL=C

VISITOR_LIMIT=5   # Mbit per second for visitor phones
STAFF_LIMIT=10    # Mbit per second for staff tablets
IMSI1=999700000000001
IMSI2=999700000000002
IMSI3=999700000000003
UDIR=/opt/UERANSIM
APT="apt-get -y -q -o DPkg::Lock::Timeout=600"

say()  { echo; echo "== $* =="; }
diag() {
  for s in open5gs-amfd open5gs-smfd open5gs-nssfd lab-upf2 lab-smf2 lab-upf3 lab-smf3 lab-gnb lab-ue1 lab-ue2 lab-ue3; do
    echo "--- $s ---"; journalctl -u "$s" -n 20 --no-pager 2>/dev/null || true
  done
  for f in amf smf smf2 smf3 upf2 upf3; do
    echo "--- $f.log ---"; tail -n 20 "/var/log/open5gs/$f.log" 2>/dev/null || true
  done
}
fail() { echo "FAILED: $*"; diag; exit 1; }
trap 'echo "FAILED at line $LINENO"' ERR

[ "$(id -u)" = 0 ] || { echo "Run with sudo."; exit 1; }
[ -x "$UDIR/build/nr-ue" ] && [ -f "$UDIR/config/lab-ue1.yaml" ] && command -v open5gs-smfd >/dev/null ||
  { echo "FAILED: run setup-core.sh first."; exit 1; }
# Right after the machine starts, the database needs a while before it answers.
systemctl start mongod || true
for i in $(seq 1 90); do
  (exec 3<>/dev/tcp/127.0.0.1/27017) 2>/dev/null && break
  [ "$i" = 1 ] && echo "Waiting for the database."
  [ "$i" = 90 ] && { echo "FAILED: the database does not answer."; journalctl -u mongod -n 20 --no-pager; tail -n 20 /var/log/mongodb/mongod.log 2>/dev/null; exit 1; }
  sleep 2
done
[ "$(mongosh open5gs --quiet --eval "db.subscribers.countDocuments({imsi:'$IMSI1'})")" = 1 ] ||
  { echo "FAILED: the first SIM record is missing. Run setup-core.sh first."; exit 1; }

say "1. Tools"
NEED=""
command -v iperf3 >/dev/null || NEED="$NEED iperf3"
python3 -c 'import yaml' 2>/dev/null || NEED="$NEED python3-yaml"
if [ -n "$NEED" ]; then
  # Just after start-up, Ubuntu may be updating its own package lists, so try again if busy.
  for i in $(seq 1 30); do $APT update && break; sleep 10; done
  $APT install $NEED
fi
for m in sch_tbf sch_ingress cls_matchall act_police; do
  if ! modprobe "$m"; then
    $APT update; $APT install "linux-modules-extra-$(uname -r)"; modprobe "$m"
  fi
done

say "2. Core ports for guests and staff"
# The ports are owned by the open5gs user, so the extra UPFs can always open them.
for n in 2 3; do
  printf '[NetDev]\nName=ogstun%s\nKind=tun\n\n[Tun]\nUser=open5gs\n' $n > /etc/systemd/network/98-lab-ogstun$n.netdev
  printf '[Match]\nName=ogstun%s\n\n[Network]\nAddress=10.4%s.0.1/16\nConfigureWithoutCarrier=yes\n\n[Link]\nMTUBytes=1400\nRequiredForOnline=false\n' \
    $n $((n + 4)) > /etc/systemd/network/98-lab-ogstun$n.network
done
chmod 644 /etc/systemd/network/98-lab-ogstun*
has_ports() {
  ip -4 addr show ogstun2 2>/dev/null | grep -q '10\.46\.0\.1' && ip -4 addr show ogstun3 2>/dev/null | grep -q '10\.47\.0\.1'
}
has_ports || networkctl reload
for i in $(seq 1 40); do
  has_ports && break
  [ "$i" = 10 ] && systemctl restart systemd-networkd
  [ "$i" = 40 ] && fail "The core ports ogstun2 and ogstun3 are missing."
  sleep 1
done

cat > /usr/local/sbin/lab-nat.sh <<'NAT'
#!/bin/sh
sysctl -q -w net.ipv4.ip_forward=1
for pair in "10.45.0.0/16 ogstun" "10.46.0.0/16 ogstun2" "10.47.0.0/16 ogstun3"; do
  set -- $pair
  iptables -t nat -C POSTROUTING -s "$1" ! -o "$2" -j MASQUERADE 2>/dev/null ||
    iptables -t nat -A POSTROUTING -s "$1" ! -o "$2" -j MASQUERADE
done
# The slices must not reach each other.
for a in ogstun ogstun2 ogstun3; do
  for b in ogstun ogstun2 ogstun3; do
    [ "$a" = "$b" ] && continue
    iptables -C FORWARD -i "$a" -o "$b" -j DROP 2>/dev/null || iptables -I FORWARD -i "$a" -o "$b" -j DROP
  done
done
NAT
chmod +x /usr/local/sbin/lab-nat.sh
/usr/local/sbin/lab-nat.sh

say "3. Three slices in the 5G core"
python3 - <<'PY'
import copy, os, shutil, yaml
ETC = '/etc/open5gs'
HEART = {'sst': 2}
STAFF = {'sst': 1, 'sd': '000001'}
GUEST = {'sst': 1, 'sd': '000002'}

def load(name):
    path = f'{ETC}/{name}.yaml'
    if not os.path.exists(path + '.orig'):
        shutil.copy2(path, path + '.orig')
    with open(path + '.orig') as f:
        return yaml.safe_load(f)

def save(name, data):
    path = f'{ETC}/{name}.yaml'
    with open(path, 'w') as f:
        f.write(yaml.dump(copy.deepcopy(data), sort_keys=False, Dumper=Plain))
    os.chmod(path, 0o644)

class Plain(yaml.SafeDumper):
    def ignore_aliases(self, data):
        return True

amf = load('amf')
for plmn in amf['amf']['plmn_support']:
    plmn['s_nssai'] = [HEART, STAFF, GUEST]
save('amf', amf)

nssf = load('nssf')
client = nssf['nssf']['sbi']['client']
uri = client['nsi'][0]['uri']
client['nsi'] = [{'uri': uri, 's_nssai': s} for s in (HEART, STAFF, GUEST)]
save('nssf', nssf)

smf = load('smf')
smf['smf']['info'] = [{'s_nssai': [{**HEART, 'dnn': ['internet']}]}]
save('smf', smf)

# Each extra slice gets its own SMF (addresses, paths) and its own UPF (data).
for n, slice_id, dnn, net in ((2, GUEST, 'visitors', '10.46'), (3, STAFF, 'staff', '10.47')):
    extra = copy.deepcopy(smf)
    s = extra['smf']
    for key in ('sbi', 'pfcp', 'gtpc', 'gtpu', 'metrics'):
        s[key]['server'][0]['address'] = f'127.0.0.{n}4'
    s['pfcp']['client']['upf'] = [{'address': f'127.0.0.{n}7'}]
    s['session'] = [{'subnet': f'{net}.0.0/16', 'gateway': f'{net}.0.1', 'dnn': dnn}]
    s['info'] = [{'s_nssai': [{**slice_id, 'dnn': [dnn]}]}]
    s.pop('freeDiameter', None)
    extra['logger']['file']['path'] = f'/var/log/open5gs/smf{n}.log'
    save(f'smf{n}', extra)

    extra = load('upf')
    u = extra['upf']
    for key in ('pfcp', 'gtpu', 'metrics'):
        u[key]['server'][0]['address'] = f'127.0.0.{n}7'
    u['session'] = [{'subnet': f'{net}.0.0/16', 'gateway': f'{net}.0.1', 'dnn': dnn, 'dev': f'ogstun{n}'}]
    extra['logger']['file']['path'] = f'/var/log/open5gs/upf{n}.log'
    save(f'upf{n}', extra)
PY

for n in 2 3; do
  for part in upf smf; do
    cat > /etc/systemd/system/lab-$part$n.service <<UNIT
[Unit]
Description=5G lab extra ${part^^} number $n
After=network-online.target systemd-networkd.service open5gs-nrfd.service
[Service]
User=open5gs
Group=open5gs
ExecStart=$(command -v open5gs-${part}d) -c /etc/open5gs/$part$n.yaml
Restart=always
RestartSec=2
[Install]
WantedBy=multi-user.target
UNIT
  done
done

# SIM records. The guest and staff records are copies of the first one, each with its own slice.
mongosh open5gs --quiet --eval "
  const first = db.subscribers.findOne({imsi:'$IMSI1'});
  const rows = [['$IMSI1', 2, null, 'internet'], ['$IMSI2', 1, '000002', 'visitors'], ['$IMSI3', 1, '000001', 'staff']];
  for (const [imsi, sst, sd, dnn] of rows) {
    if (db.subscribers.countDocuments({imsi: imsi}) === 0) {
      const d = Object.assign({}, first);
      delete d._id;
      d.imsi = imsi;
      db.subscribers.insertOne(d);
    }
    const s = JSON.parse(JSON.stringify(first.slice[0]));
    delete s._id; delete s.sd; delete s.session[0]._id;
    s.sst = sst;
    if (sd) s.sd = sd;
    s.session[0].name = dnn;
    s.session = [s.session[0]];
    db.subscribers.updateOne({imsi: imsi}, {\$set: {slice: [s]}});
  }" >/dev/null

systemctl daemon-reload
systemctl enable lab-upf2 lab-smf2 lab-upf3 lab-smf3
systemctl restart open5gs-nssfd open5gs-amfd open5gs-smfd
systemctl restart lab-upf2 lab-upf3
systemctl restart lab-smf2 lab-smf3
sleep 6
for s in open5gs-nssfd open5gs-amfd open5gs-smfd lab-upf2 lab-smf2 lab-upf3 lab-smf3; do
  systemctl is-active --quiet "$s" || fail "$s is not running."
done

say "4. Speed limits"
cat > /usr/local/sbin/lab-limit <<LIMITSH
#!/bin/sh
# lab-limit on | off      the visitor limit ($VISITOR_LIMIT Mbit/s)
# lab-limit staff         sets the staff limit ($STAFF_LIMIT Mbit/s), which is always on
# lab-limit status
put() {  # port, Mbit
  tc qdisc replace dev "\$1" root tbf rate "\$2mbit" burst 32k latency 100ms
  tc qdisc del dev "\$1" ingress 2>/dev/null
  tc qdisc add dev "\$1" handle ffff: ingress
  tc filter add dev "\$1" parent ffff: matchall action police rate "\$2mbit" burst 64k drop
}
case "\$1" in
  on) put ogstun2 $VISITOR_LIMIT ;;
  off)
    tc qdisc del dev ogstun2 root 2>/dev/null
    tc qdisc del dev ogstun2 ingress 2>/dev/null
    true ;;
  staff) put ogstun3 $STAFF_LIMIT ;;
  status) tc qdisc show dev ogstun2; tc qdisc show dev ogstun3 ;;
  *) echo "Use: lab-limit on | off | staff | status"; exit 1 ;;
esac
LIMITSH
chmod +x /usr/local/sbin/lab-limit
cat > /etc/systemd/system/lab-limit.service <<'UNIT'
[Unit]
Description=5G lab speed limits for guests and staff
After=systemd-networkd.service lab-upf2.service lab-upf3.service
[Service]
Type=oneshot
ExecStartPre=/bin/sleep 3
ExecStart=/usr/local/sbin/lab-limit on
ExecStart=/usr/local/sbin/lab-limit staff
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable lab-limit
systemctl restart lab-limit

say "5. Antenna and the three devices"
python3 - <<PY
import yaml
base = '$UDIR/config'

def load(name):
    with open(f'{base}/{name}.yaml') as f:
        return yaml.safe_load(f)

def save(name, data):
    with open(f'{base}/{name}.yaml', 'w') as f:
        yaml.safe_dump(data, f, sort_keys=False)

gnb = load('lab-gnb')
gnb['slices'] = [{'sst': 2}, {'sst': 1, 'sd': 1}, {'sst': 1, 'sd': 2}]
save('lab-gnb', gnb)

ue = load('lab-ue1')
devices = ((1, '$IMSI1', 'internet', 2, None), (2, '$IMSI2', 'visitors', 1, 2), (3, '$IMSI3', 'staff', 1, 1))
for n, imsi, dnn, sst, sd in devices:
    def slice_id():
        return {'sst': sst, 'sd': sd} if sd else {'sst': sst}
    ue['supi'] = 'imsi-' + imsi
    ue['imei'] = '35693803564380%d' % (n - 1) if n < 3 else '356938035643829'
    ue['imeiSv'] = '437081612581615%d' % n if n < 3 else '4370816125816153'
    ue['nsNamePrefix'] = 'dev%d' % n
    ue['sessions'] = [{'type': 'IPv4', 'apn': dnn, 'slice': slice_id()}]
    ue['configured-nssai'] = [slice_id()]
    ue['default-nssai'] = [slice_id()]
    save('lab-ue%d' % n, ue)
PY
for n in 2 3; do
  [ "$n" = 2 ] && WHO="visitor phone" || WHO="staff tablet"
  cat > /etc/systemd/system/lab-ue$n.service <<UNIT
[Unit]
Description=5G lab fake device $n ($WHO)
After=lab-ue1.service
[Service]
ExecStartPre=/bin/sleep $((2 + n * 6))
ExecStart=$UDIR/build/nr-ue -c $UDIR/config/lab-ue$n.yaml
Restart=always
RestartSec=5
[Install]
WantedBy=multi-user.target
UNIT
done
# Speed test servers. 1, 2 and 5 are for the tests. 3, 4 and 6 are for the live screen.
for pair in "1 10.45.0.1" "2 10.46.0.1" "3 10.45.0.1" "4 10.46.0.1" "5 10.47.0.1" "6 10.47.0.1"; do
  set -- $pair
  cat > /etc/systemd/system/lab-iperf$1.service <<UNIT
[Unit]
Description=5G lab speed test server $1
After=network-online.target
StartLimitIntervalSec=0
[Service]
ExecStart=$(command -v iperf3) -s -B $2 -p 520$1
Restart=always
RestartSec=3
[Install]
WantedBy=multi-user.target
UNIT
done
cat > /usr/local/sbin/lab-alive <<'ALIVE'
#!/bin/bash
# Says yes (exit 0) when all three devices get answers from their own core port.
export LC_ALL=C
for pair in "dev1 10.45.0.1" "dev2 10.46.0.1" "dev3 10.47.0.1"; do
  set -- $pair
  ns=$(ip netns list | awk -v p="^$1-" '$1 ~ p {print $1; exit}')
  [ -n "$ns" ] && ip netns exec "$ns" ping -c 2 -W 2 "$2" >/dev/null 2>&1 || exit 1
done
ALIVE
chmod +x /usr/local/sbin/lab-alive
systemctl daemon-reload
systemctl enable lab-ue2 lab-ue3 lab-iperf{1,2,3,4,5,6}
systemctl restart lab-iperf{1,2,3,4,5,6}
systemctl stop lab-ue3 lab-ue2 lab-ue1
systemctl restart lab-gnb
sleep 3
systemctl restart lab-ue1 lab-ue2 lab-ue3

say "6. Check the three devices"
find_dev() {  # $1 = name start, $2 = address start. Sets NS and ADDR.
  NS=""; ADDR=""
  for i in $(seq 1 60); do
    NS=$(ip netns list | awk -v p="^$1-" '$1 ~ p {print $1; exit}')
    if [ -n "$NS" ]; then
      ADDR=$(ip netns exec "$NS" ip -4 -o addr show | awk -v a="$2" 'index($4, a) == 1 {split($4, x, "/"); print x[1]; exit}')
      [ -n "$ADDR" ] && return 0
    fi
    sleep 2
  done
  fail "Device $1 did not get an address starting with $2"
}
find_dev dev1 10.45.; NS1=$NS; echo "Heart monitor address: $ADDR"
find_dev dev2 10.46.; NS2=$NS; echo "Visitor phone address: $ADDR"
find_dev dev3 10.47.; NS3=$NS; echo "Staff tablet address:  $ADDR"
sleep 3
for ns in "$NS1" "$NS2" "$NS3"; do
  ip netns exec "$ns" ping -c 3 -W 3 8.8.8.8 >/dev/null ||
    ip netns exec "$ns" curl -sS -m 15 -o /dev/null http://1.1.1.1 ||
    fail "A device cannot reach the internet ($ns)."
done
echo "All three devices reach the internet."
cat > /usr/local/sbin/lab-apart <<'APART'
#!/bin/bash
# Checks that every device answers the core, and that no device can reach a device in another slice.
export LC_ALL=C
declare -A NS IP
for n in 1 2 3; do
  NS[$n]=$(ip netns list | awk -v p="^dev$n-" '$1 ~ p {print $1; exit}')
  IP[$n]=$(ip -n "${NS[$n]}" -4 -o addr show | awk '/uesimtun/ {split($4, x, "/"); print x[1]; exit}')
  ping -c 2 -W 2 "${IP[$n]}" >/dev/null || { echo "FAILED: device $n does not answer the core."; exit 1; }
done
for a in 1 2 3; do
  for b in 1 2 3; do
    [ "$a" = "$b" ] && continue
    if ip netns exec "${NS[$a]}" ping -c 2 -W 1 "${IP[$b]}" >/dev/null 2>&1; then
      echo "FAILED: device $a can reach device $b in another slice."; exit 1
    fi
  done
done
echo "SEPARATE: no slice can reach another slice (6 of 6 checks)."
APART
chmod +x /usr/local/sbin/lab-apart
/usr/local/sbin/lab-apart || fail "The slices are not separate."

say "7. Check the speed limits"
speed() {  # $1 name space, $2 server, $3 port: download speed in Mbit per second
  ip netns exec "$1" timeout 60 iperf3 -c "$2" -p "$3" -R -t 8 -J |
    python3 -c 'import json,sys; print("%.1f" % (json.load(sys.stdin)["end"]["sum_received"]["bits_per_second"]/1e6))'
}
V=$(speed "$NS2" 10.46.0.1 5202) || fail "The speed test on the guest slice did not run."
S=$(speed "$NS3" 10.47.0.1 5205) || fail "The speed test on the staff slice did not run."
echo "Visitor phone: $V Mbit/s, limit $VISITOR_LIMIT"
echo "Staff tablet:  $S Mbit/s, limit $STAFF_LIMIT"
awk -v v="$V" -v s="$S" -v a="$VISITOR_LIMIT" -v b="$STAFF_LIMIT" \
  'BEGIN { exit !(v > 0 && v <= a * 1.3 && s > 0 && s <= b * 1.3) }' || fail "A speed limit did not hold."

say "DONE. Three slices work and both limits hold."
