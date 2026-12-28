#!/usr/bin/env bash
# ==============================================================================
# Script: build-recovery-image.sh
# Purpose: Builds a dedicated, lightweight Debian + Openbox Recovery Environment
#          featuring the Rust-based Pulsar OS Recovery Assistant.
#
#          The recovery desktop is ALWAYS Openbox + pulsar-recovery-assistant.
#          No GNOME/display-manager may ever start in this environment.
#
#          Uses a cached clean Debian base (base-recovery) and clones it fresh
#          every build, so configuration changes always take effect.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PULSAR_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CONFIG_DIR="$SCRIPT_DIR/configs"
BUILD_DIR="${SCRIPT_DIR}/build/recovery"
OUTPUT_DIR="${SCRIPT_DIR}/build/recovery-out"
SQUASHFS_REC="$OUTPUT_DIR/filesystem.squashfs"

DEBIAN_VERSION="trixie"
ARCH="amd64"
MIRROR="http://deb.debian.org/debian"
BRANCH="${BRANCH:-stable}"
USE_LOCAL_PKGS="${USE_LOCAL_PKGS:-false}"
SQUASHFS_LEVEL="${SQUASHFS_LEVEL:-19}"   # Nivel zstd para el squashfs de recovery (19=release, 12=test rápido)

while [[ $# -gt 0 ]]; do
    case "$1" in
        --branch)
            BRANCH="$2"
            shift 2
            ;;
        --local-pkgs)
            USE_LOCAL_PKGS=true
            shift
            ;;
        --prod)
            USE_LOCAL_PKGS=false
            shift
            ;;
        *)
            shift
            ;;
    esac
done

SUDO=""
if [ "$(id -u)" -ne 0 ]; then
    SUDO="sudo"
fi

echo "======================================================================="
echo "🛠️  BUILDING DEDICATED PULSAR OS RECOVERY ENVIRONMENT (DEBIAN + OPENBOX)"
echo "======================================================================="

mkdir -p "$BUILD_DIR" "$OUTPUT_DIR"

## Helper: Unmount directory tree safely
unmount_tree() {
    local target_dir="$1"
    [ -z "$target_dir" ] && return 0
    [ ! -d "$target_dir" ] && return 0
    awk '$2 ~ "^'"$target_dir"'/" || $2 == "'"$target_dir"'" {print $2}' /proc/self/mounts 2>/dev/null | sort -r | while read -r mp; do
        $SUDO umount -l "$mp" 2>/dev/null || true
    done
    for mp in "$target_dir/dev/pts" "$target_dir/dev/shm" "$target_dir/dev" "$target_dir/proc" "$target_dir/sys" "$target_dir/run"; do
        $SUDO umount -l "$mp" 2>/dev/null || true
    done
}

cleanup_rec() {
    unmount_tree "$ROOTFS_REC"
    unmount_tree "$BASE_DIR"
    if [ -e /dev/kvm ]; then
        $SUDO chmod 666 /dev/kvm 2>/dev/null || true
        $SUDO chown root:kvm /dev/kvm 2>/dev/null || true
    fi
}
trap cleanup_rec EXIT INT TERM

# base-recovery: cached clean Debian rootfs (only rebuilt when missing or package list changes)
# rootfs-recovery: fresh clone from base, configured every build, then discarded
BASE_DIR="$BUILD_DIR/base-recovery"
ROOTFS_REC="$BUILD_DIR/rootfs-recovery"
PACKAGE_LIST_FILE="$CONFIG_DIR/recovery-debian.list"

if [ ! -f "$PACKAGE_LIST_FILE" ]; then
    echo "❌ Error: $PACKAGE_LIST_FILE not found!"
    exit 1
fi

# ==============================================================================
# STAMP / REBUILD-SKIP: reutilizar el squashfs de recovery si ninguna de las
# entradas que determinan su contenido ha cambiado (ahorra ~20 min por rebuild).
# ==============================================================================
REC_STAMP_FILE="$BUILD_DIR/.recovery-inputs.stamp"

# Resumen del estado de todas las entradas que afectan al squashfs resultante
rec_hash_inputs() {
    {
        echo "branch=$BRANCH local=$USE_LOCAL_PKGS deb=$DEBIAN_VERSION"
        echo "sqs=zstd:$SQUASHFS_LEVEL:block1048576"
        sha256sum "$SCRIPT_DIR/build-recovery-image.sh" 2>/dev/null || true
        sha256sum "$PACKAGE_LIST_FILE" 2>/dev/null || true
        [ -f "$BASE_DIR/etc/pulsaros-recovery-base.list" ] && sha256sum "$BASE_DIR/etc/pulsaros-recovery-base.list" 2>/dev/null || true
        for p in \
            "$PULSAR_ROOT/PKG/pulsaros-recovery/usr" \
            "$PULSAR_ROOT/PKG/pulsaros-recovery/rust-recovery" \
            "$PULSAR_ROOT/PKG/pulsaros-flashback-machine/usr" \
            "$PULSAR_ROOT/PKG/pulsaros-snapshots/usr" \
            "$PULSAR_ROOT/PKG/pulsaros-snapshots/etc" \
            "$PULSAR_ROOT/PKG/pulsaros-flydrop/usr" \
            "$PULSAR_ROOT/PKG/pulsar-boot-icons"; do
            if [ -f "$p" ]; then
                sha256sum "$p" 2>/dev/null || true
            elif [ -d "$p" ]; then
                find "$p" -type f -print0 2>/dev/null | sort -z | xargs -0 sha256sum 2>/dev/null || true
            fi
        done
    } | sha256sum | cut -d' ' -f1
}

if [ -f "$SQUASHFS_REC" ] && [ -d "$BASE_DIR" ] && [ -f "$REC_STAMP_FILE" ]; then
    if [ "$(cat "$REC_STAMP_FILE" 2>/dev/null)" = "$(rec_hash_inputs)" ]; then
        echo "⏭️  Recovery inputs sin cambios — reutilizando SquashFS existente: $SQUASHFS_REC"
        echo "    (recovery.py, paquetes y script sin cambios; stamp: $REC_STAMP_FILE)"
        exit 0
    fi
fi

# Optional: compile local Rust recovery assistant binary if in local development mode
if [ -d "$PULSAR_ROOT/PKG/pulsaros-recovery/rust-recovery" ]; then
    [ -f "$HOME/.cargo/env" ] && source "$HOME/.cargo/env" 2>/dev/null || true
    if command -v cargo >/dev/null 2>&1; then
        echo "🦀 Compiling Pulsar OS Recovery Assistant (Rust) from local source..."
        (
            cd "$PULSAR_ROOT/PKG/pulsaros-recovery/rust-recovery"
            cargo build --release
            mkdir -p "$PULSAR_ROOT/PKG/pulsaros-recovery/usr/bin"
            cp -f target/release/pulsar-recovery-assistant "$PULSAR_ROOT/PKG/pulsaros-recovery/usr/bin/pulsar-recovery-assistant"
        ) || echo "⚠️ Local Rust recovery compilation failed, using existing binary."
    fi
fi

# ==============================================================================
# PHASE 1: Bootstrap clean Debian base (cached, only when missing or packages changed)
# ==============================================================================

base_list_changed=false
if [ -d "$BASE_DIR" ] && [ -f "$PACKAGE_LIST_FILE" ]; then
    current_list=$(grep -v '^#' "$PACKAGE_LIST_FILE" | grep -v '^$' | sort -u)
    if [ ! -f "$BASE_DIR/etc/pulsaros-recovery-base.list" ]; then
        echo "🔄 Base package list not found in cache. Rebuilding base..."
        base_list_changed=true
    else
        cached_list=$(grep -v '^#' "$BASE_DIR/etc/pulsaros-recovery-base.list" 2>/dev/null | grep -v '^$' | sort -u || true)
        if [ "$current_list" != "$cached_list" ]; then
            echo "🔄 Package list changed since last base build. Rebuilding base..."
            base_list_changed=true
        fi
    fi
fi

if $base_list_changed; then
    echo "🧹 Cleaning stale base cache..."
    $SUDO rm -rf "$BASE_DIR"
fi

if [ ! -f "$BASE_DIR/etc/debian_version" ]; then
    echo "📥 Bootstrapping clean minimal Debian base ($DEBIAN_VERSION)..."
    $SUDO rm -rf "$BASE_DIR"
    $SUDO mkdir -p "$BASE_DIR"

    PACKAGES=$(grep -v '^#' "$PACKAGE_LIST_FILE" | grep -v '^$' | tr '\n' ',' | sed 's/,$//')

    if ! command -v mmdebstrap >/dev/null 2>&1 && ! command -v debootstrap >/dev/null 2>&1; then
        if command -v pacman >/dev/null 2>&1; then
            echo "📥 Installing debootstrap and debian-archive-keyring on Arch host..."
            $SUDO pacman -Sy --noconfirm --needed debootstrap debian-archive-keyring 2>/dev/null || true
        elif command -v apt-get >/dev/null 2>&1; then
            echo "📥 Installing mmdebstrap and debian-archive-keyring on Debian/Ubuntu host..."
            $SUDO apt-get update -y 2>/dev/null || true
            $SUDO apt-get install -y mmdebstrap debian-archive-keyring 2>/dev/null || true
        fi
    fi

    if command -v mmdebstrap >/dev/null 2>&1; then
        echo "Using mmdebstrap..."
        $SUDO mmdebstrap \
            --architecture="$ARCH" \
            --components="main,contrib,non-free,non-free-firmware" \
            --variant=apt \
            --include="$PACKAGES" \
            "$DEBIAN_VERSION" \
            "$BASE_DIR" \
            "$MIRROR"
    elif command -v debootstrap >/dev/null 2>&1; then
        echo "Using debootstrap (minbase + apt install)..."
        $SUDO debootstrap \
            --arch="$ARCH" \
            --components="main,contrib,non-free,non-free-firmware" \
            --variant=minbase \
            "$DEBIAN_VERSION" \
            "$BASE_DIR" \
            "$MIRROR"
        
        # Configure sources.list
        $SUDO bash -c "cat << 'SOURCES' > '$BASE_DIR/etc/apt/sources.list'
deb $MIRROR $DEBIAN_VERSION main contrib non-free non-free-firmware
deb $MIRROR $DEBIAN_VERSION-updates main contrib non-free non-free-firmware
deb http://security.debian.org/debian-security $DEBIAN_VERSION-security main contrib non-free non-free-firmware
SOURCES"

        # Mount virtual filesystems and install packages cleanly
        $SUDO mount -t proc proc "$BASE_DIR/proc" 2>/dev/null || true
        $SUDO mount -t sysfs sys "$BASE_DIR/sys" 2>/dev/null || true
        $SUDO mount --bind /dev "$BASE_DIR/dev" 2>/dev/null || true
        $SUDO mount --bind /dev/pts "$BASE_DIR/dev/pts" 2>/dev/null || true

        PKG_SPACE=$(grep -v '^#' "$PACKAGE_LIST_FILE" | grep -v '^$' | tr '\n' ' ')
        $SUDO chroot "$BASE_DIR" /bin/bash -c "
            export DEBIAN_FRONTEND=noninteractive
            apt-get update
            apt-get install -y --no-install-recommends $PKG_SPACE
            apt-get clean
        "

        $SUDO umount -l "$BASE_DIR/dev/pts" 2>/dev/null || true
        $SUDO umount -l "$BASE_DIR/dev" 2>/dev/null || true
        $SUDO umount -l "$BASE_DIR/sys" 2>/dev/null || true
        $SUDO umount -l "$BASE_DIR/proc" 2>/dev/null || true
    else
        echo "❌ Neither mmdebstrap nor debootstrap is installed. Please install debootstrap."
        exit 1
    fi

    # Save the package list into the base for future change detection
    grep -v '^#' "$PACKAGE_LIST_FILE" | grep -v '^$' | sort -u | $SUDO tee "$BASE_DIR/etc/pulsaros-recovery-base.list" > /dev/null

    echo "✅ Clean Debian base bootstrapped at $BASE_DIR"
