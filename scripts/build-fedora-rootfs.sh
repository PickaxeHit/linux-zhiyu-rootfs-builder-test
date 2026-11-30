#!/usr/bin/env bash
set -euo pipefail

[[ "$USERNAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || { echo "Invalid username" >&2; exit 2; }
[[ "$HOST_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] || { echo "Invalid hostname" >&2; exit 2; }
[[ "$PACKAGE_REPOSITORY" =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$ ]] ||
    { echo "Invalid package repository. Use owner/repo." >&2; exit 2; }
case "${PACKAGE_REPOSITORY#*/}" in .|..) exit 2 ;; esac

case "$DESKTOP" in
    kde) desktop=(@kde-desktop @kde-apps @kde-media) display_manager=plasmalogin.service ;;
    gnome) desktop=(@gnome-desktop) display_manager=gdm.service ;;
    none) desktop=(glibc-langpack-en) display_manager= ;;
    *) exit 2 ;;
esac
if [[ -n "$display_manager" ]]; then
    desktop+=(
        'langpacks-*' glibc-all-langpacks
        google-noto-sans-vf-fonts google-noto-sans-cjk-vf-fonts google-noto-color-emoji-fonts
    )
fi

dnf -y install tar xz policycoreutils
target=$(mktemp -d)
trap 'umount -R "$target/dev" 2>/dev/null || true; umount "$target/proc" 2>/dev/null || true' EXIT
repo=/etc/yum.repos.d/zhiyu.repo
repo_base="https://github.com/$PACKAGE_REPOSITORY/releases/download/"
case "$PACKAGE_REPOSITORY" in
    PickaxeHit/linux-zhiyu|PickaxeHit/linux-zhiyu-next)
        repo_base="https://raw.githubusercontent.com/$PACKAGE_REPOSITORY/rpm-repodata/fedora/"
        ;;
esac
cat > "$repo" <<REPO
[zhiyu]
name=Zhiyu device packages
baseurl=$repo_base
enabled=1
gpgcheck=0
repo_gpgcheck=0
skip_if_unavailable=0
REPO

installroot=(
    --installroot="$target" --use-host-config --releasever="$RELEASE"
    --setopt=tsflags=nodocs
)
board=(
    linux-zhiyu-modules linux-zhiyu-headers linux-zhiyu-firmware
    linux-zhiyu-images zhiyu-sensord hexagonrpc sensh qcom-va-driver
)
# Select the Zhiyu provider matching the enabled Fedora repositories.
upstream=$(dnf "${installroot[@]}" -q repoquery --disablerepo=zhiyu --latest-limit=1 --arch=aarch64 --queryformat '%{version}' libcamera | sort -u)
abi=$(sed -nE 's/^([0-9]+\.[0-9]+).*/\1/p' <<< "$upstream" | sort -u)
case $abi in 0.7|0.8) camera="libcamera-zhiyu-$abi.*";; *) echo "Unsupported Fedora camera ABI: $upstream" >&2; exit 1;; esac
# Keep the translation files carried by RPMs in addition to the langpacks.
rpm_config="$target/.zhiyu-rpm-config"
install -d "$rpm_config/rpm"
printf '%%_install_langs all\n' > "$rpm_config/rpm/macros"
XDG_CONFIG_HOME="$rpm_config" dnf "${installroot[@]}" --exclude=libcamera,libcamera-ipa -y install \
    @core @standard gettext-runtime \
    fedora-release fedora-repos fedora-gpg-keys passwd bash \
    NetworkManager-wifi bluez wpa_supplicant \
    pipewire pipewire-alsa pipewire-pulseaudio wireplumber alsa-ucm \
    mesa-dri-drivers mesa-vulkan-drivers \
    qbootctl qrtr \
    "${board[@]}" "$camera" "${desktop[@]}"

