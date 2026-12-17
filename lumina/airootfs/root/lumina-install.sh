#!/bin/bash
set -uo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Root privileges are required to run the Lumina Server installer."
    exit 1
fi

# ==============================================================================
# LUMINA OS SERVER - NATIVE INSTALLER (Hybrid UEFI/BIOS)
# Architecture: Btrfs (+ optional LUKS2 & zram) + systemd-boot/GRUB
# ==============================================================================

TITLE="Lumina Server Setup"
LOG_FILE="/var/log/lumina_install.log"
FAIL_FLAG="/tmp/lumina_install.failed"

: > "$LOG_FILE"
rm -f "$FAIL_FLAG"

# Suppress kernel console messages so they do not overwrite the whiptail TUI
ORIG_PRINTK_LEVEL=""
if [ -r /proc/sys/kernel/printk ]; then
    ORIG_PRINTK_LEVEL=$(awk '{print $1}' /proc/sys/kernel/printk 2>/dev/null || true)
    dmesg -n 1 2>/dev/null || true
fi
restore_console() {
    if [ -n "$ORIG_PRINTK_LEVEL" ]; then
        dmesg -n "$ORIG_PRINTK_LEVEL" 2>/dev/null || true
    fi
}
trap restore_console EXIT

exit_on_cancel() {
    if [ "$1" -ne 0 ]; then
        clear
        echo "Installation canceled by the user. Returning to terminal."
        exit 1
    fi
}

# ------------------------------------------------------------------------------
# STEP 1: WELCOME & BOOT MODE DETECTION
# ------------------------------------------------------------------------------
if [ -d "/sys/firmware/efi/efivars" ]; then
    BOOT_MODE="uefi"
    BOOT_MSG="Boot Mode: UEFI (systemd-boot will be installed)"
else
    BOOT_MODE="bios"
    BOOT_MSG="Boot Mode: Legacy BIOS (GRUB will be installed)"
fi

whiptail --title "$TITLE" --msgbox "Welcome to the Lumina Server native installer!\n\n$BOOT_MSG\n\nThis wizard will guide you step by step to configure your infrastructure." 14 65
exit_on_cancel $?

# ------------------------------------------------------------------------------
# STEP 2: NETWORK CONFIGURATION & VALIDATION
# ------------------------------------------------------------------------------
check_internet() {
    {
        echo "--- [NET] Connectivity check ($(date -Iseconds)) ---"
        ip -br addr 2>&1 || true
    } >> "$LOG_FILE"

    if timeout 6 curl -fsSI --connect-timeout 4 --max-time 5 https://repo.luminalinux.org/lumina.db >/dev/null 2>> "$LOG_FILE"; then
        echo "[NET] OK via https://repo.luminalinux.org/lumina.db" >> "$LOG_FILE"
        return 0
    fi
    if timeout 6 curl -fsSI --connect-timeout 4 --max-time 5 http://ping.archlinux.org/nm-check.txt >/dev/null 2>> "$LOG_FILE"; then
        echo "[NET] OK via http://ping.archlinux.org/nm-check.txt" >> "$LOG_FILE"
        return 0
    fi
    if timeout 4 ping -4 -c 1 -W 3 archlinux.org >/dev/null 2>> "$LOG_FILE" \
        || timeout 4 ping -6 -c 1 -W 3 archlinux.org >/dev/null 2>> "$LOG_FILE"; then
        echo "[NET] OK via ping archlinux.org" >> "$LOG_FILE"
        return 0
    fi

    echo "[NET] All connectivity checks failed." >> "$LOG_FILE"
    return 1
}

whiptail --title "$TITLE - Network" --infobox "Waiting for NetworkManager..." 8 50
nm-online -q -t 5 >/dev/null 2>&1 || true

while true; do
    whiptail --title "$TITLE - Network" --infobox "Checking current network status..." 8 50
    if check_internet; then
        NET_OK=true
        NET_STATUS="Internet connection DETECTED."
    else
        NET_OK=false
        NET_STATUS="NO internet connection detected."
    fi

    if whiptail --title "$TITLE - Network Configuration" --yesno "Status: $NET_STATUS\n\nDo you want to manually configure the network now?\n(Highly recommended to set a Static IP for servers)" 12 65; then
        nmtui
        whiptail --title "$TITLE - Network" --infobox "Applying network configuration..." 8 50
        nm-online -q -t 8 >/dev/null 2>&1 || sleep 2
        NET_OK=false
    fi

    if [ "$NET_OK" = true ]; then
        break
    fi

    whiptail --title "$TITLE - Network" --infobox "Validating connection for package download..." 8 50
    if check_internet; then
        break
    fi

    NET_DIAG=$(nmcli -t -f DEVICE,TYPE,STATE dev status 2>/dev/null | grep -v ':loopback:' | head -n 3 | tr '\n' ' ' || true)
    if ! whiptail --title "$TITLE - Network Error" --yesno "No internet connection available. Pacstrap cannot download packages.\n\nInterfaces: ${NET_DIAG:-none}\nDetails logged to: $LOG_FILE\n\nDo you want to go back and configure the network again?" 14 68; then
        clear
        exit 1
    fi