else
    echo "✨ Cached clean Debian base found at $BASE_DIR"
    # Ensure any newly added packages in recovery-debian.list are installed in the cached base
    PKG_SPACE=$(grep -v '^#' "$PACKAGE_LIST_FILE" | grep -v '^$' | tr '\n' ' ')
    $SUDO mount -t proc proc "$BASE_DIR/proc" 2>/dev/null || true
    $SUDO mount -t sysfs sys "$BASE_DIR/sys" 2>/dev/null || true
    $SUDO mount --bind /dev "$BASE_DIR/dev" 2>/dev/null || true
    $SUDO mount --bind /dev/pts "$BASE_DIR/dev/pts" 2>/dev/null || true

    $SUDO chroot "$BASE_DIR" /bin/bash -c "
        export DEBIAN_FRONTEND=noninteractive
        apt-get update
        apt-get install -y --no-install-recommends $PKG_SPACE
        apt-get clean
    " 2>/dev/null || true

    $SUDO umount -l "$BASE_DIR/dev/pts" 2>/dev/null || true
    $SUDO umount -l "$BASE_DIR/dev" 2>/dev/null || true
    $SUDO umount -l "$BASE_DIR/sys" 2>/dev/null || true
    $SUDO umount -l "$BASE_DIR/proc" 2>/dev/null || true
fi

# ==============================================================================
# PHASE 2: Clone clean base → working rootfs (always fresh)
# ==============================================================================

echo "🔄 Cloning clean base into working rootfs..."

# Unmount any leftover mounts from a previous interrupted build
for mp in "$ROOTFS_REC/proc" "$ROOTFS_REC/sys" "$ROOTFS_REC/dev/pts" "$ROOTFS_REC/dev"; do
    if mountpoint -q "$mp" 2>/dev/null; then
        $SUDO umount -l "$mp" 2>/dev/null || true
    fi
done

$SUDO rm -rf "$ROOTFS_REC"
$SUDO rsync -aHAXx --delete "$BASE_DIR/" "$ROOTFS_REC/"

echo "✅ Fresh clone ready at $ROOTFS_REC"

# ==============================================================================
# PHASE 3: Configure Recovery OS inside the fresh clone
# ==============================================================================

echo "⚙️ Configuring Recovery Environment (live user, autologin, Openbox, Rust assistant)..."

# Mount virtual filesystems and configure DNS for package installation
$SUDO mount -t proc proc "$ROOTFS_REC/proc" 2>/dev/null || true
$SUDO mount -t sysfs sys "$ROOTFS_REC/sys" 2>/dev/null || true
$SUDO mount --bind /dev "$ROOTFS_REC/dev" 2>/dev/null || true
$SUDO mount --bind /dev/pts "$ROOTFS_REC/dev/pts" 2>/dev/null || true

$SUDO rm -f "$ROOTFS_REC/etc/resolv.conf"
printf "nameserver 1.1.1.1\nnameserver 8.8.8.8\nnameserver 8.8.4.4\n" | $SUDO tee "$ROOTFS_REC/etc/resolv.conf" > /dev/null

# Set hostname and networking
$SUDO bash -c "echo 'pulsaros-recovery' > '$ROOTFS_REC/etc/hostname'"
$SUDO bash -c "cat << 'HOSTS' > '$ROOTFS_REC/etc/hosts'
127.0.0.1   localhost
127.0.1.1   pulsaros-recovery
::1         localhost ip6-localhost ip6-loopback
HOSTS"

# Set up Inled APT repository
echo "🔑 Configuring Inled repository (apt.inled.es)..."
$SUDO mkdir -p "$ROOTFS_REC/usr/share/keyrings" "$ROOTFS_REC/etc/apt/sources.list.d" "$ROOTFS_REC/etc/apt/preferences.d"
if [ -f "$CONFIG_DIR/inled-archive-keyring.gpg" ]; then
    $SUDO cp "$CONFIG_DIR/inled-archive-keyring.gpg" "$ROOTFS_REC/usr/share/keyrings/inled-archive-keyring.gpg"
elif [ -f "/usr/share/keyrings/inled-archive-keyring.gpg" ]; then
    $SUDO cp "/usr/share/keyrings/inled-archive-keyring.gpg" "$ROOTFS_REC/usr/share/keyrings/inled-archive-keyring.gpg"
fi

$SUDO bash -c "cat << 'INLEDLIST' > '$ROOTFS_REC/etc/apt/sources.list.d/inled.list'
deb [signed-by=/usr/share/keyrings/inled-archive-keyring.gpg] https://apt.inled.es ${BRANCH:-stable} main
INLEDLIST"

$SUDO bash -c "cat << 'INLEDPIN' > '$ROOTFS_REC/etc/apt/preferences.d/99inled'
Package: *
Pin: origin \"apt.inled.es\"
Pin-Priority: 990
INLEDPIN"

# Install Pulsar OS packages from apt.inled.es
echo "📦 Installing Pulsar OS packages (pulsaros-recovery, pulsaros-flashback-machine, pulsaros-flydrop, pulsaros-boot-icons, pulsaros-plymouth, pulsaros-theme)..."
$SUDO chroot "$ROOTFS_REC" /bin/bash -c "
    export DEBIAN_FRONTEND=noninteractive
    echo 'DPkg::options { \"--force-overwrite\"; };' > /etc/apt/apt.conf.d/99force-overwrite
    apt-get update
    apt-get install -y --no-install-recommends \
        pulsaros-recovery \
        pulsaros-snapshots \
        pulsaros-flashback-machine \
        pulsaros-flydrop \
        pulsaros-boot-icons \
        pulsaros-plymouth \
        pulsaros-theme || true
    # Install Seafari with its full runtime library dependencies (GTK3/DBus-GLib/NSS/ALSA) so it never exits 255
    apt-get install -y \
        libasound2t64 libgtk-3-0t64 libdbus-1-3 libgdk-pixbuf-2.0-0 \
        libdbus-glib-1-2 libnss3 libxtst6 libxcomposite1 libxdamage1 libxfixes3 libxrandr2 libpci3 \
        libx11-xcb1 libxt6 libxcb-shm0 libfontconfig1 libfreetype6 \
        seafari || { apt-get update && apt-get install -y --fix-missing libasound2t64 libgtk-3-0t64 libdbus-1-3 libgdk-pixbuf-2.0-0 libdbus-glib-1-2 libnss3 libxtst6 libxcomposite1 libxdamage1 libxfixes3 libxrandr2 libpci3 libx11-xcb1 libxt6 libxcb-shm0 seafari; }
    apt-get -f install -y 2>/dev/null || true
    rm -f /etc/apt/apt.conf.d/99force-overwrite
    apt-get clean
"

# Optional local overrides for development mode
if [ "$USE_LOCAL_PKGS" = "true" ] || [ -f "$PULSAR_ROOT/PKG/pulsaros-recovery/usr/bin/pulsar-recovery-assistant" ] || [ -d "$PULSAR_ROOT/PKG/pulsaros-flydrop" ]; then
    if [ -f "$PULSAR_ROOT/PKG/pulsaros-recovery/usr/bin/pulsar-recovery-assistant" ]; then
        echo "📂 Overriding with local Rust recovery assistant binary..."
        $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-recovery/usr/bin/pulsar-recovery-assistant" "$ROOTFS_REC/usr/bin/"
    fi
    if [ -f "$PULSAR_ROOT/PKG/pulsaros-recovery/usr/bin/pulsaros-recovery" ]; then
        $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-recovery/usr/bin/pulsaros-recovery" "$ROOTFS_REC/usr/bin/"
        $SUDO chmod +x "$ROOTFS_REC/usr/bin/pulsaros-recovery"
    fi
    if [ -d "$PULSAR_ROOT/PKG/pulsaros-recovery/usr/share/pulsaros-recovery" ]; then
        $SUDO cp -rf "$PULSAR_ROOT/PKG/pulsaros-recovery/usr/share/pulsaros-recovery/." "$ROOTFS_REC/usr/share/pulsaros-recovery/" 2>/dev/null || true
    fi
    $SUDO mkdir -p "$ROOTFS_REC/usr/share/backgrounds"
    $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-essential/usr/share/backgrounds/pulsar-os-default.jpeg" "$ROOTFS_REC/usr/share/backgrounds/pulsar-os-default.jpeg" 2>/dev/null || true
    $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-essential/usr/share/backgrounds/pulsar-os-default-blurred.jpeg" "$ROOTFS_REC/usr/share/backgrounds/pulsar-os-default-blurred.jpeg" 2>/dev/null || true
    if [ -d "$PULSAR_ROOT/PKG/pulsaros-snapshots" ]; then
        echo "📂 Overriding with local pulsaros-snapshots package files..."
        $SUDO mkdir -p "$ROOTFS_REC/usr/bin" "$ROOTFS_REC/etc/pulsaros" "$ROOTFS_REC/usr/share/polkit-1/actions" "$ROOTFS_REC/usr/share/pulsaros-snapshots"
        $SUDO install -m 755 "$PULSAR_ROOT/PKG/pulsaros-snapshots/usr/bin/pulsaros-snapshot" "$ROOTFS_REC/usr/bin/pulsaros-snapshot"
        [ -f "$ROOTFS_REC/etc/pulsaros/snapshots.conf" ] || $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-snapshots/etc/pulsaros/snapshots.conf" "$ROOTFS_REC/etc/pulsaros/snapshots.conf"
        $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-snapshots/usr/share/polkit-1/actions/org.pulsaros.snapshots.policy" "$ROOTFS_REC/usr/share/polkit-1/actions/" 2>/dev/null || true
        $SUDO cp -rf "$PULSAR_ROOT/PKG/pulsaros-snapshots/usr/share/pulsaros-snapshots/." "$ROOTFS_REC/usr/share/pulsaros-snapshots/" 2>/dev/null || true
    fi
    # The live installer (recovery.py) needs these; fail the build instead of shipping an ISO that dies at "No such file: sgdisk".
    for _bin in sgdisk parted wipefs mkfs.btrfs mkfs.vfat cryptsetup rsync zstd unsquashfs fuser lspci lsusb os-prober git ping lsblk blkid findmnt mountpoint nmcli efibootmgr; do
        if ! $SUDO chroot "$ROOTFS_REC" /bin/sh -c "PATH=/usr/sbin:/sbin:/usr/bin:/bin; command -v $_bin" >/dev/null 2>&1; then
            echo "❌ Recovery image is missing $_bin (needed by the installer). Check configs/recovery-debian.list"; exit 1
        fi
    done
    if [ -d "$PULSAR_ROOT/PKG/pulsaros-flashback-machine" ]; then
        echo "📂 Overriding with local Flashback Machine package files..."
        $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-flashback-machine/usr/bin/pulsaros-flashback-machine" "$ROOTFS_REC/usr/bin/" 2>/dev/null || true
        $SUDO mkdir -p "$ROOTFS_REC/usr/share/pulsaros-flashback-machine" "$ROOTFS_REC/usr/share/applications"
        $SUDO cp -rf "$PULSAR_ROOT/PKG/pulsaros-flashback-machine/usr/share/pulsaros-flashback-machine/." "$ROOTFS_REC/usr/share/pulsaros-flashback-machine/" 2>/dev/null || true
        $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-flashback-machine/usr/share/applications/pulsaros-flashback-machine.desktop" "$ROOTFS_REC/usr/share/applications/" 2>/dev/null || true
        $SUDO chmod +x "$ROOTFS_REC/usr/bin/pulsaros-flashback-machine" "$ROOTFS_REC/usr/share/pulsaros-flashback-machine/cli.py" 2>/dev/null || true
    fi
    if [ -d "$PULSAR_ROOT/PKG/pulsaros-flydrop" ]; then
        echo "📂 Installing FlyDrop package files into recovery..."
        $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-flydrop/usr/bin/flydrop" "$ROOTFS_REC/usr/bin/" 2>/dev/null || true
        $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-flydrop/usr/bin/flydrop-daemon" "$ROOTFS_REC/usr/bin/" 2>/dev/null || true
        $SUDO mkdir -p "$ROOTFS_REC/usr/share/flydrop" "$ROOTFS_REC/usr/share/applications" "$ROOTFS_REC/etc/xdg/autostart"
        $SUDO cp -rf "$PULSAR_ROOT/PKG/pulsaros-flydrop/usr/share/flydrop/." "$ROOTFS_REC/usr/share/flydrop/" 2>/dev/null || true
        $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-flydrop/usr/share/applications/es.pulsaros.FlyDrop.desktop" "$ROOTFS_REC/usr/share/applications/" 2>/dev/null || true
        if [ -d "$PULSAR_ROOT/PKG/pulsaros-flydrop/usr/share/icons" ]; then
            $SUDO cp -rf "$PULSAR_ROOT/PKG/pulsaros-flydrop/usr/share/icons/." "$ROOTFS_REC/usr/share/icons/" 2>/dev/null || true
        fi
        $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-flydrop/etc/xdg/autostart/flydrop-daemon.desktop" "$ROOTFS_REC/etc/xdg/autostart/" 2>/dev/null || true
        $SUDO chmod +x "$ROOTFS_REC/usr/bin/flydrop" "$ROOTFS_REC/usr/bin/flydrop-daemon" 2>/dev/null || true
        $SUDO chmod +x "$ROOTFS_REC/usr/share/flydrop/ui/"*.py 2>/dev/null || true
    fi
    if [ -d "$PULSAR_ROOT/PKG/pulsar-boot-icons" ]; then
        $SUDO cp -rf "$PULSAR_ROOT/PKG/pulsar-boot-icons/." "$ROOTFS_REC/usr/share/pulsar-boot-icons/" 2>/dev/null || true
    fi
