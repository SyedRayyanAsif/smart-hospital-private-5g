#!/bin/bash
# Runs INSIDE Ubuntu 22.04 (the virtual machine). Use: sudo bash install-5g.sh
# Installs the 5G core (Open5GS) and UERANSIM, then connects the first fake device.
# Safe to run again.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a

IMSI=999700000000001
KEY=465B5CE8B199B49FAA5F0A2EE238A6BC
OPC=E8ED289DEBA952E4283B54E88E6183CA
UERANSIM_COMMIT=e22e057c6c460ccc5df0d8604b53f1e2dc0890c2
UDIR=/opt/UERANSIM
APT="apt-get -y -q -o DPkg::Lock::Timeout=600"

say()  { echo; echo "== $* =="; }
diag() {
  for s in open5gs-amfd open5gs-smfd open5gs-upfd lab-gnb lab-ue1; do
    echo "--- $s ---"; journalctl -u "$s" -n 25 --no-pager 2>/dev/null || true
  done
  for f in amf smf upf; do
    echo "--- $f.log ---"; tail -n 15 "/var/log/open5gs/$f.log" 2>/dev/null || true
  done
}
fail() { echo "FAILED: $*"; diag; exit 1; }
# Web address lookup can drop for a short time when the network restarts, so wait for it.
wait_dns() {
  for i in $(seq 1 60); do
    getent hosts github.com >/dev/null && getent hosts raw.githubusercontent.com >/dev/null && return 0
    [ "$i" = 30 ] && systemctl restart systemd-resolved
    sleep 2
  done
  resolvectl status || true
  fail "The virtual machine cannot look up web addresses."
}
trap 'echo "FAILED at line $LINENO"' ERR

[ "$(id -u)" = 0 ] || { echo "Run with sudo."; exit 1; }
. /etc/os-release
[ "$VERSION_ID" = "22.04" ] || { echo "FAILED: needs Ubuntu 22.04, found $VERSION_ID"; exit 1; }
grep -qw avx /proc/cpuinfo || { echo "FAILED: this processor shows no AVX, which the database needs."; exit 1; }

say "1. Basic tools"
$APT update
$APT install software-properties-common curl gnupg git make gcc g++ cmake libsctp-dev lksctp-tools iproute2 iptables iputils-ping
if ! modprobe sctp; then
  $APT install "linux-modules-extra-$(uname -r)"
  modprobe sctp
fi
echo sctp > /etc/modules-load.d/sctp.conf

say "2. Database (MongoDB 8.0)"
if ! command -v mongod >/dev/null; then
  curl -fsSL https://pgp.mongodb.com/server-8.0.asc | gpg --yes --dearmor -o /usr/share/keyrings/mongodb-server-8.0.gpg
  echo "deb [ arch=amd64 signed-by=/usr/share/keyrings/mongodb-server-8.0.gpg ] https://repo.mongodb.org/apt/ubuntu jammy/mongodb-org/8.0 multiverse" \
    > /etc/apt/sources.list.d/mongodb-org-8.0.list
  $APT update
  $APT install mongodb-org
fi
systemctl enable --now mongod
for i in $(seq 1 60); do
  mongosh --quiet --eval 'db.runCommand({ping:1})' >/dev/null 2>&1 && break
  [ "$i" = 60 ] && fail "The database did not start."
  sleep 2
done

say "3. 5G core (Open5GS)"
if ! command -v open5gs-amfd >/dev/null; then
  add-apt-repository -y ppa:open5gs/latest
  $APT update
  $APT install open5gs
fi
echo "Open5GS $(dpkg-query -W -f='${Version}' open5gs-amf)"

say "4. Internet access for devices"
cat > /usr/local/sbin/lab-nat.sh <<'EOF'
#!/bin/sh
sysctl -q -w net.ipv4.ip_forward=1
iptables -t nat -C POSTROUTING -s 10.45.0.0/16 ! -o ogstun -j MASQUERADE 2>/dev/null ||
  iptables -t nat -A POSTROUTING -s 10.45.0.0/16 ! -o ogstun -j MASQUERADE
EOF
chmod +x /usr/local/sbin/lab-nat.sh
cat > /etc/systemd/system/lab-nat.service <<'EOF'
[Unit]
Description=5G lab internet access
After=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/lab-nat.sh
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now lab-nat
# Restart the network only if the core port is not there yet.
ip -4 addr show ogstun 2>/dev/null | grep -q '10\.45\.0\.1' || systemctl restart systemd-networkd
for i in $(seq 1 30); do
  ip -4 addr show ogstun 2>/dev/null | grep -q '10\.45\.0\.1' && break
  [ "$i" = 30 ] && fail "The core network port (ogstun) is missing."
  sleep 1
