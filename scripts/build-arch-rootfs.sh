#!/usr/bin/env bash
set -eo pipefail

PORT_REPO=https://arch-linux-repo.drzee.net/arch
BOOTSTRAP_DIR=$PORT_REPO/tarballs/os/aarch64
PORT_KEY_URL=$PORT_REPO/extra/os/aarch64/public.key
# Published long key ID; optionally pin the full independently verified fingerprint.
PORT_KEY_ID=0CF25682E6BA0751
PORT_KEY_FINGERPRINT=${ARCH_PORT_KEY_FINGERPRINT:-}
if [[ -n "$PORT_KEY_FINGERPRINT" && ! "$PORT_KEY_FINGERPRINT" =~ ^[[:xdigit:]]{40}$ ]]; then
  echo 'ARCH_PORT_KEY_FINGERPRINT must be a full 40-hex fingerprint' >&2; exit 1
fi
# Accept a dated bootstrap override; otherwise choose the newest dated archive.
if [[ -n "${ARCH_PORT_BOOTSTRAP_DATE:-}" ]]; then
  [[ "$ARCH_PORT_BOOTSTRAP_DATE" =~ ^[0-9]{4}\.[0-9]{2}\.[0-9]{2}$ ]] || { echo 'Invalid bootstrap date' >&2; exit 1; }
  F="archlinux-bootstrap-${ARCH_PORT_BOOTSTRAP_DATE}-aarch64.tar.zst"
else
  F=$(curl -fsSL --retry 3 "$BOOTSTRAP_DIR/" | grep -oE 'archlinux-bootstrap-[0-9]{4}\.[0-9]{2}\.[0-9]{2}-aarch64\.tar\.zst' | LC_ALL=C sort -u | tail -n1)
  [[ -n "$F" ]] || { echo 'No dated Arch Port bootstrap found' >&2; exit 1; }