fi

# Always ensure Recovery / Live background wallpapers exist (works both locally and in CI)
$SUDO mkdir -p "$ROOTFS_REC/usr/share/backgrounds" "$ROOTFS_REC/usr/share/pulsaros-recovery"
if [ ! -s "$ROOTFS_REC/usr/share/backgrounds/pulsar-os-default.jpeg" ]; then
    if [ -f "$PULSAR_ROOT/PKG/pulsaros-essential/usr/share/backgrounds/pulsar-os-default.jpeg" ]; then
        $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-essential/usr/share/backgrounds/pulsar-os-default.jpeg" "$ROOTFS_REC/usr/share/backgrounds/pulsar-os-default.jpeg"
    elif "$SCRIPT_DIR/fetch-from-apt.sh" pulsaros-essential "${BRANCH:-stable}" usr/share/backgrounds/pulsar-os-default.jpeg "$ROOTFS_REC/usr/share/backgrounds/pulsar-os-default.jpeg"; then
        echo "🎨 Default wallpaper taken from the published pulsaros-essential package"
    elif [ -f "$ROOTFS_REC/usr/share/backgrounds/gnome/pulsar-wallpaper.png" ]; then
        $SUDO cp -f "$ROOTFS_REC/usr/share/backgrounds/gnome/pulsar-wallpaper.png" "$ROOTFS_REC/usr/share/backgrounds/pulsar-os-default.jpeg"
    else
        echo "WARN: pulsar-os-default.jpeg not found in PKG/pulsaros-essential (no remote fallback: the old wallpaper is retired)"
    fi
fi
if [ ! -s "$ROOTFS_REC/usr/share/backgrounds/pulsar-os-default-blurred.jpeg" ]; then
    if [ -f "/usr/share/backgrounds/pulsar-os-default-blurred.jpeg" ]; then
        $SUDO cp -f "/usr/share/backgrounds/pulsar-os-default-blurred.jpeg" "$ROOTFS_REC/usr/share/backgrounds/pulsar-os-default-blurred.jpeg"
    elif "$SCRIPT_DIR/fetch-from-apt.sh" pulsaros-essential "${BRANCH:-stable}" usr/share/backgrounds/pulsar-os-default-blurred.jpeg "$ROOTFS_REC/usr/share/backgrounds/pulsar-os-default-blurred.jpeg"; then
        echo "🎨 Blurred wallpaper taken from the published pulsaros-essential package"
    elif [ -s "$ROOTFS_REC/usr/share/backgrounds/pulsar-os-default.jpeg" ]; then
        echo "🎨 Generating blurred Pulsar wallpaper for Recovery/Live..."
        $SUDO python3 -c "
from PIL import Image, ImageFilter
im = Image.open('$ROOTFS_REC/usr/share/backgrounds/pulsar-os-default.jpeg').convert('RGB')
im.filter(ImageFilter.GaussianBlur(radius=32)).save('$ROOTFS_REC/usr/share/backgrounds/pulsar-os-default-blurred.jpeg', 'JPEG')
" 2>/dev/null || \
        $SUDO magick "$ROOTFS_REC/usr/share/backgrounds/pulsar-os-default.jpeg" -blur 0x24 "$ROOTFS_REC/usr/share/backgrounds/pulsar-os-default-blurred.jpeg" 2>/dev/null || \
        $SUDO convert "$ROOTFS_REC/usr/share/backgrounds/pulsar-os-default.jpeg" -blur 0x24 "$ROOTFS_REC/usr/share/backgrounds/pulsar-os-default-blurred.jpeg" 2>/dev/null || \
        $SUDO cp -f "$ROOTFS_REC/usr/share/backgrounds/pulsar-os-default.jpeg" "$ROOTFS_REC/usr/share/backgrounds/pulsar-os-default-blurred.jpeg"
    fi
fi
if [ -s "$ROOTFS_REC/usr/share/backgrounds/pulsar-os-default-blurred.jpeg" ]; then
    $SUDO cp -f "$ROOTFS_REC/usr/share/backgrounds/pulsar-os-default-blurred.jpeg" "$ROOTFS_REC/usr/share/pulsaros-recovery/wallpaper.png"
fi

if [ -f "$ROOTFS_REC/usr/bin/pulsar-recovery-assistant" ]; then
    $SUDO chmod +x "$ROOTFS_REC/usr/bin/pulsar-recovery-assistant"
fi

# The recovery assistant's "System Snapshots" screen runs `pulsaros-snapshot`: fail
# the build instead of shipping a recovery that shows "pulsaros-snapshot: not found".
if [ ! -x "$ROOTFS_REC/usr/bin/pulsaros-snapshot" ]; then
    echo "❌ Error: pulsaros-snapshot is missing from the recovery rootfs (package pulsaros-snapshots not installed and no local copy found)."
    exit 1
fi

# Configure user 'live' and permissions
$SUDO chroot "$ROOTFS_REC" /bin/bash -c "
    export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    if ! id live >/dev/null 2>&1; then
        useradd -m -s /bin/bash live
        for g in sudo audio video render tty plugdev disk users input; do
            groupadd -f \"\$g\" 2>/dev/null || true
            usermod -aG \"\$g\" live 2>/dev/null || true
        done
        echo 'live:live' | chpasswd 2>/dev/null || true
        passwd -u live 2>/dev/null || true
    fi
    for g in sudo audio video render tty plugdev disk users input; do
        groupadd -f \"\$g\" 2>/dev/null || true
        usermod -aG \"\$g\" live 2>/dev/null || true
    done
    mkdir -p /etc/sudoers.d
    echo 'live ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/99-live-user
    echo 'ALL ALL=(ALL) NOPASSWD: ALL' >> /etc/sudoers.d/99-live-user
    chmod 0440 /etc/sudoers.d/99-live-user
"

# ==============================================================================
# Recovery desktop MUST be Openbox + pulsar-recovery-assistant (never GNOME)
# ==============================================================================
# Defensive purge: if a cached base ever carries a desktop stack, remove it so the
# recovery environment can only ever boot as Openbox + Recovery Assistant.
echo "🧹 Purging any leftover desktop stack (GNOME/display managers) from recovery rootfs..."
$SUDO chroot "$ROOTFS_REC" /bin/bash -c "
    export DEBIAN_FRONTEND=noninteractive
    apt-get purge -y gdm3 gdm gnome-shell gnome-core gnome-session \
        lightdm sddm x-display-manager metacity mutter fluxbox epiphany-browser epiphany-browser-data 2>/dev/null || true
    apt-get autoremove -y 2>/dev/null || true
    apt-get clean
" || true
$SUDO rm -f "$ROOTFS_REC/usr/bin/gnome-session" "$ROOTFS_REC/usr/bin/startfluxbox" 2>/dev/null || true

if [ ! -x "$ROOTFS_REC/usr/bin/openbox" ]; then
    echo "❌ Error: /usr/bin/openbox missing in recovery rootfs."
    echo "    'openbox' must be present in configs/recovery-debian.list"
    exit 1
fi
if [ ! -x "$ROOTFS_REC/usr/bin/pulsar-recovery-assistant" ]; then
    echo "❌ Error: /usr/bin/pulsar-recovery-assistant missing in recovery rootfs."
    exit 1
fi

# Configure dedicated systemd graphical service for recovery (bypasses agetty/PAM login loop completely)
$SUDO bash -c "cat << 'GUISVC' > '$ROOTFS_REC/etc/systemd/system/pulsar-recovery-gui.service'
[Unit]
Description=Pulsar OS Recovery GUI (Openbox + Pulsar Recovery Assistant)
After=systemd-user-sessions.service plymouth-quit-wait.service
Wants=systemd-user-sessions.service
Conflicts=getty@tty1.service

[Service]
Type=simple
User=root
WorkingDirectory=/root
Environment=HOME=/root
Environment=USER=root
Environment=LOGNAME=root
Environment=DISPLAY=:0
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
Environment=GTK_THEME=MacTahoe-Dark
Environment=GDK_BACKEND=x11
Environment=NO_AT_BRIDGE=1
Environment=XCURSOR_THEME=MacTahoe-dark
Environment=XCURSOR_SIZE=24
TTYPath=/dev/tty1
TTYReset=yes
TTYVHangup=yes
StandardInput=tty
StandardOutput=null
StandardError=journal
ExecStartPre=-/usr/bin/plymouth --quit --retain-splash
ExecStartPre=-/usr/local/bin/pulsar-tty-quiet
ExecStart=/usr/bin/xinit /etc/X11/xinit/xinitrc.recovery -- /usr/bin/X :0 vt1 -keeptty -nolisten tcp
ExecStopPost=-/usr/local/bin/pulsar-tty-shutdown
Restart=always
RestartSec=2

[Install]
WantedBy=graphical.target
GUISVC"

# Enable the GUI service DETERMINISTICALLY.
# `systemctl enable` inside the chroot silently fails (no running systemd/dbus),
# which used to ship an image with NO X at all (black screen). Creating the
# wants symlinks by hand guarantees the desktop really starts.
$SUDO mkdir -p "$ROOTFS_REC/etc/systemd/system/graphical.target.wants" \
             "$ROOTFS_REC/etc/systemd/system/multi-user.target.wants"
