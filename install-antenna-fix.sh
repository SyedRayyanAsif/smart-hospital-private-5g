#!/bin/bash
# Runs INSIDE the virtual machine, after install-5g.sh. Use: sudo bash install-antenna-fix.sh
# UERANSIM drops a device after 2 seconds of silence, and a dropped device often cannot come back.
# A busy laptop can pause the machine that long. This makes both sides wait 20 seconds, and not count
# time when the program itself was paused. Safe to run again.
set -euo pipefail
export LC_ALL=C
trap 'echo "FAILED at line $LINENO"' ERR
UDIR=/opt/UERANSIM
[ "$(id -u)" = 0 ] || { echo "Run with sudo."; exit 1; }
[ -d "$UDIR/src" ] || { echo "FAILED: run setup-core.sh first."; exit 1; }
if [ -f "$UDIR/build/.patient" ]; then echo "The antenna fix is already in place."; exit 0; fi
python3 - "$UDIR/src" <<'PY'
import sys
for side, seen in (('ue', 'm_cells'), ('gnb', 'm_ueMap')):
    path = f'{sys.argv[1]}/{side}/rls/udp_task.cpp'
    text = open(path).read()
    if 'PATIENT' in text:
        continue
    for old, new in (
        ('HEARTBEAT_THRESHOLD = 2000;', 'HEARTBEAT_THRESHOLD = 20000; // PATIENT: was 2000.'),
        ('        m_lastLoop = current;\n',
         '        // PATIENT: if this program was paused, the silence is not the fault of the other side.\n'
         '        if (current - m_lastLoop > 3 * LOOP_PERIOD)\n'
         f'            for (auto &item : {seen})\n'
         '                item.second.lastSeen = current;\n'
         '        m_lastLoop = current;\n')):
        assert text.count(old) == 1, (path, old)
        text = text.replace(old, new)
    open(path, 'w').write(text)
PY
echo "Building the antenna and device programs again. This can take 10 minutes."
cd "$UDIR"
rm -rf /opt/lab-old-build
cp -a build /opt/lab-old-build   # the working programs, put back if the build fails
if ! make JOBS=2 > /tmp/lab-build.log 2>&1 || [ ! -x build/nr-ue ] || [ ! -x build/nr-gnb ]; then
  tail -n 30 /tmp/lab-build.log
  rm -rf build
  cp -a /opt/lab-old-build build
  echo "FAILED: the build did not work. The old programs are back."
  exit 1
fi
touch "$UDIR/build/.patient"
echo "DONE. The antenna fix is in place."