install -Dm644 "$rpm_config/rpm/macros" "$target/etc/rpm/macros.zhiyu-langpacks"
rm "$rpm_config/rpm/macros"
rmdir "$rpm_config/rpm" "$rpm_config"
if [[ "$DESKTOP" == kde && ! -s "$target/usr/share/locale/zh_CN/LC_MESSAGES/plasmashell.mo" ]]; then
    echo "Plasma Chinese translation was omitted from the RPM transaction" >&2
    exit 1
fi
install -Dm644 "$repo" "$target$repo"

mount --rbind /dev "$target/dev"
mount --make-rslave "$target/dev"
mount -t proc proc "$target/proc"
ch() { chroot "$target" "$@"; }

install -d "$target/etc/systemd/system"
ch systemd-sysusers /usr/lib/sysusers.d/fastrpc.conf
ch systemd-tmpfiles --create /usr/lib/tmpfiles.d/hexagonrpc.conf
cat > "$target/etc/systemd/system/zhiyu-boot-success.service" <<'UNIT'
[Unit]
Description=Mark the active slot as successfully booted
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/bin/qbootctl -m

[Install]
WantedBy=multi-user.target
UNIT

printf '%s\n' "$HOST_NAME" > "$target/etc/hostname"
printf 'CHASSIS=tablet\n' > "$target/etc/machine-info"
printf 'LANG=en_US.UTF-8\n' > "$target/etc/locale.conf"
printf '127.0.0.1 localhost %s\n::1 localhost\n' "$HOST_NAME" > "$target/etc/hosts"
# Keep video/render for camera and GPU access outside a local seat (e.g. SSH).
# logind grants input and audio access to the active local session.
ch useradd -m -G wheel,video,render -s /bin/bash "$USERNAME"
[[ $(ch getent passwd "$USERNAME" | cut -d: -f7) == /bin/bash ]]
ch test -x /bin/bash
printf '%s:%s\n' "$USERNAME" "$PASSWORD" | ch chpasswd
ch passwd -l root
ch systemctl --root=/ disable qbootctl.service
units=(NetworkManager.service sshd.service bluetooth.service chronyd.service \
    hexagonrpcd-adsp-rootpd.service hexagonrpcd-adsp-sensorspd.service \
    zhiyu-sensord.service zhiyu-boot-success.service)
# kmscon (pulled in by the desktop packages) owns
# /etc/systemd/system/autovt@.service -> kmsconvt@.service. Enabling
# getty@.service on top of that fails with "already exists and is a symlink"
# and makes `systemctl enable' exit non-zero, which aborts the build under
# `set -e'. Only request getty when nothing else claimed the VT alias.
if ! ch test -L /etc/systemd/system/autovt@.service; then
    units+=(getty@.service)
fi
ch systemctl --root=/ enable "${units[@]}"
if [[ -n "$display_manager" ]]; then
    # Fedora desktop packages can set the alias during installation.
    if ! ch test -e /etc/systemd/system/display-manager.service; then
        ch systemctl --root=/ --force enable "$display_manager"
    fi
    ch systemctl --root=/ set-default graphical.target
else
    ch systemctl --root=/ set-default multi-user.target
fi
ch rpm -q "${board[@]}" libcamera-zhiyu mesa-dri-drivers mesa-vulkan-drivers \
    hostname gettext-runtime chrony zram-generator zram-generator-defaults qbootctl qrtr

umount -R "$target/dev"
umount "$target/proc"
trap - EXIT
dnf "${installroot[@]}" clean all
: > "$target/etc/machine-id"

# Preserve file contexts in the archive for the SELinux boot-image variant.
setfiles -F -r "$target" "$target/etc/selinux/targeted/contexts/files/file_contexts" "$target"
out="fedora-$RELEASE-aarch64-$DESKTOP-rootfs.tar.xz"
tar --numeric-owner --acls --xattrs --xattrs-include='*' --selinux \
    -C "$target" -I 'xz -9e -T0' -cpf "$out" .
sha256sum "$out" > "$out.sha256"