$SUDO ln -sf /etc/systemd/system/pulsar-recovery-gui.service \
    "$ROOTFS_REC/etc/systemd/system/graphical.target.wants/pulsar-recovery-gui.service"
$SUDO ln -sf /etc/systemd/system/pulsar-recovery-gui.service \
    "$ROOTFS_REC/etc/systemd/system/multi-user.target.wants/pulsar-recovery-gui.service"

# Mask anything that could hijack the console with a GNOME/other session.
# Even if a future apt pull sneaks a display manager in, the recovery
# environment can only ever come up as Openbox + Recovery Assistant.
for _svc in getty@tty1.service gdm3.service gdm.service lightdm.service \
            sddm.service display-manager.service x-display-manager.service \
            plymouth-quit-wait.service; do
    $SUDO ln -sf /dev/null "$ROOTFS_REC/etc/systemd/system/$_svc"
done

$SUDO chroot "$ROOTFS_REC" /bin/bash -c "
    systemctl --root=/ enable pulsar-recovery-gui.service 2>/dev/null || true
    systemctl set-default graphical.target 2>/dev/null || true
" || true

# Fail loudly instead of shipping a headless (black screen) recovery image.
if [ ! -L "$ROOTFS_REC/etc/systemd/system/graphical.target.wants/pulsar-recovery-gui.service" ]; then
    echo "❌ Error: pulsar-recovery-gui.service is not enabled (recovery would boot headless)."
    exit 1
fi
echo "✅ pulsar-recovery-gui.service enabled (Openbox + Recovery Assistant on tty1)"

# Silence systemd status lines on tty1 during boot/reboot/shutdown
$SUDO mkdir -p "$ROOTFS_REC/etc/systemd/system.conf.d"
$SUDO bash -c "cat << 'SYSCONF' > '$ROOTFS_REC/etc/systemd/system.conf.d/99-quiet.conf'
[Manager]
ShowStatus=no
LogLevel=err
LogTarget=journal
SYSCONF"

# Quiet TTY / shutdown helpers so Openbox never flashes console logs on boot or shutdown
$SUDO tee "$ROOTFS_REC/usr/local/bin/pulsar-tty-quiet" > /dev/null << 'TTYQUIET'
#!/bin/sh
[ -w /proc/sys/kernel/printk ] && echo "0 0 0 0" > /proc/sys/kernel/printk 2>/dev/null || true
dmesg -n 1 2>/dev/null || true
printf '\033[?25l\033[2J\033[H' > /dev/tty1 2>/dev/null || true
TTYQUIET

$SUDO tee "$ROOTFS_REC/usr/local/bin/pulsar-tty-shutdown" > /dev/null << 'TTYSHUT'
#!/bin/sh
[ -w /proc/sys/kernel/printk ] && echo "0 0 0 0" > /proc/sys/kernel/printk 2>/dev/null || true
dmesg -n 1 2>/dev/null || true
printf '\033[?25l\033[2J\033[H' > /dev/tty1 2>/dev/null || true
plymouthd --mode=shutdown --attach-to-session 2>/dev/null || true
plymouth --show-splash 2>/dev/null || true
TTYSHUT

$SUDO tee "$ROOTFS_REC/usr/local/bin/pulsar-quiet-reboot" > /dev/null << 'QREB'
#!/bin/sh
/usr/local/bin/pulsar-tty-shutdown
exec systemctl --no-wall reboot
QREB

$SUDO tee "$ROOTFS_REC/usr/local/bin/pulsar-quiet-poweroff" > /dev/null << 'QPWR'
#!/bin/sh
/usr/local/bin/pulsar-tty-shutdown
exec systemctl --no-wall poweroff
QPWR

$SUDO chmod +x "$ROOTFS_REC/usr/local/bin/pulsar-tty-quiet" \
               "$ROOTFS_REC/usr/local/bin/pulsar-tty-shutdown" \
               "$ROOTFS_REC/usr/local/bin/pulsar-quiet-reboot" \
               "$ROOTFS_REC/usr/local/bin/pulsar-quiet-poweroff"

# Configure X11 permissions
$SUDO mkdir -p "$ROOTFS_REC/etc/X11/xinit"
$SUDO bash -c "cat << 'XWRAP' > '$ROOTFS_REC/etc/X11/Xwrapper.config'
allowed_users=anybody
needs_root_rights=yes
XWRAP"
$SUDO chmod 4755 "$ROOTFS_REC/usr/lib/xorg/Xorg.wrap" 2>/dev/null || true

# Configure xinitrc + Openbox session for the Recovery Assistant
for _h in "$ROOTFS_REC/home/live" "$ROOTFS_REC/root" "$ROOTFS_REC/etc/skel"; do
    $SUDO mkdir -p "$_h/.config/openbox"
done

$SUDO bash -c "cat << 'XINIT' > '$ROOTFS_REC/etc/X11/xinit/xinitrc.recovery'
#!/bin/sh
# Pulsar OS Recovery session: Openbox + Pulsar Recovery Assistant
exec >/tmp/pulsaros-xinit.log 2>&1
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export DISPLAY=:0
export GDK_BACKEND=x11
export GSK_RENDERER=cairo
export NO_AT_BRIDGE=1
chmod 1777 /dev/shm 2>/dev/null || true
# Silence kernel/console log spam on TTY1 during Openbox start/reboot
[ -w /proc/sys/kernel/printk ] && echo \"0 0 0 0\" > /proc/sys/kernel/printk 2>/dev/null || true
dmesg -n 1 2>/dev/null || true
printf '\\033[?25l\\033[2J\\033[H' > /dev/tty1 2>/dev/null || true
export GTK_THEME=\"MacTahoe-Light\"
export XCURSOR_THEME=\"MacTahoe-dark\"
export XCURSOR_SIZE=\"24\"
if command -v picom >/dev/null 2>&1; then
    picom --config /etc/xdg/picom.conf -b 2>/dev/null || true
fi
if command -v feh >/dev/null 2>&1; then
    if [ -f /usr/share/backgrounds/pulsar-os-default-blurred.jpeg ]; then
        feh --bg-fill /usr/share/backgrounds/pulsar-os-default-blurred.jpeg 2>/dev/null || true
    elif [ -f /usr/share/backgrounds/pulsar-os-default.jpeg ]; then
        feh --bg-fill /usr/share/backgrounds/pulsar-os-default.jpeg 2>/dev/null || true
    fi
else
    xsetroot -solid '#1e293b'
fi
plymouth --quit 2>/dev/null || true
xset s off -dpms
[ -f /root/.Xresources ] && xrdb -merge /root/.Xresources 2>/dev/null || true
[ -f ~/.Xresources ] && xrdb -merge ~/.Xresources 2>/dev/null || true
xhost +local: 2>/dev/null || xhost + 2>/dev/null || true
# Session bus for GTK4/libadwaita widgets
if command -v dbus-launch >/dev/null 2>&1; then
    eval \$(dbus-launch --sh-syntax)
fi
# Autostart the Pulsar OS Installer (recovery.py) in Live Installer mode,
# or Recovery Assistant in Recovery mode.
if grep -qw "pulsar.mode=installer" /proc/cmdline 2>/dev/null && [ -x /usr/bin/pulsaros-recovery ]; then
    /usr/bin/pulsaros-recovery &
elif [ -f /usr/bin/pulsar-recovery-assistant ]; then
    /usr/bin/pulsar-recovery-assistant &
fi
exec /usr/bin/openbox --config-file /etc/xdg/openbox/rc.xml
XINIT"

$SUDO cp -f "$ROOTFS_REC/etc/X11/xinit/xinitrc.recovery" "$ROOTFS_REC/home/live/.xinitrc"
$SUDO cp -f "$ROOTFS_REC/etc/X11/xinit/xinitrc.recovery" "$ROOTFS_REC/root/.xinitrc"
$SUDO cp -f "$ROOTFS_REC/etc/X11/xinit/xinitrc.recovery" "$ROOTFS_REC/etc/skel/.xinitrc"
$SUDO chmod +x "$ROOTFS_REC/etc/X11/xinit/xinitrc.recovery" "$ROOTFS_REC/home/live/.xinitrc" "$ROOTFS_REC/root/.xinitrc" "$ROOTFS_REC/etc/skel/.xinitrc"

# Openbox autostart: launch Installer or Recovery Assistant depending on boot mode
$SUDO bash -c "cat << 'OB_AUTOSTART' > '$ROOTFS_REC/etc/xdg/openbox/autostart'
# Pulsar OS Live / Recovery — start the appropriate assistant automatically
if [ -x /usr/bin/flydrop-daemon ]; then
    /usr/bin/flydrop-daemon &
fi
if grep -qw \"pulsar.mode=installer\" /proc/cmdline 2>/dev/null && [ -x /usr/bin/pulsaros-recovery ]; then
    /usr/bin/pulsaros-recovery
else
    /usr/bin/pulsar-recovery-assistant
fi
OB_AUTOSTART"

# Configure clean Openbox right-click menu
$SUDO bash -c "cat << 'OB_MENU' > '$ROOTFS_REC/etc/xdg/openbox/menu.xml'
<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<openbox_menu xmlns=\"http://openbox.org/3.4/menu\">
  <menu id=\"root-menu\" label=\"Pulsar OS Recovery\">
    <item label=\"Recovery Assistant\">
      <action name=\"Execute\"><command>/usr/bin/pulsar-recovery-assistant</command></action>
    </item>
    <item label=\"OpenCode\">
      <action name=\"Execute\"><command>/usr/bin/lxterminal -t \"OpenCode\" -e /usr/local/bin/opencode</command></action>
    </item>
    <item label=\"FlyDrop\">
      <action name=\"Execute\"><command>/usr/bin/flydrop send</command></action>
    </item>
    <item label=\"GParted\">
      <action name=\"Execute\"><command>/usr/sbin/gparted</command></action>
    </item>
    <item label=\"Root Terminal\">
      <action name=\"Execute\"><command>/usr/bin/lxterminal -t \"Root Terminal\" -e /bin/bash</command></action>
    </item>
    <separator/>
    <item label=\"Restart Desktop\">
      <action name=\"Reconfigure\"/>
    </item>
    <item label=\"Reboot\">
      <action name=\"Exit\"><command>/usr/local/bin/pulsar-quiet-reboot</command></action>
    </item>
    <item label=\"Shutdown\">
      <action name=\"Exit\"><command>/usr/local/bin/pulsar-quiet-poweroff</command></action>
    </item>
  </menu>
</openbox_menu>
OB_MENU"

