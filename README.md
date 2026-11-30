# Zhiyu Rootfs Builder

The Debian, Arch Linux Port (AArch64), Fedora and Void Linux workflows produce standalone root filesystems.
Their device packages come from the [Zhiyu test package repository](https://github.com/PickaxeHit/linux-zhiyu-test/releases) by default. The traditional rootfs builders install third-party software from the distro or BSP package repositories, except Arch AUR packages, which are built from current community PKGBUILDs during rootfs assembly.
The NixOS deployment workflow builds a root filesystem and its four paired Android
boot images from a single generated NixOS configuration. Download them together
from one Actions run.

## Build a NixOS deployment

Use **Build Rootfs (NixOS)** in Actions to select a desktop, the NixOS build
entry point, an initial username, hostname and password. The entry point can
be `flake` (default) or `configuration.nix`. Both are installed and use the
same generated configuration and dependency versions.

On an ARM64 Nix machine with flakes enabled, run:

```sh
ROOTFS_USERNAME=alice ROOTFS_HOSTNAME=zhiyu-tablet \
  scripts/build-nixos.sh minimal "$PWD/deploy" flake
(cd deploy && sha256sum --check --strict SHA256SUMS)
```

Desktop choices are `minimal`, `kde`, `gnome` and `plasmamobile`.
Use the same rootfs archive for Android userdata (`/data/linux`) or an
ext4 microSD rescue root. The initramfs mounts the root with the appropriate
options before starting NixOS. Stage 2 inherits the existing mount.
If Android userdata cannot be unlocked or cannot provide a bootable system,
the initramfs tries the microSD. On the rescue card it first looks for
`/sbin/init`, then tries the current or another executable NixOS generation
without requiring a Boot ID match. Rescue userspace runs with the kernel
already loaded by the device. All rootfs workflows upload their results as
Actions artifacts. The initial username is
`username`, and the initial password is `changeme` unless a different workflow input
or the `ROOTFS_PASSWORD` repository secret is set. The secret takes precedence.
NixOS defaults to hostname `nixos`. Packaging writes the initial password hash
to the rootfs's `/etc/shadow` outside the Nix store. NixOS creates the accounts
at first boot and preserves the password, including future changes made with
`passwd`.

## Deploy a matched set

1. Check `SHA256SUMS` and confirm the build details in `manifest.json`. Preserve
   numeric ownership and permissions when extracting the tarball as a privileged
   user into the empty target directory or mounted microSD root. The target must
   support Unix permissions and symlinks.
2. Log in locally using the username and password selected for the build.
   Change the default password after the first login. For SSH, put your public key
   at `etc/ssh/authorized_keys.d/<username>` in the extracted root, owned by root
   with mode `0600`.
3. For initial deployment, use an unlocked Android bootloader. In fastboot,
   check the active slot with `fastboot getvar current-slot`. Install this set’s
   `boot.img`, `vendor_boot.img`, `init_boot.img` and `vbmeta.img` to the matching
   four partitions of the slot you have reserved for Linux. The C boot selector
   checks both Boot IDs on Android userdata before stage 2. When adding a
   microSD rescue root to an existing installation, extract the rootfs to the
   card and keep the installed boot images.
4. The archive includes a registered Nix store and the installed system profile.
   The selected desktop, user and hostname are already set in
   `/etc/nixos/configuration.nix`. Edit this file for system changes. Both
   rebuild commands below use the same configuration and dependency versions.

   ```sh
   # Auto-select the Flake configuration by hostname
   sudo nixos-rebuild boot

   # Traditional entry point
   sudo nixos-rebuild boot --no-flake
   ```

   The generated Flake exports `nixosConfigurations.<hostname>`, using the
   same build input as `networking.hostName`.

   Use the BSP's `zhiyu-install --expect-slot a|b GENERATION` with the resulting
   generation path and your actual slot. It supports `--dry-run`. Keep a
   known-good generation available for recovery.

The four Android partition writes are separate operations. Retain a recovery path
and preserve the matching rootfs and image set.

## BSP versions and cache

The builder repository stores templates. At the start of each build, Nix resolves
the current `main` commit of the selected `bsp_repository` (default: [linux-zhiyu-test](https://github.com/PickaxeHit/linux-zhiyu-test))
and follows the nixpkgs version pinned by that BSP. The generated lock stays
fixed for that build and is installed at `/etc/nixos/flake.lock` alongside
`flake.nix` and `configuration.nix`. The archive manifest records the exact
BSP and nixpkgs commits and the lock checksum.

To deliberately update an installed system's BSP and its nixpkgs input, run
`sudo nix flake update zhiyu --flake /etc/nixos`, then rebuild with the Flake
entry point. That also updates the traditional entry point's nixpkgs path
for subsequent rebuilds.

CI keeps the official Nix cache enabled. In the builder repository, set the Actions
variable `ZHIYU_BSP_CACHE_PUBLIC_KEY` to the BSP cache's public key to enable
its signed package Release cache from `package_repository` (default: [linux-zhiyu-test](https://github.com/PickaxeHit/linux-zhiyu-test/releases/tag/nix-cache-index)). Both repositories can be overridden. The deployment does not publish its NixOS
store closure to the BSP cache.

The BSP NixOS module uses `system.replaceDependencies` to substitute the
ABI-matched Zhiyu libcamera in the assembled runtime closure. PipeWire and
other consumers retain their upstream derivations so they can use the official
cache. Nix handles substitution during the deployment build.

## Arch Linux Port (AArch64)

The Arch workflow uses the community [drzee.net AArch64 port](https://ports.archlinux.page/aarch64/) (ARMv8.2+), not ALARM. It selects the newest dated signed bootstrap by default; set `bootstrap_date` to `YYYY.MM.DD` to override. The bootstrap date does not pin the rolling package repositories.

The bootstrap signature is verified with the Port public key and its published long key ID `0CF25682E6BA0751`. For stronger trust pinning, set the repository Actions variable `ARCH_PORT_KEY_FINGERPRINT` to the full independently verified 40-hex fingerprint. The target uses the Port repos and its own initialized pacman keyring. The BSP builds its own packages in a verified Arch Port bootstrap container, but does not distribute AUR packages. The builder fetches current qrtr, qbootctl and hexagonrpcd PKGBUILDs, builds them using makepkg as an unprivileged user, and installs them with pacman. It records the actual versions and recipe commits in /usr/share/zhiyu/aur-sources.tsv. The BSP sensh package declares its required QRTR upstream version; a mismatch fails dependency resolution. The builder also checks the camera ABI and shared-library dependencies.

Artifacts are named `arch-aarch64-<desktop>-rootfs.tar.xz`.

## Void Linux (aarch64 glibc)

Use **Build Rootfs (Void Linux)** in Actions. KDE Plasma (SDDM), GNOME (GDM) and a command-line-only system are available. Builds are manually triggered and default to KDE. Plasma Mobile is not offered because the complete upstream package set was not found in Void.

Set the repository Actions variable `ZHIYU_BSP_VOID_PUBLIC_KEY` to the PEM public key from the BSP signing key, e.g. `openssl pkey -in void-repo-key.pem -pubout`. The workflow derives the XBPS fingerprint and installs the public-key plist before syncing the signed repository. It does not download or accept an untrusted signing key. The default BSP repository is `PickaxeHit/linux-zhiyu-test` at `releases/download/repo-xbps/`. The build uses the official Void aarch64 repository and installs the BSP packages, including qbootctl, with XBPS. The libcamera replacement must match the current official ABI (including 0.8); publish a matching BSP package before building the rootfs. Runit services are enabled in the persistent default runsvdir; PipeWire is started in the desktop session. No boot partitions are written during the build.

Artifacts: `void-aarch64-<desktop>-rootfs.tar.xz` and its SHA-256 checksum. Use the matching BSP boot images. Rootfs boot, display, camera, audio and suspend still need real device validation.

All rootfs variants use Bash as the initial user's login shell. The distribution's own POSIX `/bin/sh` is left intact; install another interactive shell after deployment if desired.