done

say "5. SIM record for the first device"
wait_dns
DBCTL="$(command -v open5gs-dbctl || true)"
if [ -z "$DBCTL" ]; then
  curl -fsSL --retry 5 --retry-delay 3 --retry-all-errors https://raw.githubusercontent.com/open5gs/open5gs/main/misc/db/open5gs-dbctl -o /usr/local/bin/open5gs-dbctl
  chmod +x /usr/local/bin/open5gs-dbctl
  DBCTL=/usr/local/bin/open5gs-dbctl
fi
COUNT=$(mongosh open5gs --quiet --eval "db.subscribers.countDocuments({imsi:'$IMSI'})")
[ "$COUNT" = 0 ] && "$DBCTL" add "$IMSI" "$KEY" "$OPC"
COUNT=$(mongosh open5gs --quiet --eval "db.subscribers.countDocuments({imsi:'$IMSI'})")
[ "$COUNT" = 1 ] || fail "The SIM record was not saved."

for u in $(systemctl list-unit-files 'open5gs-*' --no-legend | awk '{print $1}'); do
  systemctl restart "$u"
done
sleep 5
for s in nrf scp amf smf upf ausf udm udr pcf nssf bsf; do
  systemctl is-active --quiet "open5gs-${s}d" || fail "open5gs-${s}d is not running."
done
echo "All 5G core parts are running."

say "6. Fake antenna and device (UERANSIM). Building takes several minutes."
if [ ! -x "$UDIR/build/nr-ue" ]; then
  mkdir -p "$UDIR"
  cd "$UDIR"
  [ -d .git ] || git init -q
  wait_dns
  for i in 1 2 3; do
    git fetch -q --depth 1 https://github.com/aligungr/UERANSIM.git "$UERANSIM_COMMIT" && break
    [ "$i" = 3 ] && fail "Could not download UERANSIM."
    sleep 5
  done
  git checkout -q -f FETCH_HEAD
  make JOBS=2
  cd - >/dev/null
fi
cp "$UDIR/config/open5gs-gnb.yaml" "$UDIR/config/lab-gnb.yaml"
# The device gets its own private network space, so its traffic must pass through the 5G core.
sed -e 's/^useNamespace:.*/useNamespace: true/' -e "s/^nsNamePrefix:.*/nsNamePrefix: 'dev1'/" \
  "$UDIR/config/open5gs-ue.yaml" > "$UDIR/config/lab-ue1.yaml"

cat > /etc/systemd/system/lab-gnb.service <<EOF
[Unit]
Description=5G lab fake antenna
After=open5gs-amfd.service open5gs-upfd.service
[Service]
ExecStart=$UDIR/build/nr-gnb -c $UDIR/config/lab-gnb.yaml
Restart=always
RestartSec=5
[Install]
WantedBy=multi-user.target
EOF
cat > /etc/systemd/system/lab-ue1.service <<EOF
[Unit]
Description=5G lab fake device 1
After=lab-gnb.service
[Service]
ExecStartPre=/bin/sleep 8
ExecStart=$UDIR/build/nr-ue -c $UDIR/config/lab-ue1.yaml
Restart=always
RestartSec=5
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable lab-gnb lab-ue1
systemctl restart lab-gnb
systemctl restart lab-ue1

say "7. Test the device"
NS=""
ADDR=""
for i in $(seq 1 45); do
  NS=$(ip netns list | awk '/^dev1-/{print $1; exit}')
  if [ -n "$NS" ]; then
    ADDR=$(ip netns exec "$NS" ip -4 -o addr show | awk '$4 ~ /^10\.45\./ {print $4; exit}')
    [ -n "$ADDR" ] && break
  fi
  sleep 2
done
[ -n "$ADDR" ] || fail "The device did not get an address from the 5G core."
echo "Device address: $ADDR"
echo "Device name space: $NS"
ip netns exec "$NS" ip route
sleep 2
if ip netns exec "$NS" ping -c 4 -W 3 8.8.8.8; then
  echo "Internet through 5G: ping works."
elif ip netns exec "$NS" curl -sS -m 15 -o /dev/null http://1.1.1.1; then
  echo "Internet through 5G: web works, ping does not."
else
  fail "The device has an address but cannot reach the internet."
fi

say "DONE. The 5G core runs and the first device reaches the internet."
