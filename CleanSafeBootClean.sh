#!/bin/bash

set -euo pipefail

LOGFILE="/var/log/safe-kernel-cleaner-$(date +%Y%m%d%H%M%S).log"
touch "$LOGFILE"
exec > >(tee -a "$LOGFILE") 2>&1

echo "==== SAFE KERNEL CLEANER STARTED ===="

CURRENT_KERNEL=$(uname -r)
echo "[INFO] Running kernel: $CURRENT_KERNEL"

# Detect distro
if [[ -f /etc/os-release ]]; then
    . /etc/os-release
    DISTRO=$ID
else
    echo "[ERROR] Cannot determine Linux distribution!"
    exit 1
fi

# Get installed kernels
if [[ "$DISTRO" =~ ^(rhel|centos|rocky|almalinux|fedora)$ ]]; then
    INSTALLED_KERNELS=($(rpm -q kernel | sed 's/kernel-//g' | sort -V))
elif [[ "$DISTRO" =~ ^(debian|ubuntu|linuxmint|pop)$ ]]; then
    INSTALLED_KERNELS=($(dpkg --list | grep -Po 'linux-image-[0-9.]*-[a-z]*' | sed 's/linux-image-//g' | sort -V))
else
    echo "[ERROR] Unsupported distribution: $DISTRO"
    exit 1
fi

echo "[INFO] Installed kernels: ${INSTALLED_KERNELS[*]}"

# Determine newest and oldest
OLDEST_KERNEL=${INSTALLED_KERNELS[0]}
NEWEST_KERNEL=${INSTALLED_KERNELS[-1]}

echo "[INFO] Keeping oldest: $OLDEST_KERNEL"
echo "[INFO] Keeping newest: $NEWEST_KERNEL"

# Kernels to keep
KEEP_KERNELS=("$CURRENT_KERNEL" "$OLDEST_KERNEL" "$NEWEST_KERNEL")

# Filter kernels for deletion
DELETE_KERNELS=()
for K in "${INSTALLED_KERNELS[@]}"; do
    if [[ ! " ${KEEP_KERNELS[*]} " =~ " $K " ]]; then
        DELETE_KERNELS+=("$K")
    fi
done

if [[ ${#DELETE_KERNELS[@]} -eq 0 ]]; then
    echo "[INFO] No kernels to remove. Exiting."
    exit 0
fi

echo "[INFO] Kernels marked for removal:"
printf '%s\n' "${DELETE_KERNELS[@]}"

confirm_removal() {
    echo
    read -rp "[CONFIRM] Do you want to remove the listed kernels and their files? [y/N]: " ans
    [[ "$ans" =~ ^[Yy]$ ]]
}

if confirm_removal; then
    for K in "${DELETE_KERNELS[@]}"; do
        echo "[INFO] Processing kernel $K"

        # Validate associated files exist
        INITRAMFS="/boot/initramfs-${K}.img"
        VMLINUZ="/boot/vmlinuz-${K}"
        MODULES="/lib/modules/${K}"

        MISSING=0
        for f in "$INITRAMFS" "$VMLINUZ" "$MODULES"; do
            if [[ ! -e "$f" ]]; then
                echo "[WARN] Missing: $f"
                MISSING=1
            fi
        done

        if [[ $MISSING -eq 1 ]]; then
            echo "[SKIP] Incomplete set for kernel $K. Skipping."
            continue
        fi

        # Remove kernel package
        if [[ "$DISTRO" =~ ^(rhel|centos|rocky|almalinux|fedora)$ ]]; then
            sudo dnf remove -y "kernel-$K"
        else
            sudo apt-get purge -y "linux-image-$K"
        fi

        # Double-check file removal
        for f in "$INITRAMFS" "$VMLINUZ"; do
            if [[ -e "$f" ]]; then
                echo "[INFO] Deleting leftover file: $f"
                rm -f "$f"
            fi
        done

        if [[ -d "$MODULES" ]]; then
            echo "[INFO] Deleting leftover modules: $MODULES"
            rm -rf "$MODULES"
        fi

        echo "[SUCCESS] Kernel $K fully removed."
    done
else
    echo "[INFO] Removal aborted by user."
    exit 0
fi

echo "[INFO] Cleaning package manager cache..."
if [[ "$DISTRO" =~ ^(rhel|centos|rocky|almalinux|fedora)$ ]]; then
    dnf clean all
else
    apt-get autoremove -y
    apt-get clean
fi

echo "[INFO] Final /boot usage:"
df -h /boot

echo "==== CLEANUP COMPLETE ===="
