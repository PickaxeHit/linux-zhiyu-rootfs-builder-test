#!/usr/bin/env bash
set -eo pipefail

MIRROR=http://deb.debian.org/debian
[[ "$USERNAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || { echo "invalid username"; exit 1; }
[[ "$HOST_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] || { echo "invalid hostname"; exit 1; }
if ! [[ "$PACKAGE_REPOSITORY" =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$ ]] ||
  [[ "${PACKAGE_REPOSITORY#*/}" = . || "${PACKAGE_REPOSITORY#*/}" = .. ]]; then
  echo "Invalid package repository. Use owner/repo." >&2
  exit 1
fi
PACKAGE_REPO_BASE="https://github.com/$PACKAGE_REPOSITORY/releases/download/repo-apt"

T="$PWD/target"
mkdir -p "$T"
# Root owned from the start: the package maintainer scripts and
# systemd-tmpfiles both refuse to work under a non-root owned "/".
sudo chown root:root "$T"

# ---- 1. debootstrap ----
# mmdebstrap rather than debootstrap: it knows every suite without
# needing a script per codename and it handles usrmerge, so forky/sid
# work with whatever debootstrap the runner happens to ship.
sudo mmdebstrap --arch=arm64 --variant=apt \
  --components=main,contrib,non-free,non-free-firmware \
  --include=systemd,systemd-sysv,dbus,ca-certificates,locales,apt-utils,sudo \
  "$RELEASE" "$T" "$MIRROR"

sudo mount --bind /dev "$T/dev"
sudo mount -t proc proc "$T/proc"
sudo mount -t sysfs sysfs "$T/sys"
sudo cp -L /etc/resolv.conf "$T/etc/resolv.conf"
trap 'sudo umount -R "$T/dev" "$T/proc" "$T/sys" 2>/dev/null || true' EXIT

ch() { sudo chroot "$T" /usr/bin/env -i HOME=/root TERM=dumb \
         PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin DEBIAN_FRONTEND=noninteractive "$@"; }

cat <<EOF | sudo tee "$T/etc/apt/sources.list" >/dev/null
deb $MIRROR $RELEASE main contrib non-free non-free-firmware
EOF
if [ "$RELEASE" = "trixie" ]; then
  echo "deb $MIRROR $RELEASE-updates main contrib non-free non-free-firmware" |
    sudo tee -a "$T/etc/apt/sources.list" >/dev/null
  echo "deb http://security.debian.org/debian-security $RELEASE-security main contrib non-free non-free-firmware" |
    sudo tee -a "$T/etc/apt/sources.list" >/dev/null
fi
ch apt-get update

# ---- 2. base system ----
ch apt-get install -y --no-install-recommends \
  sudo curl git vim bash openssh-server kmod less man-db tzdata \
  passwd pciutils usbutils iproute2 iputils-ping rfkill

# ---- 3. application layer ----
# mesa-vulkan-drivers carries freedreno's Turnip and mesa-opencl-icd
# rusticl: without them vulkaninfo has no ICD and clinfo no platform.
APPS="qbootctl
      wireless-regdb wpasupplicant iw rfkill alsa-ucm-conf
      vainfo systemd-timesyncd xz-utils
      libgl1-mesa-dri mesa-vulkan-drivers mesa-opencl-icd clinfo
      pipewire pipewire-pulse wireplumber alsa-utils
      libva2 libva-drm2 libdrm2 libgbm1
      network-manager bluetooth bluez
      fonts-noto-core fonts-noto-cjk fonts-noto-color-emoji
      tesseract-ocr-eng tesseract-ocr-chi-sim"

# The desktop itself comes from the distribution's metapackages, with
# their Recommends: that is how Arch's plasma-meta behaves too, and it
# is what brings systemsettings, plasma-nm, plasma-pa, powerdevil and
# kscreen.  Keeping --no-install-recommends for the rest of the list
# keeps the support packages predictable.
DM_UNIT=""
case "$DESKTOP" in
  kde)
    # kde-standard's Recommends can pull in SDDM. Resolve the greeter in
    # the same APT transaction so only the chosen unit claims the alias.
    if ch apt-cache show plasma-login-manager >/dev/null 2>&1; then
      DESKTOP_PKGS="kde-standard plasma-login-manager sddm-"
      DM_UNIT=plasmalogin
    else
      DESKTOP_PKGS="kde-standard sddm"
      DM_UNIT=sddm
    fi
    ;;
  gnome)
    # gnome alone does not pull the Adwaita icon theme or Cantarell:
    # without them the shell has no symbolic icons (missing arrows,
    # missing panel icons) and falls back to an ugly font.
    DM_UNIT=gdm3
    DESKTOP_PKGS="gnome gdm3 adwaita-icon-theme fonts-cantarell
                  fonts-dejavu-core gnome-themes-extra" ;;
  plasmamobile)
    # plasma-mobile pulls the shell and the mobile settings client;
    # the applications a tablet needs are listed explicitly.
    DM_UNIT=sddm
    DESKTOP_PKGS="plasma-mobile sddm
                  angelfish dolphin konsole kate okular gwenview
                  ark kalk kclock discover
                  breeze-icon-theme upower" ;;
  none) DESKTOP_PKGS="" ;;
  *) echo "bad desktop"; exit 1 ;;
