#!/bin/bash
# Runs as root inside the disposable Arch Port bootstrap. Build as a normal user.
set -euo pipefail
work=/var/tmp/zhiyu-aur
install -d -m755 "$work"
useradd -m -s /bin/bash zhiyu-aur
install -d -o zhiyu-aur -g zhiyu-aur "$work/packages"
: > "$work/sources.tsv"
for name in qrtr qbootctl hexagonrpcd; do
    src="$work/$name"
    git clone --depth 1 "https://aur.archlinux.org/$name.git" "$src"
    commit=$(git -C "$src" rev-parse HEAD)
    # Keep native pkgver/pkgrel and source checksums. An ELF package must
    # carry the actual build architecture, not the legacy 'any' declaration.
    printf '\narch=(aarch64)\noptions+=(!debug)\n' >> "$src/PKGBUILD"
    if [[ $name == hexagonrpcd ]]; then
        # The legacy AUR recipe names linux-headers, but this userspace
        # program needs exported UAPI headers, not a kernel build tree.
        test -f /usr/include/misc/fastrpc.h || {
            echo "Missing FastRPC UAPI header: /usr/include/misc/fastrpc.h (linux-api-headers)" >&2
            exit 1
        }
        cat >> "$src/PKGBUILD" <<'PKGBUILD'
for _i in "${!makedepends[@]}"; do
    if [[ ${makedepends[_i]} == linux-headers ]]; then
        makedepends[_i]=linux-api-headers
    fi
done
unset _i
PKGBUILD
    fi
    chown -R zhiyu-aur:zhiyu-aur "$src"
    runuser -u zhiyu-aur -- env HOME=/home/zhiyu-aur PKGDEST="$work/packages" PKGEXT=.pkg.tar.zst bash -ec 'cd "$1"; makepkg --noconfirm --cleanbuild' _ "$src"
    shopt -s nullglob
    packages=("$work/packages/$name"-[0-9]*.pkg.tar.zst)
    if [[ ${#packages[@]} != 1 ]]; then
        printf 'Expected one runtime package for %s, got %s\n' "$name" "${#packages[@]}" >&2
        exit 1
    fi
    read -r actual version < <(pacman -Qp "${packages[0]}")
    [[ $actual == "$name" && -n $version ]]
    printf '%s\t%s\t%s\n' "$name" "$version" "$commit" >> "$work/sources.tsv"
done
