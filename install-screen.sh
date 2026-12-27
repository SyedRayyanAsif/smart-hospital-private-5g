#!/bin/bash
# Runs INSIDE the virtual machine, after install-charts.sh. Use: sudo bash install-screen.sh
# Installs the live screen from the folder live-screen next to this file. Safe to run again.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l NEEDRESTART_SUSPEND=1 LC_ALL=C
APT="apt-get -y -q -o DPkg::Lock::Timeout=600"
HERE="$(cd "$(dirname "$0")" && pwd)"

say()  { echo; echo "== $* =="; }
fail() { echo "FAILED: $*"; journalctl -u lab-screen -n 40 --no-pager 2>/dev/null || true; exit 1; }
trap 'echo "FAILED at line $LINENO"' ERR
[ "$(id -u)" = 0 ] || { echo "Run with sudo."; exit 1; }
[ -x /usr/local/sbin/lab-reset ] && [ -x /usr/local/sbin/lab-alive ] || { echo "FAILED: run setup-three-slices.sh first."; exit 1; }
[ -f "$HERE/live-screen/server.js" ] || { echo "FAILED: the folder live-screen is missing."; exit 1; }

say "1. Node.js"
if ! command -v node >/dev/null; then
  for i in $(seq 1 30); do $APT update && break; [ "$i" = 30 ] && fail "Cannot update the package lists."; sleep 10; done
  $APT install --no-install-recommends nodejs
fi
echo "Node.js $(node -v)"

say "2. Live screen"
rm -rf /opt/lab-screen
mkdir -p /opt/lab-screen
cp -r "$HERE/live-screen/server.js" "$HERE/live-screen/public" /opt/lab-screen/
cat > /etc/systemd/system/lab-screen.service <<UNIT
[Unit]
Description=5G lab live screen
After=network-online.target lab-ue3.service
[Service]
ExecStart=$(command -v node) /opt/lab-screen/server.js
Restart=always
RestartSec=3
[Install]
WantedBy=multi-user.target
UNIT

cat > /usr/local/sbin/lab-ready <<'READY'
#!/bin/bash
# Makes sure all three devices have the network and all limits are on. Repairs the network if needed.
export LC_ALL=C
/usr/local/sbin/lab-radio on
/usr/local/sbin/lab-limit on
/usr/local/sbin/lab-limit staff
if /usr/local/sbin/lab-alive; then
  echo "All three devices are connected."
else
  echo "The devices lost the network. Restarting it (about 1 minute)."
  /usr/local/sbin/lab-reset && echo "All three devices are connected." || exit 1
fi

/usr/local/sbin/lab-charts-fix || exit 1
READY
chmod +x /usr/local/sbin/lab-ready
systemctl daemon-reload
systemctl enable lab-screen
systemctl restart lab-screen
for i in $(seq 1 30); do
  curl -fs http://127.0.0.1:8080/ >/dev/null 2>&1 && break
  [ "$i" = 30 ] && fail "The live screen did not start."
  sleep 1
done
say "DONE. The live screen runs."