done

# ------------------------------------------------------------------------------
# STEP 3: KEYBOARD, LOCALE, TIMEZONE, KERNEL, SWAP, SNAPSHOTS & ENCRYPTION
# ------------------------------------------------------------------------------
while true; do
    KEYMAP=$(whiptail --title "$TITLE - Keyboard" --menu "Select your physical keyboard layout:" 19 65 10 \
        "us" "English (US)" \
        "la-latin1" "Spanish (Latin America)" \
        "es" "Spanish (Spain)" \
        "uk" "English (UK)" \
        "br-abnt2" "Portuguese (Brazil ABNT2)" \
        "pt-latin1" "Portuguese (Portugal)" \
        "fr-latin1" "French" \
        "de-latin1" "German" \
        "it" "Italian" \
        "__other__" "Browse all available keyboard layouts..." \
        3>&1 1>&2 2>&3)
    exit_on_cancel $?

    if [ "$KEYMAP" = "__other__" ]; then
        declare -a ALL_KEYMAPS=()
        while IFS= read -r km; do
            [ -n "$km" ] && ALL_KEYMAPS+=("$km" "")
        done < <(find /usr/share/kbd/keymaps -type f -name '*.map.gz' -printf '%f\n' | sed 's/\.map\.gz$//' | sort -u)

        KEYMAP=$(whiptail --title "$TITLE - All Keyboards" --menu "Select a keyboard layout:" 22 65 14 "${ALL_KEYMAPS[@]}" 3>&1 1>&2 2>&3)
        [ $? -ne 0 ] && continue
    fi

    if loadkeys "$KEYMAP" >> "$LOG_FILE" 2>&1; then
        break
    else
        whiptail --title "Error" --msgbox "Could not load keymap '$KEYMAP'. Please choose another." 10 55
    fi
done

