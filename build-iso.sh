#!/bin/bash
# ==============================================================================
# Pulsar OS - Clean Chroot and Live ISO Builder
# ==============================================================================
# This script builds the clean chroot base file system for Pulsar OS,
# installs packages from the local builds or the APT repository, and packages
# everything into a bootable hybrid Live CD ISO image.
#
# Supports both Debian-based and Arch Linux editions.
#
# Este script construye el sistema de archivos base (chroot) de Pulsar OS,
# instala paquetes locales o desde el repositorio APT, y empaqueta todo en
# una imagen ISO booteable híbrida de Live CD.
#
# Usage / Uso:
#   ./build-iso.sh [--clean-base] [--local] [--arch]
#
# Options / Opciones:
#   --clean-base    Delete the base Debian cache and download it from scratch.
#                   Borra la caché base de Debian y la descarga de nuevo.
#   --local         Use local .deb packages from build/packages/ instead of the repo.
#                   Usa los paquetes .deb locales de build/packages/ en vez del repo.
#   --arch          Build Arch Linux edition instead of Debian.
#                   Construye la edición Arch Linux en vez de Debian.
#
# Safety / Seguridad:
#   By default the script NEVER installs packages on the host machine. If host
#   dependencies are missing it aborts with instructions. To allow host package
#   installation, run with ALLOW_HOST_INSTALL=true (dangerous on Arch hosts).
#   Por defecto el script NUNCA instala paquetes en el host. Si faltan dependencias
#   del host, aborta con instrucciones. Para autorizar la instalación en el host,
#   ejecuta con ALLOW_HOST_INSTALL=true (peligroso en hosts Arch).
# ==============================================================================

set -e

ISO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_DIR="$ISO_DIR"
PULSAR_ROOT="$(cd "$ISO_DIR/.." && pwd)"
BUILD_DIR="$ISO_DIR/build"

# Guardar argumentos originales para la auto-elevación antes de ser consumidos por shift
ORIGINAL_ARGS=("$@")

# ==============================================================================
# Parse Arguments / Parámetros
# ==============================================================================
CLEAN_BASE=false
USE_LOCAL_PKGS=true
if [ ! -d "$ISO_DIR/../PKG" ]; then
    USE_LOCAL_PKGS=false
fi
SKIP_PKG_BUILD=false
INCREMENTAL_PKG_BUILD=false
BOOTLOADER="grub" # Default bootloader is GRUB / El cargador por defecto es GRUB
BRANCH="stable"
WITH_NVIDIA=false
DISTRO="debian"   # Distribution: debian or arch / Distribución: debian o arch
MINIMAL=true      # Minimal ISO: trimmed package list for ~2-3GB target (default)
BIG_ISO=false     # Big ISO: ship full application suite directly in live environment
SQUASHFS_LEVEL="${SQUASHFS_LEVEL:-19}"  # Nivel zstd para squashfs (19=omarchy/pulsar ultra-compression, 12=test rápido)
PULSAR_VERSION=""
BUILD_VERBOSE="${BUILD_VERBOSE:-${VERBOSE:-0}}"
export BUILD_VERBOSE

while [[ $# -gt 0 ]]; do
    case "$1" in
        --verbose)
            BUILD_VERBOSE=1
            export BUILD_VERBOSE
            shift
            ;;
        --quiet|-q)
            BUILD_VERBOSE=0
            export BUILD_VERBOSE
            shift
            ;;
        --clean-base)
            CLEAN_BASE=true
            shift
            ;;
        --production|--remote)
            USE_LOCAL_PKGS=false
            shift
            ;;
        --local|--local-pkgs|--local-debs)
            USE_LOCAL_PKGS=true
            shift
            ;;
        --skip-all|--skip-pkg|--pack-only|--skip-build)
            USE_LOCAL_PKGS=true
            SKIP_PKG_BUILD=true
            shift
            ;;
        --incremental|-i|--rebuild-modified|--smart|--smart-build)
            USE_LOCAL_PKGS=true
            INCREMENTAL_PKG_BUILD=true
            shift
            ;;
        --refind)
            BOOTLOADER="refind"
            shift
            ;;
        --grub)
            BOOTLOADER="grub"
            shift
            ;;
        --nvidia)
            WITH_NVIDIA=true
            shift
            ;;
        --minimal)
            MINIMAL=true
            BIG_ISO=false
            shift
            ;;
        --full)
            MINIMAL=false
            shift
            ;;
        --big|--big-iso|--full-live)
            BIG_ISO=true
            MINIMAL=false
            shift
            ;;
        --arch)
            DISTRO="arch"
            shift
            ;;
        --debian)
            DISTRO="debian"
            shift
            ;;
        --branch|-b)
            BRANCH="$2"
            shift 2
            ;;
        --version|-v)
            PULSAR_VERSION="$2"
            export PULSAR_VERSION
            shift 2
            ;;
        *)
            echo "❌ Unknown option: $1"
            exit 1
            ;;
    esac
done

if [ "$BRANCH" != "stable" ] && [ "$BRANCH" != "unstable" ] && [ "$BRANCH" != "forky" ] && [ "$BRANCH" != "rolling" ]; then
    echo "❌ Error: Branch must be 'stable', 'unstable', 'forky' or 'rolling'. Value received: $BRANCH"
    exit 1
fi

# ==============================================================================
# Detect distribution type from branch suffix or explicit flag
# ==============================================================================
if [ "$DISTRO" = "arch" ]; then
    echo "🏗️  Arch Mode Enabled | Building arch image"
fi

# ==============================================================================
# Check Host Dependencies / Comprobación de Dependencias del Host
# ==============================================================================
check_host_package_installed() {
    local pkg="$1"
    if command -v pacman >/dev/null 2>&1; then
        local arch_pkg="$pkg"
        case "$pkg" in
            grub-pc-bin|grub-efi-amd64-bin)
                arch_pkg="grub"
                ;;
            mtools)
                arch_pkg="mtools"
                ;;
            debian-archive-keyring)
                arch_pkg="debian-archive-keyring"
                ;;
        esac
        pacman -Qs "^${arch_pkg}$" >/dev/null 2>&1
        return $?
    elif command -v dpkg >/dev/null 2>&1; then
        dpkg -l | grep -q "^ii\s\+${pkg}\b" >/dev/null 2>&1
        return $?
    else
        return 0
    fi
}

MISSING_PACKAGES=()

# Check standard commands / Comprobar comandos estándar
if [ "$DISTRO" = "arch" ]; then
    CMDS=("pacstrap" "fakeroot" "rsync" "jq" "curl" "unzip" "wget" "mksquashfs" "xorriso" "sassc" "patchelf")
else
    CMDS=("fakeroot" "rsync" "jq" "curl" "unzip" "wget" "mksquashfs" "xorriso" "sassc")
fi
if [ "$BOOTLOADER" = "grub" ]; then
    CMDS+=("grub-mkrescue")
fi
# The rEFInd Secure Boot chain signs rEFInd and the live kernels with the Pulsar
# MOK key. If that key is present on the build host, sbsign is required.
if [ "$BOOTLOADER" = "refind" ] && [ -f "$ISO_DIR/assets/secureboot/pulsar-mok.key" ]; then
    CMDS+=("sbsign")
fi

for cmd in "${CMDS[@]}"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        MISSING_PACKAGES+=("$cmd")
    fi
done

# Command to package name mapping for special cases
# Casos especiales de mapeo comando -> paquete
if ! command -v convert >/dev/null 2>&1; then
    MISSING_PACKAGES+=("imagemagick")
fi

if ! command -v fuser >/dev/null 2>&1; then
    MISSING_PACKAGES+=("psmisc")
fi

if ! check_host_package_installed "mtools"; then
    MISSING_PACKAGES+=("mtools")
fi

if [ "$DISTRO" = "debian" ]; then
    if [ "$BOOTLOADER" = "grub" ]; then
        # We also need the BIOS and UEFI build files for grub-mkrescue
        # También necesitamos los archivos de construcción BIOS y UEFI para grub-mkrescue
        if ! check_host_package_installed "grub-pc-bin"; then
            MISSING_PACKAGES+=("grub-pc-bin")
        fi
        if ! check_host_package_installed "grub-efi-amd64-bin"; then
            MISSING_PACKAGES+=("grub-efi-amd64-bin")
        fi
    fi

    if ! command -v debootstrap >/dev/null 2>&1 && ! command -v mmdebstrap >/dev/null 2>&1; then
        MISSING_PACKAGES+=("debootstrap")
    fi

    if [ ! -f "/usr/share/keyrings/debian-archive-keyring.gpg" ]; then
        MISSING_PACKAGES+=("debian-archive-keyring")
    fi
fi

# Map internal tool/binary names to the real package names of the host's
# package manager (sbsign is sbsigntools on Arch and sbsigntool on Debian, etc).
# Traduce nombres internos (binarios) a los nombres de paquete reales del
# gestor del host (p.ej. sbsign -> sbsigntools en Arch, sbsigntool en Debian).
host_package_names() {
    local pkg_manager="$1" out=() item
    for item in "${MISSING_PACKAGES[@]}"; do
        case "$item" in
            mmdebstrap|debootstrap|fakeroot|rsync|jq|curl|unzip|wget|xorriso|imagemagick|psmisc|mtools|debian-archive-keyring|sassc)
                out+=("$item")
                ;;
            mksquashfs)
                out+=("squashfs-tools")
                ;;
            pacstrap)
                out+=("arch-install-scripts")
                ;;
            grub-mkrescue)
                if [ "$pkg_manager" = "pacman" ]; then
                    out+=("grub")
                else
                    out+=("grub-common")
                fi
                ;;
            grub-pc-bin|grub-efi-amd64-bin)
                if [ "$pkg_manager" = "apt" ]; then
                    out+=("$item")
                fi
                ;;
            sbsign)
                if [ "$pkg_manager" = "pacman" ]; then
                    out+=("sbsigntools")
                else
                    out+=("sbsigntool")
                fi
                ;;
            *)
                out+=("$item")
                ;;
        esac
    done
    printf '%s\n' "${out[@]}"
}

