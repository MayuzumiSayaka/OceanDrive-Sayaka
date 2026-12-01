#!/bin/bash
set -euo pipefail
# Run as root from this source directory. Only a newly created image is formatted.
test "$(id -u)" = 0
image=/var/lib/ocean-drive-log-volume.img
storage=/var/lib/ocean-drive-logs
if ! id oceandrive-support >/dev/null 2>&1; then
    useradd --system --user-group --no-create-home --shell /usr/sbin/nologin oceandrive-support
fi
if [ ! -e "$image" ]; then
    python3 - <<'PY'
import os
path='/var/lib/ocean-drive-log-volume.img'
fd=os.open(path,os.O_CREAT|os.O_EXCL|os.O_WRONLY,0o600)
try: os.ftruncate(fd,10_000_000_000)
finally: os.close(fd)
PY
    mkfs.ext4 -q -F -m 0 -L OceanDriveLogs "$image"
else
    test -f "$image"
    test "$(stat -c %s "$image")" = 10000000000
    test "$(blkid -p -s LABEL -o value "$image")" = OceanDriveLogs
fi
install -d -m 700 "$storage"
if ! grep -Fq "$image $storage " /etc/fstab; then
    printf '%s %s ext4 loop,nofail,nosuid,nodev,noexec 0 0\n' "$image" "$storage" >> /etc/fstab
fi
systemctl daemon-reload
if ! mountpoint -q "$storage"; then mount "$storage"; fi
chown oceandrive-support:oceandrive-support "$storage"
chmod 700 "$storage"
install -d -m 755 /opt/ocean-drive-support
install -m 644 server.py /opt/ocean-drive-support/server.py
install -m 644 update-public-key.txt /opt/ocean-drive-support/update-public-key.txt
install -m 644 ocean-drive-support.service /etc/systemd/system/ocean-drive-support.service
python3 -c 'import cryptography'
systemctl daemon-reload
systemctl enable --now ocean-drive-support.service
systemctl restart ocean-drive-support.service
systemctl is-active ocean-drive-support.service