while true; do
    LOCALE=$(whiptail --title "$TITLE - Locale" --menu "Select the system locale (language & formatting):" 19 65 10 \
        "en_US.UTF-8" "English (US) — Recommended for servers" \
        "es_MX.UTF-8" "Spanish (Mexico)" \
        "es_ES.UTF-8" "Spanish (Spain)" \
        "es_AR.UTF-8" "Spanish (Argentina)" \
        "es_CO.UTF-8" "Spanish (Colombia)" \
        "es_CL.UTF-8" "Spanish (Chile)" \
        "pt_BR.UTF-8" "Portuguese (Brazil)" \
        "pt_PT.UTF-8" "Portuguese (Portugal)" \
        "fr_FR.UTF-8" "French (France)" \
        "de_DE.UTF-8" "German (Germany)" \
        "__other__" "Browse all UTF-8 locales..." \
        3>&1 1>&2 2>&3)
    exit_on_cancel $?

    if [ "$LOCALE" = "__other__" ]; then
        declare -a ALL_LOCALES=()
        while IFS= read -r loc; do
            [ -n "$loc" ] && ALL_LOCALES+=("$loc" "")
        done < <(grep -E '^[a-z]{2,3}_[A-Z]{2}\.UTF-8 UTF-8$' /usr/share/i18n/SUPPORTED 2>/dev/null | awk '{print $1}' | sort -u)

        if [ ${#ALL_LOCALES[@]} -eq 0 ]; then
            LOCALE=$(whiptail --title "$TITLE - Custom Locale" --inputbox "Enter UTF-8 locale (e.g. en_US.UTF-8):" 10 55 "en_US.UTF-8" 3>&1 1>&2 2>&3)
            [ $? -ne 0 ] && continue
        else
            LOCALE=$(whiptail --title "$TITLE - All UTF-8 Locales" --menu "Select a UTF-8 locale:" 22 65 14 "${ALL_LOCALES[@]}" 3>&1 1>&2 2>&3)
            [ $? -ne 0 ] && continue
        fi
    fi

    [ -n "$LOCALE" ] && break
done

while true; do
    TZ_REGION=$(whiptail --title "$TITLE - Timezone (Region)" --menu "Select your timezone region:" 18 65 10 \
        "UTC" "Coordinated Universal Time (Recommended for servers)" \
        "America" "Americas" \
        "Europe" "Europe" \
        "Asia" "Asia" \
        "Africa" "Africa" \
        "Atlantic" "Atlantic" \
        "Australia" "Australia" \
        "Pacific" "Pacific" \
        "Indian" "Indian Ocean" \
        "Antarctica" "Antarctica" \
        3>&1 1>&2 2>&3)
    exit_on_cancel $?

    if [ "$TZ_REGION" = "UTC" ]; then
        TIMEZONE="UTC"
        break
    fi

    declare -a TZ_CITIES=()
    while IFS= read -r city; do
        [ -n "$city" ] && TZ_CITIES+=("$city" "")
    done < <(find "/usr/share/zoneinfo/$TZ_REGION" -type f -printf '%P\n' 2>/dev/null | sort)

    if [ ${#TZ_CITIES[@]} -eq 0 ]; then
        whiptail --title "Error" --msgbox "No cities found under region '$TZ_REGION'." 10 55
        continue
    fi

    TZ_CITY=$(whiptail --title "$TITLE - Timezone ($TZ_REGION)" --menu "Select your city/zone in $TZ_REGION:" 22 65 14 "${TZ_CITIES[@]}" 3>&1 1>&2 2>&3)
    [ $? -ne 0 ] && continue

    if [ -f "/usr/share/zoneinfo/$TZ_REGION/$TZ_CITY" ]; then
        TIMEZONE="$TZ_REGION/$TZ_CITY"
        break
    fi
done

KERNEL_PKG=$(whiptail --title "$TITLE - Kernel" --menu "Select the kernel to install:" 15 65 3 \
    "linux-lts" "LTS Kernel (Stable & Recommended for servers)" \
    "linux" "Standard Arch Linux Kernel" \
    "linux-hardened" "Hardened Kernel (Advanced Security)" \
    3>&1 1>&2 2>&3)
exit_on_cancel $?

SWAP_MODE=$(whiptail --title "$TITLE - Swap" --menu "Select swap configuration:" 14 65 2 \
    "zram" "Compressed RAM Swap via zram (Recommended)" \
    "none" "No swap" \
    3>&1 1>&2 2>&3)
exit_on_cancel $?

if whiptail --title "Lumina Server - Snapshots" --yesno \
   "Would you like to enable BTRFS Snapshots (Snapper)?" 10 60; then
    ENABLE_SNAPSHOTS="true"
else
    ENABLE_SNAPSHOTS="false"
fi

LUKS_PASS1=""
if whiptail --title "Lumina Server - Disk Encryption" --defaultno --yesno \
   "Would you like to encrypt the root filesystem with LUKS2?\n\n(Note: You will need to enter the passphrase on every boot.)" 12 65; then
    ENABLE_LUKS="true"
    while true; do
        LUKS_PASS1=$(whiptail --title "$TITLE - LUKS2 Passphrase" --passwordbox "Enter the disk encryption passphrase:" 10 55 3>&1 1>&2 2>&3)
        exit_on_cancel $?
        if [ -z "$LUKS_PASS1" ]; then
            whiptail --title "Error" --msgbox "Passphrase cannot be empty." 10 50
            continue
        fi
        LUKS_PASS2=$(whiptail --title "$TITLE - Confirm LUKS2" --passwordbox "Confirm the disk encryption passphrase:" 10 55 3>&1 1>&2 2>&3)
        exit_on_cancel $?
        if [ "$LUKS_PASS1" = "$LUKS_PASS2" ]; then
            break
        else
            whiptail --title "Error" --msgbox "Passphrases do not match. Please try again." 10 50
        fi
    done
else
    ENABLE_LUKS="false"
fi

# ------------------------------------------------------------------------------
# STEP 4: SYSTEM IDENTITY & ROOT ACCOUNT POLICY
# ------------------------------------------------------------------------------
while true; do
    HOSTNAME=$(whiptail --title "$TITLE - Hostname" --inputbox "Enter the server hostname:" 10 55 "lumina-server" 3>&1 1>&2 2>&3)
    exit_on_cancel $?
    if [[ "$HOSTNAME" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]; then
        break
    else
        whiptail --title "Invalid Hostname" --msgbox "Hostname must use only letters, digits, and hyphens (not starting/ending with a hyphen)." 10 55
    fi
done

while true; do
    USERNAME=$(whiptail --title "$TITLE - User" --inputbox "Enter the administrator username (lowercase):" 10 55 "" 3>&1 1>&2 2>&3)
    exit_on_cancel $?
    if [[ "$USERNAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] && [ "$USERNAME" != "root" ]; then
        break
    else
        whiptail --title "Invalid Username" --msgbox "Username cannot be empty or 'root', and must match [a-z_][a-z0-9_-]*." 10 55
    fi
done

while true; do
    USER_PASS1=$(whiptail --title "$TITLE - Password" --passwordbox "Enter the password for $USERNAME:" 10 55 3>&1 1>&2 2>&3)
    exit_on_cancel $?
    if [ -z "$USER_PASS1" ]; then
        whiptail --title "Error" --msgbox "Password cannot be empty. Please try again." 10 50
        continue
    fi
    USER_PASS2=$(whiptail --title "$TITLE - Confirm" --passwordbox "Confirm the password for $USERNAME:" 10 55 3>&1 1>&2 2>&3)
    exit_on_cancel $?
    if [ "$USER_PASS1" = "$USER_PASS2" ]; then
        break
    else
        whiptail --title "Error" --msgbox "Passwords do not match. Please try again." 10 50
    fi
done

ROOT_MODE=$(whiptail --title "$TITLE - Root Account" --menu "How should the root account be configured?" 15 68 3 \
    "lock" "Lock direct root login (Recommended — use sudo via $USERNAME)" \
    "custom" "Set a separate password for root" \
    "same" "Use the same password as $USERNAME" \
    3>&1 1>&2 2>&3)
exit_on_cancel $?

ROOT_PASS1=""
if [ "$ROOT_MODE" = "custom" ]; then
    while true; do
        ROOT_PASS1=$(whiptail --title "$TITLE - Root Password" --passwordbox "Enter the password for root:" 10 55 3>&1 1>&2 2>&3)
        exit_on_cancel $?
        if [ -z "$ROOT_PASS1" ]; then
            whiptail --title "Error" --msgbox "Root password cannot be empty." 10 50
            continue
        fi
        ROOT_PASS2=$(whiptail --title "$TITLE - Confirm Root" --passwordbox "Confirm the password for root:" 10 55 3>&1 1>&2 2>&3)
        exit_on_cancel $?
        if [ "$ROOT_PASS1" = "$ROOT_PASS2" ]; then
            break
        else
            whiptail --title "Error" --msgbox "Passwords do not match. Please try again." 10 50
        fi
    done
elif [ "$ROOT_MODE" = "same" ]; then
    ROOT_PASS1="$USER_PASS1"
fi

# ------------------------------------------------------------------------------
# STEP 5: DISK SELECTION (excluding live USB boot device)
# ------------------------------------------------------------------------------
LIVE_SRC=$(findmnt -no SOURCE /run/archiso/bootmnt 2>/dev/null || true)
LIVE_DISK=""
if [ -n "$LIVE_SRC" ]; then
    LIVE_DISK=$(lsblk -no PKNAME "$LIVE_SRC" 2>/dev/null | head -n 1 || true)
    [ -z "$LIVE_DISK" ] && LIVE_DISK=$(basename "$LIVE_SRC")
fi

declare -a DISK_ARRAY=()
while read -r name size model; do
    [ -z "$name" ] && continue
    [ "$name" = "$LIVE_DISK" ] && continue
    DISK_ARRAY+=("/dev/$name" "$size - ${model:-Disk}")
done < <(lsblk -d -n -e 7,11 -o NAME,SIZE,MODEL)

if [ ${#DISK_ARRAY[@]} -eq 0 ]; then
    whiptail --title "$TITLE - Error" --msgbox "No installable disks were detected." 10 50
    clear
    exit 1
fi

TARGET_DISK=$(whiptail --title "$TITLE - Disk Selection" --menu "Select the target drive for Lumina OS (WARNING: ALL DATA WILL BE ERASED):" 15 68 5 "${DISK_ARRAY[@]}" 3>&1 1>&2 2>&3)
exit_on_cancel $?

whiptail --title "$TITLE - WARNING" --yesno "You selected $TARGET_DISK.\n\nAre you ABSOLUTELY sure? This will wipe the entire drive without recovery." 10 55
exit_on_cancel $?

whiptail --title "$TITLE - Summary" --yesno "Configuration complete. Review your details:\n\nBoot Mode: $BOOT_MODE\nKernel: $KERNEL_PKG\nSwap: $SWAP_MODE | Snapshots: $ENABLE_SNAPSHOTS | LUKS2: $ENABLE_LUKS\nKeyboard: $KEYMAP | Locale: $LOCALE\nTimezone: $TIMEZONE\nHostname: $HOSTNAME | User: $USERNAME (root: $ROOT_MODE)\nDisk: $TARGET_DISK\n\nDo you want to begin the unattended installation?" 21 70
exit_on_cancel $?

# ==============================================================================
# UNATTENDED INSTALLATION PHASE (PROGRESS BAR WITH REAL ERROR DETECTION)
# ==============================================================================

{
    set -euo pipefail
    trap 'echo "INSTALL_FAILED_AT_LINE_${LINENO}" > "$FAIL_FLAG"' ERR

    echo "XXX"
    echo "5"
    echo "Initiating disk partition scheme..."
    echo "XXX"

    umount -R /mnt >> "$LOG_FILE" 2>&1 || true
    cryptsetup close cryptroot >> "$LOG_FILE" 2>&1 || true
    wipefs -af "$TARGET_DISK" >> "$LOG_FILE" 2>&1 || true
    sgdisk -Z "$TARGET_DISK" >> "$LOG_FILE" 2>&1

    if [[ "$TARGET_DISK" == *"nvme"* ]] || [[ "$TARGET_DISK" == *"loop"* ]] || [[ "$TARGET_DISK" == *"mmcblk"* ]]; then
        PART_SUFFIX="p"
    else
        PART_SUFFIX=""
    fi

    BOOT_FS_PART=""
    if [ "$BOOT_MODE" = "uefi" ]; then
        sgdisk -n 1:0:+512M -t 1:ef00 -c 1:"EFI System" "$TARGET_DISK" >> "$LOG_FILE" 2>&1
        if [ "$ENABLE_LUKS" = "true" ]; then
            sgdisk -n 2:0:0 -t 2:8309 -c 2:"Lumina LUKS" "$TARGET_DISK" >> "$LOG_FILE" 2>&1
        else
            sgdisk -n 2:0:0 -t 2:8300 -c 2:"Lumina Root" "$TARGET_DISK" >> "$LOG_FILE" 2>&1
        fi
        BOOT_FS_PART="${TARGET_DISK}${PART_SUFFIX}1"
        ROOT_PART="${TARGET_DISK}${PART_SUFFIX}2"
    else
        sgdisk -n 1:0:+2M -t 1:ef02 -c 1:"BIOS Boot" "$TARGET_DISK" >> "$LOG_FILE" 2>&1
        if [ "$ENABLE_LUKS" = "true" ]; then
            # Separate unencrypted /boot so GRUB does not need to unlock LUKS2 Argon2id
            sgdisk -n 2:0:+512M -t 2:8300 -c 2:"Lumina Boot" "$TARGET_DISK" >> "$LOG_FILE" 2>&1
            sgdisk -n 3:0:0 -t 3:8309 -c 3:"Lumina LUKS" "$TARGET_DISK" >> "$LOG_FILE" 2>&1
            BOOT_FS_PART="${TARGET_DISK}${PART_SUFFIX}2"
            ROOT_PART="${TARGET_DISK}${PART_SUFFIX}3"
        else
            sgdisk -n 2:0:0 -t 2:8300 -c 2:"Lumina Root" "$TARGET_DISK" >> "$LOG_FILE" 2>&1
            ROOT_PART="${TARGET_DISK}${PART_SUFFIX}2"
        fi
    fi

    partprobe "$TARGET_DISK" >> "$LOG_FILE" 2>&1 || true
    udevadm settle >> "$LOG_FILE" 2>&1

    echo "XXX"
    echo "15"
    echo "Formatting filesystems and creating Btrfs subvolumes..."
    echo "XXX"

    if [ "$BOOT_MODE" = "uefi" ]; then
        mkfs.fat -F32 "$BOOT_FS_PART" >> "$LOG_FILE" 2>&1
    elif [ -n "$BOOT_FS_PART" ]; then
        mkfs.ext4 -F -L LUMINA_BOOT "$BOOT_FS_PART" >> "$LOG_FILE" 2>&1
    fi

    LUKS_UUID=""
    if [ "$ENABLE_LUKS" = "true" ]; then
        printf '%s' "$LUKS_PASS1" | cryptsetup luksFormat --type luks2 --batch-mode "$ROOT_PART" - >> "$LOG_FILE" 2>&1
        printf '%s' "$LUKS_PASS1" | cryptsetup open "$ROOT_PART" cryptroot - >> "$LOG_FILE" 2>&1
        LUKS_UUID=$(blkid -s UUID -o value "$ROOT_PART")
        FS_DEV="/dev/mapper/cryptroot"
    else
        FS_DEV="$ROOT_PART"
    fi

    mkfs.btrfs -f -L LUMINA "$FS_DEV" >> "$LOG_FILE" 2>&1

    mount -t btrfs "$FS_DEV" /mnt >> "$LOG_FILE" 2>&1
    btrfs subvolume create /mnt/@ >> "$LOG_FILE" 2>&1
    btrfs subvolume create /mnt/@home >> "$LOG_FILE" 2>&1
    btrfs subvolume create /mnt/@log >> "$LOG_FILE" 2>&1
    btrfs subvolume create /mnt/@pkg >> "$LOG_FILE" 2>&1

    if [ "$ENABLE_SNAPSHOTS" = "true" ]; then
        btrfs subvolume create /mnt/@snapshots >> "$LOG_FILE" 2>&1
    fi

    umount /mnt >> "$LOG_FILE" 2>&1

    echo "XXX"
    echo "25"
    echo "Mounting filesystems with optimized flags (ZSTD)..."
    echo "XXX"

    BTRFS_OPTS="defaults,noatime,compress=zstd,space_cache=v2,discard=async"
    mount -t btrfs -o "${BTRFS_OPTS},subvol=@" "$FS_DEV" /mnt >> "$LOG_FILE" 2>&1
    mkdir -p /mnt/{boot,home,var/log,var/cache/pacman/pkg}
    mount -t btrfs -o "${BTRFS_OPTS},subvol=@home" "$FS_DEV" /mnt/home >> "$LOG_FILE" 2>&1
    mount -t btrfs -o "${BTRFS_OPTS},subvol=@log" "$FS_DEV" /mnt/var/log >> "$LOG_FILE" 2>&1
    mount -t btrfs -o "${BTRFS_OPTS},subvol=@pkg" "$FS_DEV" /mnt/var/cache/pacman/pkg >> "$LOG_FILE" 2>&1

    if [ "$ENABLE_SNAPSHOTS" = "true" ]; then
        mkdir -p /mnt/.snapshots
        mount -t btrfs -o "${BTRFS_OPTS},subvol=@snapshots" "$FS_DEV" /mnt/.snapshots >> "$LOG_FILE" 2>&1
    fi

    if [ "$BOOT_MODE" = "uefi" ]; then
        mount -t vfat -o umask=0077 "$BOOT_FS_PART" /mnt/boot >> "$LOG_FILE" 2>&1
    elif [ -n "$BOOT_FS_PART" ]; then
        mount -t ext4 "$BOOT_FS_PART" /mnt/boot >> "$LOG_FILE" 2>&1
    fi

    echo "XXX"
    echo "35"
    echo "Syncing repositories and installing base system ($KERNEL_PKG)..."
    echo "Grab a coffee, this will take a moment..."
    echo "XXX"

    if [ ! -f /etc/pacman.d/gnupg/trustdb.gpg ]; then
        pacman-key --init >> "$LOG_FILE" 2>&1
    fi
    pacman-key --populate archlinux lumina >> "$LOG_FILE" 2>&1

    CORE_PACKAGES=(
        base
        "$KERNEL_PKG"
        "${KERNEL_PKG}-headers"
        linux-firmware
        btrfs-progs
        networkmanager
        nano
        sudo
        libnewt
    )
    if grep -q 'AuthenticAMD' /proc/cpuinfo 2>/dev/null; then
        CORE_PACKAGES+=(amd-ucode)
    elif grep -q 'GenuineIntel' /proc/cpuinfo 2>/dev/null; then
        CORE_PACKAGES+=(intel-ucode)
    fi
    if [ "$BOOT_MODE" = "bios" ]; then
        CORE_PACKAGES+=(grub)
    fi
    if [ "$ENABLE_SNAPSHOTS" = "true" ]; then
        CORE_PACKAGES+=(snapper snap-pac)
    fi
    if [ "$SWAP_MODE" = "zram" ]; then
        CORE_PACKAGES+=(zram-generator)
    fi
    if [ "$ENABLE_LUKS" = "true" ]; then
        CORE_PACKAGES+=(cryptsetup)
    fi

    pacstrap -K /mnt "${CORE_PACKAGES[@]}" >> "$LOG_FILE" 2>&1

    echo "XXX"
    echo "65"
    echo "Generating fstab and Pacman configuration..."
    echo "XXX"

    genfstab -U /mnt >> /mnt/etc/fstab 2>> "$LOG_FILE"

    cp /etc/pacman.conf /mnt/etc/pacman.conf
    mkdir -p /mnt/usr/share/pacman/keyrings /mnt/etc/pacman.d
    cp -a /usr/share/pacman/keyrings/lumina* /mnt/usr/share/pacman/keyrings/
    cp -a /etc/pacman.d/lumina-repos.conf /etc/pacman.d/mirrorlist.lumina /mnt/etc/pacman.d/
    chown -R root:root /mnt/usr/share/pacman/keyrings
    chmod 644 /mnt/usr/share/pacman/keyrings/lumina*

    # Preserve NetworkManager profiles (e.g. Static IPs configured via nmtui)
    if compgen -G "/etc/NetworkManager/system-connections/*" >/dev/null; then
        mkdir -p /mnt/etc/NetworkManager/system-connections
        cp -a /etc/NetworkManager/system-connections/* /mnt/etc/NetworkManager/system-connections/
        chown -R root:root /mnt/etc/NetworkManager/system-connections
        chmod 600 /mnt/etc/NetworkManager/system-connections/*
    fi

    echo "XXX"
    echo "75"
    echo "Installing role manager into the new system..."
    echo "XXX"

    mkdir -p /mnt/usr/local/bin
    install -m 755 /usr/local/bin/roleman /mnt/usr/local/bin/roleman >> "$LOG_FILE" 2>&1

    ROOT_UUID=$(blkid -s UUID -o value "$FS_DEV")

    # Pass sensitive credentials safely via a root-only 0600 file (no shell expansion)
    install -m 600 /dev/null /mnt/root/.lumina_chpasswd
    {
        printf '%s:%s\n' "$USERNAME" "$USER_PASS1"
        if [ "$ROOT_MODE" != "lock" ]; then
            printf 'root:%s\n' "$ROOT_PASS1"
        fi
    } > /mnt/root/.lumina_chpasswd

    cat << 'EOF_CHROOT' > /mnt/root/chroot-infiltrator.sh
#!/bin/bash
set -euo pipefail

echo "$LUMINA_HOSTNAME" > /etc/hostname
cat << EOF_HOSTS > /etc/hosts
127.0.0.1   localhost
::1         localhost
127.0.1.1   ${LUMINA_HOSTNAME}.localdomain ${LUMINA_HOSTNAME}
EOF_HOSTS
echo "KEYMAP=$LUMINA_KEYMAP" > /etc/vconsole.conf

rm -f /var/lib/pacman/db.lck
pacman-key --populate archlinux lumina

cat << 'EOF_OS' > /etc/os-release
NAME="Lumina Server"
ID="lumina"
ID_LIKE="arch"
PRETTY_NAME="Lumina Server"
ANSI_COLOR="1;34"
HOME_URL="https://luminalinux.org"
EOF_OS

cat << 'EOF_MOTD' > /etc/motd
Lumina Server — Run 'sudo roleman' to manage server roles.
EOF_MOTD

ln -sf "/usr/share/zoneinfo/$LUMINA_TIMEZONE" /etc/localtime
hwclock --systohc

{
    echo "en_US.UTF-8 UTF-8"
    if [ "$LUMINA_LOCALE" != "en_US.UTF-8" ]; then
        echo "$LUMINA_LOCALE UTF-8"
    fi
} > /etc/locale.gen
locale-gen
echo "LANG=$LUMINA_LOCALE" > /etc/locale.conf

systemctl enable NetworkManager.service
systemctl enable systemd-timesyncd.service
systemctl enable fstrim.timer

if [ "$LUMINA_SWAP" = "zram" ]; then
    cat << 'EOF_ZRAM' > /etc/systemd/zram-generator.conf
[zram0]
zram-size = min(ram / 2, 4096)
compression-algorithm = zstd
EOF_ZRAM
fi

useradd -m -G wheel -s /bin/bash "$LUMINA_USERNAME"
chpasswd < /root/.lumina_chpasswd
rm -f /root/.lumina_chpasswd
if [ "$LUMINA_ROOT_MODE" = "lock" ]; then
    passwd -l root
fi
sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers

if [ "$LUMINA_SNAPSHOTS" = "true" ]; then
    if mountpoint -q /.snapshots; then
        umount /.snapshots
    fi
    rm -rf /.snapshots
    snapper --no-dbus -c root create-config /
    btrfs subvolume delete /.snapshots 2>/dev/null || rm -rf /.snapshots
    mkdir -p /.snapshots
    mount /.snapshots
    chmod 750 /.snapshots
fi

KERNEL_OPTS="root=UUID=$LUMINA_ROOT_UUID rootflags=subvol=@ rw quiet"
if [ "$LUMINA_LUKS" = "true" ]; then
    if grep -qE '^HOOKS=.*\bsystemd\b' /etc/mkinitcpio.conf; then
        sed -i 's/\bblock filesystems\b/block sd-encrypt filesystems/' /etc/mkinitcpio.conf
        LUKS_PARAM="rd.luks.name=${LUMINA_LUKS_UUID}=cryptroot"
    else
        sed -i 's/\bblock filesystems\b/block encrypt filesystems/' /etc/mkinitcpio.conf
        LUKS_PARAM="cryptdevice=UUID=${LUMINA_LUKS_UUID}:cryptroot"
    fi
    mkinitcpio -P
    KERNEL_OPTS="${LUKS_PARAM} root=/dev/mapper/cryptroot rootflags=subvol=@ rw quiet"
fi

if [ "$LUMINA_BOOT_MODE" = "uefi" ]; then
    bootctl install
    cat << 'BOOTCONF' > /boot/loader/loader.conf
default lumina.conf
timeout 3
console-mode max
editor no
BOOTCONF
    {
        echo "title   Lumina Server ($LUMINA_KERNEL)"
        echo "linux   /vmlinuz-$LUMINA_KERNEL"
        if [ -f /boot/amd-ucode.img ]; then
            echo "initrd  /amd-ucode.img"
        fi
        if [ -f /boot/intel-ucode.img ]; then
            echo "initrd  /intel-ucode.img"
        fi
        echo "initrd  /initramfs-$LUMINA_KERNEL.img"
        echo "options $KERNEL_OPTS"
    } > /boot/loader/entries/lumina.conf
else
    grub-install --target=i386-pc "$LUMINA_TARGET_DISK"
    if grep -q '^GRUB_DISTRIBUTOR=' /etc/default/grub; then
        sed -i 's/^GRUB_DISTRIBUTOR=.*/GRUB_DISTRIBUTOR="Lumina Server"/' /etc/default/grub
    else
        echo 'GRUB_DISTRIBUTOR="Lumina Server"' >> /etc/default/grub
    fi
    if [ "$LUMINA_LUKS" = "true" ]; then
        sed -i "s|^GRUB_CMDLINE_LINUX=\"|GRUB_CMDLINE_LINUX=\"${LUKS_PARAM} |" /etc/default/grub
    fi
    grub-mkconfig -o /boot/grub/grub.cfg
fi

rm -f /root/chroot-infiltrator.sh
EOF_CHROOT

    chmod 700 /mnt/root/chroot-infiltrator.sh

    echo "XXX"
    echo "85"
    echo "Configuring system identity and bootloader..."
    echo "XXX"

    LUMINA_HOSTNAME="$HOSTNAME" \
    LUMINA_KEYMAP="$KEYMAP" \
    LUMINA_TIMEZONE="$TIMEZONE" \
    LUMINA_LOCALE="$LOCALE" \
    LUMINA_USERNAME="$USERNAME" \
    LUMINA_ROOT_MODE="$ROOT_MODE" \
    LUMINA_SWAP="$SWAP_MODE" \
    LUMINA_SNAPSHOTS="$ENABLE_SNAPSHOTS" \
    LUMINA_LUKS="$ENABLE_LUKS" \
    LUMINA_LUKS_UUID="$LUKS_UUID" \
    LUMINA_BOOT_MODE="$BOOT_MODE" \
    LUMINA_KERNEL="$KERNEL_PKG" \
    LUMINA_ROOT_UUID="$ROOT_UUID" \
    LUMINA_TARGET_DISK="$TARGET_DISK" \
    arch-chroot /mnt /root/chroot-infiltrator.sh >> "$LOG_FILE" 2>&1

    echo "XXX"
    echo "100"
    echo "Deployment completed successfully!"
    echo "XXX"
    sleep 1
} | whiptail --title "Lumina Server Installer" --gauge "\nInitiating installation sequence..." 9 70 0

if [ -f "$FAIL_FLAG" ]; then
    FAIL_REASON=$(cat "$FAIL_FLAG")
    rm -f "$FAIL_FLAG" /mnt/root/.lumina_chpasswd
    whiptail --title "$TITLE - Installation Failed" --msgbox "Installation failed ($FAIL_REASON).\n\nPlease inspect $LOG_FILE for the exact error details." 12 65
    clear
    echo "Installation failed ($FAIL_REASON). Check $LOG_FILE"
    exit 1
fi

# ==============================================================================
# STEP 7.5: INTERACTIVE ROLE DEPLOYMENT
# ==============================================================================
clear
if [ -x /mnt/usr/local/bin/roleman ]; then
    arch-chroot /mnt /usr/local/bin/roleman
else
    echo "    [!] roleman not found in the new system."
    sleep 3
fi

# ------------------------------------------------------------------------------
# STEP 8: PERSIST LOG, UNMOUNT & REBOOT PROMPT
# ------------------------------------------------------------------------------
install -m 600 "$LOG_FILE" /mnt/var/log/lumina_install.log 2>/dev/null || true
umount -R /mnt >> "$LOG_FILE" 2>&1 || true
if [ "$ENABLE_LUKS" = "true" ]; then
    cryptsetup close cryptroot >> "$LOG_FILE" 2>&1 || true
fi

clear
if whiptail --title "Installation completed!" --yesno "LUMINA SERVER INSTALLATION IS COMPLETE!\n\nA copy of the install log was saved to /var/log/lumina_install.log on the new system.\n\nWould you like to reboot now? (Remove installation media)" 13 65; then
    reboot
fi