fi
TARBALL_URL=$BOOTSTRAP_DIR/$F
[[ "$USERNAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || { echo "invalid username"; exit 1; }
[[ "$HOST_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] || { echo "invalid hostname"; exit 1; }
if ! [[ "$PACKAGE_REPOSITORY" =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$ ]] ||
  [[ "${PACKAGE_REPOSITORY#*/}" = . || "${PACKAGE_REPOSITORY#*/}" = .. ]]; then
  echo "Invalid package repository. Use owner/repo." >&2
  exit 1
fi
PACKAGE_REPO_BASE="https://github.com/$PACKAGE_REPOSITORY/releases/download/repo-pacman"

B="$PWD/bootstrap"   # temporary Arch Port bootstrap environment
T="$PWD/target"      # the new system, installed with pacstrap
mkdir -p "$B" "$T"

# The target directory has to be root owned before anything runs inside
# it.  It used to be created by the runner (uid 1001), and both the
# pacman scriptlets in arch-chroot and systemd-tmpfiles at boot refuse
# to work under a non-root owned "/" ("Detected unsafe path transition
# / (owned by 1001) -> /etc"), which is why the packed image ended up
# with / owned by 1001, /tmp/.X11-unix never created and no Xwayland.
sudo chown root:root "$B" "$T"

# ---- 1. verify and extract the Arch Port bootstrap ----
download=$(mktemp -d)
cleanup() {
  sudo umount -R "$B" 2>/dev/null || sudo umount -Rl "$B" || true
  rm -rf "$download"
}
trap cleanup EXIT
mkdir -m 700 "$download/gnupg"
curl -fsSL --retry 3 "$PORT_KEY_URL" -o "$download/port.key"
curl -fsSL --retry 3 "$TARBALL_URL" -o "$download/$F"
curl -fsSL --retry 3 "$TARBALL_URL.sig" -o "$download/$F.sig"
key_info=$(gpg --batch --homedir "$download/gnupg" --with-colons --show-keys "$download/port.key")
[[ $(awk -F: '$1=="pub" {n++} END {print n+0}' <<< "$key_info") == 1 ]] || { echo 'Expected exactly one Port public key' >&2; exit 1; }
fingerprint=$(awk -F: '$1=="fpr" {print $10; exit}' <<< "$key_info")
[[ "$fingerprint" =~ ^[[:xdigit:]]{40}$ && "$fingerprint" == *"$PORT_KEY_ID" ]] || { echo "Unexpected Port signing key: $fingerprint" >&2; exit 1; }
if [[ -n "$PORT_KEY_FINGERPRINT" && "$fingerprint" != "${PORT_KEY_FINGERPRINT^^}" ]]; then
  echo 'Port signing key fingerprint mismatch' >&2; exit 1
fi
echo "Arch Port bootstrap: $TARBALL_URL; signing key: $fingerprint"
gpg --batch --homedir "$download/gnupg" --import "$download/port.key"
gpg --batch --homedir "$download/gnupg" --verify "$download/$F.sig" "$download/$F"
sudo bsdtar -xpf "$download/$F" -C "$B" --numeric-owner --strip-components=1
rm -f "$download/$F" "$download/$F.sig"
sudo mkdir -p "$B/mnt/target"
sudo mount --bind "$B" "$B"
sudo mount -t proc proc "$B/proc"
sudo mount --rbind /sys "$B/sys" && sudo mount --make-rslave "$B/sys"
sudo mount --rbind /dev "$B/dev" && sudo mount --make-rslave "$B/dev"
sudo mount -t tmpfs tmpfs "$B/run"
sudo mount -t tmpfs tmpfs "$B/tmp"
sudo mount --bind "$T" "$B/mnt/target"     # pacstrap needs a mountpoint
sudo rm -f "$B/etc/resolv.conf"
sudo cp -L /etc/resolv.conf "$B/etc/resolv.conf"

bc() { sudo chroot "$B" /usr/bin/env -i HOME=/root TERM=dumb \
         PATH=/usr/local/bin:/usr/bin LANG=C "$@"; }
c()  { bc arch-chroot /mnt/target "$@"; }   # run inside the new system

# Explicit repositories and signature policy; never inherit ALARM or unsigned Port packages.
sudo tee "$B/etc/pacman.conf" >/dev/null <<'EOF'
[options]
Architecture = auto
SigLevel = Required DatabaseOptional
LocalFileSigLevel = Optional
ParallelDownloads = 5

[core]
Server = https://arch-linux-repo.drzee.net/arch/$repo/os/$arch

[extra]
Server = https://arch-linux-repo.drzee.net/arch/$repo/os/$arch

[forge]
Server = https://arch-linux-repo.drzee.net/arch/$repo/os/$arch
EOF
if bc pacman -V | grep -qE 'Pacman v([7-9]|[1-9][0-9])\.'; then
  bc sed -i '/^\[options\]/a DisableSandbox' /etc/pacman.conf
fi
bc pacman-key --init
bc pacman-key --populate archlinux
sudo install -m 644 "$download/port.key" "$B/tmp/arch-port.key"
bc pacman-key --add /tmp/arch-port.key
bc pacman-key --lsign-key "$fingerprint"
# Keep upstream package signatures mandatory; the Port databases may be unsigned.
bc pacman-conf --repo-list | grep -Fx core
bc pacman-conf --repo-list | grep -Fx extra
bc pacman-conf --repo-list | grep -Fx forge
if bc pacman-conf --repo-list | grep -Eq '^(alarm|aur)$'; then
  echo 'Unexpected ALARM repository in bootstrap' >&2; exit 1
fi
bc pacman -Syu --noconfirm
bc pacman -S --needed --noconfirm arch-install-scripts base-devel git meson ninja linux-api-headers
# Fetch current AUR recipes; build in the disposable bootstrap, not the target.
sudo install -Dm755 scripts/build-arch-aur.sh "$B/tmp/zhiyu-build-aur.sh"
bc bash /tmp/zhiyu-build-aur.sh

# ---- 2. pacstrap: only the base system ----
# Everything above "base" (desktop, audio, fonts, NetworkManager) is
# installed in the chroot below, where the package scriptlets run
# against a root owned target and systemd tooling works.
PKGS=(base base-devel archlinux-keyring git bash zsh openssh vim protobuf-c)

# Use bootstrap repository configuration and trust for the initial transaction.
bc pacstrap -P /mnt/target "${PKGS[@]}"
# Create a separate target keyring rather than distributing the bootstrap private key.
c gpgconf --homedir /etc/pacman.d/gnupg --kill all || true
sudo rm -rf "$T/etc/pacman.d/gnupg"
c pacman-key --init
c pacman-key --populate archlinux
sudo install -m 644 "$download/port.key" "$T/var/tmp/arch-port.key"
c pacman-key --add /var/tmp/arch-port.key
c pacman-key --lsign-key "$fingerprint"
sudo rm -f "$T/var/tmp/arch-port.key"
c pacman-conf --repo-list
# Install the native AUR packages before resolving BSP package dependencies.
sudo install -d "$T/var/tmp/zhiyu-aur" "$T/usr/share/zhiyu"
sudo cp "$B"/var/tmp/zhiyu-aur/packages/*.pkg.tar.zst "$T/var/tmp/zhiyu-aur/"
sudo install -m644 "$B/var/tmp/zhiyu-aur/sources.tsv" "$T/usr/share/zhiyu/aur-sources.tsv"
c bash -ec 'pacman -U --needed --noconfirm /var/tmp/zhiyu-aur/*.pkg.tar.zst'
sudo rm -rf "$T/var/tmp/zhiyu-aur"

# ---- 3. application layer, inside the new system ----
# vulkan-freedreno is Turnip and opencl-mesa is rusticl: without
# them vulkaninfo finds no ICD and clinfo no platform.
APPS=(pipewire-audio pipewire-alsa pipewire-pulse wireplumber alsa-utils
      alsa-ucm-conf libva mesa libva-utils
      vulkan-freedreno opencl-mesa vulkan-tools clinfo
      networkmanager bluez bluez-utils
      noto-fonts noto-fonts-cjk noto-fonts-emoji
      tesseract-data-eng tesseract-data-chi_sim
      man-db man-pages texinfo)

case "$DESKTOP" in
  kde)
    APPS+=(plasma-meta
           kde-accessibility-meta kde-graphics-meta kde-multimedia-meta
           kde-network-meta kde-system-meta kde-utilities-meta)
    DM=plasmalogin ;;
  gnome)
    # Keep the existing tablet-oriented GNOME selection, not the entire group.
    APPS+=(gnome-shell gnome-session gnome-settings-daemon
           gnome-control-center gnome-keyring gnome-backgrounds
           gnome-themes-extra gnome-disk-utility gnome-system-monitor
           gnome-text-editor gnome-console gnome-calculator
           mutter nautilus xdg-desktop-portal-gnome gvfs gdm)
    DM=gdm ;;
  plasmamobile)
    # Plasma Mobile: phone-style shell (plasma-workspace, kwin,
    # plasma-nano, plasma-keyboard, plasma-nm/pa come with it).
    # plasma-mobile is only the shell: no browser, no settings
    # app, no file manager.  Add the apps a tablet needs, plus the
    # mobile settings client.
    APPS+=(plasma-mobile sddm
           angelfish plasma-settings plasma-camera
           dolphin konsole kate okular gwenview ark spectacle
           kalk kclock calindori discover
           breeze-icons upower)
    # plasmalogin kept hanging or spawning a lock screen on this
    # board; sddm with autologin removes the greeter entirely.
    DM=sddm ;;
  none)
    DM= ;;
  *) echo "bad desktop"; exit 1 ;;
esac
c pacman -S --needed --noconfirm "${APPS[@]}"

# ---- 4. configure ----
# locale
sudo sed -i -E 's/^#(en_US\.UTF-8 UTF-8|zh_CN\.UTF-8 UTF-8)/\1/' "$T/etc/locale.gen"
c locale-gen
echo 'LANG=zh_CN.UTF-8' | sudo tee "$T/etc/locale.conf" >/dev/null

# hostname
echo "$HOST_NAME" | sudo tee "$T/etc/hostname" >/dev/null
# Identify the tablet form factor even when the kernel runs under Gunyah.
printf 'CHASSIS=tablet\n' | sudo tee "$T/etc/machine-info" >/dev/null

# users
# Keep video/render for headless hardware access; logind grants input access.
c useradd -m -G wheel,video,render -s "/usr/bin/$LOGIN_SHELL" "$USERNAME"
printf '%s:%s\n' "$USERNAME" "$PASSWORD" | c chpasswd
c passwd -l root
echo '%wheel ALL=(ALL:ALL) ALL' | sudo tee "$T/etc/sudoers.d/10-wheel" >/dev/null
sudo chmod 440 "$T/etc/sudoers.d/10-wheel"
if [ "$LOGIN_SHELL" = zsh ]; then
  sudo touch "$T/home/$USERNAME/.zshrc"
  c chown "$USERNAME:$USERNAME" "/home/$USERNAME/.zshrc"
fi

# services
c systemctl enable NetworkManager bluetooth
[ -z "$DM" ] || c systemctl enable "$DM"
c systemctl --global enable pipewire.socket pipewire-pulse.socket wireplumber.service || true

sudo tee -a "$T/etc/pacman.conf" >/dev/null <<EOF

[zhiyu]
SigLevel = Never
Server = $PACKAGE_REPO_BASE
EOF
c pacman -Sy --noconfirm
# Verify that the BSP replacement matches the Port camera ABI.
camera_abi() {
  c env LC_ALL=C pacman -Si "$1" | awk '/^Version[[:space:]]*:/ {v=$3; sub(/^[0-9]+:/,"",v); if (match(v,/^[0-9]+\.[0-9]+/)) print substr(v,RSTART,RLENGTH); exit}'
}
upstream_abi=$(camera_abi libcamera)
bsp_abi=$(camera_abi zhiyu/libcamera-zhiyu)
echo "libcamera ABI series: Port=$upstream_abi Zhiyu=$bsp_abi"
[[ -n "$upstream_abi" && "$upstream_abi" == "$bsp_abi" ]] || { echo 'Rebuild the Zhiyu camera package for the Port ABI before proceeding' >&2; exit 1; }
# Complete a full upgrade together with the BSP installation.
c pacman -Su --needed --noconfirm --ask=4 \
  linux-zhiyu-modules linux-zhiyu-headers linux-zhiyu-firmware \
  libcamera-zhiyu zhiyu-sensord linux-zhiyu-images \
  sensh qcom-va-driver
# The sensh package has an exact QRTR upstream-version dependency.
# Pacman rejects a newer incompatible AUR version rather than installing it.
c pacman -Q qrtr qbootctl hexagonrpcd
sudo bash scripts/install-fastrpc-units.sh "$T"
c systemd-sysusers
c install -d -o fastrpc -g fastrpc -m 755 /usr/share/qcom/sensors/registry
c systemctl enable hexagonrpcd-adsp-rootpd hexagonrpcd-adsp-sensorspd zhiyu-sensord

# /etc/resolv.conf ships as a symlink to systemd-resolved's stub
# (resolved itself is part of the systemd package), but resolved
# is not enabled by default: the stub file never exists, nothing
# resolves a name, and NetworkManager hands DNS to a service that
# is not running.  Enable it, like a normal Arch install does
# whenever the stub symlink is present.
c systemctl enable systemd-resolved
# The PMIC RTC (rtc-pm8xxx) works and sets the clock at boot, but
# nothing corrects it: without NTP the image keeps whatever stale
# value the RTC had.  timesyncd also writes the time back.
c systemctl enable systemd-timesyncd
# libcamera's software ISP (the Debayer used by the simple
# pipeline) needs a dma-buf heap.  The kernel exposes
# /dev/dma_heap/* as 0600 root:root, which locks the desktop user
# out ("Could not open any dma-buf provider"), so every GStreamer /
# QtMultimedia camera client fails while libcamera's raw capture
# still works.
# The firmware package installs the board udev rules for DMA heaps,
# the torch LED, focus lens and FastRPC devices.
c systemctl is-enabled systemd-resolved

# makepkg defaults to zstd in the new system
sudo sed -i -E "s/^#?PKGEXT=.*/PKGEXT='.pkg.tar.zst'/" "$T/etc/makepkg.conf"
grep -E '^(PKGEXT|COMPRESSZST)' "$T/etc/makepkg.conf"

# ---- 5. default boot target ----
# Plasma Mobile is hardcoded to the phone form factor by its own
# session script (PLASMA_PLATFORM=phone:handset) even on a 12.7 inch
# tablet.  The shell's metadata does not restrict form factors, so
# ask for the tablet one.
if [ "$DESKTOP" = plasmamobile ]; then
  sudo install -Dm644 /dev/stdin "$T/etc/xdg/kdeglobals" >/dev/null <<EOF
[Icons]
Theme=breeze
EOF
  # Log straight into the mobile session: no greeter, no lock screen,
  # no on-screen keyboard needed.
  sudo install -d "$T/etc/sddm.conf.d"
  printf '[Autologin]\nUser=%s\nSession=plasma-mobile\nRelogin=true\n' "$USERNAME" |
    sudo tee "$T/etc/sddm.conf.d/10-autologin.conf" >/dev/null
fi
if [ "$DESKTOP" = plasmamobile ] && [ -f "$T/usr/bin/startplasmamobile" ]; then
  sudo sed -i 's/^export PLASMA_PLATFORM=.*/export PLASMA_PLATFORM=tablet/' \
    "$T/usr/bin/startplasmamobile"
  grep -n PLASMA_PLATFORM "$T/usr/bin/startplasmamobile"
  # The mobile lock screen asks for a PIN that nobody has set.
  sudo install -Dm644 /dev/stdin "$T/etc/xdg/kscreenlockerrc" >/dev/null <<'EOF'
[Daemon]
Autolock=false
LockOnResume=false
EOF
fi

# default boot target
c systemctl set-default graphical.target
# sshd is how a headless board is reached at all
c systemctl enable sshd

# mark the booted slot successful on every boot
sudo tee "$T/etc/systemd/system/qbootctl-mark-success.service" >/dev/null <<'EOF'
[Unit]
Description=Mark current boot slot as successful (qbootctl -m)
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/bin/qbootctl -m
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
c systemctl enable qbootctl-mark-success.service

# ---- 6. verify what we promised ----
c pacman -Qq | grep -E '^linux($|-)' || echo "no linux* packages installed"
c systemctl is-enabled NetworkManager bluetooth qbootctl-mark-success ${DM:+$DM}
find "$T/usr/lib/firmware" -type f | wc -l
find "$T/usr/share/alsa/ucm2/conf.d/sm8750" -type f | wc -l
c getent group wheel
c systemctl get-default
echo "--- packages that matter:"
c pacman -Q qbootctl qcom-va-driver sensh hexagonrpcd qrtr libcamera-zhiyu zhiyu-sensord
# Check dynamic dependencies of the board-specific programs and camera libs.
c bash -ec '
  shopt -s nullglob
  camera_libs=(/usr/lib/libcamera.so.*)
  ((${#camera_libs[@]})) || { echo "No libcamera shared library installed" >&2; exit 1; }
  for f in /usr/bin/qbootctl /usr/bin/hexagonrpcd /usr/bin/qrtr-lookup /usr/bin/zhiyu-sensord /usr/bin/sensh /usr/lib/dri/qcom_drv_video.so /usr/lib/libcamera*.so* /usr/lib/spa-0.2/libcamera/*.so /usr/lib/gstreamer-1.0/libgstlibcamera.so; do
    # GStreamer plugin is optional when not installed by the chosen desktop.
    [[ "$f" != /usr/lib/gstreamer-1.0/libgstlibcamera.so || -f "$f" ]] || continue
    [[ -f "$f" ]] || { echo "Missing $f" >&2; exit 1; }
    deps=$(ldd "$f" 2>&1) || { echo "$deps" >&2; exit 1; }
    printf "%s\n%s\n" "$f" "$deps"
    if grep -q "not found" <<< "$deps"; then exit 1; fi
  done
'
ls -l "$T/usr/lib/dri/" | grep -E 'qcom|msm|v4l2'
echo "--- ownership:"
stat -c '%u:%g %n' "$T" "$T/etc" "$T/tmp"

# ---- 7. cleanup ----
sudo sed -i '/^DisableSandbox$/d' "$T/etc/pacman.conf"
c gpgconf --homedir /etc/pacman.d/gnupg --kill all || true
sudo rm -rf "$T"/var/cache/pacman/pkg/* "$T"/var/log/pacman.log
sudo rm -f "$T/etc/resolv.conf"
: | sudo tee "$T/etc/machine-id" >/dev/null
sudo find "$T/etc/pacman.d/gnupg" -name 'S.*' -delete 2>/dev/null || true
cleanup
trap - EXIT

sudo du -sh "$T"

# Pack the finished rootfs.
OUT="arch-aarch64-${DESKTOP}-rootfs.tar.xz"
# The top level "." entry must be root owned in the archive too: a
# non-root owned "/" makes systemd-tmpfiles abort at boot.
sudo chown root:root target
# xz -9e is noticeably smaller than zstd -19 here and the runtime is
# acceptable for a rootfs that is downloaded once per device.
sudo tar --numeric-owner --xattrs --acls -C target \
  -I 'xz -9e -T0' -cpf "$OUT" .
sudo chown "$USER" "$OUT"
sha256sum "$OUT" | tee "$OUT.sha256"
ls -lh "$OUT"