esac
ch apt-get install -y --no-install-recommends $APPS
[ -z "$DESKTOP_PKGS" ] || ch apt-get install -y $DESKTOP_PKGS

# The board's userspace (freedreno/msm) wants mesa 26 or newer.
# forky and sid already have it; trixie's main has 25.x, so pull
# mesa from backports there.
if [ "$RELEASE" = "trixie" ]; then
  echo "deb $MIRROR trixie-backports main contrib non-free non-free-firmware" |
    sudo tee -a "$T/etc/apt/sources.list" >/dev/null
  ch apt-get update
  ch apt-get install -y --no-install-recommends -t trixie-backports \
    libgl1-mesa-dri mesa-vulkan-drivers libegl-mesa0 libglx-mesa0 libgbm1 qcom-va-driver
else
  ch apt-get install -y --no-install-recommends qcom-va-driver
fi
MESA_VER=$(ch dpkg-query -W -f='${Version}' libgl1-mesa-dri 2>/dev/null || true)
echo "mesa (libgl1-mesa-dri): $MESA_VER"
case "$MESA_VER" in
  2[6-9].*|[3-9][0-9].*) ;;
  *) echo "::error::mesa $MESA_VER is older than 26"; exit 1 ;;
esac

# ---- 4. configure ----
sudo sed -i -E 's/^# *(en_US\.UTF-8|zh_CN\.UTF-8)/\1/' "$T/etc/locale.gen"
ch locale-gen
echo 'LANG=zh_CN.UTF-8' | sudo tee "$T/etc/locale.conf" >/dev/null
echo "$HOST_NAME" | sudo tee "$T/etc/hostname" >/dev/null
# Identify the tablet form factor even when the kernel runs under Gunyah.
printf 'CHASSIS=tablet\n' | sudo tee "$T/etc/machine-info" >/dev/null
printf '127.0.0.1\tlocalhost\n127.0.1.1\t%s\n' "$HOST_NAME" | sudo tee "$T/etc/hosts" >/dev/null
sudo ln -sf /usr/share/zoneinfo/Asia/Shanghai "$T/etc/localtime"

# Keep video/render for headless hardware access; logind grants input/audio access.
ch useradd -m -G sudo,video,render -s /bin/bash "$USERNAME"
[[ $(ch getent passwd "$USERNAME" | cut -d: -f7) == /bin/bash ]]
ch test -x /bin/bash
printf '%s:%s\n' "$USERNAME" "$PASSWORD" | ch chpasswd
echo '%sudo ALL=(ALL:ALL) ALL' | sudo tee "$T/etc/sudoers.d/10-sudo" >/dev/null
sudo chmod 440 "$T/etc/sudoers.d/10-sudo"
ch systemctl enable NetworkManager bluetooth ssh
if [ -n "$DM_UNIT" ]; then
  ch systemctl enable "$DM_UNIT.service"
fi