# Install dependencies if they are missing / Instalar dependencias si faltan
if [ ${#MISSING_PACKAGES[@]} -ne 0 ]; then
    echo "⚠️ Essential dependencies detected to be missing from the host: ${MISSING_PACKAGES[*]}"
    echo "These tools are required for Pulsar OS build ($BOOTLOADER)."

    # Detect the host package manager to give accurate install hints.
    # Detecta el gestor de paquetes del host para dar pistas de instalación correctas.
    pkg_manager=""
    if command -v pacman >/dev/null 2>&1; then
        pkg_manager="pacman"
    elif command -v apt-get >/dev/null 2>&1; then
        pkg_manager="apt"
    fi

    # SAFETY GUARD: never touch the host package manager by default on developer machines.
    if [ "$ALLOW_HOST_INSTALL" != "true" ] && [ "$GITHUB_ACTIONS" != "true" ] && [ "$CI" != "true" ]; then
        echo "❌ Missing host dependencies. They will NOT auto-install to protect your system."
        if [ -n "$pkg_manager" ]; then
            mapfile -t manual_pkgs < <(host_package_names "$pkg_manager")
            if [ "$pkg_manager" = "pacman" ]; then
                echo "   Manually install missing packages (e.g. sudo pacman -S ${manual_pkgs[*]})"
            else
                echo "   Manually install missing packages (e.g. sudo apt-get install ${manual_pkgs[*]})"
            fi
        else
            echo "   Manually install missing packages: ${MISSING_PACKAGES[*]}"
        fi
        echo "   or repeat the command with the variable ALLOW_HOST_INSTALL=true to authorize the installation. To install pacstrap use arch-install-scripts"
        exit 1
    fi
    
    # Auto-approve if in non-interactive environment (CI, pipeline, no TTY stdin)
    # Aprobación automática si estamos en un entorno no interactivo (CI, pipeline, sin TTY stdin)
    auto_install=false
    if [ "$GITHUB_ACTIONS" = "true" ] || [ ! -t 0 ]; then
        auto_install=true
    else
        read -p "Do you want to install the missing dependencies now? (y/n):" confirm
        confirm=$(echo "$confirm" | tr -d '\r')
        if [[ "$confirm" =~ ^[sSyY]$ ]] || [ -z "$confirm" ]; then
            auto_install=true
        fi
    fi
    
    if [ "$auto_install" = true ]; then
        if [ -z "$pkg_manager" ]; then
            echo "❌ Error: A supported package manager (apt or pacman) was not detected."
            exit 1
        fi

        mapfile -t packages_to_install < <(host_package_names "$pkg_manager")

        # Deduplicate
        packages_to_install=($(echo "${packages_to_install[@]}" | tr ' ' '\n' | sort -u | tr '\n' ' '))

        if [ ${#packages_to_install[@]} -gt 0 ]; then
            echo "📥 Installing dependencies on the host using $pkg_manager..."
            if [ "$pkg_manager" = "pacman" ]; then
                # Separate official pacman packages from AUR packages
                pacman_official=()
                aur_packages=()
                for pkg in "${packages_to_install[@]}"; do
                    if pacman -Si "$pkg" >/dev/null 2>&1; then
                        pacman_official+=("$pkg")
                    else
                        aur_packages+=("$pkg")
                    fi
                done

                if [ ${#pacman_official[@]} -gt 0 ]; then
                    echo "📥 Installing official dependencies using pacman..."
                    if command -v pkexec >/dev/null 2>&1 && [ -n "$DISPLAY" ]; then
                        pkexec pacman -S --needed --noconfirm "${pacman_official[@]}"
                    else
                        sudo pacman -S --needed --noconfirm "${pacman_official[@]}"
                    fi
                fi

                if [ ${#aur_packages[@]} -gt 0 ]; then
                    echo "⚠️ The following packages are from the AUR repository and are not in the official repos:"
                    echo "   ${aur_packages[*]}"
                    
                    # Try to locate an AUR helper
                    aur_helper=""
                    if command -v yay >/dev/null 2>&1; then
                        aur_helper="yay"
                    elif command -v paru >/dev/null 2>&1; then
                        aur_helper="paru"
                    fi

                    if [ -n "$aur_helper" ]; then
                        echo "🚀 An AUR helper has been detected: $aur_helper. Installing..."
                        # Run AUR helper as the original non-root user if SUDO_USER is defined
                        if [ -n "$SUDO_USER" ] && [ "$SUDO_USER" != "root" ]; then
                            sudo -u "$SUDO_USER" "$aur_helper" -S --noconfirm "${aur_packages[@]}"
                        else
                            "$aur_helper" -S --noconfirm "${aur_packages[@]}"
                        fi
                    else
                        echo "❌ No AUR helper (like yay or paru) detected."
                        echo "Please install these packages manually before continuing:"
                        echo "   yay -S ${aur_packages[*]}"
                        exit 1
                    fi
                fi
            elif [ "$pkg_manager" = "apt" ]; then
                if command -v pkexec >/dev/null 2>&1 && [ -n "$DISPLAY" ]; then
                    pkexec /bin/bash -c "apt-get update && apt-get install -y ${packages_to_install[*]}"
                else
                    sudo apt-get update && sudo apt-get install -y "${packages_to_install[@]}"
                fi
            fi
            echo "✅ Successfully installed dependencies."
        else
            echo "✅ There are no packages to install for your platform."
        fi
    else
        echo "❌ Error: Host requirements cannot be met. Going out..."
        exit 1
    fi
fi

# ==============================================================================
# Helper: Auto-Elevate to Root
# Ayudante: Auto-elevación a privilegios de superusuario
# ==============================================================================
if [ "$EUID" -ne 0 ]; then
    echo "🔐 This script requires superuser privileges to run."
    echo "Re-ejecutando con pkexec..."
    SCRIPT_PATH="$ISO_DIR/$(basename "${BASH_SOURCE[0]}")"
    if command -v pkexec >/dev/null 2>&1 && [ -n "$DISPLAY" ]; then
        exec pkexec "$SCRIPT_PATH" "${ORIGINAL_ARGS[@]}"
    else
        exec sudo "$SCRIPT_PATH" "${ORIGINAL_ARGS[@]}"
    fi
fi

# Sanitize root environment (pkexec leaves user's XDG_RUNTIME_DIR which breaks gpg-agent / root sockets)
unset XDG_RUNTIME_DIR
export HOME="/root"

# Build timing: captured after auto-elevation so they survive the re-exec
BUILD_START_TS=$(date '+%Y-%m-%d %H:%M:%S')
BUILD_START_EPOCH=$(date +%s)

SUDO=""

# ==============================================================================
# PHASE 1: Environment Settings and Initialization / FASE 1: Configuración de Entorno
# ==============================================================================

# Import global configs if present / Importar configuración global si existe
if [ -f "../configs/env.sh" ]; then
    source ../configs/env.sh
elif [ -f "configs/env.sh" ]; then
    source configs/env.sh
else
    ARCH="amd64"
if [ "$DISTRO" = "arch" ]; then
        MIRROR="https://geo.mirror.pkgbuild.com/\$repo/os/\$arch"
    else
        MIRROR="http://deb.debian.org/debian"
    fi
fi

if [ "$DISTRO" = "debian" ]; then
    # Override Debian version based on the selected branch
    case "$BRANCH" in
        stable)
            DEBIAN_VERSION="trixie"
            ;;
        unstable)
            DEBIAN_VERSION="testing"
            ;;
        forky)
            DEBIAN_VERSION="forky"
            ;;
        rolling)
            DEBIAN_VERSION="testing"
            ;;
    esac
fi

ARCH_REPO_SERVER="https://apt.inled.es/arch/stable/\$arch"
if [ "$BRANCH" = "unstable" ]; then
    ARCH_REPO_SERVER="https://apt.inled.es/arch/unstable/\$arch"
fi

# Paths in the project / Rutas del proyecto
ISO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_DIR="$ISO_DIR"
BUILD_DIR="$ISO_DIR/build"

# Get the original user who ran the script to find their home and run makepkg
ORIGINAL_USER=""
if [ -n "$SUDO_USER" ] && [ "$SUDO_USER" != "root" ]; then
    ORIGINAL_USER="$SUDO_USER"
elif [ -n "$PKEXEC_UID" ] && [ "$PKEXEC_UID" != "0" ]; then
    ORIGINAL_USER=$(id -un "$PKEXEC_UID" 2>/dev/null || true)
fi

if [ -z "$ORIGINAL_USER" ] || [ "$ORIGINAL_USER" = "root" ]; then
    ORIGINAL_USER=$(stat -c '%U' "$ISO_DIR/.." 2>/dev/null || true)
fi

ORIGINAL_HOME=$(getent passwd "$ORIGINAL_USER" | cut -d: -f6)
if [ -z "$ORIGINAL_HOME" ]; then
    ORIGINAL_HOME="$HOME"
fi

VARIANT_NAME="$BRANCH-$DISTRO"
if $WITH_NVIDIA; then
    VARIANT_NAME="${VARIANT_NAME}-nvidia"
fi
if $MINIMAL; then
    VARIANT_NAME="${VARIANT_NAME}-minimal"
elif $BIG_ISO; then
    VARIANT_NAME="${VARIANT_NAME}-big"
fi

ROOTFS_BASE="$BUILD_DIR/rootfs-base-${VARIANT_NAME}"
ROOTFS_TARGET="$BUILD_DIR/rootfs-target-${VARIANT_NAME}-${BOOTLOADER}"
ISO_STAGING="$BUILD_DIR/iso-staging-${VARIANT_NAME}-${BOOTLOADER}"

# Pacman cache dir per build variant & bootloader to avoid parallel download/lock collisions
PACMAN_CACHE_DIR="$ORIGINAL_HOME/.cache/pulsaros-pacman-${VARIANT_NAME}-${BOOTLOADER}"
mkdir -p "$PACMAN_CACHE_DIR"
rm -f "$PACMAN_CACHE_DIR"/*.part 2>/dev/null || true
if [ "$EUID" -eq 0 ] && [ -n "$ORIGINAL_USER" ]; then
    chown -R "$ORIGINAL_USER":"$ORIGINAL_USER" "$ORIGINAL_HOME/.cache" 2>/dev/null || true
fi

# CPU & Resource Optimization for Parallel and Safe Builds
TOTAL_CORES=$(nproc 2>/dev/null || echo 4)
if [ -z "$BUILD_PROCESSORS" ]; then
    # Dejar siempre 1 núcleo libre para que el escritorio responda (política del usuario)
    if [ "$TOTAL_CORES" -ge 2 ]; then
        BUILD_PROCESSORS=$(( TOTAL_CORES - 1 ))
    else
        BUILD_PROCESSORS=$TOTAL_CORES
    fi
fi

# Run with lower CPU scheduling priority to keep desktop responsive and prevent thermal spikes
renice -n 10 $$ >/dev/null 2>&1 || true
if command -v ionice >/dev/null 2>&1; then
    ionice -c 2 -n 4 -p $$ >/dev/null 2>&1 || true
fi

# Select package list based on distro and minimal flag
if [ "$DISTRO" = "arch" ]; then
    if $MINIMAL; then
        echo "🪶 Minimal mode: using trimmed package list (~2-3GB target)"
        PACKAGE_LIST_FILE="$ISO_DIR/configs/base-arch-minimal.list"
    else
        PACKAGE_LIST_FILE="$ISO_DIR/configs/base-arch.list"
    fi
else
    if $MINIMAL; then
        echo "🪶 Minimal mode: using trimmed Debian package list (~2-3GB target)"
        PACKAGE_LIST_FILE="$ISO_DIR/configs/base-debian-minimal.list"
    else
        PACKAGE_LIST_FILE="$ISO_DIR/configs/base.list"
    fi
fi

# Adjust paths / Fallback to root repo configuration if local config is missing
# Corregir rutas / Usar configuración del repo raíz como fallback si no existe el de la ISO
if [ ! -f "$PACKAGE_LIST_FILE" ]; then
if [ "$DISTRO" = "arch" ]; then
        if $MINIMAL; then
            PACKAGE_LIST_FILE="$ISO_DIR/../configs/base-arch-minimal.list"
        else
            PACKAGE_LIST_FILE="$ISO_DIR/../configs/base-arch.list"
        fi
    else
        if $MINIMAL; then
            PACKAGE_LIST_FILE="$ISO_DIR/../configs/base-debian-minimal.list"
        else
            PACKAGE_LIST_FILE="$ISO_DIR/../configs/base.list"
        fi
    fi
fi

# Dynamic detection of chroot binary path
# Detección dinámica de la ruta de chroot en el host
CHROOT_BIN=$(command -v chroot || echo "/usr/sbin/chroot")

## Helper: Unmount directory tree safely
unmount_tree() {
    local target_dir="$1"
    [ -z "$target_dir" ] && return 0
    [ ! -d "$target_dir" ] && return 0
    awk '$2 ~ "^'"$target_dir"'/" || $2 == "'"$target_dir"'" {print $2}' /proc/self/mounts 2>/dev/null | sort -r | while read -r mp; do
        $SUDO umount -l "$mp" 2>/dev/null || true
    done
}

# Helper: Safely unmount and remove a directory without touching bind mounts
safe_remove_dir() {
    local target_dir="$1"
    [ -z "$target_dir" ] && return 0
    [ ! -d "$target_dir" ] && return 0
    unmount_tree "$target_dir"
    $SUDO rm -rf "$target_dir" 2>/dev/null || true
}

# Preventative cleanup function to ensure filesystems are unmounted on interruption
# Función de limpieza preventiva para asegurar desmontajes en caso de interrupción
cleanup() {
    echo "🧹 Terminating and freeing chroot-mounted resources for ${VARIANT_NAME}..."

    # Desactivar swap del rootfs target si quedó activo (p.ej. creado por pulsaros-setup-hibernation)
    # Deactivate any swap inside the rootfs target (e.g. created by pulsaros-setup-hibernation)
    if [ -f "$ROOTFS_TARGET/swapfile" ]; then
        $SUDO swapoff "$ROOTFS_TARGET/swapfile" 2>/dev/null || true
    fi

    # Ensure solid fallback DNS configuration in the target live system
    $SUDO rm -f "$ROOTFS_TARGET/etc/resolv.conf.bak"
    if [ -d "$ROOTFS_TARGET/etc" ]; then
        printf "nameserver 1.1.1.1\nnameserver 8.8.8.8\nnameserver 1.0.0.1\n" | $SUDO tee "$ROOTFS_TARGET/etc/resolv.conf" > /dev/null 2>&1 || true
    fi

    unmount_tree "$ROOTFS_TARGET"
    unmount_tree "$ROOTFS_BASE"
    unmount_tree "$ISO_STAGING"

    # Restore host KVM and PTMX node permissions
    if [ -e /dev/kvm ]; then
        $SUDO chmod 666 /dev/kvm 2>/dev/null || true
        $SUDO chown root:kvm /dev/kvm 2>/dev/null || true
    fi
    $SUDO chmod 666 /dev/pts/ptmx 2>/dev/null || true
    if [ ! -L /dev/ptmx ]; then
        $SUDO ln -sf pts/ptmx /dev/ptmx 2>/dev/null || true
    fi
    $SUDO chmod 666 /dev/ptmx 2>/dev/null || true
}

# Preflight: release any leftover mounts from previous interrupted builds for this specific target variant.
preflight_cleanup() {
    echo "🔍 Checking residual mounts for ${VARIANT_NAME}..."
    unmount_tree "$ROOTFS_TARGET"
    unmount_tree "$ROOTFS_BASE"
    unmount_tree "$ISO_STAGING"
    $SUDO chmod 666 /dev/pts/ptmx 2>/dev/null || true
    if [ ! -L /dev/ptmx ]; then
        $SUDO ln -sf pts/ptmx /dev/ptmx 2>/dev/null || true
    fi
    $SUDO chmod 666 /dev/ptmx 2>/dev/null || true
    echo "✅ Residual mnt check completed."
}

# Run a command as the original non-root user without requiring a pty.
# runuser does not need a controlling terminal, so it works when this script
# is re-executed under pkexec (where 'sudo -u' fails to allocate a pty).
# Ejecuta un comando como el usuario original sin requerir una pty.
# runuser no necesita terminal de control, por lo que funciona cuando este
# script se re-ejecuta bajo pkexec (donde 'sudo -u' no puede asignar una pty).
run_as_user() {
    if command -v runuser >/dev/null 2>&1; then
        runuser -u "$ORIGINAL_USER" -- "$@"
    else
        sudo -u "$ORIGINAL_USER" -- "$@"
    fi
}

# ==============================================================================
# cloudflare-warp-bin (AUR) — bundling for the ISO
#
# Builds the Cloudflare WARP client directly from the AUR with git clone +
# makepkg. Unlike the AUR_DEPS loop below, this does NOT require yay or paru on
# the build host, so the recovery/installer "Enable WARP" button works in BOTH
# local and production builds. The package is a pure bin package (it downloads
# Cloudflare's own .deb and repackages it), so it only needs git + base-devel +
# patchelf + network at build time. Failures are non-fatal so the ISO can still
# be built offline.
# ==============================================================================
build_cloudflare_warp() {
    local dest_dir="$1"
    local warp_tmp="/tmp/pulsaros-warp-bin-$$"
    local warp_log
    $SUDO mkdir -p "$dest_dir"
    if [ -n "$ORIGINAL_USER" ] && [ "$ORIGINAL_USER" != "root" ]; then
        $SUDO chown -R "$ORIGINAL_USER":"$ORIGINAL_USER" "$dest_dir" 2>/dev/null || true
    fi

    if ls "$dest_dir"/cloudflare-warp-bin-*.pkg.tar.zst >/dev/null 2>&1; then
        echo "✅ cloudflare-warp-bin already built in $dest_dir"
        return 0
    fi
    if ! command -v makepkg >/dev/null 2>&1 || ! command -v git >/dev/null 2>&1; then
        echo "⚠️ makepkg/git not available — cannot build cloudflare-warp-bin (install base-devel)."
        return 0
    fi

    warp_log="$dest_dir/cloudflare-warp-bin-build.log"
    $SUDO rm -f "$warp_log"
    $SUDO rm -rf "$warp_tmp"
    mkdir -p "$warp_tmp"
    $SUDO chown "$ORIGINAL_USER":"$ORIGINAL_USER" "$warp_tmp"
    echo "🔨 Compiling cloudflare-warp-bin from AUR into $dest_dir ..."
    if [ "$BUILD_VERBOSE" = "1" ]; then
        if ! run_as_user bash -c "git clone --depth=1 https://aur.archlinux.org/cloudflare-warp-bin.git '$warp_tmp/repo'"; then
            echo "⚠️ Could not clone cloudflare-warp-bin from the AUR — WARP will not be bundled."
            $SUDO rm -rf "$warp_tmp"
            return 0
        fi
        # The AUR package uses 'chrpath' (a makedepends) to rewrite the rpath of
        # its bundled ELF libraries. When the host lacks chrpath, transparently
        # use patchelf (already required by this ISO builder) instead of failing.
        if ! command -v chrpath >/dev/null 2>&1; then
            run_as_user bash -c "sed -i -e 's#chrpath --delete #patchelf --remove-rpath #g' -e 's#chrpath --replace \([^ ]*\) #patchelf --set-rpath \\1 #g' '$warp_tmp/repo/PKGBUILD'"
        fi
        if ! run_as_user bash -c "cd '$warp_tmp/repo' && PKGDEST='$dest_dir' makepkg -cfd --noconfirm --nosign"; then
            echo "⚠️ cloudflare-warp-bin build failed — WARP will not be bundled."
            $SUDO rm -rf "$warp_tmp"
            return 0
        fi
    else
        if ! run_as_user bash -c "git clone --quiet --depth=1 https://aur.archlinux.org/cloudflare-warp-bin.git '$warp_tmp/repo' > '$warp_log' 2>&1"; then
            echo "⚠️ Could not clone cloudflare-warp-bin from the AUR — WARP will not be bundled (see $warp_log)."
            $SUDO rm -rf "$warp_tmp"
            return 0
        fi
        # The AUR package uses 'chrpath' (a makedepends) to rewrite the rpath of
        # its bundled ELF libraries. When the host lacks chrpath, transparently
        # use patchelf (already required by this ISO builder) instead of failing.
        if ! command -v chrpath >/dev/null 2>&1; then
            run_as_user bash -c "sed -i -e 's#chrpath --delete #patchelf --remove-rpath #g' -e 's#chrpath --replace \([^ ]*\) #patchelf --set-rpath \\1 #g' '$warp_tmp/repo/PKGBUILD'"
        fi
        local start_sec=$SECONDS
        run_as_user bash -c "cd '$warp_tmp/repo' && PKGDEST='$dest_dir' makepkg -cfd --noconfirm --nosign >> '$warp_log' 2>&1" &
        local pid=$!
        local spin='-\|/'
        local i=0
        while kill -0 $pid 2>/dev/null; do
            i=$(( (i+1) % 4 ))
            local elapsed=$(( SECONDS - start_sec ))
            printf "\r   \e[36m[%c]\e[0m Compiling cloudflare-warp-bin... (%ds) " "${spin:$i:1}" "$elapsed"
            sleep 0.5
        done
        printf "\r\033[K"
        if ! wait $pid; then
            echo "⚠️ cloudflare-warp-bin build failed — WARP will not be bundled (see $warp_log)."
            echo "--- Last 20 lines of log ($warp_log) ---"
            tail -n 20 "$warp_log" 2>/dev/null || true
            echo "---------------------------------------"
            $SUDO rm -rf "$warp_tmp"
            return 0
        fi
    fi
    $SUDO rm -rf "$warp_tmp"
    echo "✅ cloudflare-warp-bin compiled into $dest_dir"
}
trap cleanup EXIT INT TERM
preflight_cleanup

# ==============================================================================
# PHASE 2: Build and Maintain Base Cache / FASE 2: Caché Base Virgen
# ==============================================================================

# Auto-cleanup if previous bootstrap was incomplete or corrupted
# Auto-limpieza en caso de bootstrap anterior incompleto o corrupto
if [ -d "$ROOTFS_BASE" ] && { [ ! -d "$ROOTFS_BASE/etc" ] || [ ! -d "$ROOTFS_BASE/proc" ] || [ ! -d "$ROOTFS_BASE/boot" ]; }; then
    echo "⚠️ Incomplete or corrupt base cache detected. Cleaning to regenerate..."
    safe_remove_dir "$ROOTFS_BASE"
fi

# Detect if the package list has changed since the cache was created
# Detectar si la lista de paquetes ha cambiado desde que se creó la caché
base_list_changed=false
if [ -d "$ROOTFS_BASE" ] && [ -f "$PACKAGE_LIST_FILE" ]; then
    # Generate the current list of packages to install (line-separated, no comments or empty lines)
if [ "$DISTRO" = "arch" ]; then
        current_list=$(grep -v '^#' "$PACKAGE_LIST_FILE" | grep -v '^$')
    elif $WITH_NVIDIA; then
        current_list=$(grep -v '^#' "$PACKAGE_LIST_FILE" | grep -v '^$')
    else
        current_list=$(grep -v '^#' "$PACKAGE_LIST_FILE" | grep -v '^$' | grep -v -E 'nvidia-driver|nvidia-settings')
    fi
    
    if [ ! -f "$ROOTFS_BASE/etc/pulsaros-base.list" ]; then
        echo "🔄 Pulros-base.list was not found in the cache. Regenerating base..."
        base_list_changed=true
    else
        cached_list=$(cat "$ROOTFS_BASE/etc/pulsaros-base.list")
        if [ "$current_list" != "$cached_list" ]; then
            echo "🔄 A change has been detected in the required package list with respect to the cached base. Regenerating base..."
            base_list_changed=true
        fi
    fi
fi

if $CLEAN_BASE || [ "$base_list_changed" = true ]; then
    echo "🚨 Base cache cleanup requested or package list change detected..."
    safe_remove_dir "$ROOTFS_BASE"
fi

if [ ! -d "$ROOTFS_BASE/etc" ]; then
    mkdir -p "$BUILD_DIR"
    (
        flock -x 200
        if [ ! -d "$ROOTFS_BASE/etc" ]; then
            safe_remove_dir "$ROOTFS_BASE"
            mkdir -p "$ROOTFS_BASE"
            
if [ "$DISTRO" = "arch" ]; then
                echo "--- 📥 Creating Arch Linux base ---"
                PACKAGE_LIST=$(grep -v '^#' "$PACKAGE_LIST_FILE" | grep -v '^$' | tr '\n' ' ')
                
                # Bootstrap Arch Linux using pacstrap
                # Create clean pacman.conf with only official Arch repos to avoid
                # conflicts from third-party repos
                # NOTE: the mirror is pinned to $MIRROR (Arch official by default) so the
                # build does NOT depend on the host OS's repositories -> reproducible
                # builds regardless of the machine that runs build-iso.sh
                CLEAN_PACMAN_CONF="/tmp/pulsaros-pacman-$$.conf"
                cat > "$CLEAN_PACMAN_CONF" <<CLEANEof
[options]
HoldPkg = pacman glibc
Architecture = auto
SigLevel = Required DatabaseOptional
LocalFileSigLevel = Optional
NoProgressBar
ParallelDownloads = 5
# Do not abort the whole bootstrap when a mirror briefly stalls
# (avoids "Operation too slow. Less than 1 bytes/sec" build failures).
DisableDownloadTimeout
# Omarchy-style extreme pruning: do not extract enterprise server firmware and docs
NoExtract = usr/share/help/* usr/share/doc/* usr/share/man/* usr/share/gtk-doc/*
NoExtract = usr/lib/firmware/mellanox/* usr/lib/firmware/liquidio/* usr/lib/firmware/netronome/* usr/lib/firmware/cavium/* usr/lib/firmware/qed/* usr/lib/firmware/cxgb4/*

[core]
Server = $MIRROR

[extra]
Server = $MIRROR

[multilib]
Server = $MIRROR
CLEANEof

                mkdir -p "$ROOTFS_BASE"

                # Seed an Arch-pinned pacman keyring BEFORE pacstrap so package signatures
                # validate during the bootstrap.
                mkdir -p "$ROOTFS_BASE/etc/pacman.d"
                if [ -d /etc/pacman.d/gnupg ]; then
                    echo "🔑 Copiando keyring pacman del host al rootfs base..."
                    $SUDO cp -a /etc/pacman.d/gnupg "$ROOTFS_BASE/etc/pacman.d/"
                elif [ -f /usr/share/pacman/keyrings/archlinux.gpg ]; then
                    $SUDO install -d "$ROOTFS_BASE/usr/share/pacman/keyrings"
                    $SUDO cp /usr/share/pacman/keyrings/archlinux.gpg /usr/share/pacman/keyrings/archlinux-trusted \
                        /usr/share/pacman/keyrings/archlinux-revoked "$ROOTFS_BASE/usr/share/pacman/keyrings/"
                    env -u XDG_RUNTIME_DIR HOME="/root" $SUDO pacman-key --gpgdir "$ROOTFS_BASE/etc/pacman.d/gnupg" --init
                    env -u XDG_RUNTIME_DIR HOME="/root" $SUDO pacman-key --gpgdir "$ROOTFS_BASE/etc/pacman.d/gnupg" --populate archlinux
                    $SUDO rm -f "$ROOTFS_BASE"/usr/share/pacman/keyrings/archlinux.gpg \
                        "$ROOTFS_BASE"/usr/share/pacman/keyrings/archlinux-trusted \
                        "$ROOTFS_BASE"/usr/share/pacman/keyrings/archlinux-revoked
                else
                    echo "⚠️  archlinux-keyring not found on host - signatures may fail during bootstrap"
                fi

                # -M: do not copy the host's mirrorlist into the target (reproducibility)
                # -K: initialize and copy keyring from host
                if [ "$BUILD_VERBOSE" = "1" ]; then
                    $SUDO pacstrap -K -M -c -C "$CLEAN_PACMAN_CONF" "$ROOTFS_BASE" $PACKAGE_LIST
                else
                    pacstrap_log="/tmp/pulsaros-pacstrap-$$.log"
                    echo "   ⏳ Bootstrapping Arch Linux base (logs: $pacstrap_log)..."
                    start_sec=$SECONDS
                    $SUDO pacstrap -K -M -c -C "$CLEAN_PACMAN_CONF" "$ROOTFS_BASE" $PACKAGE_LIST > "$pacstrap_log" 2>&1 &
                    pid=$!
                    spin='-\|/'
                    i=0
                    while kill -0 $pid 2>/dev/null; do
                        i=$(( (i+1) % 4 ))
                        elapsed=$(( SECONDS - start_sec ))
                        printf "\r   \e[36m[%c]\e[0m Bootstrapping base packages... (%ds) " "${spin:$i:1}" "$elapsed"
                        sleep 0.5
                    done
                    printf "\r\033[K"
                    if ! wait $pid; then
                        echo "❌ Error in pacstrap bootstrap! (see $pacstrap_log)"
                        echo "--- Last 40 lines of pacstrap log ---"
                        tail -n 40 "$pacstrap_log" 2>/dev/null || true
                        echo "--------------------------------------"
                        rm -f "$CLEAN_PACMAN_CONF"
                        exit 1
                    fi
                    rm -f "$pacstrap_log"
                fi
                rm -f "$CLEAN_PACMAN_CONF"

                # Write the pinned mirrorlist inside the base rootfs as well
                echo "Server = $MIRROR" | $SUDO tee "$ROOTFS_BASE/etc/pacman.d/mirrorlist" > /dev/null

                # Save the actually used package list in the base cache for future diffs
                grep -v '^#' "$PACKAGE_LIST_FILE" | grep -v '^$' | $SUDO tee "$ROOTFS_BASE/etc/pulsaros-base.list" > /dev/null
                
                echo "✅ Arch base bootstraping completed on $ROOTFS_BASE"
            else
                echo "--- 📥 Creating Clean Debian Base (mmdebstrap) ---"
                
                if $WITH_NVIDIA; then
                    echo "💚 Including proprietary NVIDIA hardware drivers in the installation..."
                    PACKAGE_LIST=$(grep -v '^#' "$PACKAGE_LIST_FILE" | grep -v '^$' | tr '\n' ',' | sed 's/,$//')
                else
                    echo "💙 Excluding proprietary NVIDIA drivers from base (Broadcom STA & DKMS included for Mac/PC Wi-Fi)..."
                    PACKAGE_LIST=$(grep -v '^#' "$PACKAGE_LIST_FILE" | grep -v '^$' | grep -v -E 'nvidia-driver|nvidia-settings' | tr '\n' ',' | sed 's/,$//')
                fi
                
                # Add Debian keyring parameter if it exists (required on Ubuntu/Mint hosts)
                KEYRING_PARAM=""
                if [ -f "/usr/share/keyrings/debian-archive-keyring.gpg" ]; then
                    KEYRING_PARAM="--keyring=/usr/share/keyrings/debian-archive-keyring.gpg"
                    echo "🔑 Usando llavero de Debian: /usr/share/keyrings/debian-archive-keyring.gpg"
                fi
                
                # Execute Debian Bootstrap (mmdebstrap if available, fallback to debootstrap)
                if command -v mmdebstrap >/dev/null 2>&1; then
                    $SUDO mmdebstrap \
                        --architecture="$ARCH" \
                        --components="main,contrib,non-free,non-free-firmware" \
                        --variant=apt \
                        --dpkgopt='path-exclude=/usr/share/doc/*' \
                        --dpkgopt='path-exclude=/usr/share/man/*' \
                        --dpkgopt='path-exclude=/usr/share/groff/*' \
                        --dpkgopt='path-exclude=/usr/share/info/*' \
                        --dpkgopt='path-exclude=/usr/lib/firmware/mellanox/*' \
                        --dpkgopt='path-exclude=/usr/lib/firmware/liquidio/*' \
                        --dpkgopt='path-exclude=/usr/lib/firmware/netronome/*' \
                        --dpkgopt='path-exclude=/usr/lib/firmware/cavium/*' \
                        --dpkgopt='path-exclude=/usr/lib/firmware/qed/*' \
                        --dpkgopt='path-exclude=/usr/lib/firmware/cxgb4/*' \
                        $KEYRING_PARAM \
                        --include="$PACKAGE_LIST" \
                        "$DEBIAN_VERSION" \
                        "$ROOTFS_BASE" \
                        "$MIRROR"
                else
                    echo "📦 mmdebstrap no encontrado; usando debootstrap..."
                    $SUDO debootstrap \
                        --arch="$ARCH" \
                        --components="main,contrib,non-free,non-free-firmware" \
                        $KEYRING_PARAM \
                        "$DEBIAN_VERSION" \
                        "$ROOTFS_BASE" \
                        "$MIRROR"

                    (
                        set +e
                        echo "⚙️ Configurando montajes temporales en base Debian para resolución APT..."
                        $SUDO rm -f "$ROOTFS_BASE/etc/resolv.conf"
                        printf "nameserver 1.1.1.1\nnameserver 8.8.8.8\n" | $SUDO tee "$ROOTFS_BASE/etc/resolv.conf" > /dev/null
                        $SUDO mount -t proc proc "$ROOTFS_BASE/proc"
                        $SUDO mount -t sysfs sys "$ROOTFS_BASE/sys"
                        $SUDO mount --bind /dev "$ROOTFS_BASE/dev"
                        $SUDO mount --make-rprivate "$ROOTFS_BASE/dev" 2>/dev/null || true
                        $SUDO mount --bind /dev/pts "$ROOTFS_BASE/dev/pts" 2>/dev/null || true
                        $SUDO mount -t tmpfs tmpfs "$ROOTFS_BASE/dev/shm" -o mode=1777 2>/dev/null || true

                        printf '#!/bin/sh\nexit 101\n' | $SUDO tee "$ROOTFS_BASE/usr/sbin/policy-rc.d" > /dev/null
                        $SUDO chmod +x "$ROOTFS_BASE/usr/sbin/policy-rc.d"

                        echo "📦 Instalando paquetes base con APT en el chroot..."
                        APT_PKGS=$(echo "$PACKAGE_LIST" | tr ',' ' ')
                        $SUDO "$CHROOT_BIN" "$ROOTFS_BASE" /bin/bash -c "
                            set -e
                            export DEBIAN_FRONTEND=noninteractive
                            export LANG=C.UTF-8
                            export LC_ALL=C.UTF-8
                            echo 'refind refind/install_to_esp boolean false' | debconf-set-selections 2>/dev/null || true
                            apt-get update
                            apt-get install -y --no-install-recommends $APT_PKGS
                            apt-get clean
                        "
                        apt_status=$?

                        $SUDO rm -f "$ROOTFS_BASE/usr/sbin/policy-rc.d"
                        unmount_tree "$ROOTFS_BASE"

                        if [ $apt_status -ne 0 ]; then
                            echo "❌ Error instalando paquetes base de Debian vía APT"
                            exit $apt_status
                        fi
                    )
                fi
                    
                # Save the actually used package list in the base cache for future diffs
                if $WITH_NVIDIA; then
                    grep -v '^#' "$PACKAGE_LIST_FILE" | grep -v '^$' | $SUDO tee "$ROOTFS_BASE/etc/pulsaros-base.list" > /dev/null
                else
                    grep -v '^#' "$PACKAGE_LIST_FILE" | grep -v '^$' | grep -v -E 'nvidia-driver|nvidia-settings' | $SUDO tee "$ROOTFS_BASE/etc/pulsaros-base.list" > /dev/null
                fi
                
                echo "✅ Base Debian Bootstrap completed in: $ROOTFS_BASE"
            fi
        fi
    ) 200>"$BUILD_DIR/.base-${VARIANT_NAME}.lock"
else
    echo "✨ Virgin base detected in cache. Jumping bootstrap."
fi

# ==============================================================================
# PHASE 3: Clone clean base for working target / FASE 3: Clonar base limpia
# ==============================================================================

if [ "$DISTRO" = "arch" ]; then
    echo "--- 🔄 Cloning Arch base in the working directory (target) ---"
else
    echo "--- 🔄 Cloning Debian base in the working directory (target) ---"
fi
cleanup
$SUDO rm -rf "$ROOTFS_TARGET"
mkdir -p "$ROOTFS_TARGET"

# Sync keeping special attributes / Sincronización manteniendo atributos especiales
$SUDO rsync -aHAXx --delete "$ROOTFS_BASE/" "$ROOTFS_TARGET/"
ln -sfn "$ROOTFS_TARGET" "$BUILD_DIR/rootfs-target-${VARIANT_NAME}" 2>/dev/null || true

# ==============================================================================
# PHASE 4: Mount virtual filesystems and network / FASE 4: Montar directorios y red
# ==============================================================================

echo "⚙️ Configuring virtual mounts and DNS..."
$SUDO mount -t proc proc "$ROOTFS_TARGET/proc"
$SUDO mount -t sysfs sys "$ROOTFS_TARGET/sys"
$SUDO mount --bind /dev "$ROOTFS_TARGET/dev"
$SUDO mount --make-rprivate "$ROOTFS_TARGET/dev" 2>/dev/null || true
$SUDO mount --bind /dev/pts "$ROOTFS_TARGET/dev/pts" 2>/dev/null || true
$SUDO mount -t tmpfs tmpfs "$ROOTFS_TARGET/dev/shm" -o mode=1777 2>/dev/null || true
$SUDO chmod 666 /dev/ptmx 2>/dev/null || true
$SUDO chmod 666 /dev/pts/ptmx 2>/dev/null || true

# Bind mount pacman cache dir in home (not root partition) if on Arch
if [ "$DISTRO" = "arch" ]; then
    $SUDO mount --bind "$PACMAN_CACHE_DIR" "$ROOTFS_TARGET/var/cache/pacman/pkg"
    # Purge incomplete downloads (.part files) to prevent "could not find package in cache" errors
    $SUDO rm -f "$PACMAN_CACHE_DIR"/*.part 2>/dev/null || true
    # Purge previously cached Inled-repo packages and obsolete packages (like calamares):
    # an interrupted download or obsolete package leaves stale/broken .pkg.tar.zst in the
    # bind-mounted cache that fails signature checks or reintroduces removed packages.
    for pattern in "pulsaros-*" "pulsar-store-*" "tubeos-*" "tube-os-*" "*calamares*" "sayri-*" \
                   "droidtux-*" "appinstall-*" "seafari-*" "nautilus*" "gnome-control-center*" \
                   "winboat*" "winboat-bin*" "driverman*" \
                   "gnome-macos-remap-wayland-*" "spotlight-gtk-*" \
                   "pulsar-pear-sound-theme-*" "*-debug-*"; do
        $SUDO rm -f "$PACMAN_CACHE_DIR"/$pattern.pkg.tar.zst \
                    "$PACMAN_CACHE_DIR"/$pattern.pkg.tar.zst.sig \
                    "$PACMAN_CACHE_DIR"/$pattern.pkg.tar.zst.part \
                    "$PACMAN_CACHE_DIR"/$pattern*.part 2>/dev/null || true
    done
    $SUDO rm -rf "$ROOTFS_TARGET/var/lib/pacman/sync"/* 2>/dev/null || true
fi

# Ensure working DNS in chroot / Asegurar DNS funcional en el chroot
if [ -f "$ROOTFS_TARGET/etc/resolv.conf" ]; then
    $SUDO cp "$ROOTFS_TARGET/etc/resolv.conf" "$ROOTFS_TARGET/etc/resolv.conf.bak"
fi
printf "nameserver 8.8.8.8\nnameserver 1.1.1.1\nnameserver 8.8.4.4\n" | $SUDO tee "$ROOTFS_TARGET/etc/resolv.conf" > /dev/null

# English: Create Plymouth theme directory in advance to satisfy initramfs hooks
# Español: Crear el directorio del tema Plymouth con antelación para satisfacer los hooks de initramfs
theme_dir="$ROOTFS_TARGET/usr/share/plymouth/themes/pulsar-plymouth"
$SUDO mkdir -p "$theme_dir"
$SUDO rm -rf "$theme_dir/images"

# ==============================================================================
# PHASE 5: Configure repositories and install Pulsar OS / FASE 5: Repositorios
# ==============================================================================

if [ "$DISTRO" = "arch" ]; then
    # ==========================================================================
    # ARCH LINUX PATH
    # ==========================================================================
    echo "--- 🐧 Configuring Arch Linux (Inled) repositories ---"

    ARCH_CHANNEL="stable"
    if [ "$BRANCH" = "unstable" ]; then
        ARCH_CHANNEL="unstable"
        INLED_PACMAN_SERVERS="Server = https://apt.inled.es/arch/unstable/\$arch
Server = https://apt.inled.es/arch/
Server = https://apt.inled.es/arch/\$arch"
    else
        INLED_PACMAN_SERVERS="Server = https://apt.inled.es/arch/stable/\$arch
Server = https://apt.inled.es/arch/
Server = https://apt.inled.es/arch/\$arch"
    fi

    # Copy the Inled keyring to chroot
    $SUDO mkdir -p "$ROOTFS_TARGET/usr/share/keyrings"
    $SUDO cp "$ISO_DIR/configs/inled-archive-keyring.gpg" "$ROOTFS_TARGET/usr/share/keyrings/inled-archive-keyring.gpg"

    # Write a complete default pacman.conf with [inled] repository at top priority
    $SUDO tee "$ROOTFS_TARGET/etc/pacman.conf" > /dev/null <<EOF
[options]
HoldPkg = pacman glibc
Architecture = auto
SigLevel = Optional TrustAll
LocalFileSigLevel = Optional
#CheckSpace
NoProgressBar
# Downloads are serial (one at a time) to avoid GitHub release rate-limiting that
# causes intermittent 404s when pacman fetches the [inled] repo (redirects to GitHub).
ParallelDownloads = 1
# Omarchy-style extreme pruning: do not extract enterprise server firmware and docs
NoExtract = usr/share/help/* usr/share/doc/* usr/share/man/* usr/share/gtk-doc/*
NoExtract = usr/lib/firmware/mellanox/* usr/lib/firmware/liquidio/* usr/lib/firmware/netronome/* usr/lib/firmware/cavium/* usr/lib/firmware/qed/* usr/lib/firmware/cxgb4/*

[inled]
SigLevel = Never
${INLED_PACMAN_SERVERS}

[core]
Include = /etc/pacman.d/mirrorlist

[extra]
Include = /etc/pacman.d/mirrorlist
EOF

    # Disable CheckSpace: inside chroot, pacman reads host's /proc/self/mountinfo
    # and can't find chroot root as a mountpoint, causing false 'not enough space' errors.
    $SUDO sed -i 's/^[[:space:]]*CheckSpace/#CheckSpace/' "$ROOTFS_TARGET/etc/pacman.conf"

    # Bootstrap packages into target
    if [ "$BOOTLOADER" = "grub" ]; then
        BOOTLOADER_PKGS="grub efibootmgr os-prober"
    else
        BOOTLOADER_PKGS="refind efibootmgr grub os-prober mokutil"
    fi

    if $USE_LOCAL_PKGS; then
        echo "--- 🛠️ LOCAL DEVELOPMENT MODE: Installing local Arch packages ---"
        pkg_dir_source="$ISO_DIR/../PKG/arch"
        if [ ! -d "$pkg_dir_source" ]; then
            pkg_dir_source="/home/jaime/Documentos/pulsarbase/PKG/arch"
        fi

        if $SKIP_PKG_BUILD; then
            echo "⚡ [SKIP-ALL] Reusing already compiled packages in build/packages (skipping compilation)..."
        elif [ -f "$pkg_dir_source/package-and-deploy.sh" ]; then
            chmod +x "$pkg_dir_source/package-and-deploy.sh" 2>/dev/null || true
            pkg_cmd="./package-and-deploy.sh all"
            if $INCREMENTAL_PKG_BUILD; then
                echo "⚡ [INCREMENTAL] Checking and rebuilding only modified packages..."
                pkg_cmd="./package-and-deploy.sh all --incremental"
            else
                echo "🔨 Compilando todos los paquetes locales de forma fresca..."
            fi
            # Run as the original non-root user since makepkg cannot run as root
            if [ -n "$ORIGINAL_USER" ] && [ "$ORIGINAL_USER" != "root" ]; then
                # Guarantee non-root user ownership across the whole PKG tree so makepkg never hits EACCES
                $SUDO chown -R "$ORIGINAL_USER:$ORIGINAL_USER" "$pkg_dir_source/.." 2>/dev/null || true
                run_as_user bash -c "cd '$pkg_dir_source' && env BUILD_VERBOSE='$BUILD_VERBOSE' $pkg_cmd"
            else
                (cd "$pkg_dir_source" && env BUILD_VERBOSE="$BUILD_VERBOSE" eval "$pkg_cmd")
            fi
        else
            echo "⚠️ Warning: Packaging script not found in $pkg_dir_source/package-and-deploy.sh. An attempt will be made to use pre-existing packages."
        fi

        LOCAL_PKGS_DIR=""
        POSSIBLE_DIRS=(
            "$ISO_DIR/../PKG/arch/build/packages"
            "$ISO_DIR/../PKG/build/packages"
            "/home/jaime/Documentos/pulsarbase/PKG/arch/build/packages"
        )

        for dir in "${POSSIBLE_DIRS[@]}"; do
            if [ -d "$dir" ] && [ -n "$(ls "$dir"/*.pkg.tar.zst 2>/dev/null)" ]; then
                LOCAL_PKGS_DIR="$dir"
                break
            fi
        done

        if [ -z "$LOCAL_PKGS_DIR" ]; then
            echo "❌ Error: No local Arch packages found in any of the search paths:"
            for dir in "${POSSIBLE_DIRS[@]}"; do echo "   - $dir"; done
            echo "First run the packager in the PKG/arch/folder."
            exit 1
        fi

        # Deduplicate local packages keeping only the newest version of each
        # package. pacman -U rejects two versions of the same package with
        # "duplicate target", and the package build directory accumulates old
        # builds over time.
        echo "🧹 Removing old versions and orphan packages from local packages..."
        for pkg_file in $(ls -rv "$LOCAL_PKGS_DIR"/*.pkg.tar.zst 2>/dev/null); do
            pkg_name=$(LC_ALL=C pacman -Qip "$pkg_file" 2>/dev/null | awk -F': ' '/^Name/{print $2; exit}')
            [ -z "$pkg_name" ] && continue
            if [[ "$pkg_name" == *calamares* ]] || [[ "$pkg_name" == *-debug* ]]; then
                echo "   Eliminando paquete no deseado: $(basename "$pkg_file")"
                rm -f "$pkg_file"
                continue
            fi
            if echo "$seen_pkg_names" | grep -qx "$pkg_name"; then
                echo "   Eliminando versión anterior de $pkg_name: $(basename "$pkg_file")"
                rm -f "$pkg_file"
            else
                seen_pkg_names="$seen_pkg_names
$pkg_name"
            fi
        done
        unset seen_pkg_names

        # Bundling cloudflare-warp-bin is mandatory for the recovery/installer's WARP
        # button, so build it unconditionally (no yay/paru required) into the local
        # package dir. The AUR_DEPS loop below will then skip it ("already compiled").
        build_cloudflare_warp "$LOCAL_PKGS_DIR"

        # cloudflare-warp-bin is bundled in the (minimal) ISO so the recovery/installer can
        # offer the user a VPN to reach the Inled repo in regions where Cloudflare is censored.
        # Both must be compiled from AUR since they are not present in official repos.
        AUR_DEPS=("pamtester" "xremap-gnome-bin" "autokey-gtk" "winboat-bin" "python-vlc")
        aur_helper=""
        if command -v yay >/dev/null 2>&1; then
            aur_helper="yay"
        elif command -v paru >/dev/null 2>&1; then
            aur_helper="paru"
        fi

        if [ -n "$aur_helper" ]; then
            for dep in "${AUR_DEPS[@]}"; do
                # Check if package is already built/present in LOCAL_PKGS_DIR
                if ls "$LOCAL_PKGS_DIR"/$dep-*.pkg.tar.zst >/dev/null 2>&1; then
                    echo "✅ AUR dependency already compiled: $dep"
                    continue
                fi
                
                echo "🔨 Compiling AUR dependency: $dep..."
                BUILD_TEMP_DIR="/tmp/pulsaros-aur-$dep-$$"
                aur_log="/tmp/pulsaros-aur-$dep-$$.log"
                [ -n "$LOCAL_PKGS_DIR" ] && aur_log="$LOCAL_PKGS_DIR/aur-$dep.log"
                $SUDO rm -rf "$BUILD_TEMP_DIR" "$aur_log"
                mkdir -p "$BUILD_TEMP_DIR"
                $SUDO chown "$ORIGINAL_USER":"$ORIGINAL_USER" "$BUILD_TEMP_DIR"
                
                # Resolve package base name for split packages
                pkg_base="$dep"
                if [ "$dep" = "autokey-gtk" ]; then
                    pkg_base="autokey"
                fi

                # Download PKGBUILD using git clone directly for reliability and speed
                if [ "$BUILD_VERBOSE" = "1" ]; then
                    run_as_user bash -c "cd '$BUILD_TEMP_DIR' && git clone https://aur.archlinux.org/${pkg_base}.git"
                else
                    run_as_user bash -c "cd '$BUILD_TEMP_DIR' && git clone --quiet https://aur.archlinux.org/${pkg_base}.git" > "$aur_log" 2>&1 || true
                fi
                
                # Dynamically locate the directory containing the PKGBUILD
                dep_dir=$(find "$BUILD_TEMP_DIR" -maxdepth 2 -name "PKGBUILD" -exec dirname {} \; | head -n 1)

                if [ -n "$dep_dir" ]; then
                    # If we are building autokey, strip autokey-qt to avoid unresolvable Qt5/QScintilla dependencies
                    if [ "$pkg_base" = "autokey" ]; then
                        echo "⚙️ Quitando autokey-qt del PKGBUILD para evitar fallos de dependencias..."
                        sed -i "s/'autokey-qt'//g" "$dep_dir/PKGBUILD"
                        sed -i 's/"autokey-qt"//g' "$dep_dir/PKGBUILD"
                        sed -i 's/ autokey-qt//g' "$dep_dir/PKGBUILD"
                        sed -i "s/''//g" "$dep_dir/PKGBUILD"
                        sed -i 's/""//g' "$dep_dir/PKGBUILD"
                    fi

                    # Build package and save to LOCAL_PKGS_DIR
                    # We run as ORIGINAL_USER since makepkg cannot run as root.
                    # Use -cfd to build without checking or installing dependencies on the host system.
                    # Local AUR dependencies are installed inside the target chroot, never on the host.
                    if [ "$BUILD_VERBOSE" = "1" ]; then
                        if ! run_as_user bash -c "cd '$dep_dir' && PKGDEST='$LOCAL_PKGS_DIR' makepkg -cfd --noconfirm --nosign"; then
                            echo "❌ Error: Could not compile AUR dependency: $dep"
                            exit 1
                        fi
                    else
                        start_sec=$SECONDS
                        run_as_user bash -c "cd '$dep_dir' && PKGDEST='$LOCAL_PKGS_DIR' makepkg -cfd --noconfirm --nosign" >> "$aur_log" 2>&1 &
                        pid=$!
                        spin='-\|/'
                        i=0
                        while kill -0 $pid 2>/dev/null; do
                            i=$(( (i+1) % 4 ))
                            elapsed=$(( SECONDS - start_sec ))
                            printf "\r   \e[36m[%c]\e[0m Compiling %s from AUR... (%ds) " "${spin:$i:1}" "$dep" "$elapsed"
                            sleep 0.5
                        done
                        printf "\r\033[K"
                        if ! wait $pid; then
                            echo "❌ Error: Could not compile AUR dependency: $dep (see $aur_log)"
                            echo "--- Last 40 lines of AUR build log ---"
                            tail -n 40 "$aur_log" 2>/dev/null || true
                            echo "---------------------------------------"
                            exit 1
                        fi
                    fi
                    echo "✅ AUR dependency $dep compiled successfully."
                else
                    echo "❌ Error: Could not get the PKGBUILD for $dep."
                    exit 1
                fi
                $SUDO rm -rf "$BUILD_TEMP_DIR"
            done
        fi

        echo "📂 Using local packages from: $LOCAL_PKGS_DIR"

        # Stage offline packages into /opt/pulsar-pkgs so recovery can always find and install them
        echo "📦 Staging offline Pulsar packages to /opt/pulsar-pkgs..."
        $SUDO mkdir -p "$ROOTFS_TARGET/opt/pulsar-pkgs"
        $SUDO cp "$LOCAL_PKGS_DIR"/*.pkg.tar.zst "$ROOTFS_TARGET/opt/pulsar-pkgs/"
        $SUDO rm -f "$ROOTFS_TARGET/opt/pulsar-pkgs"/autokey-qt-*.pkg.tar.zst
        $SUDO rm -f "$ROOTFS_TARGET/opt/pulsar-pkgs"/*-debug-*.pkg.tar.zst
        $SUDO rm -f "$ROOTFS_TARGET/opt/pulsar-pkgs"/*calamares*
        $SUDO rm -f "$ROOTFS_TARGET/opt/pulsar-pkgs"/pulsar-store-*.pkg.tar.zst
        $SUDO rm -f "$ROOTFS_TARGET/opt/pulsar-pkgs"/winboat-bin-*.pkg.tar.zst
        $SUDO rm -f "$ROOTFS_TARGET/opt/pulsar-pkgs"/droidtux-*.pkg.tar.zst
        $SUDO rm -f "$ROOTFS_TARGET/opt/pulsar-pkgs"/pulsaros-update-*.pkg.tar.zst
        if ! $BIG_ISO; then
            $SUDO rm -f "$ROOTFS_TARGET/opt/pulsar-pkgs"/pulsar-windows-*.pkg.tar.zst
        fi

        $SUDO mkdir -p "$ROOTFS_TARGET/tmp/packages"
        $SUDO cp "$LOCAL_PKGS_DIR"/*.pkg.tar.zst "$ROOTFS_TARGET/tmp/packages/"

        # pulsar-windows is built outside PKG/ (Electron, own repo). Pre-install it in the
        # image like every other app: the installer only unsquashes the rootfs, so having it
        # here costs no install-time work (no download, no pacman run on the target disk).
        PW_PKG=""
        for pw_dist in "$ISO_DIR/../pulsar-windows/dist" "/home/jaime/Documentos/pulsar/pulsar-windows/dist"; do
            PW_PKG="$(ls -t "$pw_dist"/pulsar-windows-*.pkg.tar.zst 2>/dev/null | head -n1)"
            [ -n "$PW_PKG" ] && break
        done
        if [ -n "$PW_PKG" ]; then
            echo "📦 Including pulsar-windows in the image: $PW_PKG"
            $SUDO cp "$PW_PKG" "$ROOTFS_TARGET/tmp/packages/"
        else
            echo "⚠️ pulsar-windows package not found in pulsar-windows/dist: the ISO will ship without it."
        fi

        # Clean up packages that are not needed or cause dependency issues inside the chroot
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/autokey-qt-*.pkg.tar.zst
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/*-debug-*.pkg.tar.zst
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/*calamares*
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/gnome-keybindings-*
        # In the live ISO, install the native Next suite (Files, System Settings,
        # System Monitor, Player, Calculator) and retain gnome-control-center for dual settings.
        # Remove conflicting legacy GNOME packages from /tmp/packages.
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/nautilus-*.pkg.tar.zst
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/gnome-system-monitor-*.pkg.tar.zst
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/totem-*.pkg.tar.zst
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/spotlight-gtk-*.pkg.tar.zst
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/tubeos-*.pkg.tar.zst
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/tube-os-*.pkg.tar.zst
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/dockermigrate-*.pkg.tar.zst
        # Not on the live ISO: pulsar-store, the Windows-app runner and the Update
        # Assistant are installed to disk at install time by pulsaros-recovery
        # (forced "Pulsar OS extras"), together with the rest of the extras.
        # Always exclude pulsar-store, winboat, droidtux, and pulsaros-update
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/pulsar-store-*.pkg.tar.zst
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/winboat-bin-*.pkg.tar.zst
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/droidtux-*.pkg.tar.zst
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/pulsaros-update-*.pkg.tar.zst

        if [ "$BOOTLOADER" = "grub" ]; then
            $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/pulsaros-refind-*.pkg.tar.zst
        else
            $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/pulsaros-grub-*.pkg.tar.zst
        fi

        $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "
            set -e
            export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

            # Verify pacman is available in chroot
            if ! command -v pacman >/dev/null 2>&1; then
                echo '❌ ERROR: pacman not found in chroot. ROOTFS may be incomplete.'
                echo '   Delete build/rootfs-base-* and rebuild.'
                exit 1
            fi

            # Init pacman keyring
            mkdir -p /etc/pacman.d/gnupg
            chmod 755 /etc/pacman.d/gnupg

            # Write mirrorlist
            echo 'Server = $MIRROR' > /etc/pacman.d/mirrorlist

            # Init pacman keyring and import Inled repo key BEFORE syncing databases
            /usr/bin/pacman-key --init
            /usr/bin/pacman-key --populate archlinux 2>/dev/null || true

            # Import and sign Inled repo key from bundled file with ultimate trust
            if [ -f /usr/share/keyrings/inled-archive-keyring.gpg ]; then
                /usr/bin/pacman-key --add /usr/share/keyrings/inled-archive-keyring.gpg
            else
                curl -fsSL https://apt.inled.es/archive.key 2>/dev/null | /usr/bin/pacman-key -a - 2>/dev/null || true
            fi
            /usr/bin/pacman-key --lsign-key 89F828A9675B63CD0077CE9965AA57CF36E2018F 2>/dev/null || true
            echo "89F828A9675B63CD0077CE9965AA57CF36E2018F:6:" | gpg --homedir /etc/pacman.d/gnupg --import-ownertrust 2>/dev/null || true
            chmod 755 /etc/pacman.d/gnupg
            chmod 644 /etc/pacman.d/gnupg/pubring.gpg /etc/pacman.d/gnupg/trustdb.gpg /etc/pacman.d/gnupg/tofu.db /etc/pacman.d/gnupg/gpg.conf 2>/dev/null || true

            /usr/bin/pacman -Syy --noconfirm
            /usr/bin/pacman -S --noconfirm archlinux-keyring qt6-multimedia-ffmpeg 2>/dev/null || /usr/bin/pacman -S --noconfirm archlinux-keyring
            /usr/bin/pacman-key --populate archlinux 2>/dev/null || true

            # Satisfy virtual providers explicitly before package transactions to prevent interactive prompts
            /usr/bin/pacman -S --needed --noconfirm tesseract-data-eng tesseract-data-spa 2>/dev/null || /usr/bin/pacman -S --needed --noconfirm tesseract-data-eng 2>/dev/null || true

            # In the live ISO we install the native Pulsar Next apps (system-settings,
            # pulsar-files, system-monitor, video-player, calculator).
            # Remove conflicting legacy GNOME packages from the base chroot first
            # to prevent unresolvable conflict errors during pacman -U.
            for conflict_pkg in gnome-calculator gnome-system-monitor totem nautilus python-nautilus libnautilus-extension gnome-control-center; do
                pacman -Rdd --noconfirm "\$conflict_pkg" 2>/dev/null || true
            done

            # Pin custom local packages so pacman -Syu doesn't download/replace them with remote/upstream
            if ! grep -q '^IgnorePkg' /etc/pacman.conf; then
                sed -i '/^Architecture = auto$/a IgnorePkg = nautilus pulsaros-gnome pulsaros-theme pulsaros-symbols pulsaros-branding pulsar-files system-settings system-monitor video-player calculator appinstall pulsar-ui pulsaros-gtk-jelly' /etc/pacman.conf
            else
                sed -i 's/^IgnorePkg.*/IgnorePkg = nautilus pulsaros-gnome pulsaros-theme pulsaros-symbols pulsaros-branding pulsar-files system-settings system-monitor video-player calculator appinstall pulsar-ui pulsaros-gtk-jelly/' /etc/pacman.conf
            fi

            # Perform a full system upgrade of the base chroot first to prevent rolling-release dependency conflicts
            pacman -Syu --noconfirm --overwrite '*'

            # pulsaros-gnome bundles gnome-shell-extension-appindicator and declares
            # conflicts+replaces on it. pacman only honors 'replaces' for packages
            # coming from a sync repo, so a local -U install fails on an
            # unresolvable package conflict. Remove the distro copy first.
            if pacman -Q gnome-shell-extension-appindicator >/dev/null 2>&1; then
                pacman -Rdd --noconfirm gnome-shell-extension-appindicator || true
            fi

            # Ensure conflicting legacy GNOME packages are removed before installing local Next packages
            for conflict_pkg in gnome-calculator gnome-system-monitor totem nautilus python-nautilus libnautilus-extension; do
                pacman -Rdd --noconfirm "\$conflict_pkg" 2>/dev/null || true
            done

            # Install local packages (using -U) and pull dependencies
            pacman -U --noconfirm --overwrite '*' /tmp/packages/*.pkg.tar.zst

            # Install remaining dependencies and packages (local packages like gnome-control-center and appinstall are already installed via -U above).
            pacman -S --needed --noconfirm --overwrite '*' \
                $BOOTLOADER_PKGS \
                qt6-multimedia \
                qt6-multimedia-gstreamer

            # Install optional apps if published in repository
            # seafari alone: appinstall/circle-to-search are installed from the local build; asking pacman for the
            # (older) repo copy of appinstall broke the whole transaction and silently dropped seafari from the ISO.
            pacman -S --needed --noconfirm --overwrite '*' seafari || echo '❌ seafari could not be installed from the [inled] repo'

            if ! $BIG_ISO; then
                # Strip heavy third-party VM runners in minimal mode while keeping full native Pulsar OS suite
                pacman -Rdd --noconfirm pulsar-store winboat-bin droidtux pulsaros-update 2>/dev/null || true
            else
                echo '🌟 [Pulsar OS Live Big] Manteniendo suite completa de aplicaciones en el entorno Live...'
                pacman -Rdd --noconfirm pulsar-store winboat-bin droidtux pulsaros-update 2>/dev/null || true
            fi
        "
        $SUDO rm -rf "$ROOTFS_TARGET/tmp/packages"
        if ! grep -q '\[inled\]' "$ROOTFS_TARGET/etc/pacman.conf"; then
            if [ "$BRANCH" = "unstable" ]; then
                INLED_SERVERS_ESCAPED="Server = https://apt.inled.es/arch/unstable/\\\\\\\$arch\\\nServer = https://apt.inled.es/arch/\\\nServer = https://apt.inled.es/arch/\\\\\\\$arch"
            else
                INLED_SERVERS_ESCAPED="Server = https://apt.inled.es/arch/stable/\\\\\\\$arch\\\nServer = https://apt.inled.es/arch/\\\nServer = https://apt.inled.es/arch/\\\\\\\$arch"
            fi
            $SUDO sed -i "/\[core\]/i \[inled\]\nSigLevel = Never\n${INLED_SERVERS_ESCAPED}\n" "$ROOTFS_TARGET/etc/pacman.conf"
        fi
        echo "✅ Successfully installed local Arch packages."
    else
        echo "---🌐 PRODUCTION MODE: Installing packages from Arch repository (Inled) ---"

        $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "
            set -e
            export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

            # Verify pacman is available in chroot
            if ! command -v pacman >/dev/null 2>&1; then
                echo '❌ ERROR: pacman not found in chroot. ROOTFS may be incomplete.'
                echo '   Delete build/rootfs-base-* and rebuild.'
                exit 1
            fi

            # Init pacman keyring
            mkdir -p /etc/pacman.d/gnupg
            chmod 755 /etc/pacman.d/gnupg

            # Write mirrorlist
            echo 'Server = $MIRROR' > /etc/pacman.d/mirrorlist

            # Init pacman keyring and import Inled repo key BEFORE syncing databases
            /usr/bin/pacman-key --init
            /usr/bin/pacman-key --populate archlinux 2>/dev/null || true

            # Import and sign Inled repo key from bundled file with ultimate trust
            if [ -f /usr/share/keyrings/inled-archive-keyring.gpg ]; then
                /usr/bin/pacman-key --add /usr/share/keyrings/inled-archive-keyring.gpg
            else
                curl -fsSL https://apt.inled.es/archive.key 2>/dev/null | /usr/bin/pacman-key -a - 2>/dev/null || true
            fi
            /usr/bin/pacman-key --lsign-key 89F828A9675B63CD0077CE9965AA57CF36E2018F 2>/dev/null || true
            echo "89F828A9675B63CD0077CE9965AA57CF36E2018F:6:" | gpg --homedir /etc/pacman.d/gnupg --import-ownertrust 2>/dev/null || true
            chmod 755 /etc/pacman.d/gnupg
            chmod 644 /etc/pacman.d/gnupg/pubring.gpg /etc/pacman.d/gnupg/trustdb.gpg /etc/pacman.d/gnupg/tofu.db /etc/pacman.d/gnupg/gpg.conf 2>/dev/null || true

            /usr/bin/pacman -Syy --noconfirm
            /usr/bin/pacman -S --noconfirm archlinux-keyring 2>/dev/null || true
            /usr/bin/pacman-key --populate archlinux 2>/dev/null || true

            # Satisfy virtual providers explicitly before package transactions to prevent interactive prompts
            /usr/bin/pacman -S --needed --noconfirm tesseract-data-eng tesseract-data-spa 2>/dev/null || /usr/bin/pacman -S --needed --noconfirm tesseract-data-eng 2>/dev/null || true

            # In the live ISO we install the native Pulsar Next apps (system-settings,
            # pulsar-files, system-monitor, video-player, calculator).
            # Remove conflicting legacy GNOME packages before installing Next apps (system-settings replaces gnome-control-center)
            for conflict_pkg in gnome-calculator gnome-system-monitor totem nautilus python-nautilus libnautilus-extension gnome-control-center; do
                /usr/bin/pacman -Rdd --noconfirm "\$conflict_pkg" 2>/dev/null || true
            done

            # pulsaros-gnome bundles gnome-shell-extension-appindicator and declares
            # conflicts+replaces on it. Remove the distro copy explicitly so the
            # transaction resolves deterministically (both -S and -U installs).
            if /usr/bin/pacman -Q gnome-shell-extension-appindicator >/dev/null 2>&1; then
                /usr/bin/pacman -Rdd --noconfirm gnome-shell-extension-appindicator || true
            fi

            # Install Pulsar OS packages and bootloader
            # droidtux/macboat/appinstall/seafari come from the [inled] repo via pacman.
            /usr/bin/pacman -Syu --noconfirm --overwrite '*' \
                $BOOTLOADER_PKGS \
                pulsar-files \
                system-settings \
                system-monitor \
                video-player \
                calculator \
                pulsar-ui \
                pulsaros-gtk-jelly \
                pulsaros-branding \
                pulsaros-theme \
                pulsaros-symbols \
                pulsaros-gnome \
                pulsaros-circle-to-search \
                pulsaros-global-menu \
                pulsaros-search-hub \
                pulsaros-isle \
                pulsaros-sddm \
                pulsaros-plymouth \
                pulsaros-$BOOTLOADER \
                pulsaros-essential \
                pulsaros-welcome \
                pulsaros-feedback \
                pulsaros-notices \
                pulsaros-flydrop \
                pulsaros-recovery \
                pulsaros-live-wallpaper \
                pulsaros-bootsound \
                pulsaros-hibernate \
                pulsar-pear-sound-theme \
                pulsaros-boot-icons \
                gnome-macos-remap-wayland \
                pulsaros-cloud \
                pulsar-dmg-viewer \
                pulsaros-whatsnew \
                pulsaros-firewall \
                pulsaros-hblock \
                pulsaros-vpn \
                gparted \
                qt6-multimedia \
                qt6-multimedia-gstreamer

            if ! $BIG_ISO; then
                # pulsar-windows, gaze, hidamari, sayri, scrcpy, meta se instalan al instalar el sistema a disco, no en la ISO live
                echo 'ℹ️ [Pulsar OS Live] Apps pesadas y GNOME utilities se reservan para la instalación a disco (pulsaros-firewall, pulsaros-hblock y pulsaros-vpn se quedan: los paneles de Ajustes dependen de ellos).'

                # Ensure extra/heavy packages are stripped from the live ISO chroot
                /usr/bin/pacman -Rdd --noconfirm pulsaros-meta \
                    pulsaros-flashback-machine gaze sayri scrcpy gnome-tweaks file-roller \
                    gnome-text-editor gnome-disk-utility gnome-system-monitor droidtux pulsaros-update 2>/dev/null || true
            else
                echo '🌟 [Pulsar OS Live Big] Instalando suite completa de aplicaciones Arch en el entorno Live...'
                /usr/bin/pacman -S --needed --noconfirm --overwrite '*' \
                    pulsaros-meta pulsaros-vpn pulsaros-hblock pulsaros-firewall \
                    pulsaros-flashback-machine gaze sayri driverman pulsar-windows gnome-tweaks file-roller \
                    gnome-text-editor gnome-disk-utility gparted gnome-system-monitor 2>/dev/null || true
                /usr/bin/pacman -Rdd --noconfirm pulsar-store winboat-bin droidtux pulsaros-update 2>/dev/null || true
            fi


            # Install optional apps if published in repository
            # seafari alone (see above): a failing appinstall/circle-to-search request used to drop it silently.
            /usr/bin/pacman -S --needed --noconfirm --overwrite '*' seafari || echo '❌ seafari could not be installed from the [inled] repo'
            /usr/bin/pacman -Q seafari >/dev/null 2>&1 || { echo '❌ seafari is missing from the Arch rootfs'; exit 1; }
        "
        echo "✅ Arch packages installed from the Inled repository."
    fi

    # Cloudflare WARP removed from ISO per user request (also saves ~200 MB)

    # The archlinux:latest Docker image ships a /etc/pacman.conf with
    # 'NoExtract = usr/share/i18n/*' (only en_* locales, C/POSIX and two
    # charmaps are whitelisted), so the pacstrap base never writes
    # /usr/share/i18n/SUPPORTED nor most locale sources. The OOTB assistant
    # reads /usr/share/i18n/SUPPORTED and aborts without it. Restore the full
    # i18n subtree from the glibc package (the chroot's pacman.conf is clean,
    # so the download is not affected by the image's NoExtract).
    echo "🔤 Restoring full glibc local sources..."
    $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "
        set -e
        export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
        /usr/bin/pacman -Sw --noconfirm glibc >/dev/null 2>&1
        glibc_pkg=\$(ls -1 /var/cache/pacman/pkg/glibc-*.pkg.tar.zst 2>/dev/null | tail -n 1)
        if [ -z \"\$glibc_pkg\" ]; then
            echo '❌ No se pudo descargar glibc para restaurar i18n' >&2
            exit 1
        fi
        tar --zstd -xf \"\$glibc_pkg\" -C / usr/share/i18n
        rm -f \"\$glibc_pkg\" \"\$glibc_pkg.sig\"
        echo '✅ Locales de glibc restaurados.'
    "
else
    # Ensure solid DNS in chroot
    $SUDO rm -f "$ROOTFS_TARGET/etc/resolv.conf"
    printf "nameserver 1.1.1.1\nnameserver 8.8.8.8\nnameserver 8.8.4.4\n" | $SUDO tee "$ROOTFS_TARGET/etc/resolv.conf" > /dev/null

    echo "--- 🌐 Configuring APT repositories (Debian Contrib/Backports and Inled) ---"
    $SUDO sed -i "s/$DEBIAN_VERSION main/$DEBIAN_VERSION main contrib non-free non-free-firmware/g" "$ROOTFS_TARGET/etc/apt/sources.list"
    if [ "$DEBIAN_VERSION" != "trixie" ] && [ "$DEBIAN_VERSION" != "forky" ] && [ "$DEBIAN_VERSION" != "sid" ]; then
        if ! grep -q "${DEBIAN_VERSION}-backports" "$ROOTFS_TARGET/etc/apt/sources.list"; then
            echo "deb http://deb.debian.org/debian ${DEBIAN_VERSION}-backports main contrib non-free non-free-firmware" | $SUDO tee -a "$ROOTFS_TARGET/etc/apt/sources.list" > /dev/null
        fi
    fi

    # Copy the bundled Inled APT GPG keyring directly to the chroot target
    echo "🔑 Copying the pre-packaged Inled GPG keychain..."
    $SUDO mkdir -p "$ROOTFS_TARGET/usr/share/keyrings"
    $SUDO cp "$ISO_DIR/configs/inled-archive-keyring.gpg" "$ROOTFS_TARGET/usr/share/keyrings/inled-archive-keyring.gpg"

    echo "deb [signed-by=/usr/share/keyrings/inled-archive-keyring.gpg] https://apt.inled.es $BRANCH main" | \
        $SUDO tee "$ROOTFS_TARGET/etc/apt/sources.list.d/inled.list" > /dev/null

    $SUDO tee "$ROOTFS_TARGET/etc/apt/preferences.d/99inled" > /dev/null <<'EOF'
Package: *
Pin: origin "apt.inled.es"
Pin-Priority: 990
EOF

    # Create temporary dpkg-diverts to intercept DroidTux's and AppInstall's keyring setup
    echo "⚙️ Setting up temporary dpkg bypasses for DroidTux and AppInstall..."
    $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "
        dpkg-divert --add --rename --divert /usr/bin/curl.real /usr/bin/curl
        dpkg-divert --add --rename --divert /usr/bin/wget.real /usr/bin/wget
        dpkg-divert --add --rename --divert /usr/bin/gpg.real /usr/bin/gpg
    "

    $SUDO tee "$ROOTFS_TARGET/usr/bin/curl" > /dev/null << 'EOF'
#!/bin/bash
if [[ "$*" == *"apt.inled.es/archive.key"* ]]; then
    echo "dummy-key"
    exit 0
fi
exec /usr/bin/curl.real "$@"
EOF
    $SUDO chmod +x "$ROOTFS_TARGET/usr/bin/curl"

    $SUDO tee "$ROOTFS_TARGET/usr/bin/wget" > /dev/null << 'EOF'
#!/bin/bash
if [[ "$*" == *"apt.inled.es/archive.key"* ]]; then
    echo "dummy-key"
    exit 0
fi
exec /usr/bin/wget.real "$@"
EOF
    $SUDO chmod +x "$ROOTFS_TARGET/usr/bin/wget"

    $SUDO tee "$ROOTFS_TARGET/usr/bin/gpg" > /dev/null << 'EOF'
#!/bin/bash
if [[ "$*" == *"--dearmor"* ]] && [[ "$*" == *"/usr/share/keyrings/inled-archive-keyring.gpg"* ]]; then
    exit 0
fi
exec /usr/bin/gpg.real --yes --batch "$@"
EOF
    $SUDO chmod +x "$ROOTFS_TARGET/usr/bin/gpg"

    if $USE_LOCAL_PKGS; then
        echo "--- 🛠️ MODO DESARROLLO LOCAL: Instalando paquetes deb locales ---"
        pkg_dir_source="$ISO_DIR/../PKG"
        if [ ! -d "$pkg_dir_source" ]; then
            pkg_dir_source="/home/jaime/Documentos/pulsarbase/PKG"
        fi

        if $SKIP_PKG_BUILD; then
            echo "⚡ [SKIP-ALL] Reutilizando paquetes .deb ya compilados en build/packages (omitiendo compilación)..."
        elif [ -f "$pkg_dir_source/package-and-deploy.sh" ]; then
            chmod +x "$pkg_dir_source/package-and-deploy.sh" 2>/dev/null || true
            pkg_cmd="./package-and-deploy.sh all --branch $BRANCH --no-arch"
            if $INCREMENTAL_PKG_BUILD; then
                echo "⚡ [INCREMENTAL] Comprobando y recompilando únicamente paquetes .deb modificados para $BRANCH..."
                pkg_cmd="./package-and-deploy.sh all --incremental --branch $BRANCH --no-arch"
            else
                echo "🔨 Compilando todos los paquetes locales de forma fresca para la rama $BRANCH..."
            fi
            (cd "$pkg_dir_source" && DEBIAN_CHROOT="$ROOTFS_TARGET" ROOTFS_TARGET="$ROOTFS_TARGET" ROOTFS_BASE="$ROOTFS_BASE" eval "$pkg_cmd")
            if [ -n "$ORIGINAL_USER" ] && [ "$ORIGINAL_USER" != "root" ]; then
                $SUDO chown -R "$ORIGINAL_USER:$ORIGINAL_USER" "$pkg_dir_source" 2>/dev/null || true
            fi
        else
            echo "⚠️ Warning: Packaging script not found in $pkg_dir_source/package-and-deploy.sh. An attempt will be made to use pre-existing debs."
        fi

        LOCAL_DEBS_DIR=""
        POSSIBLE_DIRS=(
            "$ISO_DIR/../PKG/build/packages"
            "$ISO_DIR/../build/packages"
            "$ISO_DIR/build/packages"
            "/home/jaime/Documentos/pulsarbase/PKG/build/packages"
        )

        for dir in "${POSSIBLE_DIRS[@]}"; do
            if [ -d "$dir" ] && [ -n "$(ls "$dir"/*.deb 2>/dev/null)" ]; then
                LOCAL_DEBS_DIR="$dir"
                break
            fi
        done

        if [ -z "$LOCAL_DEBS_DIR" ]; then
            echo "❌Error: No local .deb packages found in any of the search paths:"
            for dir in "${POSSIBLE_DIRS[@]}"; do echo "   - $dir"; done
            echo "Ejecuta primero el empaquetador en la carpeta PKG/."
            exit 1
        fi

        echo "📂 Using local packages from: $LOCAL_DEBS_DIR"
        for pw_dist in "$ISO_DIR/../pulsar-windows/dist" "/home/jaime/Documentos/pulsar/pulsar-windows/dist"; do
            if [ -d "$pw_dist" ]; then
                $SUDO cp -n "$pw_dist"/*.deb "$LOCAL_DEBS_DIR"/ 2>/dev/null || true
            fi
        done

        # Stage offline packages into /opt/pulsar-pkgs so recovery can always find and install them
        echo "📦 Staging offline Debian packages to /opt/pulsar-pkgs..."
        $SUDO mkdir -p "$ROOTFS_TARGET/opt/pulsar-pkgs"
        $SUDO cp "$LOCAL_DEBS_DIR"/*.deb "$ROOTFS_TARGET/opt/pulsar-pkgs/"
        $SUDO rm -f "$ROOTFS_TARGET/opt/pulsar-pkgs"/*calamares*
        $SUDO rm -f "$ROOTFS_TARGET/opt/pulsar-pkgs"/*-debug*
        $SUDO rm -f "$ROOTFS_TARGET/opt/pulsar-pkgs"/gnome-control-center*.deb "$ROOTFS_TARGET/opt/pulsar-pkgs"/pulsaros-control-center*.deb
        $SUDO rm -f "$ROOTFS_TARGET/opt/pulsar-pkgs"/nautilus*.deb
        $SUDO rm -f "$ROOTFS_TARGET/opt/pulsar-pkgs"/gnome-system-monitor*.deb
        $SUDO rm -f "$ROOTFS_TARGET/opt/pulsar-pkgs"/totem*.deb
        $SUDO rm -f "$ROOTFS_TARGET/opt/pulsar-pkgs"/pulsar-store_*.deb
        $SUDO rm -f "$ROOTFS_TARGET/opt/pulsar-pkgs"/winboat*.deb
        $SUDO rm -f "$ROOTFS_TARGET/opt/pulsar-pkgs"/droidtux*.deb
        $SUDO rm -f "$ROOTFS_TARGET/opt/pulsar-pkgs"/pulsaros-update_*.deb
        # pulsar-windows is part of every edition (also minimal), like on the Arch ISO.

        $SUDO mkdir -p "$ROOTFS_TARGET/tmp/packages"
        $SUDO cp "$LOCAL_DEBS_DIR"/*.deb "$ROOTFS_TARGET/tmp/packages/"
        # Clean up packages that are not needed or cause dependency issues inside the chroot
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/*calamares*
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/*-debug*
        # Remove conflicting legacy GNOME packages so only the Next apps are installed
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/gnome-control-center*.deb "$ROOTFS_TARGET/tmp/packages"/pulsaros-control-center*.deb
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/nautilus*.deb
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/gnome-system-monitor*.deb
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/totem*.deb
        # Always exclude pulsar-store, winboat, droidtux, and pulsaros-update from live ISO
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/pulsar-store_*.deb
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/winboat*.deb
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/droidtux*.deb
        $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/pulsaros-update_*.deb
        if [ "$BOOTLOADER" = "grub" ]; then
            $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/pulsaros-refind_*.deb
        else
            $SUDO rm -f "$ROOTFS_TARGET/tmp/packages"/pulsaros-grub_*.deb
        fi

        if [ "$BOOTLOADER" = "grub" ]; then
            BOOTLOADER_PKGS="grub-pc grub-efi-amd64-bin efibootmgr os-prober"
        else
            BOOTLOADER_PKGS="efibootmgr grub-pc grub-efi-amd64-bin os-prober mokutil"
        fi

        $SUDO tee "$ROOTFS_TARGET/etc/apt/preferences.d/local-pulsar" > /dev/null <<EOF
Package: pulsaros-* gnome-macos-remap-wayland
Pin: release *
Pin-Priority: -1
EOF

        # Ensure working DNS right before entering chroot
        $SUDO rm -f "$ROOTFS_TARGET/etc/resolv.conf"
        printf "nameserver 1.1.1.1\nnameserver 8.8.8.8\nnameserver 8.8.4.4\n" | $SUDO tee "$ROOTFS_TARGET/etc/resolv.conf" > /dev/null

        $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "
            set -e
            export DEBIAN_FRONTEND=noninteractive
            export PULSAR_BUILD_CHROOT=1
            export LANG=C.UTF-8
            export LC_ALL=C.UTF-8
            echo 'refind refind/install_to_esp boolean false' | debconf-set-selections
            echo 'DPkg::options { \"--force-overwrite\"; };' > /etc/apt/apt.conf.d/99force-overwrite
            apt-get update || true

            if [ \"$BOOTLOADER\" = \"refind\" ]; then
                echo \"📥 Ensuring rEFInd binary is installed...\"
                if ! apt-get install -y --no-install-recommends refind 2>/dev/null; then
                    curl -fsSL -o /tmp/refind.deb \"https://sourceforge.net/projects/refind/files/0.14.2/refind_0.14.2-1_amd64.deb/download\" || true
                    if [ -f /tmp/refind.deb ]; then
                        dpkg -x /tmp/refind.deb / 2>/dev/null || true
                        rm -f /tmp/refind.deb
                    fi
                fi
            fi
            yes | apt-get install -y --allow-downgrades --no-install-recommends $BOOTLOADER_PKGS
            # In the live ISO we install the native Pulsar Next apps (pulsar-files, system-settings, system-monitor, video-player, calculator)
            # Remove conflicting legacy GNOME packages first
            dpkg --purge --force-all gnome-control-center pulsaros-control-center nautilus gnome-system-monitor totem 2>/dev/null || true
            yes | apt-get install -y --allow-downgrades \
                /tmp/packages/*.deb \
                appinstall \
                seafari || {
                    echo '⚠️ Direct batch install encountered conflicts, resolving...'
                    apt-get install -y --fix-broken || true
                    yes | apt-get install -y --allow-downgrades /tmp/packages/*.deb
                    apt-get install -y --allow-downgrades appinstall seafari || true
                }
            if ! $BIG_ISO; then
                # Strip heavy third-party VM runners in minimal mode while keeping full native Pulsar OS suite
                dpkg --purge --force-all pulsar-store winboat droidtux pulsaros-update 2>/dev/null || true
            else
                echo '🌟 [Pulsar OS Live Big] Manteniendo la suite completa de aplicaciones Debian en el Live...'
                if ls /tmp/packages/pulsar-windows*.deb 1>/dev/null 2>&1; then
                    echo '📦 Instalando pulsar-windows en Live Big...'
                    dpkg -i /tmp/packages/pulsar-windows*.deb 2>/dev/null || apt-get install -f -y 2>/dev/null || true
                fi
                dpkg --purge --force-all pulsar-store winboat droidtux pulsaros-update 2>/dev/null || true
            fi
            rm -f /etc/apt/apt.conf.d/99force-overwrite
            apt-get clean
            rm -f /etc/xdg/autostart/pulsaros-update.desktop /usr/share/applications/pulsaros-update.desktop 2>/dev/null || true
            rm -f /etc/xdg/autostart/droidtux.desktop /usr/share/applications/droidtux.desktop 2>/dev/null || true
        "
        $SUDO rm -rf "$ROOTFS_TARGET/tmp/packages"
        $SUDO rm -f "$ROOTFS_TARGET/etc/apt/preferences.d/local-pulsar"
        $SUDO rm -f "$ROOTFS_TARGET/etc/xdg/autostart/pulsaros-update.desktop" "$ROOTFS_TARGET/usr/share/applications/pulsaros-update.desktop" 2>/dev/null || true
        $SUDO rm -f "$ROOTFS_TARGET/etc/xdg/autostart/droidtux.desktop" "$ROOTFS_TARGET/usr/share/applications/droidtux.desktop" 2>/dev/null || true
        echo "✅ Local and cross-installed packages successfully."
    else
        echo "---🌐 PRODUCTION MODE: Installing packages from APT repository ---"
        if [ "$BOOTLOADER" = "grub" ]; then
            BOOTLOADER_PKGS="grub-pc grub-efi-amd64-bin efibootmgr os-prober"
        else
            BOOTLOADER_PKGS="efibootmgr grub-pc grub-efi-amd64-bin os-prober mokutil"
        fi

        $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "
            set -e
            export DEBIAN_FRONTEND=noninteractive
            export PULSAR_BUILD_CHROOT=1
            export LANG=C.UTF-8
            export LC_ALL=C.UTF-8
            echo 'refind refind/install_to_esp boolean false' | debconf-set-selections
            echo 'DPkg::options { \"--force-overwrite\"; };' > /etc/apt/apt.conf.d/99force-overwrite
            apt-get update
            apt-get install -y cpio 2>/dev/null || true
            apt-get install -y rclone 2>/dev/null || true
            apt-get install -y network-manager-applet nm-connection-editor 2>/dev/null || true

            if [ \"$BOOTLOADER\" = \"refind\" ]; then
                echo \"📥 Ensuring rEFInd binary is installed...\"
                if ! apt-get install -y --no-install-recommends refind 2>/dev/null; then
                    curl -fsSL -o /tmp/refind.deb \"https://sourceforge.net/projects/refind/files/0.14.2/refind_0.14.2-1_amd64.deb/download\" || true
                    if [ -f /tmp/refind.deb ]; then
                        dpkg -x /tmp/refind.deb / 2>/dev/null || true
                        rm -f /tmp/refind.deb
                    fi
                fi
            fi

            yes | apt-get install -y --allow-downgrades --no-install-recommends \
                $BOOTLOADER_PKGS \
                pulsaros-branding \
                pulsaros-theme \
                pulsaros-symbols \
                pulsaros-gnome \
                pulsar-files \
                system-settings \
                pulsar-ui \
                pulsaros-global-menu \
                pulsaros-search-hub \
                pulsaros-circle-to-search \
                pulsaros-sddm \
                pulsaros-plymouth \
                pulsaros-$BOOTLOADER \
                pulsaros-essential \
                pulsaros-welcome \
                pulsaros-feedback \
                pulsaros-notices \
                pulsaros-flydrop \
                pulsaros-recovery \
                pulsaros-live-wallpaper \
                pulsaros-bootsound \
                pulsaros-hibernate \
                pulsar-pear-sound-theme \
                pulsaros-boot-icons \
                gnome-macos-remap-wayland \
                pulsaros-cloud \
                pulsar-dmg-viewer \
                pulsaros-whatsnew \
                pulsaros-firewall \
                pulsaros-hblock \
                pulsaros-vpn

            apt-get install -y --allow-downgrades appinstall seafari gparted driverman 2>/dev/null || true
            apt-get --fix-broken install -y --allow-downgrades 2>/dev/null || true
            if ! $BIG_ISO; then
                # pulsar-windows, gaze, hidamari, sayri, scrcpy se instalan al instalar el sistema a disco, no en la ISO live
                echo 'ℹ️ [Pulsar OS Live Debian] Apps pesadas y GNOME utilities se reservan para la instalación a disco.'
                dpkg --purge --force-all pulsaros-meta \
                    pulsaros-flashback-machine gaze sayri winboat pulsar-windows pulsar-store pulsaros-update \
                    gnome-tweaks file-roller gnome-text-editor gnome-disk-utility \
                    gnome-system-monitor gnome-logs baobab restic cifs-utils smbclient imagemagick droidtux 2>/dev/null || true
            else
                echo '🌟 [Pulsar OS Live Big] Instalando suite completa de aplicaciones Debian en el Live...'
                apt-get install -y --allow-downgrades --no-install-recommends \
                    pulsaros-meta pulsaros-vpn pulsaros-hblock pulsaros-firewall \
                    pulsaros-flashback-machine sayri driverman \
                    gnome-tweaks file-roller gnome-text-editor gnome-disk-utility gparted \
                    gnome-system-monitor gnome-logs baobab restic cifs-utils smbclient imagemagick 2>/dev/null || true
                dpkg --purge --force-all pulsar-store winboat droidtux pulsaros-update 2>/dev/null || true
            fi
            apt-get --fix-broken install -y --allow-downgrades 2>/dev/null || true
            rm -f /etc/apt/apt.conf.d/99force-overwrite
            apt-get clean
            rm -f /etc/xdg/autostart/pulsaros-update.desktop /usr/share/applications/pulsaros-update.desktop 2>/dev/null || true
            rm -f /etc/xdg/autostart/droidtux.desktop /usr/share/applications/droidtux.desktop 2>/dev/null || true
        "
    fi

    # Clean up temporary DroidTux and AppInstall mocks and restore dpkg-diverts
    echo "🧹 Cleaning DroidTux and AppInstall dpkg mocks and bypasses..."
    $SUDO rm -f "$ROOTFS_TARGET/usr/bin/curl"
    $SUDO rm -f "$ROOTFS_TARGET/usr/bin/wget"
    $SUDO rm -f "$ROOTFS_TARGET/usr/bin/gpg"
    $SUDO rm -f "$ROOTFS_TARGET/etc/xdg/autostart/pulsaros-update.desktop" "$ROOTFS_TARGET/usr/share/applications/pulsaros-update.desktop" 2>/dev/null || true
    $SUDO rm -f "$ROOTFS_TARGET/etc/xdg/autostart/droidtux.desktop" "$ROOTFS_TARGET/usr/share/applications/droidtux.desktop" 2>/dev/null || true

    $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "
        dpkg-divert --remove --rename /usr/bin/curl 2>/dev/null || true
        dpkg-divert --remove --rename /usr/bin/wget 2>/dev/null || true
        dpkg-divert --remove --rename /usr/bin/gpg 2>/dev/null || true
    "

    # Pre-generate Debian locales (es_ES.UTF-8 and en_US.UTF-8) with default en_US.UTF-8
    echo "🔤 Configuring and generating Debian locales..."
    $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "
        set -e
        export PATH=\"/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:\${PATH:-}\"
        export DEBIAN_FRONTEND=noninteractive
        mkdir -p /etc
        sed -i 's/^# *\(es_ES.UTF-8 UTF-8\)/\1/' /etc/locale.gen 2>/dev/null || true
        sed -i 's/^# *\(en_US.UTF-8 UTF-8\)/\1/' /etc/locale.gen 2>/dev/null || true
        grep -q '^es_ES.UTF-8 UTF-8' /etc/locale.gen 2>/dev/null || echo 'es_ES.UTF-8 UTF-8' >> /etc/locale.gen
        grep -q '^en_US.UTF-8 UTF-8' /etc/locale.gen 2>/dev/null || echo 'en_US.UTF-8 UTF-8' >> /etc/locale.gen
        if command -v locale-gen >/dev/null 2>&1; then
            locale-gen || true
        elif command -v localedef >/dev/null 2>&1; then
            localedef -i en_US -f UTF-8 en_US.UTF-8 2>/dev/null || true
            localedef -i es_ES -f UTF-8 es_ES.UTF-8 2>/dev/null || true
        fi
        if command -v update-locale >/dev/null 2>&1; then
            update-locale LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 2>/dev/null || true
        fi
        echo 'LANG=en_US.UTF-8' > /etc/default/locale
        echo 'LANG=en_US.UTF-8' > /etc/locale.conf
    "
fi

# ==============================================================================
# Install pre-compiled Tauri binary for pulsaros-welcome
# Instalar el binario Tauri pre-compilado de pulsaros-welcome
#
# The pulsaros-welcome package installed from the repo may only contain the
# Python+WebKitGTK fallback. The Tauri binary (compiled on the build host with
# `npx tauri build`) must be installed separately at /usr/lib/pulsaros-welcome/
# so the wrapper at /usr/bin/pulsaros-welcome picks it up. The binary is
# architecture-specific: it must be compiled on the same distro as the target
# rootfs (Arch binary for Arch ISOs, Debian binary for Debian ISOs).
# ==============================================================================
echo "🦀 Checking pulsaros-welcome Tauri binary..."
WELCOME_PKG_SRC="$ISO_DIR/../PKG/pulsaros-welcome"
WELCOME_TAURI_BIN="$WELCOME_PKG_SRC/usr/share/pulsaros-welcome/src-tauri/target/release/pulsaros-welcome"

if [ -f "$WELCOME_TAURI_BIN" ] && [ -x "$WELCOME_TAURI_BIN" ]; then
    $SUDO mkdir -p "$ROOTFS_TARGET/usr/lib/pulsaros-welcome"
    $SUDO cp -f "$WELCOME_TAURI_BIN" "$ROOTFS_TARGET/usr/lib/pulsaros-welcome/pulsaros-welcome"
    $SUDO chmod 755 "$ROOTFS_TARGET/usr/lib/pulsaros-welcome/pulsaros-welcome"
    # Also update the wrapper script to the new version that checks /usr/lib first
    $SUDO cp -f "$WELCOME_PKG_SRC/usr/bin/pulsaros-welcome" "$ROOTFS_TARGET/usr/bin/pulsaros-welcome"
    $SUDO chmod 755 "$ROOTFS_TARGET/usr/bin/pulsaros-welcome"
    # Also update dist/ with the freshly built frontend assets
    if [ -d "$WELCOME_PKG_SRC/usr/share/pulsaros-welcome/dist" ]; then
        $SUDO mkdir -p "$ROOTFS_TARGET/usr/share/pulsaros-welcome"
        $SUDO cp -rf "$WELCOME_PKG_SRC/usr/share/pulsaros-welcome/dist" \
                     "$ROOTFS_TARGET/usr/share/pulsaros-welcome/"
    fi
    echo "✅ pulsaros-welcome Tauri binary installed from local build at /usr/lib/pulsaros-welcome/pulsaros-welcome"
elif [ -f "$ROOTFS_TARGET/usr/lib/pulsaros-welcome/pulsaros-welcome" ] && [ -x "$ROOTFS_TARGET/usr/lib/pulsaros-welcome/pulsaros-welcome" ]; then
    echo "✅ pulsaros-welcome Tauri binary already present in rootfs from package (/usr/lib/pulsaros-welcome/pulsaros-welcome)"
else
    echo "⚠️  pulsaros-welcome Tauri binary not found. Python fallback will be used."
fi

# ==============================================================================
# Cloudflare WARP for the Debian edition (installed the official way)
#
# The official Debian instructions add Cloudflare's own APT repo and install the
# cloudflare-warp package from it. It is bundled in the ISO so the recovery and
# installer can offer the user a VPN to reach the Inled repo in regions where
# Cloudflare is censored. (On Arch we bundle cloudflare-warp-bin from the AUR.)
# ==============================================================================
# Cloudflare WARP removed from Debian ISO per user request

# ==============================================================================
# PHASE 5.5: Configure System Apps (Flatpak and External Winboat)
# FASE 5.5: Configuración de Aplicaciones del Sistema (Flatpak y Winboat)
# ==============================================================================

# Configure the Search Hub icon / Configurar el icono de Search Hub a 'view-app-grid'
echo "⚙️ Customizing Search Hub launcher..."
$SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "
    set -e
    export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    if [ -f /usr/share/applications/pulsaros-search-hub.desktop ]; then
        sed -i 's/^Icon=.*/Icon=view-app-grid/' /usr/share/applications/pulsaros-search-hub.desktop
    elif [ -f /usr/share/applications/spotlight-python.desktop ]; then
        sed -i 's/^Icon=.*/Icon=view-app-grid/' /usr/share/applications/spotlight-python.desktop
    elif [ -f /usr/share/applications/spotlight-gtk.desktop ]; then
        sed -i 's/^Icon=.*/Icon=view-app-grid/' /usr/share/applications/spotlight-gtk.desktop
    fi
"

# Winboat eliminado: reemplazado por pulsar-windows

# Hidamari Flatpak is excluded from the Live ISO to keep it lightweight (~2GB).
# It will be installed onto the target drive post-install via pulsaros-recovery.
$SUDO rm -rf "$ROOTFS_TARGET/var/lib/flatpak"

# Asegurar identidad visual y logo oficial de Pulsar OS en GNOME Settings
echo "🎨 Aplicando identidad visual y logo de Pulsar OS..."
    _iso_ver="${PULSAR_VERSION:-2.0-preview}"
    _iso_pretty="Pulsar OS Bitten Fruit ${_iso_ver} (${DISTRO^} Based)"
    _build_id="$(date +%Y%m%d%H%M)"

    cat <<EOF > "$ROOTFS_TARGET/etc/os-release"
NAME="Pulsar OS"
PRETTY_NAME="${_iso_pretty}"
VERSION_ID="${_iso_ver}"
VERSION="${_iso_ver}"
BUILD_ID="${_build_id}"
IMAGE_VERSION="${_iso_ver}"
ID=pulsaros
ID_LIKE=${DISTRO}
HOME_URL="https://os.inled.es"
DOCUMENTATION_URL="https://os.inled.es/help/"
SUPPORT_URL="https://link.inled.es/discord"
BUG_REPORT_URL="https://github.com/Inled-Pulsar-OS"
PRIVACY_POLICY_URL="https://inled.es"
LOGO=pulsar-logo
ANSI_COLOR="38;2;135;206;235"
EOF
    $SUDO mkdir -p "$ROOTFS_TARGET/usr/lib"
    # On Arch /etc/os-release is a symlink to ../usr/lib/os-release (and on some
    # layouts the other way around), so the 'cat' above already wrote the real
    # file. A plain 'cp' between the two paths then fails with
    # "cp: '...os-release' and '...os-release' are the same file", which aborts
    # the whole build because of 'set -e'. Only copy when they are distinct.
    if [ "$(readlink -f "$ROOTFS_TARGET/etc/os-release" 2>/dev/null)" != \
         "$(readlink -f "$ROOTFS_TARGET/usr/lib/os-release" 2>/dev/null)" ]; then
        $SUDO cp -f "$ROOTFS_TARGET/etc/os-release" "$ROOTFS_TARGET/usr/lib/os-release"
    fi
    
    $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "
    
    # Reemplazar cualquier logo residual de Manjaro/Arch con el de Pulsar OS
    if [ -f /usr/share/pixmaps/pulsar-logo.png ]; then
        for alias in distributor-logo archlinux-logo manjarolinux-logo manjaro-logo; do
            cp -f /usr/share/pixmaps/pulsar-logo.png /usr/share/pixmaps/\$alias.png 2>/dev/null || true
        done
    fi
    if [ -f /usr/share/icons/manjaro/manjarolinux-text-dark-rounded.svg ]; then
        cp -f /usr/share/icons/manjaro/manjarolinux-text-dark-rounded.svg /usr/share/icons/manjaro/manjarolinux-text-rounded.svg 2>/dev/null || true
    fi
    
    gtk-update-icon-cache -f -t /usr/share/icons/hicolor 2>/dev/null || true
"

# English: Configure static autologin for SDDM live user inside the rootfs (using GNOME Wayland)
# Español: Configurar autologin estático para el usuario live de SDDM en el rootfs (usando GNOME Wayland)
echo "⚙️ Configuring static autologin for the live session (Wayland)..."
$SUDO mkdir -p "$ROOTFS_TARGET/etc/sddm.conf.d"
cat <<EOF | $SUDO tee "$ROOTFS_TARGET/etc/sddm.conf.d/autologin.conf" > /dev/null
[Autologin]
User=live
Session=gnome
EOF
$SUDO chmod 644 "$ROOTFS_TARGET/etc/sddm.conf.d/autologin.conf"

# Crear marcador de sesión Live para scripts que solo deben operar en modo Live
$SUDO touch "$ROOTFS_TARGET/etc/pulsaros-live"
$SUDO chmod 644 "$ROOTFS_TARGET/etc/pulsaros-live"

# Force Plymouth to not use SimpleDRM in the configuration file to prevent early boot graphics freezes
if [ -f "$ROOTFS_TARGET/etc/plymouth/plymouthd.conf" ]; then
    echo "⚙️ Forzando UseSimpledrm=false en /etc/plymouth/plymouthd.conf..."
    $SUDO sed -i 's/^UseSimpledrm=.*/UseSimpledrm=false/' "$ROOTFS_TARGET/etc/plymouth/plymouthd.conf"
fi

# Configure NetworkManager and modprobe for Broadcom Wi-Fi stability on MacBooks (prevent MAC randomization and module conflict failures)
echo "📡 Configuring NetworkManager & modprobe rules for Broadcom/MacBook Wi-Fi compatibility..."
$SUDO mkdir -p "$ROOTFS_TARGET/etc/NetworkManager/conf.d"
cat << 'EOF' | $SUDO tee "$ROOTFS_TARGET/etc/NetworkManager/conf.d/99-broadcom-mac.conf" > /dev/null
[device]
wifi.scan-rand-mac-address=no

[connection]
wifi.cloned-mac-address=preserve
ethernet.cloned-mac-address=preserve
wifi.powersave=2
EOF
$SUDO chmod 644 "$ROOTFS_TARGET/etc/NetworkManager/conf.d/99-broadcom-mac.conf"

$SUDO mkdir -p "$ROOTFS_TARGET/etc/modprobe.d"
cat << 'EOF' | $SUDO tee "$ROOTFS_TARGET/etc/modprobe.d/broadcom-wl-blacklist.conf" > /dev/null
blacklist b43
blacklist b43legacy
blacklist ssb
blacklist bcm43xx
blacklist brcm80211
blacklist brcmfmac
blacklist brcmsmac
blacklist bcma
EOF
$SUDO chmod 644 "$ROOTFS_TARGET/etc/modprobe.d/broadcom-wl-blacklist.conf"

# ultimate-macOS-KVM is excluded from the Live ISO to keep it lightweight.
# It will be installed onto the target drive post-install via pulsaros-recovery.
$SUDO rm -rf "$ROOTFS_TARGET/opt/.ultimate-macOS-KVM"

# ==============================================================================
# PHASE 6: Final Tasks (Initramfs regeneration and cleanup)
# FASE 6: Tareas Finales del Sistema (Generación de Kernel y Limpieza)
# ==============================================================================

if [ "$DISTRO" = "arch" ]; then
    echo "---🔄 Regenerating initramfs with mkinitcpio ---"
    # Create mkinitcpio hook configuration for live booting
    $SUDO mkdir -p "$ROOTFS_TARGET/etc/mkinitcpio.conf.d"
    echo 'HOOKS=(base udev modconf keyboard kms plymouth archiso archiso_loop_mnt block filesystems)' | $SUDO tee "$ROOTFS_TARGET/etc/mkinitcpio.conf.d/archiso.conf" > /dev/null
    echo 'COMPRESSION="zstd"' | $SUDO tee -a "$ROOTFS_TARGET/etc/mkinitcpio.conf.d/archiso.conf" > /dev/null
    echo 'COMPRESSION_OPTIONS=(-19)' | $SUDO tee -a "$ROOTFS_TARGET/etc/mkinitcpio.conf.d/archiso.conf" > /dev/null
    echo 'MODULES=(i915 amdgpu radeon nouveau virtio_gpu bochs vboxvideo vmwgfx 9p 9pnet 9pnet_virtio virtio_pci virtio_blk)' | $SUDO tee "$ROOTFS_TARGET/etc/mkinitcpio.conf.d/kms.conf" > /dev/null
    
    # Ensure /usr/share/pixmaps/archlinux-logo.png exists so mkinitcpio's plymouth hook does not error out
    $SUDO mkdir -p "$ROOTFS_TARGET/usr/share/pixmaps"
    if [ ! -f "$ROOTFS_TARGET/usr/share/pixmaps/archlinux-logo.png" ]; then
        if [ -f "$ROOTFS_TARGET/usr/share/plymouth/themes/pulsar-plymouth/pulsar-logo.png" ]; then
            $SUDO cp "$ROOTFS_TARGET/usr/share/plymouth/themes/pulsar-plymouth/pulsar-logo.png" "$ROOTFS_TARGET/usr/share/pixmaps/archlinux-logo.png"
        else
            echo "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=" | base64 -d | $SUDO tee "$ROOTFS_TARGET/usr/share/pixmaps/archlinux-logo.png" > /dev/null
        fi
    fi
    
    # Set canonical HOOKS and MODULES for the installed system.
    # CRITICAL: With the systemd hook, systemd-hibernate-resume handles resume natively.
    # The legacy busybox 'resume' hook MUST NOT coexist with 'systemd' — it causes the
    # kernel to hang after Plymouth splash on resume (waiting for /sys/power/resume that
    # systemd already consumed). Hard-write the canonical line to avoid any stale state
    # from the host's mkinitcpio.conf being inherited by the rootfs.
    if [ -f "$ROOTFS_TARGET/etc/mkinitcpio.conf" ]; then
        echo "⚙️ Estableciendo HOOKS y MODULES canónicos en /etc/mkinitcpio.conf del sistema instalado..."
        $SUDO sed -i 's/^HOOKS=.*/HOOKS=(base systemd microcode modconf kms keyboard sd-vconsole plymouth sd-encrypt block filesystems fsck btrfs)/' \
            "$ROOTFS_TARGET/etc/mkinitcpio.conf"
        $SUDO sed -i 's/^MODULES=.*/MODULES=(i915 amdgpu radeon nouveau virtio_gpu bochs vboxvideo vmwgfx 9p 9pnet 9pnet_virtio virtio_pci virtio_blk)/' \
            "$ROOTFS_TARGET/etc/mkinitcpio.conf"
        echo "   HOOKS → $(grep '^HOOKS=' "$ROOTFS_TARGET/etc/mkinitcpio.conf")"
        echo "   MODULES → $(grep '^MODULES=' "$ROOTFS_TARGET/etc/mkinitcpio.conf")"
    fi
    # Set the GRUB menu entry label to Pulsar OS instead of the archiso default "Arch"
    if [ -f "$ROOTFS_TARGET/etc/default/grub" ]; then
        $SUDO sed -i 's/^#*GRUB_DISTRIBUTOR=.*/GRUB_DISTRIBUTOR="Pulsar OS"/' "$ROOTFS_TARGET/etc/default/grub"
    fi
    # Forward initramfs boot messages to Plymouth so the splash always shows the
    # last log line at the bottom. Also done by the pulsaros-plymouth install
    # hook; this second pass guarantees it survives the package install order.
    # Reenviar los mensajes del initramfs a Plymouth para mostrar la última
    # línea de log en el splash. Se repite aquí por si el paquete se reordena.
    $SUDO tee "$ROOTFS_TARGET/tmp/patch-plymouth-msg.awk" > /dev/null <<'AWK'
/^msg\(\) \{/ { inmsg=1 }
inmsg && /^}/ {
    print "    ( command -v plymouth >/dev/null 2>&1 && timeout 2 plymouth --ping >/dev/null 2>&1 && timeout 2 plymouth message --text=\"${*#-n }\" >/dev/null 2>&1 ) &"
    inmsg=0
}
{ print }
AWK
    $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "
        INITCPIO_FUNCTIONS=/usr/lib/initcpio/init_functions
        if [ -f \"\$INITCPIO_FUNCTIONS\" ] && ! grep -q 'plymouth message' \"\$INITCPIO_FUNCTIONS\"; then
            awk -f /tmp/patch-plymouth-msg.awk \"\$INITCPIO_FUNCTIONS\" > \"\$INITCPIO_FUNCTIONS.tmp\" && mv \"\$INITCPIO_FUNCTIONS.tmp\" \"\$INITCPIO_FUNCTIONS\"
        fi
        rm -f /tmp/patch-plymouth-msg.awk
    "
    # Clear the Plymouth message line right after the initramfs cleanup hooks,
    # before switch_root, so the splash doesn't freeze showing the last initramfs
    # message once forwarding stops. Also done by the pulsaros-plymouth install
    # hook; this second pass guarantees it survives the package install order.
    # Limpiar la línea de Plymouth tras los cleanup hooks del initramfs, antes
    # del switch_root, para que el splash no se quede congelado en el último
    # mensaje del initramfs. Se repite aquí por si el paquete se reordena.
    $SUDO tee "$ROOTFS_TARGET/tmp/patch-plymouth-clear.awk" > /dev/null <<'AWK'
/^run_hookfunctions .run_cleanuphook. .cleanup hook. .CLEANUPHOOKS$/ {
    print
    print "( command -v plymouth >/dev/null 2>&1 && timeout 2 plymouth message --text=\"\" >/dev/null 2>&1 ) &"
    next
}
{ print }
AWK
    $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "
        INITCPIO_INIT=/usr/lib/initcpio/init
        if [ -f \"\$INITCPIO_INIT\" ] && ! grep -q 'plymouth message --text=\"\"' \"\$INITCPIO_INIT\"; then
            awk -f /tmp/patch-plymouth-clear.awk \"\$INITCPIO_INIT\" > \"\$INITCPIO_INIT.tmp\" && mv \"\$INITCPIO_INIT.tmp\" \"\$INITCPIO_INIT\"
        fi
        rm -f /tmp/patch-plymouth-clear.awk
    "
    # Patch the archiso hook to support progress bar/updates on copytoram
    if [ -f "$ROOTFS_TARGET/usr/lib/initcpio/hooks/archiso" ]; then
        echo "--- 🔄 Parcheando hook de archiso para progreso de copytoram ---"
        $SUDO python3 -c '
import sys
target = sys.argv[1]
with open(target, "r") as f:
    content = f.read()

old_block = """    if [ "${copytoram}" = "y" ]; then
        msg -n ":: Copying rootfs image to RAM..."

        # in case we have pv use it to display copy progress feedback otherwise
        # fallback to using plain cp
        if command -v pv >/dev/null 2>&1; then
            echo ""
            (pv "${img}" -o "/run/archiso/copytoram/${img_fullname}")
            local rc=$?
        else
            (cp -- "${img}" "/run/archiso/copytoram/${img_fullname}")
            local rc=$?
        fi

        if [ "$rc" != 0 ]; then
            echo "ERROR: while copy \x27${img}\x27 to \x27/run/archiso/copytoram/${img_fullname}\x27"
            launch_interactive_shell
        fi

        img="/run/archiso/copytoram/${img_fullname}"
        msg "done."
    fi"""

new_block = """    if [ "${copytoram}" = "y" ]; then
        msg -n ":: Copying rootfs image to RAM..."
        total_size=$(stat -c %s "${img}")
        img_dest="/run/archiso/copytoram/${img_fullname}"

        # Detect once whether a splash/plymouth is available. Normal boots use it
        # (or the debug/console boot falls back to a single clean progress line on
        # the console, so the user does not get a flood of logs from the copy).
        have_plymouth=0
        if command -v plymouth >/dev/null 2>&1; then
            timeout 2 plymouth --ping >/dev/null 2>&1 && have_plymouth=1
        fi

        # Start copy in the background
        cp -- "${img}" "${img_dest}" &
        cp_pid=$!

        # The debug boot runs the initramfs hooks with `set -x`, which dumps a
        # trace line for every command in the copy loop and floods the console.
        # Remember the shell option state and silence the trace just for the copy
        # loop, so on a console boot all the user sees is a single percentage.
        _xtrace=0
        case $- in *x*) _xtrace=1 ;; esac
        set +x

        # Monitor progress in the foreground (avoids background subshell TTY/race issues)
        while kill -0 $cp_pid 2>/dev/null; do
            curr_size=$(stat -c %s "${img_dest}" 2>/dev/null || echo 0)
            if [ "$total_size" -gt 0 ] 2>/dev/null; then
                pct=$((curr_size * 100 / total_size))
            else
                pct=0
            fi

            if [ "$have_plymouth" = "1" ]; then
                (
                    timeout 2 plymouth message --text="Copiando sistema a memoria RAM: ${pct}%" >/dev/null 2>&1
                    timeout 2 plymouth --progress="$pct" >/dev/null 2>&1
                ) &
            else
                # No plymouth (debug/console): overwrite a single line. Just a
                # number + % so it does not matter how fast it scrolls.
                printf "\r%3d%%  " "$pct" >/dev/console 2>/dev/null
            fi
            sleep 0.2
        done

        # Re-attach and get exit status of cp
        wait $cp_pid
        rc=$?

        if [ "$have_plymouth" = "1" ]; then
            (
                timeout 2 plymouth message --text="Copiando sistema a memoria RAM: 100%" >/dev/null 2>&1
                timeout 2 plymouth --progress=100 >/dev/null 2>&1
            ) &
        else
            printf "\r100%%  \n" >/dev/console 2>/dev/null
        fi

        # Restore the previous trace state for the remaining boot
        [ "$_xtrace" = "1" ] && set -x

        if [ "$rc" != 0 ]; then
            echo "ERROR: while copy \x27${img}\x27 to \x27/run/archiso/copytoram/${img_fullname}\x27"
            launch_interactive_shell
        fi

        img="/run/archiso/copytoram/${img_fullname}"
        msg "done."
    fi"""

if old_block in content:
    content = content.replace(old_block, new_block)
    with open(target, "w") as f:
        f.write(content)
    print("Patch applied successfully")
else:
    print("Old block not found!")
' "$ROOTFS_TARGET/usr/lib/initcpio/hooks/archiso"
    fi
    # Create a temporary modprobe config to blacklist Nvidia modules inside the initramfs.
    # This prevents the kms/udev hooks from loading nouveau or nvidia drivers during the
    # initramfs stage (avoiding Plymouth freezes on hybrid laptops).
    $SUDO mkdir -p "$ROOTFS_TARGET/etc/modprobe.d"
    cat <<'EOF' | $SUDO tee "$ROOTFS_TARGET/etc/modprobe.d/nvidia-initramfs-blacklist.conf" > /dev/null
blacklist nouveau
blacklist nvidia
blacklist nvidia_modeset
blacklist nvidia_uvm
blacklist nvidia_drm
install nouveau /bin/false
install nvidia /bin/false
install nvidia_modeset /bin/false
install nvidia_uvm /bin/false
install nvidia_drm /bin/false
EOF

    # Show the actual error (not swallowed) so a failure aborts visibly.
    $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "
        mkinitcpio -P
    "

    # Remove the temporary modprobe config so that the Nvidia drivers can still load
    # normally in the final booted system.
    $SUDO rm -f "$ROOTFS_TARGET/etc/modprobe.d/nvidia-initramfs-blacklist.conf"

    # Ensure Cloudflare WARP daemon is disabled by default on boot so it does not hijack DNS/network.
    # It will be enabled on-demand by pulsaros-recovery when the user clicks 'Enable Cloudflare WARP VPN'.
    if [ -f "$ROOTFS_TARGET/usr/lib/systemd/system/warp-svc.service" ] || [ -f "$ROOTFS_TARGET/lib/systemd/system/warp-svc.service" ]; then
        $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "systemctl disable warp-svc 2>/dev/null || true"
    fi

    # Prepare UFW default Pulsar OS rules, but disable ufw.service on the live ISO
    # so the live installer session is never blocked from DHCP or DNS.
    if [ -f "$ROOTFS_TARGET/usr/bin/ufw" ] || [ -f "$ROOTFS_TARGET/usr/sbin/ufw" ]; then
        echo "🛡️ Configuring default Pulsar OS firewall rules (UFW)..."
        $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "
            if [ -x /usr/lib/pulsaros-firewall/firewall-helper ]; then
                /usr/lib/pulsaros-firewall/firewall-helper init-defaults 2>/dev/null || true
            fi
            systemctl disable ufw.service 2>/dev/null || true
            mkdir -p /etc/systemd/user/graphical-session.target.wants 2>/dev/null || true
            ln -sf /usr/lib/systemd/user/pulsar-firewall-watcher.service /etc/systemd/user/graphical-session.target.wants/ 2>/dev/null || true
        "
    fi

    # Copy skeleton files to live user home directory to ensure all dconf settings and GTK4 themes are applied
    echo "⚙️ Configurando el directorio home del usuario live..."
    $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "
        if [ -d /home/live ]; then
            cp -rf /etc/skel/. /home/live/ 2>/dev/null || true
            chown -R live:live /home/live 2>/dev/null || true
        fi
    "

    # Configure NetworkManager to manage DNS dynamically and set working fallback DNS
    echo "🌐 Setting up solid NetworkManager DNS configuration and fallback resolv.conf..."
    $SUDO mkdir -p "$ROOTFS_TARGET/etc/NetworkManager/conf.d"
    cat << 'EOF' | $SUDO tee "$ROOTFS_TARGET/etc/NetworkManager/conf.d/dns.conf" > /dev/null
[main]
dns=default
EOF
    cat << 'EOF' | $SUDO tee "$ROOTFS_TARGET/etc/resolv.conf" > /dev/null
nameserver 1.1.1.1
nameserver 8.8.8.8
nameserver 1.0.0.1
EOF
else
    echo "--- 🔄 Finalizando y actualizando initramfs y servicios de sistema (Debian) ---"
    DEBIAN_LIGHTWEIGHT_PREBAKE=false
    if [ -f "$SCRIPT_DIR/build/recovery-out/filesystem.squashfs" ] && [ -f "$SCRIPT_DIR/build/recovery-out/vmlinuz-recovery" ] && [ -f "$SCRIPT_DIR/build/recovery-out/initramfs-recovery.img" ]; then
        DEBIAN_LIGHTWEIGHT_PREBAKE=true
    fi
    $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "
        export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
        mkdir -p /etc/systemd/system/poweroff.target.wants \
                 /etc/systemd/system/reboot.target.wants \
                 /etc/systemd/system/halt.target.wants 2>/dev/null || true
        for srv in plymouth-poweroff.service plymouth-reboot.service plymouth-halt.service; do
            for d in /lib/systemd/system /usr/lib/systemd/system; do
                if [ -f \"\$d/\$srv\" ]; then
                    case \"\$srv\" in
                        plymouth-poweroff.service) ln -sf \"\$d/\$srv\" /etc/systemd/system/poweroff.target.wants/ ;;
                        plymouth-reboot.service)   ln -sf \"\$d/\$srv\" /etc/systemd/system/reboot.target.wants/ ;;
                        plymouth-halt.service)     ln -sf \"\$d/\$srv\" /etc/systemd/system/halt.target.wants/ ;;
                    esac
                fi
            done
        done
        mkdir -p /etc/systemd/sleep.conf.d
        cat << 'EOF' > /etc/systemd/sleep.conf.d/pulsaros-hibernate.conf
[Sleep]
AllowHibernation=yes
AllowHybridSleep=yes
AllowSuspendThenHibernate=yes
HibernateMode=shutdown
HibernateState=disk
EOF
        if command -v plymouth-set-default-theme >/dev/null 2>&1; then
            plymouth-set-default-theme pulsar-plymouth 2>/dev/null || true
        fi
        mkdir -p /etc/initramfs-tools/conf.d
        echo 'RESUME=none' > /etc/initramfs-tools/conf.d/resume
        # In Lightweight Live Mode, recovery boots the Live ISO so the target rootfs
        # does not need live-boot hooks inside its pre-baked initrd.
        if [ '$DEBIAN_LIGHTWEIGHT_PREBAKE' = 'true' ]; then
            dpkg --purge --force-all live-boot live-boot-initramfs-tools live-config live-config-systemd >/dev/null 2>&1 || true
            rm -rf /usr/share/initramfs-tools/hooks/live /usr/share/initramfs-tools/scripts/live* 2>/dev/null || true
            touch /etc/pulsaros-universal-initramfs
        fi
        if command -v update-initramfs >/dev/null 2>&1; then
            update-initramfs -u -k all
        fi
        if [ -f /etc/grub.d/10_linux ]; then
            sed -i 's/^quiet_boot="0"/quiet_boot="1"/' /etc/grub.d/10_linux || true
            sed -i 's/if \[ x"\$quiet_boot" = x0 \] || \[ x"\$type" != xsimple \]; then/if [ x"$quiet_boot" = x0 ]; then/g' /etc/grub.d/10_linux || true
        fi
        if [ -f /etc/grub.d/05_debian_theme ]; then
            chmod 644 /etc/grub.d/05_debian_theme || true
        fi
        # Ensure pulsarui SDK is importable by Debian's default system python3 (/usr/lib/python3/dist-packages)
        if [ -d /usr/lib/pulsar-ui/sdk/pulsarui ]; then
            mkdir -p /usr/lib/python3/dist-packages
            ln -sfn /usr/lib/pulsar-ui/sdk/pulsarui /usr/lib/python3/dist-packages/pulsarui
        fi
    "
fi

# Ensure Live OS reboots and powers off cleanly without hanging on media-eject prompts or Plymouth VT/DRM lock
$SUDO mkdir -p "$ROOTFS_TARGET/etc/live" "$ROOTFS_TARGET/etc/default" \
    "$ROOTFS_TARGET/etc/systemd/system/plymouth-reboot.service.d" \
    "$ROOTFS_TARGET/etc/systemd/system/plymouth-poweroff.service.d" \
    "$ROOTFS_TARGET/etc/systemd/system/plymouth-halt.service.d" \
    "$ROOTFS_TARGET/etc/systemd/system/reboot.target.d" \
    "$ROOTFS_TARGET/etc/systemd/system/poweroff.target.d"
$SUDO bash -c "cat << 'LIVECONF' > '$ROOTFS_TARGET/etc/live/boot.conf'
LIVE_NOPROMPT=yes
LIVECONF"
$SUDO bash -c "cat << 'LIVETOOLS' > '$ROOTFS_TARGET/etc/default/live-tools'
OPTIONS=\"--noprompt\"
LIVETOOLS"
$SUDO rm -f "$ROOTFS_TARGET/lib/systemd/system-shutdown/live-tools.shutdown" \
    "$ROOTFS_TARGET/usr/lib/systemd/system-shutdown/live-tools.shutdown" 2>/dev/null || true

for _ply_drop in plymouth-reboot.service.d plymouth-poweroff.service.d plymouth-halt.service.d; do
    $SUDO bash -c "cat << 'PLYLIVE' > '$ROOTFS_TARGET/etc/systemd/system/$_ply_drop/live-skip.conf'
[Unit]
ConditionPathExists=!/run/live/medium
ConditionPathExists=!/run/archiso/bootmnt
PLYLIVE"
done

$SUDO bash -c "cat << 'FASTREB' > '$ROOTFS_TARGET/etc/systemd/system/reboot.target.d/live-fast-reboot.conf'
[Unit]
ConditionPathExists=/run/live/medium
JobTimeoutSec=12s
JobTimeoutAction=reboot-force
FASTREB"
$SUDO bash -c "cat << 'FASTPWR' > '$ROOTFS_TARGET/etc/systemd/system/poweroff.target.d/live-fast-poweroff.conf'
[Unit]
ConditionPathExists=/run/live/medium
JobTimeoutSec=12s
JobTimeoutAction=poweroff-force
FASTPWR"
$SUDO bash -c "cat << 'FASTREBA' > '$ROOTFS_TARGET/etc/systemd/system/reboot.target.d/archiso-fast-reboot.conf'
[Unit]
ConditionPathExists=/run/archiso/bootmnt
JobTimeoutSec=12s
JobTimeoutAction=reboot-force
FASTREBA"
$SUDO bash -c "cat << 'FASTPWRA' > '$ROOTFS_TARGET/etc/systemd/system/poweroff.target.d/archiso-fast-poweroff.conf'
[Unit]
ConditionPathExists=/run/archiso/bootmnt
JobTimeoutSec=12s
JobTimeoutAction=poweroff-force
FASTPWRA"

echo "✨ Chroot rootfs listo y estructurado correctamente en: $ROOTFS_TARGET"

# Mark minimal build for post-install package installation by recovery.py
if $MINIMAL; then
    $SUDO touch "$ROOTFS_TARGET/etc/pulsaros-minimal-build"
    echo "🪶 Minimal build marker placed in rootfs."
fi

# ==============================================================================
# PHASE 7: Packaging and Live ISO Generation
# FASE 7: Creación de la Imagen Live ISO
# ==============================================================================
echo "---💿 Creating Pulsar OS Live ISO Image /Creating Pulsar OS Live ISO ---"

$SUDO rm -rf "$ISO_STAGING"
mkdir -p "$ISO_STAGING/live"
mkdir -p "$ISO_STAGING/boot/grub"
mkdir -p "$ISO_STAGING/images"


if [ "$DISTRO" = "arch" ]; then
    echo "🐧 Copying Kernel and Initrd to the Live ISO (with archiso hooks)..."
    KERNEL_FILE=$(ls "$ROOTFS_TARGET"/boot/vmlinuz-* 2>/dev/null | head -n 1)
    INITRD_FILE=$(ls "$ROOTFS_TARGET"/boot/initramfs-*.img 2>/dev/null | grep -v fallback | head -n 1)
    
    if [ -z "$KERNEL_FILE" ] || [ -z "$INITRD_FILE" ]; then
        echo "❌ Error: No kernel or initrd found to copy to the live ISO."
        exit 1
    fi
    
    $SUDO cp "$KERNEL_FILE" "$ISO_STAGING/live/vmlinuz"
    $SUDO cp "$INITRD_FILE" "$ISO_STAGING/live/initrd"

    echo "🧹 Removing file hooks and regenerating initramfs for the installed system..."
    $SUDO rm -f "$ROOTFS_TARGET/etc/mkinitcpio.conf.d/archiso.conf"
    # Show the actual error (not swallowed).
    $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "mkinitcpio -P"
    $SUDO touch "$ROOTFS_TARGET/etc/pulsaros-universal-initramfs"
fi

# 0. Clean temporary logs, test accounts, and unmount virtual filesystems prior to packaging
echo "🧹 Sanitizing rootfs target (cleaning test logs, temporary accounts, and cache)..."
$SUDO rm -rf "$ROOTFS_TARGET"/tmp/* "$ROOTFS_TARGET"/var/tmp/* "$ROOTFS_TARGET"/var/log/* 2>/dev/null || true
$SUDO rm -f "$ROOTFS_TARGET"/etc/sudoers.d/pulsaros-user-* "$ROOTFS_TARGET"/etc/sudoers.d/jaime 2>/dev/null || true
$SUDO rm -f "$ROOTFS_TARGET"/var/lib/AccountsService/users/* 2>/dev/null || true
$SUDO find "$ROOTFS_TARGET/home" -mindepth 1 -maxdepth 1 ! -name 'live' -exec rm -rf {} + 2>/dev/null || true

echo "Unmounting virtual filesystems in target..."
unmount_tree "$ROOTFS_TARGET"

    # Build dedicated Debian Recovery environment (base is cached internally for speed)
    REC_OUT="$SCRIPT_DIR/build/recovery-out"
    if [ -f "$SCRIPT_DIR/build-recovery-image.sh" ]; then
        (
            flock -x 200
            echo "📦 Building / Updating dedicated Debian Recovery environment..."
            $SUDO env BRANCH="$BRANCH" USE_LOCAL_PKGS="$USE_LOCAL_PKGS" SQUASHFS_LEVEL="$SQUASHFS_LEVEL" bash "$SCRIPT_DIR/build-recovery-image.sh" --branch "$BRANCH" $([ "$USE_LOCAL_PKGS" = "true" ] && echo "--local-pkgs")
        ) 200>"$BUILD_DIR/.recovery.lock"
    fi

    if [ -f "$REC_OUT/filesystem.squashfs" ]; then
        echo "📦 Staging dedicated Debian Recovery environment into ISO staging..."
        $SUDO mkdir -p "$ISO_STAGING/recovery" "$ISO_STAGING/recovery/live"
        # Hardlinks for ISO_STAGING
        $SUDO ln -f "$REC_OUT/filesystem.squashfs" "$ISO_STAGING/recovery/filesystem.squashfs"
        $SUDO ln -f "$REC_OUT/filesystem.squashfs" "$ISO_STAGING/recovery/live/filesystem.squashfs"
        if [ -f "$REC_OUT/vmlinuz-recovery" ]; then
            $SUDO ln -f "$REC_OUT/vmlinuz-recovery" "$ISO_STAGING/recovery/vmlinuz-recovery"
        else
            echo "❌ Error: Recovery kernel missing at $REC_OUT/vmlinuz-recovery"
            exit 1
        fi
        if [ -f "$REC_OUT/initramfs-recovery.img" ]; then
            $SUDO ln -f "$REC_OUT/initramfs-recovery.img" "$ISO_STAGING/recovery/initramfs-recovery.img"
        else
            echo "❌ Error: Recovery initramfs missing at $REC_OUT/initramfs-recovery.img"
            exit 1
        fi
    fi

    # Sync latest local development packages directly into target rootfs
    echo "📦 Syncing latest local workspace components into target rootfs..."
    # 1. pulsaros-recovery (recovery.py, rust assistant, desktop entries)
    $SUDO mkdir -p "$ROOTFS_TARGET/usr/bin" "$ROOTFS_TARGET/usr/share/pulsaros-recovery" "$ROOTFS_TARGET/usr/share/applications"
    $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-recovery/usr/bin/"* "$ROOTFS_TARGET/usr/bin/" 2>/dev/null || true
    $SUDO cp -rf "$PULSAR_ROOT/PKG/pulsaros-recovery/usr/share/pulsaros-recovery/." "$ROOTFS_TARGET/usr/share/pulsaros-recovery/" 2>/dev/null || true
    $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-recovery/usr/share/applications/"* "$ROOTFS_TARGET/usr/share/applications/" 2>/dev/null || true
    $SUDO chmod +x "$ROOTFS_TARGET/usr/bin/pulsar-recovery-assistant" "$ROOTFS_TARGET/usr/bin/pulsaros-recovery"* 2>/dev/null || true
    # 2. pulsaros-hibernate
    $SUDO mkdir -p "$ROOTFS_TARGET/usr/lib/pulsaros" "$ROOTFS_TARGET/usr/lib/systemd/system-sleep" "$ROOTFS_TARGET/etc/systemd/system"
    $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-hibernate/usr/lib/pulsaros/sleep-progress" "$ROOTFS_TARGET/usr/lib/pulsaros/" 2>/dev/null || true
    $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-hibernate/usr/lib/pulsaros/resume-session" "$ROOTFS_TARGET/usr/lib/pulsaros/" 2>/dev/null || true
    $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-hibernate/usr/lib/pulsaros/verify-resume-offset" "$ROOTFS_TARGET/usr/lib/pulsaros/" 2>/dev/null || true
    $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-hibernate/usr/lib/systemd/system-sleep/pulsaros-hibernate.sh" "$ROOTFS_TARGET/usr/lib/systemd/system-sleep/" 2>/dev/null || true
    $SUDO cp -rf "$PULSAR_ROOT/PKG/pulsaros-hibernate/etc/systemd/system/." "$ROOTFS_TARGET/etc/systemd/system/" 2>/dev/null || true
    $SUDO chmod +x "$ROOTFS_TARGET/usr/lib/pulsaros/sleep-progress" \
                   "$ROOTFS_TARGET/usr/lib/pulsaros/resume-session" \
                   "$ROOTFS_TARGET/usr/lib/pulsaros/verify-resume-offset" \
                   "$ROOTFS_TARGET/usr/lib/systemd/system-sleep/pulsaros-hibernate.sh" 2>/dev/null || true
    # Enable the post-resume session restoration service (WantedBy=graphical.target)
    $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c \
        "systemctl enable pulsaros-resume-session.service 2>/dev/null || true" 2>/dev/null || true
    # 3. pulsaros-global-menu
    $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-global-menu/usr/bin/pulsaros-power-action" "$ROOTFS_TARGET/usr/bin/" 2>/dev/null || true
    $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-global-menu/usr/bin/pulsaros-setup-hibernation" "$ROOTFS_TARGET/usr/bin/" 2>/dev/null || true
    $SUDO chmod +x "$ROOTFS_TARGET/usr/bin/pulsaros-power-action" "$ROOTFS_TARGET/usr/bin/pulsaros-setup-hibernation" 2>/dev/null || true
    [ -f "$ROOTFS_TARGET/usr/bin/unix_chkpwd" ] && $SUDO chmod 6755 "$ROOTFS_TARGET/usr/bin/unix_chkpwd" 2>/dev/null || true
    [ -f "$ROOTFS_TARGET/usr/bin/pamtester" ] && $SUDO chmod 4755 "$ROOTFS_TARGET/usr/bin/pamtester" 2>/dev/null || true
    # 4. pulsaros-circle-to-search
    $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-circle-to-search/usr/bin/pulsar-circle-to-search" "$ROOTFS_TARGET/usr/bin/" 2>/dev/null || true
    $SUDO cp -rf "$PULSAR_ROOT/PKG/pulsaros-circle-to-search/usr/share/gnome-shell/extensions/pulsar-circle-to-search@inled.es" "$ROOTFS_TARGET/usr/share/gnome-shell/extensions/" 2>/dev/null || true
    $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-circle-to-search/usr/share/applications/pulsar-circle-to-search.desktop" "$ROOTFS_TARGET/usr/share/applications/" 2>/dev/null || true
    $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-circle-to-search/usr/share/gnome-shell/extensions/pulsar-circle-to-search@inled.es/schemas/"*.xml "$ROOTFS_TARGET/usr/share/glib-2.0/schemas/" 2>/dev/null || true
    $SUDO chmod +x "$ROOTFS_TARGET/usr/bin/pulsar-circle-to-search" 2>/dev/null || true

    # 5. pulsaros-gnome overrides & dconf settings
    if [ -d "$PULSAR_ROOT/PKG/pulsaros-gnome" ]; then
        if [ -f "$PULSAR_ROOT/PKG/pulsaros-gnome/prepare-assets.sh" ]; then
            $SUDO PKG_ROOT_OVERRIDE="$PULSAR_ROOT/PKG" bash "$PULSAR_ROOT/PKG/pulsaros-gnome/prepare-assets.sh" "$ROOTFS_TARGET" 2>/dev/null || true
        fi
        $SUDO cp -rf "$PULSAR_ROOT/PKG/pulsaros-gnome/usr/share/glib-2.0/schemas/." "$ROOTFS_TARGET/usr/share/glib-2.0/schemas/" 2>/dev/null || true
        $SUDO mkdir -p "$ROOTFS_TARGET/etc/dconf/db/local.d" "$ROOTFS_TARGET/etc/dconf/profile"
        $SUDO cp -rf "$PULSAR_ROOT/PKG/pulsaros-gnome/etc/dconf/db/local.d/." "$ROOTFS_TARGET/etc/dconf/db/local.d/" 2>/dev/null || true
        $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-gnome/etc/dconf/profile/user" "$ROOTFS_TARGET/etc/dconf/profile/user" 2>/dev/null || true
        if [ -d "$PULSAR_ROOT/PKG/pulsaros-gnome/etc/skel" ]; then
            $SUDO cp -rf "$PULSAR_ROOT/PKG/pulsaros-gnome/etc/skel/." "$ROOTFS_TARGET/etc/skel/" 2>/dev/null || true
        fi
        if [ -d "$PULSAR_ROOT/PKG/pulsaros-gnome/etc/xdg" ]; then
            $SUDO cp -rf "$PULSAR_ROOT/PKG/pulsaros-gnome/etc/xdg/." "$ROOTFS_TARGET/etc/xdg/" 2>/dev/null || true
        fi
        if [ -d "$PULSAR_ROOT/PKG/pulsaros-gnome/usr/bin" ]; then
            $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-gnome/usr/bin/"* "$ROOTFS_TARGET/usr/bin/" 2>/dev/null || true
            $SUDO chmod 755 "$ROOTFS_TARGET/usr/bin/pulsaros-"* "$ROOTFS_TARGET/usr/bin/pulsar-"* 2>/dev/null || true
        fi
        if [ -d "$PULSAR_ROOT/PKG/pulsaros-gnome/etc/systemd" ]; then
            $SUDO cp -rf "$PULSAR_ROOT/PKG/pulsaros-gnome/etc/systemd/." "$ROOTFS_TARGET/etc/systemd/" 2>/dev/null || true
        fi
        # En la sesión live, habilitar chequeo de aceleración GPU antes de iniciar entorno gráfico
        if [ -f "$ROOTFS_TARGET/etc/systemd/system/pulsaros-live-check-gpu.service" ]; then
            $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "systemctl enable pulsaros-live-check-gpu.service 2>/dev/null || true" 2>/dev/null || true
        fi
        # VM Guest services (GNOME Boxes / QEMU / KVM)
        $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "systemctl enable spice-vdagentd.service qemu-guest-agent.service 2>/dev/null || true" 2>/dev/null || true
        # Ensure skeleton files are also synced to live user home directory
        if [ -d "$ROOTFS_TARGET/home/live" ]; then
            $SUDO cp -rf "$ROOTFS_TARGET/etc/skel/." "$ROOTFS_TARGET/home/live/" 2>/dev/null || true
            $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "chown -R live:live /home/live 2>/dev/null || true" 2>/dev/null || true
        fi
    fi

    # 6. pulsaros-essential (icons, wallpapers & gnome-background-properties)
    if [ -d "$PULSAR_ROOT/PKG/pulsaros-notices" ]; then
        $SUDO install -Dm755 "$PULSAR_ROOT/PKG/pulsaros-notices/usr/bin/pulsaros-notices-popup" "$ROOTFS_TARGET/usr/bin/pulsaros-notices-popup"
        $SUDO install -Dm755 "$PULSAR_ROOT/PKG/pulsaros-notices/usr/bin/pulsaros-notices-check" "$ROOTFS_TARGET/usr/bin/pulsaros-notices-check"
        $SUDO install -Dm644 "$PULSAR_ROOT/PKG/pulsaros-notices/usr/lib/systemd/user/pulsaros-notices.service" "$ROOTFS_TARGET/usr/lib/systemd/user/pulsaros-notices.service"
        $SUDO install -Dm644 "$PULSAR_ROOT/PKG/pulsaros-notices/usr/lib/systemd/user/pulsaros-notices.timer" "$ROOTFS_TARGET/usr/lib/systemd/user/pulsaros-notices.timer"
        $SUDO mkdir -p "$ROOTFS_TARGET/etc/systemd/user/timers.target.wants"
        $SUDO ln -sf /usr/lib/systemd/user/pulsaros-notices.timer "$ROOTFS_TARGET/etc/systemd/user/timers.target.wants/pulsaros-notices.timer"
    fi
    if [ -d "$PULSAR_ROOT/PKG/pulsaros-essential" ]; then
        $SUDO cp -rf "$PULSAR_ROOT/PKG/pulsaros-essential/usr/share/icons/." "$ROOTFS_TARGET/usr/share/icons/" 2>/dev/null || true
        $SUDO cp -rf "$PULSAR_ROOT/PKG/pulsaros-essential/usr/share/pixmaps/." "$ROOTFS_TARGET/usr/share/pixmaps/" 2>/dev/null || true

        # Wallpapers: solo fondos propios de Pulsar OS. Los fondos de macOS se descargan bajo demanda.
        $SUDO mkdir -p "$ROOTFS_TARGET/usr/share/gnome-background-properties" "$ROOTFS_TARGET/usr/share/backgrounds" "$ROOTFS_TARGET/usr/share/backgrounds/macos"
        # Copiar SOLO xml de fondos Pulsar
        $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-essential/usr/share/gnome-background-properties/pulsar-backgrounds.xml" "$ROOTFS_TARGET/usr/share/gnome-background-properties/" 2>/dev/null || true
        # Copiar SOLO fondos propios
        for bg in pulsar-os-default.jpeg pulsar-os-default-blurred.jpeg; do
            $SUDO cp -f "$PULSAR_ROOT/PKG/pulsaros-essential/usr/share/backgrounds/$bg" "$ROOTFS_TARGET/usr/share/backgrounds/" 2>/dev/null || true
        done
        # Asegurar que NO quede el XML de macOS
        $SUDO rm -f "$ROOTFS_TARGET/usr/share/gnome-background-properties/pulsar-macos-wallpapers.xml"
        # Asegurar que el directorio macos esté vacío (descarga on-demand)
        $SUDO find "$ROOTFS_TARGET/usr/share/backgrounds/macos" -type f -delete 2>/dev/null || true

        $SUDO rm -f "$ROOTFS_TARGET/usr/bin/install-macos" 2>/dev/null || true
    fi

    # 6b. pulsaros-symbols (Ionicons symbolic icon theme)
    if [ -d "$PULSAR_ROOT/PKG/pulsaros-symbols" ]; then
        if [ ! -d "$PULSAR_ROOT/PKG/pulsaros-symbols/usr/share/icons/PulsarSymbols" ]; then
            bash "$PULSAR_ROOT/PKG/pulsaros-symbols/prepare-assets.sh" "$PULSAR_ROOT/PKG/pulsaros-symbols" 2>/dev/null || true
        fi
        if [ -d "$PULSAR_ROOT/PKG/pulsaros-symbols/usr/share/icons" ]; then
            $SUDO cp -rf "$PULSAR_ROOT/PKG/pulsaros-symbols/usr/share/icons/." "$ROOTFS_TARGET/usr/share/icons/" 2>/dev/null || true
            $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "gtk-update-icon-cache -f -t /usr/share/icons/PulsarSymbols 2>/dev/null || true" 2>/dev/null || true
        fi
    fi

    # Remove unwanted / deprecated GNOME extensions and desktop launchers from rootfs
    echo "🧹 Removing unwanted/deprecated GNOME extensions and unwanted apps..."
    $SUDO rm -f "$ROOTFS_TARGET/usr/share/applications/qv4l2.desktop" \
                 "$ROOTFS_TARGET/usr/share/applications/qvidcap.desktop" \
                 "$ROOTFS_TARGET/usr/share/applications/install-macos.desktop" \
                 "$ROOTFS_TARGET/usr/share/applications/pulsaros-biometrics.desktop" \
                 "$ROOTFS_TARGET/usr/share/applications/pulsaros-presence-debug.desktop" \
                 "$ROOTFS_TARGET/usr/share/applications/pulsaros-vpn.desktop" \
                 "$ROOTFS_TARGET/usr/share/applications/pulsaros-firewall.desktop" \
                 "$ROOTFS_TARGET/usr/share/applications/gaze.desktop" 2>/dev/null || true
    $SUDO rm -rf "$ROOTFS_TARGET/usr/share/gnome-shell/extensions/ding@rastersoft.com" \
                 "$ROOTFS_TARGET/usr/share/gnome-shell/extensions/gsconnect@andyholmes.github.io" \
                 "$ROOTFS_TARGET/usr/share/gnome-shell/extensions/macos-control-centre@pulsar.local" \
                 "$ROOTFS_TARGET/usr/share/gnome-shell/extensions/just-perfection-desktop@just-perfection" \
                 "$ROOTFS_TARGET/usr/share/gnome-shell/extensions/notification-position@drugo.dev" \
                 "$ROOTFS_TARGET/usr/share/gnome-shell/extensions/gnome-ui-tune@itstime.tech" \
                 "$ROOTFS_TARGET/usr/share/gnome-shell/extensions/pulsar-island@inled.es" \
                 "$ROOTFS_TARGET/usr/share/gnome-shell/extensions/pulsaros-control-center-button@inled.es" \
                 "$ROOTFS_TARGET/usr/share/gnome-shell/extensions/gaze@gundulabs.com" \
                 "$ROOTFS_TARGET/usr/share/gnome-shell/extensions/places-menu@gnome-shell-extensions.gcampax.github.com" \
                 "$ROOTFS_TARGET/usr/share/gnome-shell/extensions/window-list@gnome-shell-extensions.gcampax.github.com" \
                 "$ROOTFS_TARGET/usr/share/gnome-shell/extensions/apps-menu@gnome-shell-extensions.gcampax.github.com" \
                 "$ROOTFS_TARGET/usr/share/gnome-shell/extensions/auto-move-windows@gnome-shell-extensions.gcampax.github.com" \
                 "$ROOTFS_TARGET/usr/share/gnome-shell/extensions/search-light@icedman.github.com" 2>/dev/null || true

    # Recompile glib schemas, update desktop database and dconf database
    echo "⚙️ Recompiling GLib schemas and updating desktop/dconf database..."
    $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "
        for ctheme in MacTahoe-dark MacTahoe-light MacTahoe; do
            if [ -d \"/usr/share/icons/\$ctheme\" ]; then
                cat << 'IDXT' > \"/usr/share/icons/\$ctheme/index.theme\"
[Icon Theme]
Name=\$ctheme
Comment=\$ctheme Theme
Inherits=Adwaita
IDXT
                cat << 'CURT' > \"/usr/share/icons/\$ctheme/cursor.theme\"
[Icon Theme]
Name=\$ctheme
Inherits=Adwaita
CURT
            fi
        done

        if [ -d \"/usr/share/icons/Adwaita\" ]; then
            cat << 'ADWCUR' > /usr/share/icons/Adwaita/cursor.theme
[Icon Theme]
Inherits=Adwaita
ADWCUR
        fi

        mkdir -p /usr/share/icons/default
        cat << 'DEFCUR' > /usr/share/icons/default/index.theme
[Icon Theme]
Name=Default
Comment=Default Cursor Theme
Inherits=MacTahoe-dark,Adwaita
DEFCUR
        cat << 'DEFCURT' > /usr/share/icons/default/cursor.theme
[Icon Theme]
Inherits=MacTahoe-dark,Adwaita
DEFCURT

        dark_cursors=/usr/share/icons/MacTahoe-dark/cursors
        if [ -d \"\$dark_cursors\" ]; then
            for alias_src in default pointer; do
                if [ -e \"\$dark_cursors/\$alias_src\" ]; then
                    [ ! -e \"\$dark_cursors/left_ptr\" ] && ln -sf \"\$alias_src\" \"\$dark_cursors/left_ptr\" 2>/dev/null || true
                    [ ! -e \"\$dark_cursors/arrow\" ] && ln -sf \"\$alias_src\" \"\$dark_cursors/arrow\" 2>/dev/null || true
                    [ ! -e \"\$dark_cursors/hand2\" ] && ln -sf \"\$alias_src\" \"\$dark_cursors/hand2\" 2>/dev/null || true
                fi
            done
        fi

        for icondir in /usr/share/icons/MacTahoe-*; do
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
                if [ ! -e \"\$icondir/cursors\" ] && [ -d /usr/share/icons/MacTahoe-dark/cursors ]; then
                    ln -sfn ../MacTahoe-dark/cursors \"\$icondir/cursors\" 2>/dev/null || true
                fi
            fi
        done
        glib-compile-schemas /usr/share/glib-2.0/schemas/ 2>/dev/null || true
        find /usr/share/gnome-shell/extensions -name schemas -type d -exec glib-compile-schemas {} \; 2>/dev/null || true
        if command -v update-desktop-database >/dev/null 2>&1; then
            update-desktop-database -q /usr/share/applications 2>/dev/null || true
        fi
        if command -v gtk-update-icon-cache >/dev/null 2>&1; then
            gtk-update-icon-cache -f -q /usr/share/icons/hicolor 2>/dev/null || true
        fi

        # Ensure pulsar-files.desktop and system-settings.desktop are in favorite-apps for the dock (not org.gnome.Settings.desktop)
        if [ -f /etc/dconf/db/local.d/00-pulsaros-theme ]; then
            sed -i \"s/org.gnome.Nautilus.desktop/pulsar-files.desktop/g\" /etc/dconf/db/local.d/00-pulsaros-theme
            sed -i \"s/org.gnome.Calculator.desktop/calculator.desktop/g\" /etc/dconf/db/local.d/00-pulsaros-theme
            sed -i \"s/org.gnome.Settings.desktop/system-settings.desktop/g\" /etc/dconf/db/local.d/00-pulsaros-theme
            if ! grep -q \"system-settings.desktop\" /etc/dconf/db/local.d/00-pulsaros-theme; then
                sed -i \"s/'es.inled.AppInstall.desktop']/'es.inled.AppInstall.desktop', 'system-settings.desktop']/g\" /etc/dconf/db/local.d/00-pulsaros-theme
            fi
            if ! grep -q \"pulsar-files.desktop\" /etc/dconf/db/local.d/00-pulsaros-theme; then
                sed -i \"s/favorite-apps=\[/favorite-apps=\['pulsar-files.desktop', /g\" /etc/dconf/db/local.d/00-pulsaros-theme
            fi
        fi
        if [ -f /usr/share/glib-2.0/schemas/90_pulsaros.gschema.override ]; then
            sed -i \"s/org.gnome.Nautilus.desktop/pulsar-files.desktop/g\" /usr/share/glib-2.0/schemas/90_pulsaros.gschema.override
            sed -i \"s/org.gnome.Calculator.desktop/calculator.desktop/g\" /usr/share/glib-2.0/schemas/90_pulsaros.gschema.override
            sed -i \"s/org.gnome.Settings.desktop/system-settings.desktop/g\" /usr/share/glib-2.0/schemas/90_pulsaros.gschema.override
            if ! grep -q \"system-settings.desktop\" /usr/share/glib-2.0/schemas/90_pulsaros.gschema.override; then
                sed -i \"s/'es.inled.AppInstall.desktop']/'es.inled.AppInstall.desktop', 'system-settings.desktop']/g\" /usr/share/glib-2.0/schemas/90_pulsaros.gschema.override
            fi
            glib-compile-schemas /usr/share/glib-2.0/schemas/ 2>/dev/null || true
        fi

        if command -v dconf >/dev/null 2>&1; then
            dconf update 2>/dev/null || true
        fi
    " 2>/dev/null || true

    # Mask heavy background indexing daemons (localsearch / tracker), evolution, ibus, smartcard, wwan
    echo "🛑 Masking localsearch, tracker, evolution, ibus and unused daemons in rootfs..."
    $SUDO mkdir -p "$ROOTFS_TARGET/etc/systemd/user"
    for srv in localsearch-3.service localsearch-control-3.service localsearch-extractor-3.service \
               tracker-miner-fs-3.service tracker-extract-3.service \
               evolution-calendar-factory.service evolution-addressbook-factory.service \
               evolution-source-registry.service evolution-alarm-notify.service evolution-user-prompter.service \
               org.freedesktop.IBus.session.GNOME.service \
               org.gnome.SettingsDaemon.Smartcard.service org.gnome.SettingsDaemon.Wwan.service \
               org.gnome.SettingsDaemon.PrintNotifications.service \
               org.gnome.SettingsDaemon.Sharing.service org.gnome.SettingsDaemon.Sound.service \
               org.gnome.SettingsDaemon.UsbProtection.service at-spi-dbus-bus.service; do
        $SUDO ln -sf /dev/null "$ROOTFS_TARGET/etc/systemd/user/$srv" 2>/dev/null || true
    done
    $SUDO "$CHROOT_BIN" "$ROOTFS_TARGET" /bin/bash -c "
        if command -v systemctl >/dev/null 2>&1; then
            systemctl --global mask localsearch-3.service localsearch-control-3.service localsearch-extractor-3.service \
                                   tracker-miner-fs-3.service tracker-extract-3.service \
                                   evolution-calendar-factory.service evolution-addressbook-factory.service \
                                   evolution-source-registry.service evolution-alarm-notify.service evolution-user-prompter.service \
                                   org.freedesktop.IBus.session.GNOME.service \
                                   org.gnome.SettingsDaemon.Smartcard.service org.gnome.SettingsDaemon.Wwan.service \
                                   org.gnome.SettingsDaemon.PrintNotifications.service \
                                   org.gnome.SettingsDaemon.Sharing.service org.gnome.SettingsDaemon.Sound.service \
                                   org.gnome.SettingsDaemon.UsbProtection.service at-spi-dbus-bus.service 2>/dev/null || true
            systemctl mask iio-sensor-proxy.service bolt.service gazed.service colord.service 2>/dev/null || true
            systemctl disable cups.service docker.service containerd.service tailscaled.service 2>/dev/null || true
            systemctl enable cups.socket docker.socket 2>/dev/null || true
        fi
    " 2>/dev/null || true

    # Disable autostart entries for tracker/localsearch, autokey, appinstall-daemon and pulsar-windows
    if [ -f "$ROOTFS_TARGET/etc/xdg/autostart/localsearch-3.desktop" ]; then
        echo "Hidden=true" | $SUDO tee -a "$ROOTFS_TARGET/etc/xdg/autostart/localsearch-3.desktop" >/dev/null || true
    fi
    $SUDO rm -f "$ROOTFS_TARGET/etc/xdg/autostart/pulsar-windows.desktop" \
                "$ROOTFS_TARGET/etc/xdg/autostart/autokey.desktop" \
                "$ROOTFS_TARGET/etc/xdg/autostart/appinstall-daemon.desktop" 2>/dev/null || true

# ── Deep clean rootfs before compression ──────────────────────────────────
echo "🧹 Deep-cleaning rootfs before SquashFS compression..."
# Remove documentation and locale data to save space
$SUDO find "$ROOTFS_TARGET/usr/share/doc" -type f -delete 2>/dev/null || true
$SUDO find "$ROOTFS_TARGET/usr/share/man" -type f -delete 2>/dev/null || true
$SUDO find "$ROOTFS_TARGET/usr/share/gtk-doc" -type d -exec rm -rf {} + 2>/dev/null || true
$SUDO find "$ROOTFS_TARGET/usr/share/info" -type f -delete 2>/dev/null || true
# Keep only essential locales (es, en, C)
$SUDO find "$ROOTFS_TARGET/usr/share/locale" -mindepth 1 -maxdepth 1 \
    ! -name 'es' ! -name 'es_*' ! -name 'en' ! -name 'en_*' ! -name 'C' \
    -exec rm -rf {} + 2>/dev/null || true
# Remove Python cache files
$SUDO find "$ROOTFS_TARGET" -name "__pycache__" -type d -exec rm -rf {} + 2>/dev/null || true
$SUDO find "$ROOTFS_TARGET" -name "*.pyc" -delete 2>/dev/null || true
# Remove debug symbols
$SUDO find "$ROOTFS_TARGET" -name "*.debug" -delete 2>/dev/null || true
# Kickstart icon cache rebuild (do NOT delete icon themes — it breaks cursors
# and app icons, e.g. breeze for SDDM).
# Actualiza la caché de iconos (NO borrar temas — rompe cursores e iconos).
$SUDO find "$ROOTFS_TARGET/usr/share/icons" -type f -name 'icon-theme.cache' -delete 2>/dev/null || true
# Remove pacman package cache inside rootfs
$SUDO rm -rf "$ROOTFS_TARGET/var/cache/pacman/pkg"/* 2>/dev/null || true
# Remove any remaining build artifacts
$SUDO rm -rf "$ROOTFS_TARGET/var/cache/pacman/sync"/* 2>/dev/null || true
# Remove unused systemd generators and tmpfiles
$SUDO rm -rf "$ROOTFS_TARGET/usr/lib/systemd/system-generators"/*.py 2>/dev/null || true
# Remove more redundant files
$SUDO find "$ROOTFS_TARGET/usr/share/X11/locale" -mindepth 1 -maxdepth 1 \
    ! -name 'en_US.UTF-8' ! -name 'es_ES.UTF-8' -exec rm -rf {} + 2>/dev/null || true
echo "✅ Rootfs cleaned."

# ── Ensure correct system ownership and setuid permissions ─────────────────
echo "🔒 Restoring system ownership (root:root) and setuid bits in rootfs..."
$SUDO chown -R root:root "$ROOTFS_TARGET"
if [ -d "$ROOTFS_TARGET/home/live" ]; then
    $SUDO chown -R 1000:1000 "$ROOTFS_TARGET/home/live" 2>/dev/null || true
fi

SETUID_BINARIES=(
    "/usr/bin/pkexec"
    "/usr/bin/sudo"
    "/usr/bin/su"
    "/usr/bin/passwd"
    "/usr/bin/gpasswd"
    "/usr/bin/chfn"
    "/usr/bin/chsh"
    "/usr/bin/newgrp"
    "/usr/bin/mount"
    "/usr/bin/umount"
    "/usr/bin/fusermount3"
    "/usr/bin/fusermount"
    "/usr/bin/chage"
    "/usr/bin/expiry"
    "/usr/lib/polkit-1/polkit-agent-helper-1"
)

for bin_path in "${SETUID_BINARIES[@]}"; do
    if [ -f "$ROOTFS_TARGET$bin_path" ]; then
        $SUDO chown root:root "$ROOTFS_TARGET$bin_path"
        $SUDO chmod 4755 "$ROOTFS_TARGET$bin_path"
    fi
done

if [ -f "$ROOTFS_TARGET/usr/lib/dbus-1.0/dbus-daemon-launch-helper" ]; then
    $SUDO chmod 4750 "$ROOTFS_TARGET/usr/lib/dbus-1.0/dbus-daemon-launch-helper" 2>/dev/null || true
fi

# 1. Compress rootfs into SquashFS / Comprimir el rootfs en SquashFS
echo "📦 Compressing rootfs into SquashFS (zstd level 19)..."
# Exclude dynamic/temp directories and virtual filesystems to save space and prevent errors
# Excluimos directorios dinámicos, temporales y sistemas de archivos virtuales para ahorrar espacio y evitar errores
if [ "$DISTRO" = "arch" ]; then
        SQUASHFS_OUT="$ISO_STAGING/live/x86_64/airootfs.sfs"
        $SUDO mkdir -p "$ISO_STAGING/live/x86_64"
    else
        SQUASHFS_OUT="$ISO_STAGING/live/filesystem.squashfs"
    fi
    SQUASHFS_QUIET_FLAG=""
    if [ "$BUILD_VERBOSE" != "1" ] && [ "$VERBOSE" != "1" ]; then
        SQUASHFS_QUIET_FLAG="-no-progress"
    fi

    # Hide VLC launcher (libvlc is kept for Hidamari live wallpaper)
    if [ -f "$ROOTFS_TARGET/usr/share/applications/vlc.desktop" ]; then
        $SUDO sed -i '/^NoDisplay=/d' "$ROOTFS_TARGET/usr/share/applications/vlc.desktop" 2>/dev/null || true
        echo "NoDisplay=true" | $SUDO tee -a "$ROOTFS_TARGET/usr/share/applications/vlc.desktop" >/dev/null
    fi

    # Extreme Pruning (Omarchy-style): purge unneeded enterprise/ARM firmware, gcc, caches, docs, headers, unused locales/icons
    echo "✂️ Running extreme Omarchy-style rootfs pruning before compression..."
    $SUDO rm -rf "$ROOTFS_TARGET"/usr/lib/firmware/{qcom,dpaa2,mellanox,liquidio,netronome,cavium,qed,cxgb4,qlogic,bnx2,bnx2x,dvb,isdbt,v4l,s5p-mfc,mrvl,libertas,ueagle-atm,vxge,tehuti,slicoss,myricom,ene-ub6250,ess,korg,yamaha,sb16,dsp56k,keyspan,keyspan_pda,emi26,emi62,ti_3410.fw*,ti_5052.fw*,whiteheat*,cpia2,av7110,ttusb-budget} 2>/dev/null || true
    $SUDO rm -rf "$ROOTFS_TARGET"/usr/share/{doc,man,gtk-doc,info,groff,help,gir-1.0,ibus}/* 2>/dev/null || true
    $SUDO rm -rf "$ROOTFS_TARGET"/usr/include/* "$ROOTFS_TARGET"/usr/lib/modules/*/build "$ROOTFS_TARGET"/usr/lib/gcc* "$ROOTFS_TARGET"/usr/lib/guile* 2>/dev/null || true
    # Keep DKMS sources (pulsaros-facetimehd-dkms): the installed system builds them on Macs.
    $SUDO find "$ROOTFS_TARGET"/usr/src -mindepth 1 -maxdepth 1 ! -name "facetimehd*" -exec rm -rf {} + 2>/dev/null || true
    $SUDO rm -rf "$ROOTFS_TARGET"/usr/share/icons/{breeze,breeze-dark,Breeze_Light,breeze_cursors,HighContrast} 2>/dev/null || true
    $SUDO find "$ROOTFS_TARGET/usr/share/locale" -mindepth 1 -maxdepth 1 \
        ! -name 'en*' ! -name 'es*' ! -name 'fr*' ! -name 'de*' ! -name 'it*' ! -name 'pt*' \
        ! -name 'ca*' ! -name 'gl*' ! -name 'eu*' ! -name 'locale.alias' \
        -exec rm -rf {} + 2>/dev/null || true
    $SUDO find "$ROOTFS_TARGET/usr/share/i18n/charmaps" -mindepth 1 ! -name 'UTF-8.gz' -delete 2>/dev/null || true
    $SUDO find "$ROOTFS_TARGET/usr/lib" -maxdepth 2 -name '*.a' -delete 2>/dev/null || true
    $SUDO rm -rf "$ROOTFS_TARGET"/var/cache/pacman/pkg/* "$ROOTFS_TARGET"/var/lib/pacman/sync/* 2>/dev/null || true
    $SUDO rm -rf "$ROOTFS_TARGET"/var/cache/apt/archives/* "$ROOTFS_TARGET"/var/lib/apt/lists/* 2>/dev/null || true
    $SUDO rm -rf "$ROOTFS_TARGET"/opt/pulsar-pkgs "$ROOTFS_TARGET"/tmp/* "$ROOTFS_TARGET"/var/tmp/* 2>/dev/null || true

    # Clean any temporary or bulky recovery/flatpak assets from target rootfs before squashing
    $SUDO rm -rf "$ROOTFS_TARGET/recovery" "$ROOTFS_TARGET/live/filesystem.squashfs" \
                 "$ROOTFS_TARGET/var/lib/flatpak" "$ROOTFS_TARGET/opt/.ultimate-macOS-KVM"

    # Lightweight Live Mode: use recovery's minimal squashfs as the Live installer
    # environment (no GNOME in Live) + rootfs.btrfs.zst as the single OS image!
    LIGHTWEIGHT_LIVE=false
    if [ -f "$ISO_STAGING/recovery/filesystem.squashfs" ] && [ -f "$ISO_STAGING/recovery/vmlinuz-recovery" ] && [ -f "$ISO_STAGING/recovery/initramfs-recovery.img" ]; then
        LIGHTWEIGHT_LIVE=true
        echo "⚡ Lightweight Live Mode: skipping redundant 2.5GB desktop squashfs (using recovery Live + rootfs.btrfs.zst)..."
        $SUDO rm -rf "$ISO_STAGING/live" "$ISO_STAGING/arch" "$ISO_STAGING/images/pulsaros-base.squashfs"
        $SUDO mkdir -p "$ISO_STAGING/images"
        echo "$DISTRO" | $SUDO tee "$ISO_STAGING/images/distro" >/dev/null
    else
        $SUDO env "PATH=/usr/bin:/usr/sbin:/sbin:/bin:$PATH" mksquashfs "$ROOTFS_TARGET" "$SQUASHFS_OUT" \
            -noappend \
            $SQUASHFS_QUIET_FLAG \
            -comp zstd -Xcompression-level "$SQUASHFS_LEVEL" \
            -b 1048576 \
            -processors "$BUILD_PROCESSORS" \
            -e proc/* \
            -e sys/* \
            -e dev/* \
            -e run/* \
            -e tmp/* \
            -e var/tmp/* \
            -e var/log/* \
            -e recovery/* \
            -e live/* \
            -e var/lib/flatpak/* \
            -e opt/.ultimate-macOS-KVM/* \
            -e root/.bash_history

        VER_SUFFIX=""
        if [ -n "$PULSAR_VERSION" ]; then
            VER_SUFFIX="-${PULSAR_VERSION}"
        fi
        RECOVERY_SQUASHFS="$BUILD_DIR/pulsaros-${BRANCH}-${DISTRO}-${BOOTLOADER}${VER_SUFFIX}.squashfs"
        echo "📦 Exporting standalone recovery SquashFS to $RECOVERY_SQUASHFS..."
        $SUDO cp -f "$SQUASHFS_OUT" "$RECOVERY_SQUASHFS"

        $SUDO mkdir -p "$ISO_STAGING/images" "$ISO_STAGING/arch/x86_64"
        $SUDO ln -f "$SQUASHFS_OUT" "$ISO_STAGING/images/pulsaros-base.squashfs"
        $SUDO ln -f "$SQUASHFS_OUT" "$ISO_STAGING/arch/x86_64/airootfs.sfs"
    fi

    # ── Omarchy-style Pre-baked Btrfs Subvolume Stream (btrfs send | zstd) ────
    # Enables 3-5 second sequential block-level installation via `zstd -dc | btrfs receive`
    # instead of slow file-by-file extraction, while remaining compatible with LUKS & Dual Boot.
    BTRFS_STREAM_OUT="$ISO_STAGING/images/rootfs.btrfs.zst"
    if command -v btrfs >/dev/null 2>&1 && command -v mkfs.btrfs >/dev/null 2>&1 && command -v zstd >/dev/null 2>&1; then
        echo "⚡ Building Omarchy-style Btrfs block stream ($BTRFS_STREAM_OUT)..."
        BTRFS_STAGE_IMG="$BUILD_DIR/btrfs-stage-${BRANCH}-${DISTRO}-${BOOTLOADER}.img"
        BTRFS_STAGE_MNT="$BUILD_DIR/btrfs-stage-mnt-${BRANCH}-${DISTRO}-${BOOTLOADER}"
        $SUDO umount -l "$BTRFS_STAGE_MNT" 2>/dev/null || true
        $SUDO rm -rf "$BTRFS_STAGE_IMG" "$BTRFS_STAGE_MNT"
        $SUDO mkdir -p "$BTRFS_STAGE_MNT"
        ROOTFS_MB=$($SUDO du -sm "$ROOTFS_TARGET" | awk '{print $1}')
        IMG_MB=$((ROOTFS_MB + 2048))
        $SUDO truncate -s "${IMG_MB}M" "$BTRFS_STAGE_IMG"
        if $SUDO mkfs.btrfs -f -L PULSAR_OS "$BTRFS_STAGE_IMG" >/dev/null 2>&1 && \
           $SUDO mount -o loop,compress=zstd:1 "$BTRFS_STAGE_IMG" "$BTRFS_STAGE_MNT"; then
            $SUDO btrfs subvolume create "$BTRFS_STAGE_MNT/@" >/dev/null
            $SUDO rsync -aAX \
                --exclude='proc/*' \
                --exclude='sys/*' \
                --exclude='dev/*' \
                --exclude='run/*' \
                --exclude='tmp/*' \
                --exclude='var/tmp/*' \
                --exclude='var/log/*' \
                --exclude='recovery/*' \
                --exclude='live/*' \
                --exclude='var/lib/flatpak/*' \
                --exclude='opt/.ultimate-macOS-KVM/*' \
                --exclude='root/.bash_history' \
                "$ROOTFS_TARGET/" "$BTRFS_STAGE_MNT/@/"
            $SUDO btrfs subvolume snapshot -r "$BTRFS_STAGE_MNT/@" "$BTRFS_STAGE_MNT/@_ro" >/dev/null
            $SUDO btrfs send "$BTRFS_STAGE_MNT/@_ro" | zstd -T4 -19 -q -o "$BTRFS_STREAM_OUT"
            $SUDO umount "$BTRFS_STAGE_MNT"
            $SUDO rm -rf "$BTRFS_STAGE_IMG" "$BTRFS_STAGE_MNT"
            echo "✅ Btrfs block stream created: $($SUDO du -h "$BTRFS_STREAM_OUT" | cut -f1)"
        else
            echo "⚠️ Warning: Could not mount Btrfs loopback image; skipping btrfs stream (unsquashfs fallback remains)."
            $SUDO umount -l "$BTRFS_STAGE_MNT" 2>/dev/null || true
            $SUDO rm -rf "$BTRFS_STAGE_IMG" "$BTRFS_STAGE_MNT" "$BTRFS_STREAM_OUT"
            if [ "${LIGHTWEIGHT_LIVE:-false}" = "true" ]; then
                echo "❌ Error: LIGHTWEIGHT_LIVE=true requires rootfs.btrfs.zst, but Btrfs loopback failed!"
                exit 1
            fi
        fi
    elif [ "${LIGHTWEIGHT_LIVE:-false}" = "true" ]; then
        echo "❌ Error: LIGHTWEIGHT_LIVE=true requires btrfs-progs (btrfs, mkfs.btrfs) and zstd on the build host!"
        exit 1
    fi

# 2. Copy Kernel and Initrd to ISO staging / Copiar Kernel e Initrd al directorio de la ISO
if [ "${LIGHTWEIGHT_LIVE:-false}" = "true" ]; then
    KERNEL_FILE="$ISO_STAGING/recovery/vmlinuz-recovery"
    INITRD_FILE="$ISO_STAGING/recovery/initramfs-recovery.img"
elif [ "$DISTRO" = "arch" ]; then
    # Already copied and configured above, just define the variables for subsequent steps
    KERNEL_FILE="$ISO_STAGING/live/vmlinuz"
    INITRD_FILE="$ISO_STAGING/live/initrd"
else
    echo "🐧 Copiando Kernel e Initrd... / Copying Kernel and Initrd..."
    KERNEL_FILE=$(ls "$ROOTFS_TARGET"/boot/vmlinuz-* 2>/dev/null | head -n 1)
    INITRD_FILE=$(ls "$ROOTFS_TARGET"/boot/initrd.img-* 2>/dev/null | head -n 1)

    if [ -z "$KERNEL_FILE" ] || [ -z "$INITRD_FILE" ]; then
        echo "❌ Error: No se encontró kernel o initrd en el chroot target. / Error: Kernel or initrd not found in target chroot."
        exit 1
    fi

    $SUDO cp "$KERNEL_FILE" "$ISO_STAGING/live/vmlinuz"
    $SUDO cp "$INITRD_FILE" "$ISO_STAGING/live/initrd"
fi

if [ "$DISTRO" = "arch" ]; then
    KERNEL_PARAMS="archisobasedir=live archisolabel=PULSAR_ISO cow_spacesize=4G module_blacklist=pcspkr i915.modeset=1 amdgpu.modeset=1 amdgpu.dcdebugmask=0x10 radeon.modeset=1 nvme_load=yes plymouth.use-simpledrm=0 quiet splash loglevel=3"
    RAM_PARAMS="archisobasedir=live archisolabel=PULSAR_ISO cow_spacesize=4G module_blacklist=pcspkr i915.modeset=1 amdgpu.modeset=1 amdgpu.dcdebugmask=0x10 radeon.modeset=1 nvme_load=yes copytoram=y plymouth.use-simpledrm=0 quiet splash loglevel=3"
    DEBUG_PARAMS="archisobasedir=live archisolabel=PULSAR_ISO cow_spacesize=4G module_blacklist=pcspkr i915.modeset=1 amdgpu.modeset=1 amdgpu.dcdebugmask=0x10 radeon.modeset=1 nvme_load=yes copytoram=y plymouth.ignore-serial-consoles loglevel=7 rd.debug"
    LEGACY_PARAMS="archisobasedir=live archisolabel=PULSAR_ISO cow_spacesize=4G module_blacklist=nvidia,nvidia_modeset,nvidia_uvm,nvidia_drm nomodeset nvme_load=yes loglevel=3"
else
    KERNEL_PARAMS="boot=live components locales=en_US.UTF-8 username=live autologin cow_spacesize=4G module_blacklist=pcspkr i915.modeset=1 amdgpu.modeset=1 amdgpu.dcdebugmask=0x10 radeon.modeset=1 nvme_load=yes plymouth.use-simpledrm=0 quiet splash loglevel=3 noprompt"
    RAM_PARAMS="boot=live components locales=en_US.UTF-8 username=live autologin cow_spacesize=4G module_blacklist=pcspkr i915.modeset=1 amdgpu.modeset=1 amdgpu.dcdebugmask=0x10 radeon.modeset=1 nvme_load=yes toram plymouth.use-simpledrm=0 quiet splash loglevel=3 noprompt"
    DEBUG_PARAMS="boot=live components locales=en_US.UTF-8 username=live autologin cow_spacesize=4G module_blacklist=pcspkr i915.modeset=1 amdgpu.modeset=1 amdgpu.dcdebugmask=0x10 radeon.modeset=1 nvme_load=yes toram plymouth.ignore-serial-consoles loglevel=7 rd.debug noprompt"
    LEGACY_PARAMS="boot=live components locales=en_US.UTF-8 username=live autologin cow_spacesize=4G module_blacklist=nvidia,nvidia_modeset,nvidia_uvm,nvidia_drm nomodeset nvme_load=yes loglevel=3 noprompt"
fi

# ==============================================================================
# Recovery kernel (Debian live-boot) boot parameters.
#
# fsck.mode=skip evita que fsck bloquee/cielgue el arranque sobre discos
# virtio (QEMU/GNOME Boxes).
# ==============================================================================
RECOVERY_PARAMS="boot=live live-media-path=/recovery components locales=en_US.UTF-8 username=live autologin cow_spacesize=4G module_blacklist=pcspkr i915.modeset=1 amdgpu.modeset=1 amdgpu.dcdebugmask=0x10 radeon.modeset=1 nvme_load=yes fsck.mode=skip quiet splash loglevel=0 systemd.show_status=false rd.systemd.show_status=false rd.udev.log_level=0 noprompt"

resolve_boot_icons() {
    if [ -d "$ROOTFS_TARGET/usr/share/pulsar-boot-icons" ]; then
        echo "$ROOTFS_TARGET/usr/share/pulsar-boot-icons"
        return
    fi
    if [ -d "$ISO_DIR/../PKG/pulsar-boot-icons" ]; then
        echo "$ISO_DIR/../PKG/pulsar-boot-icons"
        return
    fi
    if [ -d "$ISO_DIR/boot-icons" ]; then
        echo "$ISO_DIR/boot-icons"
        return
    fi
    echo "🌐 Descargando pulsar-boot-icons desde Inled-Pulsar-OS/PKG..." >&2
    local icons_tmp_repo="$BUILD_DIR/pkg-repo-temp-${VARIANT_NAME}-${BOOTLOADER}-$$"
    local icons_tmp_dest="$BUILD_DIR/pulsar-boot-icons-${VARIANT_NAME}-${BOOTLOADER}-$$"
    $SUDO rm -rf "$icons_tmp_repo" "$icons_tmp_dest"
    $SUDO git -c http.version=HTTP/1.1 clone --depth=1 "https://github.com/Inled-Pulsar-OS/PKG.git" "$icons_tmp_repo" 2>/dev/null || true
    if [ -d "$icons_tmp_repo/pulsar-boot-icons" ]; then
        $SUDO mkdir -p "$icons_tmp_dest"
        $SUDO cp -rf "$icons_tmp_repo/pulsar-boot-icons"/* "$icons_tmp_dest/"
    fi
    $SUDO rm -rf "$icons_tmp_repo"
    echo "$icons_tmp_dest"
}

# Helper to generate loopback.cfg with full Ventoy & ISO loopback support
generate_loopback_cfg() {
    local target_cfg="$1"
    $SUDO mkdir -p "$(dirname "$target_cfg")"

    cat <<'EOF_LOOPBACK_HEAD' | $SUDO tee "$target_cfg" > /dev/null
# Standard FreeDesktop loopback.cfg for Ventoy and direct ISO loop booting
if [ -z "$iso_path" ]; then
    if [ -n "$vtoy_iso" ]; then
        set iso_path="$vtoy_iso"
    elif [ -n "$vtoy_path" ]; then
        set iso_path="$vtoy_path"
    elif [ -n "$isofile" ]; then
        set iso_path="$isofile"
    fi
fi

if [ -n "$iso_path" ]; then
    search --no-floppy --set=imgdev --file "$iso_path"
    probe -u $imgdev --set=imgdevuuid
fi

set default="0"
set timeout=10

insmod linux
insmod linux16
insmod test
insmod search
insmod search_fs_file
insmod search_label
insmod all_video
insmod font
insmod gfxterm
insmod png
insmod jpeg
insmod gfxmenu

if loadfont /boot/grub/fonts/unicode.pf2; then
    set gfxmode=auto
    keep_gfxmode=keep
    terminal_output gfxterm
fi

if [ -f /boot/grub/themes/Particle-circle-window/theme.txt ]; then
    loadfont /boot/grub/themes/Particle-circle-window/terminus-12.pf2
    loadfont /boot/grub/themes/Particle-circle-window/terminus-14.pf2
    loadfont /boot/grub/themes/Particle-circle-window/terminus-16.pf2
    loadfont /boot/grub/themes/Particle-circle-window/terminus-18.pf2
    loadfont /boot/grub/themes/Particle-circle-window/unifont-16.pf2
    set theme=/boot/grub/themes/Particle-circle-window/theme.txt
fi
EOF_LOOPBACK_HEAD

    if [ "${LIGHTWEIGHT_LIVE:-false}" = "true" ] && [ -f "$ISO_STAGING/recovery/vmlinuz-recovery" ]; then
        cat <<EOF_LIGHT | $SUDO tee -a "$target_cfg" > /dev/null
menuentry "Install Pulsar OS (RAM)" --class pulsaros-ram --class pulsaros --class gnu-linux --class os {
    linux /recovery/vmlinuz-recovery boot=live live-media-path=/recovery findiso=\$iso_path pulsar.mode=installer pulsar.distro=$DISTRO components locales=en_US.UTF-8 username=live autologin cow_spacesize=4G toram module_blacklist=pcspkr i915.modeset=1 amdgpu.modeset=1 amdgpu.dcdebugmask=0x10 radeon.modeset=1 nvme_load=yes fsck.mode=skip quiet splash loglevel=3 noprompt --
    initrd /recovery/initramfs-recovery.img
}

menuentry "Install Pulsar OS (Normal)" --class pulsaros --class gnu-linux --class os {
    linux /recovery/vmlinuz-recovery boot=live live-media-path=/recovery findiso=\$iso_path pulsar.mode=installer pulsar.distro=$DISTRO components locales=en_US.UTF-8 username=live autologin cow_spacesize=4G module_blacklist=pcspkr i915.modeset=1 amdgpu.modeset=1 amdgpu.dcdebugmask=0x10 radeon.modeset=1 nvme_load=yes fsck.mode=skip quiet splash loglevel=3 noprompt --
    initrd /recovery/initramfs-recovery.img
}

menuentry "Install Pulsar OS (Legacy GPU / nomodeset)" --class pulsaros-legacy --class pulsaros --class gnu-linux --class os {
    linux /recovery/vmlinuz-recovery boot=live live-media-path=/recovery findiso=\$iso_path pulsar.mode=installer pulsar.distro=$DISTRO components locales=en_US.UTF-8 username=live autologin cow_spacesize=4G module_blacklist=nvidia,nvidia_modeset,nvidia_uvm,nvidia_drm nomodeset nvme_load=yes fsck.mode=skip loglevel=3 noprompt --
    initrd /recovery/initramfs-recovery.img
}
EOF_LIGHT
    elif [ "$DISTRO" = "arch" ]; then
        cat <<'EOF_ARCH' | $SUDO tee -a "$target_cfg" > /dev/null
menuentry "Pulsar OS Live (RAM)" --class pulsaros-ram --class pulsaros --class gnu-linux --class os {
    linux /live/vmlinuz archisobasedir=live archisolabel=PULSAR_ISO img_dev=UUID=$imgdevuuid img_loop=$iso_path cow_spacesize=4G module_blacklist=pcspkr i915.modeset=1 amdgpu.modeset=1 amdgpu.dcdebugmask=0x10 radeon.modeset=1 nvme_load=yes copytoram=y plymouth.use-simpledrm=0 quiet splash loglevel=3 --
    initrd /live/initrd
}

menuentry "Pulsar OS Live (Normal)" --class pulsaros --class gnu-linux --class os {
    linux /live/vmlinuz archisobasedir=live archisolabel=PULSAR_ISO img_dev=UUID=$imgdevuuid img_loop=$iso_path cow_spacesize=4G module_blacklist=pcspkr i915.modeset=1 amdgpu.modeset=1 amdgpu.dcdebugmask=0x10 radeon.modeset=1 nvme_load=yes plymouth.use-simpledrm=0 quiet splash loglevel=3 --
    initrd /live/initrd
}

menuentry "Pulsar OS Live (No Plymouth / Debug)" --class pulsaros-debug --class pulsaros --class gnu-linux --class os {
    linux /live/vmlinuz archisobasedir=live archisolabel=PULSAR_ISO img_dev=UUID=$imgdevuuid img_loop=$iso_path cow_spacesize=4G module_blacklist=pcspkr i915.modeset=1 amdgpu.modeset=1 radeon.modeset=1 nvme_load=yes copytoram=y plymouth.ignore-serial-consoles loglevel=7 rd.debug --
    initrd /live/initrd
}

menuentry "Pulsar OS Live (Legacy Hardware / GPU nomodeset)" --class pulsaros-legacy --class pulsaros --class gnu-linux --class os {
    linux /live/vmlinuz archisobasedir=live archisolabel=PULSAR_ISO img_dev=UUID=$imgdevuuid img_loop=$iso_path cow_spacesize=4G module_blacklist=nvidia,nvidia_modeset,nvidia_uvm,nvidia_drm nomodeset nvme_load=yes loglevel=3 --
    initrd /live/initrd
}
EOF_ARCH
    else
        cat <<'EOF_DEBIAN' | $SUDO tee -a "$target_cfg" > /dev/null
menuentry "Pulsar OS Live (RAM)" --class pulsaros-ram --class pulsaros --class gnu-linux --class os {
    linux /live/vmlinuz boot=live findiso=$iso_path live-media-path=/live components locales=en_US.UTF-8 username=live autologin cow_spacesize=4G module_blacklist=pcspkr i915.modeset=1 amdgpu.modeset=1 amdgpu.dcdebugmask=0x10 radeon.modeset=1 nvme_load=yes toram plymouth.use-simpledrm=0 quiet splash loglevel=3 noprompt --
    initrd /live/initrd
}

menuentry "Pulsar OS Live (Normal)" --class pulsaros --class gnu-linux --class os {
    linux /live/vmlinuz boot=live findiso=$iso_path live-media-path=/live components locales=en_US.UTF-8 username=live autologin cow_spacesize=4G module_blacklist=pcspkr i915.modeset=1 amdgpu.modeset=1 amdgpu.dcdebugmask=0x10 radeon.modeset=1 nvme_load=yes plymouth.use-simpledrm=0 quiet splash loglevel=3 noprompt --
    initrd /live/initrd
}

menuentry "Pulsar OS Live (No Plymouth / Debug)" --class pulsaros-debug --class pulsaros --class gnu-linux --class os {
    linux /live/vmlinuz boot=live findiso=$iso_path live-media-path=/live components locales=en_US.UTF-8 username=live autologin cow_spacesize=4G module_blacklist=pcspkr i915.modeset=1 amdgpu.modeset=1 amdgpu.dcdebugmask=0x10 radeon.modeset=1 nvme_load=yes toram plymouth.ignore-serial-consoles loglevel=7 rd.debug noprompt --
    initrd /live/initrd
}

menuentry "Pulsar OS Live (Legacy Hardware / GPU nomodeset)" --class pulsaros-legacy --class pulsaros --class gnu-linux --class os {
    linux /live/vmlinuz boot=live findiso=$iso_path live-media-path=/live components locales=en_US.UTF-8 username=live autologin cow_spacesize=4G module_blacklist=nvidia,nvidia_modeset,nvidia_uvm,nvidia_drm nomodeset nvme_load=yes loglevel=3 noprompt --
    initrd /live/initrd
}
EOF_DEBIAN
    fi

    if [ -f "$ISO_STAGING/recovery/vmlinuz-recovery" ]; then
        cat <<'EOF_RECOVERY' | $SUDO tee -a "$target_cfg" > /dev/null
menuentry "Pulsar OS Recovery (Emergency & Bootloader Repair)" --class pulsaros-recovery --class recovery --class os {
    linux /recovery/vmlinuz-recovery boot=live live-media-path=/recovery findiso=$iso_path components locales=en_US.UTF-8 username=live autologin cow_spacesize=4G module_blacklist=pcspkr i915.modeset=1 amdgpu.modeset=1 amdgpu.dcdebugmask=0x10 radeon.modeset=1 nvme_load=yes fsck.mode=skip quiet splash loglevel=3 noprompt --
    initrd /recovery/initramfs-recovery.img
}
EOF_RECOVERY
    fi
}

# Resolve Microsoft/vendor signed Secure Boot binaries (shim, signed grub, MokManager).
# Detecta los binarios firmados de Secure Boot (shim, grub firmado, MokManager).
# Used by both the GRUB and the rEFInd packaging paths / Usado por GRUB y rEFInd.
resolve_secure_boot_bins() {
    SHIM_SIGNED=""
    for p in \
        "$ROOTFS_TARGET/usr/lib/shim/shimx64.efi.signed" \
        "$BUILD_DIR/rootfs-base-${BRANCH}-debian-${SYSTEM_TIER}/usr/lib/shim/shimx64.efi.signed" \
        "$ISO_DIR/assets/secureboot/shimx64.efi" \
        "/usr/lib/shim/shimx64.efi.signed"; do
        if [ -f "$p" ]; then
            SHIM_SIGNED="$p"
            break
        fi
    done

    GRUB_SIGNED=""
    for p in \
        "$ROOTFS_TARGET/usr/lib/grub/x86_64-efi-signed/grubx64.efi.signed" \
        "$ROOTFS_TARGET/usr/lib/grub/x86_64-efi-signed/gcdx64.efi.signed" \
        "$BUILD_DIR/rootfs-base-${BRANCH}-debian-${SYSTEM_TIER}/usr/lib/grub/x86_64-efi-signed/grubx64.efi.signed" \
        "$ISO_DIR/assets/secureboot/grubx64.efi" \
        "/usr/lib/grub/x86_64-efi-signed/grubx64.efi.signed"; do
        if [ -f "$p" ]; then
            GRUB_SIGNED="$p"
            break
        fi
    done

    MM_SIGNED=""
    for p in \
        "$ROOTFS_TARGET/usr/lib/shim/mmx64.efi.signed" \
        "$ROOTFS_TARGET/usr/lib/shim/mmx64.efi" \
        "$BUILD_DIR/rootfs-base-${BRANCH}-debian-${SYSTEM_TIER}/usr/lib/shim/mmx64.efi" \
        "$ISO_DIR/assets/secureboot/mmx64.efi" \
        "/usr/lib/shim/mmx64.efi.signed"; do
        if [ -f "$p" ]; then
            MM_SIGNED="$p"
            break
        fi
    done
}

if [ "$BOOTLOADER" = "grub" ]; then
    # --------------------------------------------------------------------------
    # GRUB BOOTLOADER PACKAGING
    # --------------------------------------------------------------------------
    echo "⚙️ Configuring GRUB for ISO..."
    $SUDO mkdir -p "$ISO_STAGING/boot/grub"
    
    # Prepare clean GRUB theme for ISO staging (overlay-free, clean background, icon-free live entries)
    echo "🎨 Preparando tema limpio de GRUB para la ISO..."
    $SUDO rm -rf "$ISO_STAGING/boot/grub/themes/Particle-circle-window"
    $SUDO mkdir -p "$ISO_STAGING/boot/grub/themes/Particle-circle-window"

    TMP_GRUB_STAGE="/tmp/iso-grub-theme-stage-${VARIANT_NAME}-${BOOTLOADER}-$$"
    $SUDO rm -rf "$TMP_GRUB_STAGE"
    mkdir -p "$TMP_GRUB_STAGE"
    git clone --depth=1 "https://github.com/Inled-Pulsar-OS/grub.theme" "$TMP_GRUB_STAGE/theme" >/dev/null 2>&1 || true

    if [ -f "$TMP_GRUB_STAGE/theme/generate.sh" ]; then
        (cd "$TMP_GRUB_STAGE/theme" && ./generate.sh -d "$ISO_STAGING/boot/grub/themes" -t window -s 1080p >/dev/null 2>&1 || true)
    fi

    # Fondo de GRUB: wallpaper por defecto ya desenfocado y a 1920x1080
    # (generado por PKG/pulsaros-grub/make-grub-background.sh; GRUB no desenfoca).
    GRUB_BG_SRC="$SCRIPT_DIR/../PKG/pulsaros-grub/usr/share/pulsaros-grub/background.jpg"
    if [ ! -f "$GRUB_BG_SRC" ] && [ -x "$SCRIPT_DIR/../PKG/pulsaros-grub/make-grub-background.sh" ]; then
        "$SCRIPT_DIR/../PKG/pulsaros-grub/make-grub-background.sh" || true
    fi
    if [ ! -f "$GRUB_BG_SRC" ]; then
        # CI has no PKG checkout: take the background from the published pulsaros-grub package.
        GRUB_BG_SRC="$(mktemp --suffix=.jpg)"
        "$SCRIPT_DIR/fetch-from-apt.sh" pulsaros-grub "$BRANCH" usr/share/pulsaros-grub/background.jpg "$GRUB_BG_SRC" || rm -f "$GRUB_BG_SRC"
    fi
    if [ -s "$GRUB_BG_SRC" ]; then
        $SUDO cp -f "$GRUB_BG_SRC" "$ISO_STAGING/boot/grub/themes/Particle-circle-window/background.jpg"
    else
        echo "⚠️  GRUB background not found (PKG checkout nor apt.inled.es)"
    fi

    # Purge any overlay assets (window.png, sidebar.png, info.png)
    $SUDO rm -f "$ISO_STAGING/boot/grub/themes/Particle-circle-window/info.png" \
                "$ISO_STAGING/boot/grub/themes/Particle-circle-window/window.png" \
                "$ISO_STAGING/boot/grub/themes/Particle-circle-window/sidebar.png"

    # Remove all icons for Live ISO
    $SUDO rm -rf "$ISO_STAGING/boot/grub/themes/Particle-circle-window/icons"
    $SUDO mkdir -p "$ISO_STAGING/boot/grub/themes/Particle-circle-window/icons"

    # Enforce icon-free and wide menu settings in theme.txt
    if [ -f "$ISO_STAGING/boot/grub/themes/Particle-circle-window/theme.txt" ]; then
        $SUDO sed -i '/\+ image {/,/}/d' "$ISO_STAGING/boot/grub/themes/Particle-circle-window/theme.txt"
        $SUDO sed -i 's/icon_width = .*/icon_width = 0/' "$ISO_STAGING/boot/grub/themes/Particle-circle-window/theme.txt"
        $SUDO sed -i 's/icon_height = .*/icon_height = 0/' "$ISO_STAGING/boot/grub/themes/Particle-circle-window/theme.txt"
        $SUDO sed -i 's/item_icon_space = .*/item_icon_space = 0/' "$ISO_STAGING/boot/grub/themes/Particle-circle-window/theme.txt"
        $SUDO sed -i 's/width = .*/width = 65%/' "$ISO_STAGING/boot/grub/themes/Particle-circle-window/theme.txt"
    fi

    if [ -d "$TMP_GRUB_STAGE/theme/common" ]; then
        $SUDO cp -f "$TMP_GRUB_STAGE/theme/common"/*.pf2 "$ISO_STAGING/boot/grub/themes/Particle-circle-window/" 2>/dev/null || true
    fi
    $SUDO rm -rf "$TMP_GRUB_STAGE"
    
    # Copiar la fuente unicode.pf2 para evitar caracteres rotos [?] en el menú de GRUB
    $SUDO mkdir -p "$ISO_STAGING/boot/grub/fonts"
    if [ -f "/usr/share/grub/unicode.pf2" ]; then
        $SUDO cp "/usr/share/grub/unicode.pf2" "$ISO_STAGING/boot/grub/fonts/"
    elif [ -f "$ROOTFS_TARGET/usr/share/grub/unicode.pf2" ]; then
        $SUDO cp "$ROOTFS_TARGET/usr/share/grub/unicode.pf2" "$ISO_STAGING/boot/grub/fonts/"
    fi
    
    # Create GRUB bootloader configuration / Crear menú de arranque de GRUB
    echo "⚙️ Configurando el menú de arranque GRUB de la ISO... / Configuring GRUB boot menu..."

    cat <<EOF | $SUDO tee "$ISO_STAGING/boot/grub/grub.cfg" > /dev/null
# Ventoy and ISO loopback auto-detection
if [ -z "\${iso_path}" ] && [ -n "\${vtoy_iso}" ]; then
    set iso_path="\${vtoy_iso}"
fi
if [ -z "\${iso_path}" ] && [ -n "\${vtoy_path}" ]; then
    set iso_path="\${vtoy_path}"
fi
if [ -z "\${iso_path}" ] && [ -n "\${isofile}" ]; then
    set iso_path="\${isofile}"
fi

set vtoy_loop_param=""
if [ -n "\${iso_path}" ]; then
if [ "$DISTRO" = "arch" ]; then
        if [ -z "\${imgdevuuid}" ]; then
            search --no-floppy --set=imgdev --file "\${iso_path}"
            probe -u \$imgdev --set=imgdevuuid
        fi
        set vtoy_loop_param="img_dev=UUID=\${imgdevuuid} img_loop=\${iso_path}"
    else
        set vtoy_loop_param="findiso=\${iso_path}"
    fi
fi

set default="0"
set timeout=10

insmod linux
insmod linux16
insmod test
insmod search
insmod search_fs_file
insmod search_label
insmod all_video
insmod font
insmod gfxterm
insmod png
insmod jpeg
insmod gfxmenu

if loadfont /boot/grub/fonts/unicode.pf2; then
    set gfxmode=auto
    keep_gfxmode=keep
    terminal_output gfxterm
fi

if [ -f /boot/grub/themes/Particle-circle-window/theme.txt ]; then
    loadfont /boot/grub/themes/Particle-circle-window/terminus-12.pf2
    loadfont /boot/grub/themes/Particle-circle-window/terminus-14.pf2
    loadfont /boot/grub/themes/Particle-circle-window/terminus-16.pf2
    loadfont /boot/grub/themes/Particle-circle-window/terminus-18.pf2
    loadfont /boot/grub/themes/Particle-circle-window/unifont-16.pf2
    set theme=/boot/grub/themes/Particle-circle-window/theme.txt
fi

menuentry "Pulsar OS Live (RAM)" --class pulsaros-ram --class pulsaros --class gnu-linux --class os {
    linux /live/vmlinuz $RAM_PARAMS \${vtoy_loop_param} --
    initrd /live/initrd
}

menuentry "Pulsar OS Live (Normal)" --class pulsaros --class gnu-linux --class os {
    linux /live/vmlinuz $KERNEL_PARAMS \${vtoy_loop_param} --
    initrd /live/initrd
}

menuentry "Pulsar OS Live (No Plymouth / Debug)" --class pulsaros-debug --class pulsaros --class gnu-linux --class os {
    linux /live/vmlinuz $DEBUG_PARAMS \${vtoy_loop_param} --
    initrd /live/initrd
}

menuentry "Pulsar OS Live (Legacy Hardware / GPU nomodeset)" --class pulsaros-legacy --class pulsaros --class gnu-linux --class os {
    linux /live/vmlinuz $LEGACY_PARAMS \${vtoy_loop_param} --
    initrd /live/initrd
}
EOF

    if [ -f "$ISO_STAGING/recovery/vmlinuz-recovery" ]; then
        cat <<EOF | $SUDO tee -a "$ISO_STAGING/boot/grub/grub.cfg" > /dev/null
menuentry "Pulsar OS Recovery (Emergency & Bootloader Repair)" --class pulsaros-recovery --class recovery --class os {
    linux /recovery/vmlinuz-recovery $RECOVERY_PARAMS \${vtoy_loop_param} --
    initrd /recovery/initramfs-recovery.img
}
EOF
    fi

    # Create GRUB loopback configuration for Ventoy compatibility
    echo "⚙️ Creando el menú de arranque loopback.cfg para Ventoy... / Creating loopback.cfg for Ventoy..."
    generate_loopback_cfg "$ISO_STAGING/boot/grub/loopback.cfg"

    VER_SUFFIX=""
    if [ -n "$PULSAR_VERSION" ]; then
        VER_SUFFIX="-${PULSAR_VERSION}"
    fi

    if $WITH_NVIDIA; then
        ISO_OUTPUT="$BUILD_DIR/pulsaros-${BRANCH}-${DISTRO}-grub${VER_SUFFIX}-nvidia.iso"
    else
        ISO_OUTPUT="$BUILD_DIR/pulsaros-${BRANCH}-${DISTRO}-grub${VER_SUFFIX}.iso"
    fi
    # Check for Microsoft/Vendor signed Secure Boot binaries (shim, signed grub, mokmanager)
    resolve_secure_boot_bins

    if [ -n "$SHIM_SIGNED" ] && [ -n "$GRUB_SIGNED" ]; then
        echo "🔒 Secure Boot con claves de Microsoft detectado y habilitado / Microsoft-signed Secure Boot enabled."
        echo "   -> Shim: $SHIM_SIGNED"
        echo "   -> GRUB: $GRUB_SIGNED"
        [ -n "$MM_SIGNED" ] && echo "   -> MokManager: $MM_SIGNED"

        # Staging EFI files
        $SUDO mkdir -p "$ISO_STAGING/EFI/BOOT"
        $SUDO cp -f "$SHIM_SIGNED" "$ISO_STAGING/EFI/BOOT/bootx64.efi"
        $SUDO cp -f "$SHIM_SIGNED" "$ISO_STAGING/EFI/BOOT/BOOTX64.EFI"
        $SUDO cp -f "$GRUB_SIGNED" "$ISO_STAGING/EFI/BOOT/grubx64.efi"
        if [ -n "$MM_SIGNED" ]; then
            $SUDO cp -f "$MM_SIGNED" "$ISO_STAGING/EFI/BOOT/mmx64.efi"
        fi

        # Forwarding grub.cfg in EFI/BOOT for EFI firmware
        cat <<'EOF_EFICFG' | $SUDO tee "$ISO_STAGING/EFI/BOOT/grub.cfg" > /dev/null
if [ -e ($root)/boot/grub/grub.cfg ]; then
    set prefix=($root)/boot/grub
    source $prefix/grub.cfg
elif [ -e /boot/grub/grub.cfg ]; then
    set prefix=/boot/grub
    source /boot/grub/grub.cfg
else
    search --no-floppy --set=root --label PULSAR_ISO
    if [ ! -f ($root)/boot/grub/grub.cfg ]; then
        search --no-floppy --set=root --file /live/vmlinuz
    fi
    set prefix=($root)/boot/grub
    source $prefix/grub.cfg
fi
EOF_EFICFG

        # Create boot/efi.img (FAT ESP image) containing the EFI bootloader
        $SUDO mkdir -p "$ISO_STAGING/boot"
        EFI_IMG="$ISO_STAGING/boot/efi.img"
        $SUDO rm -f "$EFI_IMG"
        $SUDO dd if=/dev/zero of="$EFI_IMG" bs=1M count=16 2>/dev/null
        $SUDO mkfs.vfat -F 12 -n "PULSAR_EFI" "$EFI_IMG" >/dev/null
        $SUDO mmd -i "$EFI_IMG" ::/EFI ::/EFI/BOOT
        $SUDO mcopy -i "$EFI_IMG" "$ISO_STAGING/EFI/BOOT"/bootx64.efi ::/EFI/BOOT/bootx64.efi
        $SUDO mcopy -i "$EFI_IMG" "$ISO_STAGING/EFI/BOOT"/grubx64.efi ::/EFI/BOOT/grubx64.efi
        if [ -f "$ISO_STAGING/EFI/BOOT/mmx64.efi" ]; then
            $SUDO mcopy -i "$EFI_IMG" "$ISO_STAGING/EFI/BOOT"/mmx64.efi ::/EFI/BOOT/mmx64.efi
        fi
        $SUDO mcopy -i "$EFI_IMG" "$ISO_STAGING/EFI/BOOT"/grub.cfg ::/EFI/BOOT/grub.cfg

        # Prepare BIOS El Torito boot image and copy i386-pc GRUB modules
        $SUDO mkdir -p "$ISO_STAGING/boot/grub/i386-pc"
        if [ -d "$ROOTFS_TARGET/usr/lib/grub/i386-pc" ]; then
            $SUDO cp -r "$ROOTFS_TARGET/usr/lib/grub/i386-pc"/* "$ISO_STAGING/boot/grub/i386-pc/" 2>/dev/null || true
        elif [ -d "/usr/lib/grub/i386-pc" ]; then
            $SUDO cp -r /usr/lib/grub/i386-pc/* "$ISO_STAGING/boot/grub/i386-pc/" 2>/dev/null || true
        fi
        if [ -d "$ROOTFS_TARGET/usr/lib/grub/x86_64-efi" ]; then
            $SUDO mkdir -p "$ISO_STAGING/boot/grub/x86_64-efi"
            $SUDO cp -r "$ROOTFS_TARGET/usr/lib/grub/x86_64-efi"/* "$ISO_STAGING/boot/grub/x86_64-efi/" 2>/dev/null || true
        elif [ -d "/usr/lib/grub/x86_64-efi" ]; then
            $SUDO mkdir -p "$ISO_STAGING/boot/grub/x86_64-efi"
            $SUDO cp -r /usr/lib/grub/x86_64-efi/* "$ISO_STAGING/boot/grub/x86_64-efi/" 2>/dev/null || true
        fi

        ELTORITO_IMG="$ISO_STAGING/boot/grub/i386-pc/eltorito.img"
        if command -v grub-mkimage >/dev/null 2>&1 && [ -d "/usr/lib/grub/i386-pc" ]; then
            $SUDO grub-mkimage -O i386-pc-eltorito -o "$ELTORITO_IMG" -p /boot/grub \
                biosdisk iso9660 part_msdos part_gpt search search_fs_file search_fs_uuid search_label test fat ext2 normal linux linux16 all_video gfxterm font png gfxmenu gettext video echo test 2>/dev/null || true
        fi

        HYBRID_MBR=""
        for mbr in \
            "/usr/lib/grub/i386-pc/boot_hybrid.img" \
            "/usr/lib/ISOLINUX/isohdpfx.bin" \
            "/usr/lib/syslinux/mbr/isohdpfx.bin"; do
            if [ -f "$mbr" ]; then
                HYBRID_MBR="$mbr"
                break
            fi
        done

        XORRISO_ARGS=(
            -as mkisofs
            -iso-level 3
            -o "$ISO_OUTPUT"
            -J -R -V "PULSAR_ISO"
        )

        if [ -n "$HYBRID_MBR" ]; then
            XORRISO_ARGS+=(-isohybrid-mbr "$HYBRID_MBR")
        fi

        if [ -f "$ELTORITO_IMG" ]; then
            XORRISO_ARGS+=(
                -b "boot/grub/i386-pc/eltorito.img"
                -c "boot/grub/boot.cat"
                -boot-load-size 4
                -boot-info-table
                --grub2-boot-info
                -no-emul-boot
            )
        fi

        XORRISO_ARGS+=(
            -eltorito-alt-boot
            -e "boot/efi.img"
            -no-emul-boot
            -isohybrid-gpt-basdat
            "$ISO_STAGING"
        )

        $SUDO rm -f "$ISO_OUTPUT"
        echo "💿 Generando archivo ISO GRUB con Secure Boot en / Generating GRUB ISO with Secure Boot at: $ISO_OUTPUT..."
        $SUDO xorriso "${XORRISO_ARGS[@]}"

    else
        echo "⚠️ Binarios firmados de Secure Boot no encontrados; usando fallback grub-mkrescue..."
        # Create a temporary xorriso wrapper to force -iso-level 3
        # which allows files larger than 4GB (ISO 9660 Level 3 multi-extents)
        # We also set the volume label to PULSAR_ISO so the archiso hook can locate it,
        # and strip out Apple/HFS+/APM arguments to prevent label collision on physical USB drives.
        WRAPPER_PATH="/tmp/xorriso-wrapper-${VARIANT_NAME}-${BOOTLOADER}-$$"
        cat <<'EOF' > "$WRAPPER_PATH"
#!/bin/bash
args=()
i=1
while [ $i -le $# ]; do
    arg="${!i}"
    case "$arg" in
        -hfsplus)
            # Skip this argument
            ;;
        -apm-block-size)
            # Skip this and the next argument (the size)
            i=$((i + 1))
            ;;
        -hfsplus-file-creator-type)
            # Skip this and the next three arguments
            i=$((i + 3))
            ;;
        -hfs-bless-by)
            # Skip this and the next two arguments
            i=$((i + 2))
            ;;
        -hfsplus-serial-number)
            # Skip this and the next argument
            i=$((i + 1))
            ;;
        *)
            args+=("$arg")
            ;;
    esac
    i=$((i + 1))
done

exec xorriso "${args[@]}" -iso-level 3 -volid PULSAR_ISO
EOF
        chmod +x "$WRAPPER_PATH"

        $SUDO rm -f "$ISO_OUTPUT"
        echo "💿 Generando archivo ISO GRUB en / Generating GRUB ISO file at: $ISO_OUTPUT..."
        $SUDO grub-mkrescue --xorriso="$WRAPPER_PATH" -o "$ISO_OUTPUT" "$ISO_STAGING"
        rm -f "$WRAPPER_PATH"
    fi

else
    # --------------------------------------------------------------------------
    # rEFInd BOOTLOADER PACKAGING
    # --------------------------------------------------------------------------
    echo "💿 Creando imagen EFI bootable con rEFInd... / Creating bootable EFI image with rEFInd..."
    $SUDO mkdir -p "$ISO_STAGING/boot"
    $SUDO mkdir -p "$ISO_STAGING/EFI/BOOT"
    EFI_IMG="$ISO_STAGING/boot/efi.img"

    # In Lightweight Live Mode efi.img only needs recovery kernel+initrd (~83MB) -> 128MB FAT16 is plenty!
    if [ "${LIGHTWEIGHT_LIVE:-false}" = "true" ]; then
        $SUDO dd if=/dev/zero of="$EFI_IMG" bs=1M count=128 2>/dev/null
    else
        $SUDO dd if=/dev/zero of="$EFI_IMG" bs=1M count=340 2>/dev/null
    fi
    $SUDO mkfs.vfat -F 16 "$EFI_IMG" >/dev/null

    REFIND_CONF_TMP="$BUILD_DIR/refind-${VARIANT_NAME}-${BOOTLOADER}-$$.conf"
    REFIND_MINIMAL_CONF_TMP="$BUILD_DIR/refind-minimal-${VARIANT_NAME}-${BOOTLOADER}-$$.conf"
    REFIND_THEME_DIR_TMP="$BUILD_DIR/refind-mac-theme-${VARIANT_NAME}-${BOOTLOADER}-$$"

    if [ "${LIGHTWEIGHT_LIVE:-false}" = "true" ]; then
        LIVE_LOADER="/EFI/BOOT/vmlinuz-recovery"
        LIVE_INITRD="/EFI/BOOT/initramfs-recovery.img"
        LIVE_RAM_OPTS="$RECOVERY_PARAMS pulsar.mode=installer pulsar.distro=$DISTRO toram"
        LIVE_NORM_OPTS="$RECOVERY_PARAMS pulsar.mode=installer pulsar.distro=$DISTRO"
        LIVE_DBG_OPTS="boot=live live-media-path=/recovery pulsar.mode=installer pulsar.distro=$DISTRO components locales=en_US.UTF-8 username=live autologin cow_spacesize=4G nvme_load=yes fsck.mode=skip loglevel=7 noprompt"
        LIVE_LEG_OPTS="boot=live live-media-path=/recovery pulsar.mode=installer pulsar.distro=$DISTRO components locales=en_US.UTF-8 username=live autologin cow_spacesize=4G module_blacklist=nvidia,nvidia_modeset,nvidia_uvm,nvidia_drm nomodeset nvme_load=yes fsck.mode=skip loglevel=3 noprompt"
    else
        LIVE_LOADER="/EFI/BOOT/vmlinuz"
        LIVE_INITRD="/EFI/BOOT/initrd"
        LIVE_RAM_OPTS="$RAM_PARAMS"
        LIVE_NORM_OPTS="$KERNEL_PARAMS"
        LIVE_DBG_OPTS="$DEBUG_PARAMS"
        LIVE_LEG_OPTS="$LEGACY_PARAMS"
    fi

    # Create temporary refind.conf for the ISO boot (full config with theme — goes inside efi.img)
    cat <<EOF > "$REFIND_CONF_TMP"
timeout 10
enable_mouse
mouse_speed 4
mouse_size 16
resolution max
use_graphics_for linux,osx,windows
scanfor manual
dont_scan_dirs EFI,live,recovery,boot,EFI/BOOT/drivers_x64,themes
dont_scan_files *
default_selection "Install PulsarOS,1"
hideui singleuser,hints
include themes/rEFInd-Regular-Dark/theme.conf

menuentry "Install PulsarOS - Click here to open the installer" {
    graphics on
    icon /EFI/BOOT/themes/rEFInd-Regular-Dark/icons/os_pulsaros_toram.png
    loader $LIVE_LOADER
    initrd $LIVE_INITRD
    options "$LIVE_RAM_OPTS --"
}

menuentry "Debug Mode - Verbose boot logs (No splash)" {
    icon /EFI/BOOT/themes/rEFInd-Regular-Dark/icons/os_pulsaros_debug.png
    loader $LIVE_LOADER
    initrd $LIVE_INITRD
    options "$LIVE_DBG_OPTS --"
}

menuentry "Recovery - Emergency repair & tools" {
    graphics on
    icon /EFI/BOOT/themes/rEFInd-Regular-Dark/icons/os_recovery.png
    loader /EFI/BOOT/vmlinuz-recovery
    initrd /EFI/BOOT/initramfs-recovery.img
    options "$RECOVERY_PARAMS --"
}
EOF

    # Minimal refind.conf for the ISO root (no showtools, no theme — avoids duplicate tool buttons
    # when rEFInd scans both ISO9660 and FAT efi.img filesystems)
    cat <<EOF > "$REFIND_MINIMAL_CONF_TMP"
timeout 10
resolution max
use_graphics_for linux,osx,windows
scanfor manual
dont_scan_dirs EFI,live,recovery,boot,EFI/BOOT/drivers_x64,themes
dont_scan_files *
default_selection "Install PulsarOS,1"
hideui singleuser,hints

menuentry "Install PulsarOS - Click here to open the installer" {
    graphics on
    loader $LIVE_LOADER
    initrd $LIVE_INITRD
    options "$LIVE_RAM_OPTS --"
}

menuentry "Debug Mode - Verbose boot logs (No splash)" {
    loader $LIVE_LOADER
    initrd $LIVE_INITRD
    options "$LIVE_DBG_OPTS --"
}

menuentry "Recovery - Emergency repair & tools" {
    graphics on
    loader /EFI/BOOT/vmlinuz-recovery
    initrd /EFI/BOOT/initramfs-recovery.img
    options "$RECOVERY_PARAMS --"
}
EOF

    # Get the theme (copy from installed rootfs package, local source, or GitHub fallback)
    echo "🎨 Obteniendo tema macOS de rEFInd..."
    $SUDO rm -rf "$REFIND_THEME_DIR_TMP"
    if [ -d "$ROOTFS_TARGET/usr/share/refind/themes/rEFInd-Regular-Dark" ]; then
        echo "📂 Copiando tema rEFInd desde el paquete pulsaros-refind instalado en rootfs..."
        $SUDO cp -r "$ROOTFS_TARGET/usr/share/refind/themes/rEFInd-Regular-Dark" "$REFIND_THEME_DIR_TMP"
    elif [ -d "$ISO_DIR/../refind" ]; then
        echo "📂 Copiando tema local desde: $ISO_DIR/../refind"
        $SUDO cp -r "$ISO_DIR/../refind" "$REFIND_THEME_DIR_TMP"
        $SUDO rm -rf "$REFIND_THEME_DIR_TMP/.git"
    else
        echo "🌐 Descargando tema desde GitHub..."
        $SUDO git -c http.version=HTTP/1.1 -c http.postBuffer=524288000 -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=20 clone --depth=1 "https://github.com/Inled-Pulsar-OS/refind-mac-theme" "$REFIND_THEME_DIR_TMP"
    fi
    $SUDO sed -i '/#MENUENTRIES/q' "$REFIND_THEME_DIR_TMP/theme.conf"
    $SUDO sed -i 's/^hideui .*/hideui singleuser,hints/' "$REFIND_THEME_DIR_TMP/theme.conf"
    if [ -d "$ROOTFS_TARGET/usr/share/refind/themes/rEFInd-Regular-Dark" ]; then
        $SUDO sed -i 's/^hideui .*/hideui singleuser,hints/' "$ROOTFS_TARGET/usr/share/refind/themes/rEFInd-Regular-Dark/theme.conf" 2>/dev/null || true
    fi
    BOOT_ICONS_DIR="$(resolve_boot_icons)"
    if [ -d "$BOOT_ICONS_DIR" ]; then
        echo "📦 Asegurando iconos de arranque live personalizados en rEFInd ISO..."
        $SUDO cp -f "$BOOT_ICONS_DIR/toram.png" "$REFIND_THEME_DIR_TMP/icons/os_pulsaros_toram.png" 2>/dev/null || true
        $SUDO cp -f "$BOOT_ICONS_DIR/normal.png" "$REFIND_THEME_DIR_TMP/icons/os_pulsaros_normal.png" 2>/dev/null || true
        $SUDO cp -f "$BOOT_ICONS_DIR/normal.png" "$REFIND_THEME_DIR_TMP/icons/os_pulsaros.png" 2>/dev/null || true
        $SUDO cp -f "$BOOT_ICONS_DIR/debug-noplymouth.png" "$REFIND_THEME_DIR_TMP/icons/os_pulsaros_debug.png" 2>/dev/null || true
        $SUDO cp -f "$BOOT_ICONS_DIR/old.png" "$REFIND_THEME_DIR_TMP/icons/os_pulsaros_old.png" 2>/dev/null || true
        $SUDO cp -f "$BOOT_ICONS_DIR/recovery.png" "$REFIND_THEME_DIR_TMP/icons/os_recovery.png" 2>/dev/null || true
        $SUDO cp -f "$BOOT_ICONS_DIR/recovery.png" "$REFIND_THEME_DIR_TMP/icons/os_pulsaros_recovery.png" 2>/dev/null || true
    fi
    if $SUDO curl -fsSL "https://hosted.inled.es/cdn/pulsaros-installer-logo.png" -o "$REFIND_THEME_DIR_TMP/icons/os_pulsaros_toram.png" 2>/dev/null; then
        $SUDO python3 -c "
import os
from PIL import Image, ImageDraw, ImageFont
img_path = '$REFIND_THEME_DIR_TMP/icons/os_pulsaros_toram.png'
label = 'Install PulsarOS'
font_paths = [
    '$ROOTFS_TARGET/usr/share/fonts/truetype/tahoe-sddm/SFUIText-Semibold.otf',
    '/usr/share/fonts/truetype/tahoe-sddm/SFUIText-Semibold.otf',
    '/usr/share/fonts/Adwaita/AdwaitaSans-Regular.ttf',
    '/usr/share/fonts/gnu-free/FreeSansBold.otf',
    '/usr/share/fonts/TTF/DejaVuSans-Bold.ttf',
    '/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf',
]
font_path = next((p for p in font_paths if os.path.exists(p)), None)
font = ImageFont.truetype(font_path, 13) if font_path else ImageFont.load_default()
orig = Image.open(img_path).convert('RGBA')
bbox = orig.getbbox()
cropped = orig.crop(bbox) if bbox else orig
cropped.thumbnail((72, 72), Image.Resampling.LANCZOS)
canvas = Image.new('RGBA', (128, 128), (0, 0, 0, 0))
canvas.paste(cropped, ((128 - cropped.width) // 2, 8 + (72 - cropped.height) // 2), cropped)
draw = ImageDraw.Draw(canvas)
tb = draw.textbbox((0, 0), label, font=font)
tx, ty = (128 - (tb[2] - tb[0])) // 2, 94
for dx, dy in [(-1, 0), (1, 0), (0, -1), (0, 1), (0, 2), (1, 1), (-1, 1)]:
    draw.text((tx + dx, ty + dy), label, font=font, fill=(0, 0, 0, 230))
draw.text((tx, ty), label, font=font, fill=(245, 245, 247, 255))
canvas.save(img_path, 'PNG')
" || echo "⚠️ Warning: PIL failed to render Install PulsarOS label on os_pulsaros_toram.png"
    fi

    # Ensure theme is permanently available in rootfs and live ISO staging
    $SUDO mkdir -p "$ROOTFS_TARGET/usr/share/refind/themes/rEFInd-Regular-Dark"
    $SUDO cp -r "$REFIND_THEME_DIR_TMP"/* "$ROOTFS_TARGET/usr/share/refind/themes/rEFInd-Regular-Dark/" 2>/dev/null || true
    $SUDO mkdir -p "$ISO_STAGING/EFI/BOOT/themes/rEFInd-Regular-Dark"
    $SUDO cp -r "$REFIND_THEME_DIR_TMP"/* "$ISO_STAGING/EFI/BOOT/themes/rEFInd-Regular-Dark/" 2>/dev/null || true

    # Determine the location of rEFInd files in the chroot (Debian has it under /usr/share/refind/refind or /usr/share/refind-*, Arch directly under /usr/share/refind)
    REFIND_SHARE_DIR="$ROOTFS_TARGET/usr/share/refind"
    if [ -d "$ROOTFS_TARGET/usr/share/refind/refind" ]; then
        REFIND_SHARE_DIR="$ROOTFS_TARGET/usr/share/refind/refind"
        if [ ! -d "$ROOTFS_TARGET/usr/share/refind/drivers_x64" ] && [ -d "$REFIND_SHARE_DIR/drivers_x64" ]; then
            $SUDO cp -r "$REFIND_SHARE_DIR/drivers_x64" "$ROOTFS_TARGET/usr/share/refind/drivers_x64" 2>/dev/null || true
        fi
    else
        found_refind=$(find "$ROOTFS_TARGET/usr/share" -maxdepth 3 -type f -name "refind_x64.efi" 2>/dev/null | head -1)
        if [ -n "$found_refind" ]; then
            REFIND_SHARE_DIR="$(dirname "$found_refind")"
        fi
    fi

    # 1. Populate the ISO root /EFI/BOOT folder for direct UEFI boot (resolves QEMU boot problems)
    echo "📂 Copiando archivos de rEFInd, kernel e initrd a la raíz de la ISO staging..."
    $SUDO cp "$REFIND_SHARE_DIR/refind_x64.efi" "$ISO_STAGING/EFI/BOOT/bootx64.efi"
    $SUDO mkdir -p "$ISO_STAGING/EFI/BOOT/drivers_x64"
    $SUDO cp "$REFIND_SHARE_DIR/drivers_x64/"*.efi "$ISO_STAGING/EFI/BOOT/drivers_x64/" 2>/dev/null || true
    $SUDO cp "$REFIND_MINIMAL_CONF_TMP" "$ISO_STAGING/EFI/BOOT/refind.conf"
    
    # Copy kernels and initrds directly to the UEFI boot folder on the ISO
    if [ "${LIGHTWEIGHT_LIVE:-false}" != "true" ]; then
        $SUDO cp "$ISO_STAGING/live/vmlinuz" "$ISO_STAGING/EFI/BOOT/vmlinuz"
        $SUDO cp "$ISO_STAGING/live/initrd" "$ISO_STAGING/EFI/BOOT/initrd"
    fi
    if [ -f "$ISO_STAGING/recovery/vmlinuz-recovery" ]; then
        $SUDO cp "$ISO_STAGING/recovery/vmlinuz-recovery" "$ISO_STAGING/EFI/BOOT/vmlinuz-recovery"
    fi
    if [ -f "$ISO_STAGING/recovery/initramfs-recovery.img" ]; then
        $SUDO cp "$ISO_STAGING/recovery/initramfs-recovery.img" "$ISO_STAGING/EFI/BOOT/initramfs-recovery.img"
    fi

    # 2. Populate the efi.img for El Torito boot using mtools (resolves cluster size warnings)
    echo "📥 Copiando archivos a efi.img usando mtools..."
    $SUDO mmd -i "$EFI_IMG" ::/EFI
    $SUDO mmd -i "$EFI_IMG" ::/EFI/BOOT
    $SUDO mmd -i "$EFI_IMG" ::/EFI/BOOT/drivers_x64
    $SUDO mmd -i "$EFI_IMG" ::/EFI/BOOT/themes
    $SUDO mmd -i "$EFI_IMG" ::/EFI/BOOT/icons

    $SUDO mcopy -i "$EFI_IMG" "$REFIND_SHARE_DIR/refind_x64.efi" ::/EFI/BOOT/bootx64.efi
    $SUDO mcopy -i "$EFI_IMG" "$REFIND_SHARE_DIR/drivers_x64/"*iso9660*.efi ::/EFI/BOOT/drivers_x64/ 2>/dev/null || true
    $SUDO mcopy -i "$EFI_IMG" "$REFIND_CONF_TMP" ::/EFI/BOOT/refind.conf
    $SUDO mcopy -s -i "$EFI_IMG" "$REFIND_SHARE_DIR/icons"/* ::/EFI/BOOT/icons/
    $SUDO mmd -i "$EFI_IMG" ::/EFI/BOOT/themes/rEFInd-Regular-Dark
    $SUDO mcopy -s -i "$EFI_IMG" "$REFIND_THEME_DIR_TMP"/* ::/EFI/BOOT/themes/rEFInd-Regular-Dark/
    
    # Copy kernels and initrds directly to the efi.img FAT volume using mtools
    if [ "${LIGHTWEIGHT_LIVE:-false}" != "true" ]; then
        $SUDO mcopy -i "$EFI_IMG" "$ISO_STAGING/live/vmlinuz" ::/EFI/BOOT/vmlinuz
        $SUDO mcopy -i "$EFI_IMG" "$ISO_STAGING/live/initrd" ::/EFI/BOOT/initrd
    fi
    if [ -f "$ISO_STAGING/recovery/vmlinuz-recovery" ]; then
        $SUDO mcopy -i "$EFI_IMG" "$ISO_STAGING/recovery/vmlinuz-recovery" ::/EFI/BOOT/vmlinuz-recovery
    fi
    if [ -f "$ISO_STAGING/recovery/initramfs-recovery.img" ]; then
        $SUDO mcopy -i "$EFI_IMG" "$ISO_STAGING/recovery/initramfs-recovery.img" ::/EFI/BOOT/initramfs-recovery.img
    fi

    # Cleanup temp build files
    $SUDO rm -f "$REFIND_CONF_TMP"
    $SUDO rm -f "$REFIND_MINIMAL_CONF_TMP"
    $SUDO rm -rf "$REFIND_THEME_DIR_TMP"

    # --------------------------------------------------------------------------
    # Secure Boot chain for rEFInd: shim -> grubx64.efi (signed rEFInd) + MOK
    # Cadena de Secure Boot para rEFInd: shim -> grubx64.efi (rEFInd firmado) + MOK
    # --------------------------------------------------------------------------
    # shim always verifies grubx64.efi (rEFInd signed with the Pulsar MOK key).
    # On first boot the user enrolls Pulsar's public key once (refind.cer) via
    # MokManager. If no signed shim or no MOK key is available, we fall back to
    # a plain rEFInd ISO that boots only with Secure Boot disabled.
    # shim siempre verifica grubx64.efi (rEFInd firmado con la MOK de Pulsar).
    # En el primer arranque el usuario enrola la clave pública una sola vez
    # (refind.cer) vía MokManager. Sin shim firmado o sin clave MOK, la ISO
    # queda sin Secure Boot.
    # --------------------------------------------------------------------------
    SECURE_BOOT_REFIND=false
    resolve_secure_boot_bins
    SB_MOK_KEY="$ISO_DIR/assets/secureboot/pulsar-mok.key"
    SB_MOK_CRT="$ISO_DIR/assets/secureboot/pulsar-mok.crt"
    SB_MOK_CER="$ISO_DIR/assets/secureboot/pulsar-mok.cer"

    if [ -n "$SHIM_SIGNED" ] && [ -n "$MM_SIGNED" ] && \
       [ -f "$SB_MOK_KEY" ] && [ -f "$SB_MOK_CRT" ] && [ -f "$SB_MOK_CER" ]; then
        if ! command -v sbsign >/dev/null 2>&1; then
            echo "❌ Secure Boot para rEFInd requiere 'sbsign' (paquete sbsigntool) en el host."
            echo "   / Secure Boot for rEFInd requires 'sbsign' (sbsigntool package) on the host."
            exit 1
        fi
        echo "🔒 Cadena Secure Boot rEFInd activada: shim -> grubx64.efi (rEFInd firmado con la MOK de Pulsar)."
        echo "   -> Shim: $SHIM_SIGNED"
        echo "   -> MokManager: $MM_SIGNED"
        echo "   -> Clave MOK: $SB_MOK_CER (se enrola como refind.cer desde MokManager)"

        # 1) Sign rEFInd and install it as grubx64.efi (the binary shim launches).
        #    Firmar rEFInd y colocarlo como grubx64.efi (el binario que lanza shim).
        $SUDO sbsign --key "$SB_MOK_KEY" --cert "$SB_MOK_CRT" \
            --output "$ISO_STAGING/EFI/BOOT/grubx64.efi" \
            "$REFIND_SHARE_DIR/refind_x64.efi" 2>/dev/null || exit 1

        # 2) shim as bootx64.efi plus MokManager (mmx64.efi) in the same directory.
        #    shim como bootx64.efi y MokManager (mmx64.efi) en el mismo directorio.
        $SUDO cp -f "$SHIM_SIGNED" "$ISO_STAGING/EFI/BOOT/bootx64.efi"
        $SUDO cp -f "$MM_SIGNED"   "$ISO_STAGING/EFI/BOOT/mmx64.efi"

        # 3) Public MOK certificate in DER format for MokManager "Enroll key from disk".
        #    Certificado público MOK en formato DER para "Enroll key from disk".
        $SUDO cp -f "$SB_MOK_CER" "$ISO_STAGING/EFI/BOOT/refind.cer"

        # 4) Sign the live kernels: rEFInd loads them as EFI stub images and the
        #    firmware checks their signature while Secure Boot is active.
        #    Firmar los kernels live: rEFInd los carga como imagen EFI y el
        #    firmware verifica su firma con Secure Boot activo.
        for k in vmlinuz vmlinuz-recovery; do
            if [ -f "$ISO_STAGING/EFI/BOOT/$k" ]; then
                $SUDO sbsign --key "$SB_MOK_KEY" --cert "$SB_MOK_CRT" \
                    --output "$ISO_STAGING/EFI/BOOT/$k.signed" \
                    "$ISO_STAGING/EFI/BOOT/$k" 2>/dev/null || exit 1
                $SUDO mv -f "$ISO_STAGING/EFI/BOOT/$k.signed" "$ISO_STAGING/EFI/BOOT/$k"
            fi
        done

        # 5) Mirror the signed chain into efi.img (the FAT ESP the firmware boots
        #    on hybrid ISOs). / Espejar la cadena firmada dentro de efi.img (ESP FAT).
        $SUDO mcopy -o -i "$EFI_IMG" "$ISO_STAGING/EFI/BOOT/bootx64.efi" ::/EFI/BOOT/bootx64.efi
        $SUDO mcopy -o -i "$EFI_IMG" "$ISO_STAGING/EFI/BOOT/grubx64.efi" ::/EFI/BOOT/grubx64.efi
        $SUDO mcopy -o -i "$EFI_IMG" "$ISO_STAGING/EFI/BOOT/mmx64.efi" ::/EFI/BOOT/mmx64.efi
        $SUDO mcopy -o -i "$EFI_IMG" "$ISO_STAGING/EFI/BOOT/refind.cer" ::/EFI/BOOT/refind.cer
        for k in vmlinuz vmlinuz-recovery; do
            if [ -f "$ISO_STAGING/EFI/BOOT/$k" ]; then
                $SUDO mcopy -o -i "$EFI_IMG" "$ISO_STAGING/EFI/BOOT/$k" ::/EFI/BOOT/$k
            fi
        done
        SECURE_BOOT_REFIND=true
    else
        echo "⚠️ Sin binarios de Secure Boot o clave MOK: la ISO rEFInd solo arrancará con Secure Boot desactivado."
        echo "   / No Secure Boot binaries or MOK key found: this rEFInd ISO will only boot with Secure Boot disabled."
        echo "   Proporciona ISO/assets/secureboot/{shimx64.efi,mmx64.efi,pulsar-mok.key,pulsar-mok.crt,pulsar-mok.cer}"
    fi

    # Copy the custom GRUB theme to the ISO staging directory for Ventoy compatibility
    echo "🎨 Preparando tema limpio de GRUB para Ventoy..."
    $SUDO rm -rf "$ISO_STAGING/boot/grub/themes/Particle-circle-window"
    $SUDO mkdir -p "$ISO_STAGING/boot/grub/themes/Particle-circle-window"

    TMP_GRUB_STAGE="/tmp/iso-grub-theme-stage-ventoy-${VARIANT_NAME}-${BOOTLOADER}-$$"
    $SUDO rm -rf "$TMP_GRUB_STAGE"
    mkdir -p "$TMP_GRUB_STAGE"
    git clone --depth=1 "https://github.com/Inled-Pulsar-OS/grub.theme" "$TMP_GRUB_STAGE/theme" >/dev/null 2>&1 || true

    if [ -f "$TMP_GRUB_STAGE/theme/generate.sh" ]; then
        (cd "$TMP_GRUB_STAGE/theme" && ./generate.sh -d "$ISO_STAGING/boot/grub/themes" -t window -s 1080p >/dev/null 2>&1 || true)
    fi

    # Fondo de GRUB: wallpaper por defecto ya desenfocado y a 1920x1080
    # (generado por PKG/pulsaros-grub/make-grub-background.sh; GRUB no desenfoca).
    GRUB_BG_SRC="$SCRIPT_DIR/../PKG/pulsaros-grub/usr/share/pulsaros-grub/background.jpg"
    if [ ! -f "$GRUB_BG_SRC" ] && [ -x "$SCRIPT_DIR/../PKG/pulsaros-grub/make-grub-background.sh" ]; then
        "$SCRIPT_DIR/../PKG/pulsaros-grub/make-grub-background.sh" || true
    fi
    if [ ! -f "$GRUB_BG_SRC" ]; then
        # CI has no PKG checkout: take the background from the published pulsaros-grub package.
        GRUB_BG_SRC="$(mktemp --suffix=.jpg)"
        "$SCRIPT_DIR/fetch-from-apt.sh" pulsaros-grub "$BRANCH" usr/share/pulsaros-grub/background.jpg "$GRUB_BG_SRC" || rm -f "$GRUB_BG_SRC"
    fi
    if [ -s "$GRUB_BG_SRC" ]; then
        $SUDO cp -f "$GRUB_BG_SRC" "$ISO_STAGING/boot/grub/themes/Particle-circle-window/background.jpg"
    else
        echo "⚠️  GRUB background not found (PKG checkout nor apt.inled.es)"
    fi

    # Purge any overlay assets (window.png, sidebar.png, info.png)
    $SUDO rm -f "$ISO_STAGING/boot/grub/themes/Particle-circle-window/info.png" \
                "$ISO_STAGING/boot/grub/themes/Particle-circle-window/window.png" \
                "$ISO_STAGING/boot/grub/themes/Particle-circle-window/sidebar.png"

    # Remove all icons for Live ISO
    $SUDO rm -rf "$ISO_STAGING/boot/grub/themes/Particle-circle-window/icons"
    $SUDO mkdir -p "$ISO_STAGING/boot/grub/themes/Particle-circle-window/icons"

    # Enforce icon-free and wide menu settings in theme.txt
    if [ -f "$ISO_STAGING/boot/grub/themes/Particle-circle-window/theme.txt" ]; then
        $SUDO sed -i '/\+ image {/,/}/d' "$ISO_STAGING/boot/grub/themes/Particle-circle-window/theme.txt"
        $SUDO sed -i 's/icon_width = .*/icon_width = 0/' "$ISO_STAGING/boot/grub/themes/Particle-circle-window/theme.txt"
        $SUDO sed -i 's/icon_height = .*/icon_height = 0/' "$ISO_STAGING/boot/grub/themes/Particle-circle-window/theme.txt"
        $SUDO sed -i 's/item_icon_space = .*/item_icon_space = 0/' "$ISO_STAGING/boot/grub/themes/Particle-circle-window/theme.txt"
        $SUDO sed -i 's/width = .*/width = 65%/' "$ISO_STAGING/boot/grub/themes/Particle-circle-window/theme.txt"
    fi

    if [ -d "$TMP_GRUB_STAGE/theme/common" ]; then
        $SUDO cp -f "$TMP_GRUB_STAGE/theme/common"/*.pf2 "$ISO_STAGING/boot/grub/themes/Particle-circle-window/" 2>/dev/null || true
    fi
    $SUDO rm -rf "$TMP_GRUB_STAGE"
    # Copy unicode.pf2 for Ventoy's GRUB menus
    $SUDO mkdir -p "$ISO_STAGING/boot/grub/fonts"
    if [ -f "/usr/share/grub/unicode.pf2" ]; then
        $SUDO cp "/usr/share/grub/unicode.pf2" "$ISO_STAGING/boot/grub/fonts/"
    elif [ -f "$ROOTFS_TARGET/usr/share/grub/unicode.pf2" ]; then
        $SUDO cp "$ROOTFS_TARGET/usr/share/grub/unicode.pf2" "$ISO_STAGING/boot/grub/fonts/"
    fi

    # Create GRUB loopback configuration for Ventoy compatibility
    echo "⚙️ Creando el menú de arranque loopback.cfg para Ventoy... / Creating loopback.cfg for Ventoy..."
    generate_loopback_cfg "$ISO_STAGING/boot/grub/loopback.cfg"


    VER_SUFFIX=""
    if [ -n "$PULSAR_VERSION" ]; then
        VER_SUFFIX="-${PULSAR_VERSION}"
    fi

    if $WITH_NVIDIA; then
        ISO_OUTPUT="$BUILD_DIR/pulsaros-${BRANCH}-${DISTRO}-refind${VER_SUFFIX}-nvidia.iso"
    else
        ISO_OUTPUT="$BUILD_DIR/pulsaros-${BRANCH}-${DISTRO}-refind${VER_SUFFIX}.iso"
    fi
    $SUDO rm -f "$ISO_OUTPUT"
    echo "💿 Generando archivo ISO rEFInd en / Generating rEFInd ISO file at: $ISO_OUTPUT..."
    # Add a hybrid MBR so the ISO is a valid disk image: balenaEtcher requires it
    # and direct USB flashing (dd) needs it for UEFI to find the GPT ESP partition.
    # grub-mkrescue uses boot_hybrid.img; fall back to the syslinux isohdpfx.bin.
    # Añadir un MBR híbrido para que la ISO sea una imagen de disco válida: lo exige
    # balenaEtcher y el volcado con dd (UEFI arranca desde la partición GPT ESP).
    HYBRID_MBR=""
    for mbr in \
        "/usr/lib/grub/i386-pc/boot_hybrid.img" \
        "/usr/lib/ISOLINUX/isohdpfx.bin" \
        "/usr/lib/syslinux/mbr/isohdpfx.bin"; do
        if [ -f "$mbr" ]; then
            HYBRID_MBR="$mbr"
            break
        fi
    done
    if [ -z "$HYBRID_MBR" ]; then
        echo "❌ Error: No se encontró un template MBR híbrido (boot_hybrid.img de GRUB o isohdpfx.bin de syslinux). Instala 'grub' o 'syslinux' en el host."
        exit 1
    fi
    $SUDO xorriso -as mkisofs \
      -iso-level 3 \
      -o "$ISO_OUTPUT" \
      -J -R -V "PULSAR_ISO" \
      -isohybrid-mbr "$HYBRID_MBR" \
      -eltorito-alt-boot \
      -e "boot/efi.img" \
      -no-emul-boot \
      -isohybrid-gpt-basdat \
      "$ISO_STAGING"

    if $SECURE_BOOT_REFIND; then
        echo "🔒 ISO rEFInd con cadena Secure Boot completada."
        echo "   En máquinas con Secure Boot, al primer arranque shim abre MokManager:"
        echo "   'Enroll key from disk' -> EFI/BOOT/refind.cer -> Reboot."
        echo "   / First boot on Secure Boot machines: MokManager -> 'Enroll key"
        echo "   from disk' -> EFI/BOOT/refind.cer -> Reboot."
    fi
fi

BUILD_END_TS=$(date '+%Y-%m-%d %H:%M:%S')
BUILD_END_EPOCH=$(date +%s)
ELAPSED=$((BUILD_END_EPOCH - BUILD_START_EPOCH))
ELAPSED_FMT=$(printf '%02dh %02dm %02ds' $((ELAPSED/3600)) $(((ELAPSED%3600)/60)) $((ELAPSED%60)))

echo "=============================================================================="
echo "🎉 Pulsar OS ISO ($BOOTLOADER) generated successfully!"
echo "📍 Location: $ISO_OUTPUT"
echo "🕐 Build started at: $BUILD_START_TS"
echo "🕓 Build finished at: $BUILD_END_TS"
echo "⏱️  Total build time: $ELAPSED_FMT"
echo "=============================================================================="
