#!/bin/bash
# Keep board-specific service policy independent of Debian/AUR package versions.
set -euo pipefail
target=${1:?target root filesystem}
install -d "$target/etc/systemd/system" "$target/etc/sysusers.d" "$target/etc/modules-load.d"
cat > "$target/etc/sysusers.d/fastrpc.conf" <<'CONF'
u fastrpc - "FastRPC" /var/lib/fastrpc
CONF
printf '%s\n' fastrpc > "$target/etc/modules-load.d/zhiyu-fastrpc.conf"
for pd in rootpd sensorspd; do
    extra=
    [[ $pd != sensorspd ]] || extra=' -s'
    cat > "$target/etc/systemd/system/hexagonrpcd-adsp-$pd.service" <<UNIT
[Unit]
Description=Zhiyu FastRPC ADSP $pd
After=systemd-modules-load.service systemd-tmpfiles-setup.service
ConditionPathExists=!/dev/fastrpc-sdsp
ConditionPathExists=/dev/fastrpc-adsp
Conflicts=suspend.target
Before=suspend.target

[Service]
User=fastrpc
Group=fastrpc
ExecStart=/usr/bin/hexagonrpcd -f /dev/fastrpc-adsp -d adsp$extra
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT
done