# A 12.7 inch screen is not a handset: the Plasma Mobile session
# script hardcodes the phone form factor, so ask for tablet.  Its
# shell metadata does not restrict form factors.
if [ "$DESKTOP" = plasmamobile ]; then
  # Neither plasma-mobile nor the look-and-feel sets an icon theme
  # on this image, so everything falls back to hicolor and every
  # symbolic icon (keyboard Enter/Caps, arrows, panel) is blank.
  sudo install -Dm644 /dev/stdin "$T/etc/xdg/kdeglobals" >/dev/null <<EOF
[Icons]
Theme=breeze

[KDE]
LookAndFeelPackage=org.kde.breeze.mobile
EOF
  sudo install -d "$T/etc/sddm.conf.d"
  printf '[Autologin]\nUser=%s\nSession=plasma-mobile\nRelogin=true\n' "$USERNAME" |
    sudo tee "$T/etc/sddm.conf.d/10-autologin.conf" >/dev/null
fi
if [ "$DESKTOP" = plasmamobile ] && [ -f "$T/usr/bin/startplasmamobile" ]; then
  sudo sed -i 's/^export PLASMA_PLATFORM=.*/export PLASMA_PLATFORM=tablet/' \
    "$T/usr/bin/startplasmamobile"
  # The mobile lock screen asks for a PIN that nobody has set.
  sudo install -Dm644 /dev/stdin "$T/etc/xdg/kscreenlockerrc" >/dev/null <<'EOF'
[Daemon]
Autolock=false
LockOnResume=false
EOF
fi

ch systemctl set-default graphical.target
# sshd is how a headless board is reached at all.  Debian's
# sshd.service is a symlink to ssh.service and systemd refuses to
# enable a "linked" unit.
ch systemctl enable ssh

printf 'deb [arch=arm64 trusted=yes] %s ./\n' "$PACKAGE_REPO_BASE" |
  sudo tee "$T/etc/apt/sources.list.d/zhiyu.list" >/dev/null
ch apt-get update
# Match the official camera library ABI, not the suite name.
camera_abi=
for abi in 0.8 0.7; do
    if ch apt-cache show "libcamera$abi" 2>/dev/null | grep '^Package: ' >/dev/null; then
        camera_abi=$abi
        break
    fi
done
[[ -n "$camera_abi" ]] || { echo 'Unsupported Debian libcamera ABI' >&2; exit 1; }
ch apt-get install -y --no-install-recommends \
  linux-zhiyu-modules linux-zhiyu-headers linux-zhiyu-firmware \
  "libcamera-zhiyu=$camera_abi.*" zhiyu-sensord linux-zhiyu-images \
  sensh hexagonrpcd qrtr-tools
ch systemctl enable zhiyu-sensord

# ---- 5. configure the distro-provided FastRPC daemon ----
# Debian ships /usr/bin/hexagonrpcd as a shell wrapper. Use its actual
# daemon for explicit board-specific arguments and dependency checks.
sudo bash scripts/install-fastrpc-units.sh "$T" /usr/libexec/hexagonrpc/hexagonrpcd
# Debian's generic CHRE service would compete with the two Zhiyu PDs.
ch systemctl mask hexagonrpcd.service hexagonrpcd-suspend.service hexagonrpcd-resume.service
ch systemd-sysusers
ch install -d -o fastrpc -g fastrpc -m 755 /usr/share/qcom/sensors/registry
ch systemctl enable hexagonrpcd-adsp-rootpd hexagonrpcd-adsp-sensorspd

# ---- 6. boot slot marking ----
# Trigger the packaged service from udev and wait for both slot links.
ch systemctl disable qbootctl.service
sudo install -Dm644 /dev/stdin "$T/etc/udev/rules.d/90-zhiyu-qbootctl.rules" <<'EOF'
SUBSYSTEM=="block", ENV{DEVTYPE}=="partition", ENV{ID_PART_ENTRY_SCHEME}=="gpt", ENV{ID_PART_ENTRY_NAME}=="boot_b", TAG+="systemd", ENV{SYSTEMD_WANTS}+="qbootctl.service"
EOF
sudo install -Dm644 /dev/stdin "$T/etc/systemd/system/qbootctl.service.d/10-zhiyu.conf" <<'EOF'
[Unit]
ConditionPathExistsGlob=
Requires=dev-disk-by\x2dpartlabel-boot_a.device dev-disk-by\x2dpartlabel-boot_b.device
Requisite=multi-user.target
After=multi-user.target dev-disk-by\x2dpartlabel-boot_a.device dev-disk-by\x2dpartlabel-boot_b.device
EOF