$SUDO bash -c "cat << 'OB_RC' > '$ROOTFS_REC/etc/xdg/openbox/rc.xml'
<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<openbox_config xmlns=\"http://openbox.org/3.4/rc\">
  <focus>
    <focusNew>yes</focusNew>
    <followMouse>no</followMouse>
  </focus>
  <theme>
    <name>Pulsar-macOS</name>
    <titleLayout>CIML</titleLayout>
    <keepBorder>no</keepBorder>
    <animateIconify>yes</animateIconify>
    <font place=\"ActiveWindow\"><name>Inter</name><size>10</size><weight>SemiBold</weight><slant>Normal</slant></font>
    <font place=\"InactiveWindow\"><name>Inter</name><size>10</size><weight>Normal</weight><slant>Normal</slant></font>
    <font place=\"MenuHeader\"><name>Inter</name><size>10</size><weight>SemiBold</weight><slant>Normal</slant></font>
    <font place=\"MenuItem\"><name>Inter</name><size>10</size><weight>Normal</weight><slant>Normal</slant></font>
  </theme>
  <desktops><number>1</number></desktops>
  <resize><drawContents>yes</drawContents></resize>
  <applications/>
  <keyboard>
    <keybind key=\"A-F4\">
      <action name=\"Close\"/>
    </keybind>
    <keybind key=\"A-Tab\">
      <action name=\"NextWindow\">
        <finalactions>
          <action name=\"Focus\"/>
          <action name=\"Raise\"/>
          <action name=\"Unshade\"/>
        </finalactions>
      </action>
    </keybind>
    <keybind key=\"A-S-Tab\">
      <action name=\"PreviousWindow\">
        <finalactions>
          <action name=\"Focus\"/>
          <action name=\"Raise\"/>
          <action name=\"Unshade\"/>
        </finalactions>
      </action>
    </keybind>
  </keyboard>
  <mouse>
    <dragThreshold>8</dragThreshold>
    <doubleClickTime>500</doubleClickTime>
    <screenEdgeWarpTime>0</screenEdgeWarpTime>
    <context name=\"Frame\">
      <mousebind button=\"A-Left\" action=\"Press\">
        <action name=\"Focus\"/><action name=\"Raise\"/>
      </mousebind>
      <mousebind button=\"A-Left\" action=\"Click\">
        <action name=\"Unshade\"/>
      </mousebind>
      <mousebind button=\"A-Left\" action=\"Drag\">
        <action name=\"Move\"/>
      </mousebind>
      <mousebind button=\"A-Right\" action=\"Press\">
        <action name=\"Focus\"/><action name=\"Raise\"/><action name=\"Unshade\"/>
      </mousebind>
      <mousebind button=\"A-Right\" action=\"Drag\">
        <action name=\"Resize\"/>
      </mousebind>
    </context>
    <context name=\"Titlebar\">
      <mousebind button=\"Left\" action=\"Drag\">
        <action name=\"Move\"/>
      </mousebind>
      <mousebind button=\"Left\" action=\"DoubleClick\">
        <action name=\"ToggleMaximize\"/>
      </mousebind>
      <mousebind button=\"Left\" action=\"Press\">
        <action name=\"Focus\"/><action name=\"Raise\"/>
      </mousebind>
    </context>
    <context name=\"Titlebar Top Right Bottom Left TLCorner TRCorner BRCorner BLCorner\">
      <mousebind button=\"Left\" action=\"Press\">
        <action name=\"Focus\"/><action name=\"Raise\"/><action name=\"Unshade\"/>
      </mousebind>
      <mousebind button=\"Right\" action=\"Press\">
        <action name=\"Focus\"/><action name=\"Raise\"/>
        <action name=\"ShowMenu\"><menu>client-menu</menu></action>
      </mousebind>
    </context>
    <context name=\"Top\">
      <mousebind button=\"Left\" action=\"Drag\">
        <action name=\"Resize\"><edge>top</edge></action>
      </mousebind>
    </context>
    <context name=\"Left\">
      <mousebind button=\"Left\" action=\"Drag\">
        <action name=\"Resize\"><edge>left</edge></action>
      </mousebind>
    </context>
    <context name=\"Right\">
      <mousebind button=\"Left\" action=\"Drag\">
        <action name=\"Resize\"><edge>right</edge></action>
      </mousebind>
    </context>
    <context name=\"Bottom\">
      <mousebind button=\"Left\" action=\"Drag\">
        <action name=\"Resize\"><edge>bottom</edge></action>
      </mousebind>
    </context>
    <context name=\"TRCorner BRCorner TLCorner BLCorner\">
      <mousebind button=\"Left\" action=\"Drag\">
        <action name=\"Resize\"/>
      </mousebind>
    </context>
    <context name=\"Client\">
      <mousebind button=\"Left\" action=\"Press\">
        <action name=\"Focus\"/><action name=\"Raise\"/>
      </mousebind>
      <mousebind button=\"Middle\" action=\"Press\">
        <action name=\"Focus\"/><action name=\"Raise\"/>
      </mousebind>
      <mousebind button=\"Right\" action=\"Press\">
        <action name=\"Focus\"/><action name=\"Raise\"/>
      </mousebind>
    </context>
    <context name=\"Iconify\">
      <mousebind button=\"Left\" action=\"Press\">
        <action name=\"Focus\"/><action name=\"Raise\"/><action name=\"Unshade\"/>
      </mousebind>
      <mousebind button=\"Left\" action=\"Click\">
        <action name=\"Iconify\"/>
      </mousebind>
    </context>
    <context name=\"Maximize\">
      <mousebind button=\"Left\" action=\"Press\">
        <action name=\"Focus\"/><action name=\"Raise\"/><action name=\"Unshade\"/>
      </mousebind>
      <mousebind button=\"Left\" action=\"Click\">
        <action name=\"ToggleMaximize\"/>
      </mousebind>
    </context>
    <context name=\"Close\">
      <mousebind button=\"Left\" action=\"Press\">
        <action name=\"Focus\"/><action name=\"Raise\"/><action name=\"Unshade\"/>
      </mousebind>
      <mousebind button=\"Left\" action=\"Click\">
        <action name=\"Close\"/>
      </mousebind>
      <mousebind button=\"Left\" action=\"Release\">
        <action name=\"Close\"/>
      </mousebind>
    </context>
    <context name=\"Desktop\">
      <mousebind button=\"Left\" action=\"Press\">
        <action name=\"Focus\"/><action name=\"Raise\"/>
      </mousebind>
      <mousebind button=\"Right\" action=\"Press\">
        <action name=\"ShowMenu\"><menu>root-menu</menu></action>
      </mousebind>
    </context>
  </mouse>
</openbox_config>
OB_RC"

for _h in "$ROOTFS_REC/home/live" "$ROOTFS_REC/root" "$ROOTFS_REC/etc/skel"; do
    $SUDO cp -f "$ROOTFS_REC/etc/xdg/openbox/menu.xml" "$_h/.config/openbox/menu.xml"
    $SUDO cp -f "$ROOTFS_REC/etc/xdg/openbox/rc.xml" "$_h/.config/openbox/rc.xml"
    $SUDO cp -f "$ROOTFS_REC/etc/xdg/openbox/autostart" "$_h/.config/openbox/autostart"
done

# Configure passwordless sudo and X11 display preservation for live user
$SUDO mkdir -p "$ROOTFS_REC/etc/sudoers.d"
$SUDO bash -c "cat << 'SUDOERS' > '$ROOTFS_REC/etc/sudoers.d/live'
live ALL=(ALL:ALL) NOPASSWD: ALL
Defaults:live !requiretty
Defaults:live env_keep += \"DISPLAY XAUTHORITY WAYLAND_DISPLAY\"
SUDOERS"
$SUDO chmod 0440 "$ROOTFS_REC/etc/sudoers.d/live"

# Clean bash_profile without auto-exec startx to avoid subshell exit loops
$SUDO bash -c "cat << 'PROFILE' > '$ROOTFS_REC/root/.bash_profile'
# Pulsar OS Recovery Environment
PROFILE"

$SUDO cp -f "$ROOTFS_REC/root/.bash_profile" "$ROOTFS_REC/home/live/.bash_profile"
$SUDO cp -f "$ROOTFS_REC/root/.bash_profile" "$ROOTFS_REC/etc/skel/.bash_profile"

# Ensure proper ownership of live user home directory
$SUDO chown -R 1000:1000 "$ROOTFS_REC/home/live" 2>/dev/null || true

# Configure live-boot shutdown to poweroff/reboot cleanly without media removal prompt
$SUDO mkdir -p "$ROOTFS_REC/etc/live" "$ROOTFS_REC/etc/default"
$SUDO bash -c "cat << 'LIVECONF' > '$ROOTFS_REC/etc/live/boot.conf'
LIVE_NOPROMPT=yes
LIVECONF"
$SUDO bash -c "cat << 'LIVETOOLS' > '$ROOTFS_REC/etc/default/live-tools'
OPTIONS=\"--noprompt\"
LIVETOOLS"
$SUDO rm -f "$ROOTFS_REC/lib/systemd/system-shutdown/live-tools.shutdown" 2>/dev/null || true
$SUDO rm -f "$ROOTFS_REC/usr/lib/systemd/system-shutdown/live-tools.shutdown" 2>/dev/null || true

