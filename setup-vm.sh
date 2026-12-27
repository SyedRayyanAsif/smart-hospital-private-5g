#!/bin/bash
# Builds the 5G lab virtual machine on an Intel Mac (macOS Monterey).
# Installs VirtualBox 7.0.26, creates an Ubuntu 22.04 VM named 5g-lab and checks SSH.
# Safe to run again: finished steps are skipped.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
LOG="$HERE/setup-log.txt"
WORK="$HOME/Downloads/5g-lab"
VM="5g-lab"
VMDIR="$WORK/vm"
KEY="$HOME/.ssh/5g_lab_key"
SERIAL="$WORK/serial.log"
PORT=2222

VBOX_DMG="VirtualBox-7.0.26-168464-OSX.dmg"
VBOX_URL="https://download.virtualbox.org/virtualbox/7.0.26/$VBOX_DMG"
VBOX_SHA="daeeb5a029f334861d674b34674f468db0cdd1abbbcf83e267d65ab16facb8af"
UB_URL="https://cloud-images.ubuntu.com/jammy/current"
UB_IMG="jammy-server-cloudimg-amd64.vmdk"

mkdir -p "$WORK"
exec > >(tee -a "$LOG") 2>&1

say()  { echo; echo "== $* =="; }
fail() { echo "FAILED: $*"; exit 1; }
trap 'echo "FAILED at line $LINENO"' ERR

say "Run started $(date)"

say "1. Check this Mac"
MEM_GB=$(( $(sysctl -n hw.memsize) / 1073741824 ))
FREE_GB=$(df -g "$HOME" | awk 'NR==2 {print $4}')
echo "macOS $(sw_vers -productVersion), memory ${MEM_GB} GB, free disk ${FREE_GB} GB, processors $(sysctl -n hw.ncpu)"
[ "$MEM_GB" -ge 8 ] || fail "Less than 8 GB memory. Use a teammate's laptop for the virtual machine."

# download URL FILE SHA256
download() {
  if [ -f "$2" ] && [ "$(shasum -a 256 "$2" | awk '{print $1}')" = "$3" ]; then
    echo "Already downloaded: $(basename "$2")"
    return
  fi
  rm -f "$2"
  curl -fL --retry 3 --progress-bar -o "$2" "$1"
  [ "$(shasum -a 256 "$2" | awk '{print $1}')" = "$3" ] || fail "Damaged download: $(basename "$2")"
}

find_vbox() {
  if [ -x /usr/local/bin/VBoxManage ]; then echo /usr/local/bin/VBoxManage
  elif [ -x /Applications/VirtualBox.app/Contents/MacOS/VBoxManage ]; then
    echo /Applications/VirtualBox.app/Contents/MacOS/VBoxManage
  fi
}

say "2. VirtualBox"
VBOX="$(find_vbox)"
if [ -z "$VBOX" ]; then
  [ "$FREE_GB" -ge 30 ] || fail "Need 30 GB free disk, found ${FREE_GB} GB."
  download "$VBOX_URL" "$WORK/$VBOX_DMG" "$VBOX_SHA"
  MNT="$WORK/mnt"
  hdiutil attach "$WORK/$VBOX_DMG" -nobrowse -mountpoint "$MNT" >/dev/null
  echo "Type your Mac password now. You will not see the letters."
  sudo installer -pkg "$MNT/VirtualBox.pkg" -target /
  hdiutil detach "$MNT" >/dev/null || true
  VBOX="$(find_vbox)"
  [ -n "$VBOX" ] || fail "VirtualBox did not install."
fi
echo "VirtualBox $("$VBOX" --version)"

say "3. SSH key"
mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
[ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N "" -C "5g-lab" -f "$KEY"

say "4. Virtual machine"
if "$VBOX" showvminfo "$VM" >/dev/null 2>&1; then
  echo "Virtual machine $VM already exists."
else
  [ "$FREE_GB" -ge 30 ] || fail "Need 30 GB free disk, found ${FREE_GB} GB."
  SUM=$(curl -fsSL "$UB_URL/SHA256SUMS" | awk -v f="$UB_IMG" '$2 == f || $2 == "*" f {print $1}')
  [ -n "$SUM" ] || fail "No checksum found for the Ubuntu image."
  download "$UB_URL/$UB_IMG" "$WORK/$UB_IMG" "$SUM"

  mkdir -p "$VMDIR" "$WORK/seed"
  cat > "$WORK/seed/meta-data" <<EOF
instance-id: 5g-lab-1
local-hostname: 5g-lab
EOF
  cat > "$WORK/seed/user-data" <<EOF
#cloud-config
users:
  - name: lab
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    lock_passwd: true
    ssh_authorized_keys:
      - $(cat "$KEY.pub")
ssh_pwauth: false
EOF
  rm -f "$WORK/seed.iso"
  hdiutil makehybrid -iso -joliet -default-volume-name cidata -o "$WORK/seed.iso" "$WORK/seed" >/dev/null

  if [ ! -f "$VMDIR/disk.vdi" ]; then
    "$VBOX" clonemedium disk "$WORK/$UB_IMG" "$VMDIR/disk.vdi" --format VDI
  fi
  "$VBOX" modifymedium disk "$VMDIR/disk.vdi" --resize 25600

  "$VBOX" createvm --name "$VM" --ostype Ubuntu_64 --register
  "$VBOX" modifyvm "$VM" --memory 4096 --cpus 2 --ioapic on --graphicscontroller vmsvga --vram 16 \
    --nic1 nat --natpf1 "ssh,tcp,127.0.0.1,$PORT,,22" \
    --uart1 0x3F8 4 --uartmode1 file "$SERIAL"
  "$VBOX" storagectl "$VM" --name SATA --add sata --controller IntelAhci --portcount 2
  "$VBOX" storageattach "$VM" --storagectl SATA --port 0 --device 0 --type hdd --medium "$VMDIR/disk.vdi"
  "$VBOX" storageattach "$VM" --storagectl SATA --port 1 --device 0 --type dvddrive --medium "$WORK/seed.iso"
fi

say "5. Start and check"
if ! "$VBOX" list runningvms | grep -q "\"$VM\""; then
  "$VBOX" startvm "$VM" --type headless
fi
vm() {
  ssh -i "$KEY" -p "$PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o LogLevel=ERROR -o ConnectTimeout=5 -o BatchMode=yes lab@127.0.0.1 "$@"
}
echo "Waiting for Ubuntu to start. This can take a few minutes."
READY=no
for i in $(seq 1 90); do
  if vm true 2>/dev/null; then READY=yes; break; fi
  sleep 5
done
if [ "$READY" != yes ]; then
  echo "--- last lines of the virtual machine screen ---"
  tail -n 40 "$SERIAL" || true
  fail "The virtual machine did not answer."
fi
vm "cloud-init status --wait || true; lsb_release -ds; nproc; free -h; df -h /"

say "DONE. The virtual machine is ready."