# ---- 7. verify ----
ch systemctl is-enabled NetworkManager bluetooth || true
if [ -n "$DM_UNIT" ]; then
  ch systemctl is-enabled "$DM_UNIT.service"
  dm_target=$(ch readlink -e /etc/systemd/system/display-manager.service)
  expected_dm=$(ch readlink -e "/usr/lib/systemd/system/$DM_UNIT.service")
  if [ "$dm_target" != "$expected_dm" ]; then
    echo "::error::display-manager.service points to $dm_target, expected $expected_dm"
    exit 1
  fi
fi
ch systemctl get-default
ch dpkg-query -W --showformat='${Package} ${Version}\n' qbootctl qcom-va-driver sensh hexagonrpcd qrtr-tools libcamera-zhiyu zhiyu-sensord
ch bash -ec '
  test -x /usr/bin/hexagonrpcd
  /bin/sh -n /usr/bin/hexagonrpcd
  for binary in /usr/bin/sensh /usr/libexec/hexagonrpc/hexagonrpcd /usr/bin/qbootctl /usr/bin/zhiyu-sensord; do
    test -x "$binary"
    printf "Checking %s\n" "$binary"
    deps=$(ldd "$binary" 2>&1) || { echo "$deps" >&2; exit 1; }
    printf "%s\n" "$deps"
    if grep -q "not found" <<< "$deps"; then exit 1; fi
  done
'
# Debian's libva looks in /usr/lib/<triplet>/dri; find avoids the
# ls exit status of a directory that does not exist (set -o pipefail).
find "$T/usr/lib" -name '*_drv_video.so' 2>/dev/null | head || true
ls -ld "$T/usr/share/alsa/ucm2/conf.d/sm8750" || echo "::warning::UCM profile missing in the image"
find "$T/usr/lib/firmware" -type f | wc -l
md5sum "$T/usr/lib/firmware/qcom/sm8750/sm8750-tplg.bin"
stat -c '%u:%g %n' "$T" "$T/etc" "$T/tmp"

# Debian has no systemd-resolved (it is a separate package there and
# nothing symlinks /etc/resolv.conf to its stub, unlike Arch), so
# there is nothing to enable: NetworkManager writes resolv.conf.
# The PMIC RTC (rtc-pm8xxx) works and sets the clock at boot, but
# nothing corrects it: without NTP the image keeps whatever stale
# value the RTC had.  timesyncd also writes the time back.
ch systemctl enable systemd-timesyncd
# libcamera's software ISP (the Debayer used by the simple
# pipeline) needs a dma-buf heap.  The kernel exposes
# /dev/dma_heap/* as 0600 root:root, which locks the desktop user
# out ("Could not open any dma-buf provider"), so every GStreamer /
# QtMultimedia camera client fails while libcamera's raw capture
# still works. The firmware package provides the board DMA/LED/V4L
# udev rules.
# ---- 8. cleanup ----
# Unmount the chroot pseudo filesystems before measuring the tree:
# du would otherwise walk /proc of the runner and return 1, which
# set -e turns into a failed job after everything else succeeded.
sudo umount -R "$T/proc" 2>/dev/null || true
sudo umount -R "$T/sys" 2>/dev/null || true
sudo umount -R "$T/dev" 2>/dev/null || true
trap - EXIT
sudo rm -f "$T/etc/resolv.conf"
ch apt-get clean
sudo rm -rf "$T/var/lib/apt/lists"/* "$T/var/log/apt"/* || true
: | sudo tee "$T/etc/machine-id" >/dev/null
sudo du -sh "$T" 2>/dev/null || true

# Pack the finished rootfs.
OUT="debian-${RELEASE}-aarch64-${DESKTOP}-rootfs.tar.xz"
sudo chown root:root target
sudo tar --numeric-owner --xattrs --acls -C target -I 'xz -9e -T0' -cpf "$OUT" .
sudo chown "$USER" "$OUT"
sha256sum "$OUT" | tee "$OUT.sha256"
ls -lh "$OUT"