# Install Pulsar OS Plymouth theme
echo "🎨 Configuring Pulsar OS Plymouth theme into recovery environment..."
$SUDO mkdir -p "$ROOTFS_REC/usr/share/plymouth/themes/pulsar-plymouth"
if [ ! -f "$ROOTFS_REC/usr/share/plymouth/themes/pulsar-plymouth/pulsar-plymouth.plymouth" ]; then
    if [ -d "$BUILD_DIR/rootfs-target-stable-arch/usr/share/plymouth/themes/pulsar-plymouth" ]; then
        $SUDO cp -r "$BUILD_DIR/rootfs-target-stable-arch/usr/share/plymouth/themes/pulsar-plymouth"/* "$ROOTFS_REC/usr/share/plymouth/themes/pulsar-plymouth/"
    elif [ -d "$PULSAR_ROOT/PKG/pulsaros-plymouth/repo" ]; then
        $SUDO cp -r "$PULSAR_ROOT/PKG/pulsaros-plymouth/repo"/* "$ROOTFS_REC/usr/share/plymouth/themes/pulsar-plymouth/"
    else
        TEMP_PLY="/tmp/pulsaros-recovery-plymouth"
        rm -rf "$TEMP_PLY"
        git clone --depth=1 "https://github.com/Inled-Pulsar-OS/plymouth-macoslike" "$TEMP_PLY" 2>/dev/null || true
        if [ -d "$TEMP_PLY" ]; then
            $SUDO cp -r "$TEMP_PLY"/* "$ROOTFS_REC/usr/share/plymouth/themes/pulsar-plymouth/"
            rm -rf "$TEMP_PLY"
        fi
    fi
fi

if [ -d "$ROOTFS_REC/usr/share/plymouth/themes/pulsar-plymouth/images" ]; then
    $SUDO mv "$ROOTFS_REC/usr/share/plymouth/themes/pulsar-plymouth/images"/* "$ROOTFS_REC/usr/share/plymouth/themes/pulsar-plymouth/" 2>/dev/null || true
    $SUDO rm -rf "$ROOTFS_REC/usr/share/plymouth/themes/pulsar-plymouth/images"
fi

$SUDO mkdir -p "$ROOTFS_REC/etc/plymouth"
$SUDO bash -c "cat << 'PLYCONF' > '$ROOTFS_REC/etc/plymouth/plymouthd.conf'
[Daemon]
Theme=pulsar-plymouth
ShowDelay=0
DeviceTimeout=8
UseFirmwareBackground=false
UseSimpledrm=false
PLYCONF"

# ----------------------------------------------------------------------
# Install MacTahoe GTK Theme, Icons & Cursors into Recovery Rootfs
# ----------------------------------------------------------------------
echo "🎨 Configuring MacTahoe theme, icons, and cursor theme into recovery environment..."
$SUDO mkdir -p "$ROOTFS_REC/usr/share/themes" "$ROOTFS_REC/usr/share/icons"

# 1. MacTahoe GTK Theme (Light & Dark)
if [ ! -d "$ROOTFS_REC/usr/share/themes/MacTahoe-Light" ] || [ ! -d "$ROOTFS_REC/usr/share/themes/MacTahoe-Dark" ]; then
    if [ -d "$BUILD_DIR/rootfs-target-stable-arch/usr/share/themes/MacTahoe-Light" ]; then
        $SUDO cp -r "$BUILD_DIR/rootfs-target-stable-arch/usr/share/themes/MacTahoe"* "$ROOTFS_REC/usr/share/themes/"
    elif [ -d "$PULSAR_ROOT/PKG/build/pkg-staging/pulsaros-theme/usr/share/themes/MacTahoe-Light" ]; then
        $SUDO cp -r "$PULSAR_ROOT/PKG/build/pkg-staging/pulsaros-theme/usr/share/themes/MacTahoe"* "$ROOTFS_REC/usr/share/themes/"
    elif [ -d "/usr/share/themes/MacTahoe-Light" ]; then
        $SUDO cp -r "/usr/share/themes/MacTahoe"* "$ROOTFS_REC/usr/share/themes/"
    else
        TEMP_THEME="/tmp/pulsaros-recovery-mactahoe"
        rm -rf "$TEMP_THEME"
        git clone --depth=1 "https://github.com/Inled-Pulsar-OS/MacTahoe-gtk-theme" "$TEMP_THEME" 2>/dev/null || true
        if [ -d "$TEMP_THEME" ]; then
            $SUDO cp -r "$TEMP_THEME/src/MacTahoe"* "$ROOTFS_REC/usr/share/themes/" 2>/dev/null || true
            rm -rf "$TEMP_THEME"
        fi
    fi
fi

# 2. MacTahoe Icons and Cursors
if [ ! -d "$ROOTFS_REC/usr/share/icons/MacTahoe-blue-dark" ]; then
    if [ -d "$BUILD_DIR/rootfs-target-stable-arch/usr/share/icons/MacTahoe-blue-dark" ]; then
        $SUDO cp -r "$BUILD_DIR/rootfs-target-stable-arch/usr/share/icons/MacTahoe"* "$ROOTFS_REC/usr/share/icons/"
    elif [ -d "$PULSAR_ROOT/PKG/build/pkg-staging/pulsaros-theme/usr/share/icons/MacTahoe-blue-dark" ]; then
        $SUDO cp -r "$PULSAR_ROOT/PKG/build/pkg-staging/pulsaros-theme/usr/share/icons/MacTahoe"* "$ROOTFS_REC/usr/share/icons/"
    elif [ -d "/usr/share/icons/MacTahoe-blue-dark" ]; then
        $SUDO cp -r "/usr/share/icons/MacTahoe"* "$ROOTFS_REC/usr/share/icons/"
    else
        TEMP_ICON="/tmp/pulsaros-recovery-mactahoe-icons"
        rm -rf "$TEMP_ICON"
        git clone --depth=1 "https://github.com/Inled-Pulsar-OS/MacTahoe-icon-theme" "$TEMP_ICON" 2>/dev/null || true
        if [ -d "$TEMP_ICON" ]; then
            $SUDO cp -r "$TEMP_ICON/dist/MacTahoe"* "$ROOTFS_REC/usr/share/icons/" 2>/dev/null || true
            rm -rf "$TEMP_ICON"
        fi
    fi
fi

# 3. Ensure MacTahoe-dark and fallback cursor themes are valid with index.theme
$SUDO bash -c "
    for ctheme in MacTahoe-dark MacTahoe-light MacTahoe; do
        if [ -d '$ROOTFS_REC/usr/share/icons/'\"\$ctheme\" ]; then
            cat << 'IDXT' > '$ROOTFS_REC/usr/share/icons/'\"\$ctheme\"'/index.theme'
[Icon Theme]
Name=\$ctheme
Comment=\$ctheme Cursor Theme
Inherits=Adwaita
IDXT
        fi
    done

    mkdir -p '$ROOTFS_REC/usr/share/icons/default'
    cat << 'DEFIDXT' > '$ROOTFS_REC/usr/share/icons/default/index.theme'
[Icon Theme]
Name=Default
Comment=Default Cursor Theme
Inherits=MacTahoe-dark,Adwaita
DEFIDXT

    for icondir in '$ROOTFS_REC'/usr/share/icons/MacTahoe-*; do
        if [ -d \"\$icondir\" ]; then
            if [ ! -f \"\$icondir/index.theme\" ]; then
                bname=\$(basename \"\$icondir\")
                cat << EOI > \"\$icondir/index.theme\"
[Icon Theme]
Name=\$bname
Comment=\$bname Theme
Inherits=MacTahoe-dark,Adwaita
EOI
            fi
            if [ ! -e \"\$icondir/cursors\" ] && [ -d '$ROOTFS_REC/usr/share/icons/MacTahoe-dark/cursors' ]; then
                ln -sfn ../MacTahoe-dark/cursors \"\$icondir/cursors\" 2>/dev/null || true
            fi
        fi
    done
"

# 4. Configure GTK-3.0, GTK-4.0, Xcursor and environment
$SUDO mkdir -p "$ROOTFS_REC/etc/gtk-3.0" "$ROOTFS_REC/home/live/.config/gtk-3.0" "$ROOTFS_REC/home/live/.config/gtk-4.0" "$ROOTFS_REC/root/.config/gtk-3.0" "$ROOTFS_REC/root/.config/gtk-4.0" "$ROOTFS_REC/etc/skel/.config/gtk-3.0" "$ROOTFS_REC/etc/skel/.config/gtk-4.0"

$SUDO bash -c "cat << 'GTK3CONF' > '$ROOTFS_REC/etc/gtk-3.0/settings.ini'
[Settings]
gtk-theme-name = MacTahoe-Light
gtk-icon-theme-name = MacTahoe-blue-light
gtk-cursor-theme-name = MacTahoe-dark
gtk-cursor-theme-size = 24
gtk-application-prefer-dark-theme = 0
gtk-decoration-layout = close,minimize,maximize:
gtk-font-name = Inter 10
GTK3CONF"

# Compact macOS Openbox Theme (Traffic Lights CIML + normal macOS titlebar height) + Picom 12px rounded corners
$SUDO mkdir -p "$ROOTFS_REC/usr/share/themes/Pulsar-macOS/openbox-3" "$ROOTFS_REC/etc/xdg"
$SUDO bash -c "cat << 'OBTHEME' > '$ROOTFS_REC/usr/share/themes/Pulsar-macOS/openbox-3/themerc'
border.width: 1
padding.width: 8
padding.height: 4
window.handle.width: 0
window.client.padding.width: 0
window.client.padding.height: 0
window.active.border.color: #d1d1d6
window.inactive.border.color: #e5e5ea
window.active.title.bg: flat solid
window.active.title.bg.color: #f5f5f7
window.inactive.title.bg: flat solid
window.inactive.title.bg.color: #ececef
window.active.label.bg: parentrelative
window.active.label.text.color: #1d1d1f
window.inactive.label.bg: parentrelative
window.inactive.label.text.color: #8e8e93
window.label.text.justify: center
window.active.button.unpressed.bg: parentrelative
window.active.button.hover.bg: parentrelative
window.active.button.pressed.bg: parentrelative
window.inactive.button.unpressed.bg: parentrelative
window.active.button.close.unpressed.image.color: #ff5f57
window.active.button.close.hover.image.color: #e0443e
window.active.button.iconify.unpressed.image.color: #febc2e
window.active.button.iconify.hover.image.color: #d89e24
window.active.button.max.unpressed.image.color: #28c840
window.active.button.max.hover.image.color: #1aab29
window.inactive.button.close.unpressed.image.color: #d1d1d6
window.inactive.button.iconify.unpressed.image.color: #d1d1d6
window.inactive.button.max.unpressed.image.color: #d1d1d6
menu.border.width: 1
menu.border.color: #d1d1d6
menu.title.bg: flat solid
menu.title.bg.color: #f5f5f7
menu.title.text.color: #1d1d1f
menu.items.bg: flat solid
menu.items.bg.color: #ffffff
menu.items.text.color: #1d1d1f
menu.items.active.bg: flat solid
menu.items.active.bg.color: #0071e3
menu.items.active.text.color: #ffffff
OBTHEME"
for _xbm in close iconify max max_toggled shade; do
$SUDO bash -c "cat << 'XBM' > '$ROOTFS_REC/usr/share/themes/Pulsar-macOS/openbox-3/${_xbm}.xbm'
#define circle_width 12
#define circle_height 12
static unsigned char circle_bits[] = {
   0xf0, 0x00, 0xfc, 0x03, 0xfe, 0x07, 0xfe, 0x07, 0xff, 0x0f, 0xff, 0x0f,
   0xff, 0x0f, 0xff, 0x0f, 0xfe, 0x07, 0xfe, 0x07, 0xfc, 0x03, 0xf0, 0x00 };
XBM"
done
$SUDO bash -c "cat << 'PICOM' > '$ROOTFS_REC/etc/xdg/picom.conf'
backend = \"xrender\";
vsync = false;
use-damage = false;
corner-radius = 12;
rounded-corners-exclude = [
  \"window_type = 'dock'\",
  \"window_type = 'desktop'\",
  \"window_type = 'popup_menu'\",
  \"window_type = 'dropdown_menu'\",
  \"window_type = 'menu'\",
  \"window_type = 'tooltip'\",
  \"class_g = 'XTerm'\",
  \"fullscreen\"
];
shadow = true;
shadow-radius = 16;
shadow-offset-x = -12;
shadow-offset-y = -8;
shadow-opacity = 0.24;
shadow-exclude = [
  \"window_type = 'dock'\",
  \"window_type = 'desktop'\",
  \"window_type = 'popup_menu'\",
  \"window_type = 'dropdown_menu'\",
  \"window_type = 'menu'\",
  \"window_type = 'tooltip'\",
  \"fullscreen\"
];
PICOM"

$SUDO cp -f "$ROOTFS_REC/etc/gtk-3.0/settings.ini" "$ROOTFS_REC/home/live/.config/gtk-3.0/settings.ini"
$SUDO cp -f "$ROOTFS_REC/etc/gtk-3.0/settings.ini" "$ROOTFS_REC/root/.config/gtk-3.0/settings.ini"
$SUDO cp -f "$ROOTFS_REC/etc/gtk-3.0/settings.ini" "$ROOTFS_REC/etc/skel/.config/gtk-3.0/settings.ini"

if [ -d "$ROOTFS_REC/usr/share/themes/MacTahoe-Light/gtk-4.0" ]; then
    $SUDO cp -rf "$ROOTFS_REC/usr/share/themes/MacTahoe-Light/gtk-4.0/"* "$ROOTFS_REC/home/live/.config/gtk-4.0/" 2>/dev/null || true
    $SUDO cp -rf "$ROOTFS_REC/usr/share/themes/MacTahoe-Light/gtk-4.0/"* "$ROOTFS_REC/root/.config/gtk-4.0/" 2>/dev/null || true
    $SUDO cp -rf "$ROOTFS_REC/usr/share/themes/MacTahoe-Light/gtk-4.0/"* "$ROOTFS_REC/etc/skel/.config/gtk-4.0/" 2>/dev/null || true
fi
$SUDO cp -f "$ROOTFS_REC/etc/gtk-3.0/settings.ini" "$ROOTFS_REC/home/live/.config/gtk-4.0/settings.ini"
$SUDO cp -f "$ROOTFS_REC/etc/gtk-3.0/settings.ini" "$ROOTFS_REC/root/.config/gtk-4.0/settings.ini"
$SUDO cp -f "$ROOTFS_REC/etc/gtk-3.0/settings.ini" "$ROOTFS_REC/etc/skel/.config/gtk-4.0/settings.ini"

# Preinstall OpenCode AI Assistant & Desktop Entry in Recovery OS
echo "🤖 Installing OpenCode into recovery environment..."
$SUDO mkdir -p "$ROOTFS_REC/usr/local/bin" "$ROOTFS_REC/usr/share/pixmaps" "$ROOTFS_REC/usr/share/icons/hicolor/128x128/apps" "$ROOTFS_REC/usr/share/applications"
$SUDO curl -fsSL "https://s3-new.macosicons.com/macosicons/parse/OpenCode_asORabqMmv_lowResPng-b90500f28b.png" -o "$ROOTFS_REC/usr/share/pixmaps/opencode.png" 2>/dev/null || true
if [ -s "$ROOTFS_REC/usr/share/pixmaps/opencode.png" ]; then
    $SUDO cp -f "$ROOTFS_REC/usr/share/pixmaps/opencode.png" "$ROOTFS_REC/usr/share/icons/hicolor/128x128/apps/opencode.png"
fi
if [ ! -x "$ROOTFS_REC/usr/local/bin/opencode" ]; then
    OC_TMP="/tmp/opencode-rec-dl"
    rm -rf "$OC_TMP" && mkdir -p "$OC_TMP"
    if curl -fsSL "https://github.com/anomalyco/opencode/releases/latest/download/opencode-linux-x64.tar.gz" -o "$OC_TMP/opencode.tar.gz" 2>/dev/null; then
        tar -xzf "$OC_TMP/opencode.tar.gz" -C "$OC_TMP" 2>/dev/null || true
        OC_BIN=$(find "$OC_TMP" -type f -name "opencode" | head -n1)
        if [ -n "$OC_BIN" ]; then
            $SUDO cp -f "$OC_BIN" "$ROOTFS_REC/usr/local/bin/opencode"
            $SUDO chmod +x "$ROOTFS_REC/usr/local/bin/opencode"
        fi
    fi
    rm -rf "$OC_TMP"
fi
$SUDO bash -c "cat << 'OCDESKTOP' > '$ROOTFS_REC/usr/share/applications/opencode.desktop'
[Desktop Entry]
Type=Application
Name=OpenCode
Comment=OpenCode AI Coding & Troubleshooting Assistant
Exec=/usr/bin/lxterminal -t \"OpenCode\" -e /usr/local/bin/opencode
Icon=/usr/share/pixmaps/opencode.png
Terminal=false
Categories=Utility;Development;
StartupNotify=false
OCDESKTOP"

# Set Xresources for MacTahoe cursors
$SUDO bash -c "cat << 'XRES' > '$ROOTFS_REC/home/live/.Xresources'
Xcursor.theme: MacTahoe-dark
Xcursor.size: 24
XRES"
$SUDO cp -f "$ROOTFS_REC/home/live/.Xresources" "$ROOTFS_REC/etc/skel/.Xresources"
$SUDO cp -f "$ROOTFS_REC/home/live/.Xresources" "$ROOTFS_REC/root/.Xresources"

# Configure environment variables
$SUDO bash -c "cat << 'ENVVARS' >> '$ROOTFS_REC/etc/environment'
GTK_THEME=MacTahoe-Light
XCURSOR_THEME=MacTahoe-dark
XCURSOR_SIZE=24
ENVVARS"

# Ensure proper ownership
$SUDO chown -R 1000:1000 "$ROOTFS_REC/home/live" 2>/dev/null || true

# Unlock root and configure systemd environment
$SUDO chroot "$ROOTFS_REC" /bin/bash -c "
    export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    echo 'root:root' | chpasswd
    echo 'live:live' | chpasswd
    echo 'SYSTEMD_SULOGIN_FORCE=1' >> /etc/environment
    echo 'tmpfs /tmp tmpfs defaults,nosuid,nodev 0 0' > /etc/fstab
    systemctl mask networking.service NetworkManager-wait-online.service systemd-networkd-wait-online.service 2>/dev/null || true
    systemctl mask systemd-fsck-root.service systemd-fsck@.service systemd-remount-fs.service e2scrub_reap.service 2>/dev/null || true
    systemctl set-default graphical.target 2>/dev/null || true
"

# Force-unlock root and live in /etc/shadow by removing lock prefix (! or !!)
# passwd -u can fail silently; sed is deterministic and cannot fail here.
$SUDO sed -i 's/^root:!!:/root::/' "$ROOTFS_REC/etc/shadow" 2>/dev/null || true
$SUDO sed -i 's/^root:!:/root::/' "$ROOTFS_REC/etc/shadow" 2>/dev/null || true
$SUDO sed -i 's/^live:!!:/live::/' "$ROOTFS_REC/etc/shadow" 2>/dev/null || true
$SUDO sed -i 's/^live:!:/live::/' "$ROOTFS_REC/etc/shadow" 2>/dev/null || true

# Remove OnFailure=emergency.target from local-fs.target to prevent fallback on overlayfs
$SUDO mkdir -p "$ROOTFS_REC/etc/systemd/system/local-fs.target.d"
$SUDO bash -c "cat << 'LOCALFS' > '$ROOTFS_REC/etc/systemd/system/local-fs.target.d/override.conf'
[Unit]
OnFailure=
LOCALFS"

# Configure emergency and rescue services to provide direct root shell without password prompt
# Write overrides to BOTH /etc/systemd/ and /run/systemd/ so they are found regardless
# of whether systemd in the initramfs uses the overlay or tmpfs as its config root.
for _d in "$ROOTFS_REC/etc/systemd/system" "$ROOTFS_REC/run/systemd/system"; do
    $SUDO mkdir -p "$_d/emergency.service.d" "$_d/rescue.service.d"
    $SUDO bash -c "cat << 'EMERG' > '$_d/emergency.service.d/override.conf'
[Service]
Environment=SYSTEMD_SULOGIN_FORCE=1
ExecStart=
ExecStart=-/bin/sh -c 'exec /bin/bash'
EMERG"
    $SUDO bash -c "cat << 'RESC' > '$_d/rescue.service.d/override.conf'
[Service]
Environment=SYSTEMD_SULOGIN_FORCE=1
ExecStart=
ExecStart=-/bin/sh -c 'exec /bin/bash'
RESC"
done

# Configure kernel modules for live-boot overlay in initramfs
$SUDO bash -c "cat << 'MODS' > '$ROOTFS_REC/etc/initramfs-tools/modules'
overlay
squashfs
loop
ext4
btrfs
vfat
fat
isofs
MODS"

# Configure live-boot defaults
$SUDO mkdir -p "$ROOTFS_REC/etc/live"
$SUDO bash -c "cat << 'LIVECONF' > '$ROOTFS_REC/etc/live/boot.conf'
LIVE_BOOT_COMPONENTS=\"yes\"
LIVE_USERNAME=\"live\"
LIVE_USER_DEFAULT_GROUPS=\"sudo audio video plugdev disk users input\"
LIVECONF"

# Patch live-boot to search Btrfs subvolumes (@, @/recovery/live, @/live)
# This prevents Debian live-boot from dropping to BusyBox on dualboot/Btrfs installs.
# ALSO: makes an explicit live-media= device BINDING in find_livefs, so the
# installed Recovery entry never falls back to scanning every device (which
# booted the installer live ISO — the full OS — instead of the installed
# recovery environment).
for helpers_path in "$ROOTFS_REC/usr/lib/live/boot/9990-misc-helpers.sh" "$ROOTFS_REC/lib/live/boot/9990-misc-helpers.sh"; do
    if [ -f "$helpers_path" ]; then
        $SUDO python3 -c '
import sys
p = sys.argv[1]
with open(p, "r") as f:
    c = f.read()

old_is_live = """is_live_path()
{
\tDIRECTORY="${1}/${LIVE_MEDIA_PATH}"
\tfor FILESYSTEM in squashfs ext2 ext3 ext4 xfs dir jffs
\tdo
\t\tif ls "${DIRECTORY}/"*.${FILESYSTEM} > /dev/null 2>&1
\t\tthen
\t\t\treturn 0
\t\tfi
\tdone
\treturn 1
}"""

new_is_live = """is_live_path()
{
\tfor candidate in "${1}/${LIVE_MEDIA_PATH}" "${1}/@/${LIVE_MEDIA_PATH}" "${1}/@/recovery/${LIVE_MEDIA_PATH}" "${1}/@/recovery/live" "${1}/@/live" "${1}/recovery/live" "${1}/recovery" "${1}/live" "${1}"
\tdo
\t\tfor FILESYSTEM in squashfs ext2 ext3 ext4 xfs dir jffs
\t\tdo
\t\t\tif ls "${candidate}/"*.${FILESYSTEM} > /dev/null 2>&1
\t\t\tthen
\t\t\t\tif [ "${candidate}" = "${1}" ]; then
\t\t\t\t\tLIVE_MEDIA_PATH_FOUND="."
\t\t\t\telse
\t\t\t\t\tLIVE_MEDIA_PATH_FOUND="${candidate#"${1}/"}"
\t\t\t\tfi
\t\t\t\treturn 0
\t\t\tfi
\tdone
\tdone
\treturn 1
}"""

old_mount_imgs = """\tif is_live_path "${directory}"
\tthen
\t\t[ -n "${mac}" ] && adddirectory="${directory}/${LIVE_MEDIA_PATH}/${mac}"
\t\tsetup_unionfs "${directory}/${LIVE_MEDIA_PATH}" "${rootmnt}" "${adddirectory}"
\telse"""

new_mount_imgs = """\tif is_live_path "${directory}"
\tthen
\t\tlocal rel_path="${LIVE_MEDIA_PATH_FOUND:-${LIVE_MEDIA_PATH}}"
\t\t[ "${rel_path}" = "." ] && rel_path=""
\t\t[ -n "${mac}" ] && adddirectory="${directory}${rel_path:+/${rel_path}}/${mac}"
\t\tsetup_unionfs "${directory}${rel_path:+/${rel_path}}" "${rootmnt}" "${adddirectory}"
\telse"""

old_already_tried = """\t\tdevuid=$(blkid -o value -s UUID "$devname")
\t\t[ -n "$devuid" ] && grep -qs "\\<$devuid\\>" /var/lib/live/boot/devices-already-tried-to-mount && continue"""

new_already_tried = """\t\tdevuid=$(blkid -o value -s UUID "$devname")
\t\t# Do not skip explicit LIVE_MEDIA on retry
\t\t[ -z "${skip_uuid_check}" ] && [ -n "$devuid" ] && grep -qs "\\<$devuid\\>" /var/lib/live/boot/devices-already-tried-to-mount && continue"""

old_strict_media = """\t\t\t\tif check_dev "null" "${LIVE_MEDIA}" "skip_uuid_check"
\t\t\t\tthen
\t\t\t\t\treturn 0
\t\t\t\tfi
\t\t\tfi
\t\t\t;;"""
new_strict_media = """\t\t\t\tif check_dev "null" "${LIVE_MEDIA}" "skip_uuid_check"
\t\t\t\tthen
\t\t\t\t\treturn 0
\t\t\t\tfi
\t\t\t\t# live-media= is BINDING (Pulsar OS): when an explicit medium was
\t\t\t\t# requested but does not contain the live filesystem, do NOT fall back
\t\t\t\t# to scanning every block device (CD/USB included). The old fallback
\t\t\t\t# made the installed Recovery entry silently boot the installer live
\t\t\t\t# ISO (the full OS) instead of the installed recovery environment.
\t\t\t\t# find_livefs retries during its timeout; if the medium never shows
\t\t\t\t# up, live-boot panics with a clear error instead.
\t\t\t\treturn 1
\t\t\tfi
\t\t\t;;"""

if old_is_live in c:
    c = c.replace(old_is_live, new_is_live)
if old_mount_imgs in c:
    c = c.replace(old_mount_imgs, new_mount_imgs)
if old_already_tried in c:
    c = c.replace(old_already_tried, new_already_tried)
if old_strict_media in c:
    c = c.replace(old_strict_media, new_strict_media)

with open(p, "w") as f:
    f.write(c)
' "$helpers_path"

        # The patches above are silent no-ops if upstream live-boot changes
        # its formatting. A recovery image built without them reproduces the
        # "boots the live ISO / BusyBox on dualboot" bugs, so fail the build
        # loudly instead of shipping a broken recovery environment.
        if ! $SUDO grep -q "LIVE_MEDIA_PATH_FOUND" "$helpers_path"; then
            echo "FATAL: live-boot is_live_path patch did not apply to $helpers_path" >&2
            echo "       (upstream 9990-misc-helpers.sh changed; update the patch in build-recovery-image.sh)" >&2
            exit 1
        fi
        if ! $SUDO grep -q "live-media= is BINDING" "$helpers_path"; then
            echo "FATAL: live-boot find_livefs strict live-media patch did not apply to $helpers_path" >&2
            echo "       (upstream 9990-misc-helpers.sh changed; update the patch in build-recovery-image.sh)" >&2
            exit 1
        fi
    fi
done

# ==============================================================================
# PHASE 4: Generate initramfs, kernel, and SquashFS
# ==============================================================================

# ------------------------------------------------------------------------------
# Final gate: the recovery image MUST boot Openbox + Pulsar Recovery Assistant.
# Shipping without these guarantees is what produced a black-screen recovery,
# so fail the build instead.
# ------------------------------------------------------------------------------
echo "🔎 Verifying recovery desktop contract (Openbox + Recovery Assistant)..."
VERIFY_FAIL=""
[ -x "$ROOTFS_REC/usr/bin/openbox" ]                 || VERIFY_FAIL="$VERIFY_FAIL openbox-binary"
[ -x "$ROOTFS_REC/usr/bin/xinit" ]                    || VERIFY_FAIL="$VERIFY_FAIL xinit"
[ -x "$ROOTFS_REC/usr/bin/pulsar-recovery-assistant" ] || VERIFY_FAIL="$VERIFY_FAIL recovery-assistant"
[ -x "$ROOTFS_REC/usr/bin/flydrop" ]                  || VERIFY_FAIL="$VERIFY_FAIL flydrop-binary"
[ -x "$ROOTFS_REC/usr/bin/seafari" ]                  || VERIFY_FAIL="$VERIFY_FAIL seafari-browser"
if [ -f "$ROOTFS_REC/usr/lib/seafari/libxul.so" ]; then
    if $SUDO chroot "$ROOTFS_REC" env LD_LIBRARY_PATH=/usr/lib/seafari ldd /usr/lib/seafari/libxul.so 2>/dev/null | grep -q "not found"; then
        VERIFY_FAIL="$VERIFY_FAIL seafari-missing-libs"
    fi
fi
grep -q "exec /usr/bin/openbox" "$ROOTFS_REC/etc/X11/xinit/xinitrc.recovery" 2>/dev/null \
    || VERIFY_FAIL="$VERIFY_FAIL xinitrc-runs-openbox"
grep -q "ExecStart=/usr/bin/xinit" "$ROOTFS_REC/etc/systemd/system/pulsar-recovery-gui.service" 2>/dev/null \
    || VERIFY_FAIL="$VERIFY_FAIL gui-service-missing-execstart"
[ -L "$ROOTFS_REC/etc/systemd/system/graphical.target.wants/pulsar-recovery-gui.service" ] \
    || VERIFY_FAIL="$VERIFY_FAIL gui-service-not-enabled"
[ -e "$ROOTFS_REC/etc/systemd/system/gdm3.service" ] && [ -L "$ROOTFS_REC/etc/systemd/system/gdm3.service" ] \
    && [ "$(readlink "$ROOTFS_REC/etc/systemd/system/gdm3.service")" = "/dev/null" ] \
    || VERIFY_FAIL="$VERIFY_FAIL gdm-not-masked"
[ -e "$ROOTFS_REC/usr/bin/gnome-session" ]           && VERIFY_FAIL="$VERIFY_FAIL gnome-session-present"
[ -e "$ROOTFS_REC/usr/bin/fluxbox" ]                 && VERIFY_FAIL="$VERIFY_FAIL fluxbox-present"

if [ -n "$VERIFY_FAIL" ]; then
    echo "❌ Error: recovery image would NOT boot Openbox + Recovery Assistant:$VERIFY_FAIL"
    exit 1
fi
echo "✅ Recovery desktop contract OK (Openbox + pulsar-recovery-assistant, GDM masked)"

# Write /etc/fstab del rootfs de recovery ANTES de update-initramfs para que
# mkinitramfs lo incruste en el initramfs. Inocuidad + seguro para live-boot:
# en el arranque real check_dev usa mountpoint explícito (no lee fstab), pero en
# rutas degradadas (mount por etiqueta sin mountpoint) /etc/fstab permite montar
# el medio de recovery por LABEL en vez de fallar con "can't find in /etc/fstab".
$SUDO bash -c "cat << 'FSTAB' > '$ROOTFS_REC/etc/fstab'
# fstab for PULSAR recovery initramfs/live (escrito por build-recovery-image.sh)
LABEL=PULSAR_RECOVERY  /media/pulsar-recovery  ext4    ro,noatime,nofail  0 0
LABEL=PULSAR_BOOT      /media/pulsar-boot      ext4    ro,noatime,nofail  0 0
LABEL=PULSAR_OS        /media/pulsar-os        btrfs   ro,noatime,nofail  0 0
LABEL=PULSAR_ISO       /media/pulsar-iso       iso9660 ro,noatime,nofail  0 0
FSTAB"

# Mount virtual filesystems and generate robust live-boot initramfs
$SUDO mount -t proc proc "$ROOTFS_REC/proc" 2>/dev/null || true
$SUDO mount -t sysfs sys "$ROOTFS_REC/sys" 2>/dev/null || true
$SUDO mount --bind /dev "$ROOTFS_REC/dev" 2>/dev/null || true

$SUDO chroot "$ROOTFS_REC" /bin/bash -c "
    export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    sed -i 's/^MODULES=.*/MODULES=most/' /etc/initramfs-tools/initramfs.conf 2>/dev/null || true
    if command -v plymouth-set-default-theme >/dev/null 2>&1; then
        plymouth-set-default-theme pulsar-plymouth 2>/dev/null || plymouth-set-default-theme spinner 2>/dev/null || true
    fi
    update-initramfs -u -k all
"

# Thoroughly unmount all virtual filesystems in $ROOTFS_REC
echo "🧹 Unmounting all virtual filesystems in recovery rootfs..."
unmount_tree "$ROOTFS_REC"

# Extract recovery kernel and initramfs
echo "📦 Extracting recovery kernel and initramfs..."
# Selección determinista por versión (sort -V): find|head -n 1 era inestable y
# podía tomar el kernel/initrd equivocados.
REC_VMLINUZ=$($SUDO find "$ROOTFS_REC/boot" -maxdepth 1 -name "vmlinuz-*" | sort -V | tail -n 1)
REC_INITRD=$($SUDO find "$ROOTFS_REC/boot" -maxdepth 1 -name "initrd.img-*" | sort -V | tail -n 1)

if [ -z "$REC_VMLINUZ" ] || [ -z "$REC_INITRD" ]; then
    echo "❌ Error: Could not locate vmlinuz or initrd.img in $ROOTFS_REC/boot"
    exit 1
fi

$SUDO cp -f "$REC_VMLINUZ" "$OUTPUT_DIR/vmlinuz-recovery"
$SUDO cp -f "$REC_INITRD" "$OUTPUT_DIR/initramfs-recovery.img"
# Clean temporary files, logs, and potential nologin locks
$SUDO rm -f "$ROOTFS_REC/etc/nologin" "$ROOTFS_REC/run/nologin" "$ROOTFS_REC/var/run/nologin" 2>/dev/null || true
$SUDO rm -rf "$ROOTFS_REC"/tmp/* "$ROOTFS_REC"/var/tmp/* 2>/dev/null || true

# Extreme Omarchy-style pruning for minimal Recovery image
echo "✂️ Pruning unneeded docs, headers, locales, and enterprise firmware from Recovery rootfs..."
$SUDO rm -rf "$ROOTFS_REC"/usr/lib/firmware/{mellanox,liquidio,netronome,cavium,qed,cxgb4,qlogic,bnx2,bnx2x,dvb,isdbt,v4l,s5p-mfc,mrvl,libertas,ueagle-atm,vxge,tehuti,slicoss,myricom,ene-ub6250} 2>/dev/null || true
$SUDO rm -rf "$ROOTFS_REC"/usr/share/{doc,man,gtk-doc,info,groff,help,gir-1.0,ibus}/* 2>/dev/null || true
$SUDO rm -rf "$ROOTFS_REC"/usr/include/* 2>/dev/null || true
$SUDO find "$ROOTFS_REC/usr/share/locale" -mindepth 1 -maxdepth 1 \
    ! -name 'en*' ! -name 'es*' ! -name 'fr*' ! -name 'de*' ! -name 'it*' ! -name 'pt*' \
    ! -name 'locale.alias' -exec rm -rf {} + 2>/dev/null || true
$SUDO rm -rf "$ROOTFS_REC"/var/cache/apt/archives/* "$ROOTFS_REC"/var/lib/apt/lists/* 2>/dev/null || true

# Generate Recovery SquashFS
echo "📦 Generating Debian Recovery SquashFS..."
SQUASHFS_REC="$OUTPUT_DIR/filesystem.squashfs"
$SUDO rm -f "$SQUASHFS_REC"
# Dejar siempre 1 núcleo libre para que el escritorio responda
REC_PROC=$(nproc 2>/dev/null || echo 1)
[ "$REC_PROC" -gt 1 ] && REC_PROC=$((REC_PROC - 1))
$SUDO mksquashfs "$ROOTFS_REC" "$SQUASHFS_REC" \
    -comp zstd \
    -b 1048576 \
    -Xcompression-level "$SQUASHFS_LEVEL" \
    -processors "$REC_PROC" \
    -noappend \
    -e proc/* \
    -e sys/* \
    -e dev/* \
    -e run/* \
    -e tmp/* \
    -e var/tmp/* \
    -e var/log/* \
    -e var/cache/apt/archives/* \
    -e var/lib/apt/lists/*

# Verify SquashFS was generated correctly
if [ ! -f "$SQUASHFS_REC" ] || [ ! -s "$SQUASHFS_REC" ]; then
    echo "❌ Error: Recovery SquashFS is missing or empty: $SQUASHFS_REC"
    exit 1
fi
SQUASHFS_SIZE=$(du -h "$SQUASHFS_REC" | cut -f1)
echo "✅ Recovery SquashFS verified: $SQUASHFS_REC ($SQUASHFS_SIZE)"

# Guardar stamp de entradas actuales para saltar este paso en el próximo build
rec_hash_inputs > "$REC_STAMP_FILE" 2>/dev/null || true
echo "💾 Entradas de recovery registradas (stamp: $REC_STAMP_FILE)."
echo ""
echo "📋 Boot params expected by live-boot:"
echo "   boot=live live-media-path=live   # sin live-media=any: live-boot escanea los bloques"
echo "   → SquashFS must be at: <partition>/live/filesystem.squashfs"
echo ""

# Clean up working rootfs (the base is kept cached)
unmount_tree "$ROOTFS_REC"
$SUDO rm -rf "$ROOTFS_REC"

echo "======================================================================="
echo "✅ PULSAR OS RECOVERY ENVIRONMENT BUILT SUCCESSFULLY!"
echo "   SquashFS:  $SQUASHFS_REC"
echo "   Kernel:    $OUTPUT_DIR/vmlinuz-recovery"
echo "   Initramfs: $OUTPUT_DIR/initramfs-recovery.img"
echo "======================================================================="
