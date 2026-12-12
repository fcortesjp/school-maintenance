#!/bin/bash

# ==========================================
# SCHOOL COMPUTER MAINTENANCE SCRIPT v8.1
# For Linux Mint / Zorin OS
# ==========================================
# Changes in v8.1:
#  - Disk report covers / and /home (student files live on /home)
#  - Log keeps only BleachBit summaries (not one line per deleted file) and is trimmed when large
#  - No more harmless chown errors from BleachBit when run as the student user
#  - Health check re-enables snapd.apparmor if a snapd update disabled it
# Changes since v7:
#  - Student folders are found by their real (localized) names, e.g. Descargas/Imágenes
#  - Hidden files in those folders are cleaned too (optional age limit available)
#  - BleachBit now also runs as the student user: browser caches + cookies, thumbnails, trash
#    (v7 only cleaned root's own caches)
#  - APT waits for other updaters (unattended-upgrades) instead of failing, and repairs dpkg first
#  - Exact package-installed checks (no partial-name matches)
#  - Old disabled snap revisions are removed
#  - Health check: warns about fstab entries pointing to disks that don't exist (slow boot!)
#  - Reports failed services and whether a reboot is required
#  - Only one copy of the script can run at a time

# --- CONFIGURATION ---
TARGET_USER="copesal"  # The user whose folders we are cleaning
LOG_FILE="/var/log/school_maintenance.log"
BLEACHBIT_CFG_URL="https://github.com/fcortesjp/school-maintenance/raw/refs/heads/main/bleachbit.ini"

# Which of the user's standard folders to empty (XDG names, they are localized automatically)
XDG_DIRS_TO_CLEAN=("DOWNLOAD" "PICTURES")

# Only delete files older than this many days in those folders. 0 = delete everything.
# Staff are told to keep files in their Google Workspace Drive, so we clear everything.
KEEP_RECENT_DAYS=0

# BleachBit cleaners run as the student user.
# Cookies are cleared so nobody stays logged in to Gmail/Drive on shared PCs.
USER_BLEACHBIT_CLEANERS=(
    "system.cache"
    "system.trash"
    "thumbnails.cache"
    "google_chrome.cache"
    "google_chrome.cookies"
    "chromium.cache"
    "chromium.cookies"
    "firefox.cache"
    "firefox.cookies"
)

# Colors for pretty output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Helper function for logging and printing
log_msg() {
    echo -e "${2}${1}${NC}"
    echo "$(date '+%F %T'): $1" >> "$LOG_FILE"
}

# Ensure script is run as root (sudo)
if [ "$EUID" -ne 0 ]; then
  echo -e "${RED}Please run as root (use sudo).${NC}"
  exit 1
fi

# Keep the log from growing forever: if over 5 MB, keep only the last 3000 lines
if [ -f "$LOG_FILE" ] && [ "$(stat -c %s "$LOG_FILE")" -gt 5242880 ]; then
    tail -n 3000 "$LOG_FILE" > "$LOG_FILE.tmp" && mv "$LOG_FILE.tmp" "$LOG_FILE"
fi

# Prevent two copies running at once
exec 9>/run/school_maintenance.lock
if ! flock -n 9; then
    echo -e "${RED}Maintenance is already running on this computer.${NC}"
    exit 1
fi

# Common apt-get options: never prompt, keep old configs, wait up to 10 min for the apt lock
export DEBIAN_FRONTEND=noninteractive
APT_OPTS=(-y -o DPkg::Lock::Timeout=600
          -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

# Disk usage summary for / and /home (if /home is a separate partition)
disk_summary() {
    df -h --output=target,pcent,avail / /home 2>/dev/null | awk 'NR>1 && !seen[$0]++ {printf "%s %s (%s free)  ", $1, $2, $3}'
}

# Run BleachBit, logging only its summary (it prints one line per deleted file)
run_bleachbit() {
    local out
    out=$(mktemp)
    "$@" > "$out" 2>&1
    grep -avE '^(Delete|Eliminar|Borrar|Clean|Limpiar|Wipe|Truncate|Info)' "$out" | tail -n 15 >> "$LOG_FILE"
    rm -f "$out"
}

# Exact check: is this .deb package installed?
pkg_installed() {
    dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"
}

# Resolve a user's XDG folder (e.g. DOWNLOAD -> /home/copesal/Descargas)
user_xdg_dir() {
    local user="$1" key="$2" home dir
    home=$(getent passwd "$user" | cut -d: -f6)
    dir=$(grep "^XDG_${key}_DIR=" "$home/.config/user-dirs.dirs" 2>/dev/null \
          | cut -d= -f2- | tr -d '"')
    dir="${dir/\$HOME/$home}"
    # Never return the home folder itself (XDG uses $HOME for "disabled" folders)
    if [ -n "$dir" ] && [ "$dir" != "$home" ] && [ "$dir" != "$home/" ]; then
        echo "$dir"
    fi
}

# 1. CHECK DISK USAGE (START)
# ==========================================
log_msg "--------------------------------" "$BLUE"
log_msg "STARTING MAINTENANCE TASK on $(hostname)" "$BLUE"
log_msg "--------------------------------" "$BLUE"

DISK_START=$(disk_summary)
log_msg "Initial Disk Usage: $DISK_START" "$YELLOW"


# 2. CLEAN USER FOLDERS
# ==========================================
log_msg "Step 2: Clearing Student Folders..." "$BLUE"

if ! id "$TARGET_USER" &>/dev/null; then
    log_msg "  [WARN] User $TARGET_USER does not exist on this computer. Skipping." "$YELLOW"
else
    TARGET_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)
    declare -A SEEN=()
    DIRS_TO_CLEAN=()
    for key in "${XDG_DIRS_TO_CLEAN[@]}"; do
        DIRS_TO_CLEAN+=("$(user_xdg_dir "$TARGET_USER" "$key")")
    done
    # Also clean the English default names, in case both exist
    DIRS_TO_CLEAN+=("$TARGET_HOME/Downloads" "$TARGET_HOME/Pictures")

    for dir in "${DIRS_TO_CLEAN[@]}"; do
        [ -z "$dir" ] && continue
        [ -n "${SEEN[$dir]}" ] && continue
        SEEN[$dir]=1
        if [ -d "$dir" ] && [ ! -L "$dir" ]; then
            # Delete contents (hidden files included), keep the folder itself
            if [ "$KEEP_RECENT_DAYS" -gt 0 ]; then
                find "$dir" -mindepth 1 -xdev -mtime +"$KEEP_RECENT_DAYS" ! -type d -delete 2>>"$LOG_FILE"
                find "$dir" -mindepth 1 -xdev -type d -empty -delete 2>>"$LOG_FILE"
                log_msg "  [OK] Cleared files older than $KEEP_RECENT_DAYS days in $dir" "$GREEN"
            else
                find "$dir" -mindepth 1 -xdev -delete 2>>"$LOG_FILE"
                log_msg "  [OK] Cleared contents of $dir" "$GREEN"
            fi
        else
            log_msg "  [SKIP] Directory not found: $dir" "$NC"
        fi
    done
fi


# 3. REMOVE FLATPAKS
# ==========================================
log_msg "Step 3: Removing Flatpaks..." "$BLUE"

FLATPAK_LIST=(
    "ch.openboard.OpenBoard"
    "com.github.johnfactotum.Foliate"
    "com.github.xournalpp.xournalpp"
    "com.logseq.Logseq"
    "edu.mit.Scratch"
    "io.gdevelop.ide"
    "org.fritzing.Fritzing"
    "org.kde.gcompris"
    "org.learningequality.Kolibri"
    "com.github.phase1geo.minder"
    "org.kde.minuet"
)

if command -v flatpak &>/dev/null; then
    INSTALLED_FLATPAKS=$(flatpak list --app --columns=application 2>/dev/null)
    for app in "${FLATPAK_LIST[@]}"; do
        if grep -qxF "$app" <<< "$INSTALLED_FLATPAKS"; then
            log_msg "Removing $app..." "$NC"
            if flatpak uninstall "$app" -y --noninteractive >> "$LOG_FILE" 2>&1; then
                log_msg "  [OK] $app removed." "$GREEN"
            else
                log_msg "  [ERR] Failed to remove $app." "$RED"
            fi
        else
            log_msg "  [SKIP] $app not found." "$NC"
        fi
    done

    # Clean up unused flatpak runtimes immediately to free space
    log_msg "Cleaning unused Flatpak runtimes..." "$NC"
    flatpak uninstall --unused -y --noninteractive >> "$LOG_FILE" 2>&1
else
    log_msg "  [SKIP] Flatpak is not installed." "$NC"
fi


# 4. REMOVE APT PACKAGES
# ==========================================
log_msg "Step 4: Removing Standard Packages (APT)..." "$BLUE"

# Repair any interrupted install from a previous run (e.g. computer turned off mid-update)
dpkg --configure -a >> "$LOG_FILE" 2>&1

APT_LIST=(
    "thunderbird"
    "libreoffice-base"
    "audacity"
    "musescore"
    "transmission-gtk"
    "hexchat"
    "aisleriot"
    "gnome-mahjongg"
    "gnome-mines"
    "gnome-sudoku"
    "minetest"
)

TO_PURGE=()
for pkg in "${APT_LIST[@]}"; do
    if pkg_installed "$pkg"; then
        TO_PURGE+=("$pkg")
    else
        log_msg "  [SKIP] $pkg not installed." "$NC"
    fi
done

if [ ${#TO_PURGE[@]} -gt 0 ]; then
    log_msg "Purging: ${TO_PURGE[*]}" "$NC"
    if apt-get purge "${APT_OPTS[@]}" "${TO_PURGE[@]}" >> "$LOG_FILE" 2>&1; then
        log_msg "  [OK] Packages purged." "$GREEN"
    else
        log_msg "  [ERR] Failed to purge some packages (see $LOG_FILE)." "$RED"
    fi
fi


# 5. BLEACHBIT (INSTALL/CONFIGURE/RUN)
# ==========================================
log_msg "Step 5: Setting up BleachBit..." "$BLUE"

# A. Check and Install
if ! command -v bleachbit &> /dev/null; then
    log_msg "  BleachBit not found. Installing..." "$YELLOW"
    apt-get update -o DPkg::Lock::Timeout=600 >> "$LOG_FILE" 2>&1
    if apt-get install "${APT_OPTS[@]}" bleachbit >> "$LOG_FILE" 2>&1; then
        log_msg "  [OK] BleachBit installed." "$GREEN"
    else
        log_msg "  [ERR] Could not install BleachBit." "$RED"
    fi
else
    log_msg "  [OK] BleachBit is already installed." "$GREEN"
fi

if command -v bleachbit &> /dev/null; then
    # B. Download system config. Use a temp file so a failed download never
    #    leaves an empty or partial config behind; keep the last good one.
    mkdir -p /root/.config/bleachbit
    CFG_TMP=$(mktemp)
    log_msg "  Downloading config from GitHub..." "$NC"
    if wget -q -O "$CFG_TMP" "$BLEACHBIT_CFG_URL" && grep -q '^\[tree\]' "$CFG_TMP"; then
        mv "$CFG_TMP" /root/.config/bleachbit/bleachbit.ini
        log_msg "  [OK] Config applied." "$GREEN"
    else
        rm -f "$CFG_TMP"
        log_msg "  [WARN] Download failed, using the last saved config (if any)." "$YELLOW"
    fi

    # C. Run system clean (as root: apt, journald, /tmp, root's caches)
    if [ -s /root/.config/bleachbit/bleachbit.ini ]; then
        run_bleachbit bleachbit --clean --preset
        log_msg "  [OK] BleachBit system cycle complete." "$GREEN"
    else
        log_msg "  [ERR] No BleachBit config available. Skipping system clean." "$RED"
    fi

    # D. Run user clean (as the student: browser caches, thumbnails, trash)
    if id "$TARGET_USER" &>/dev/null; then
        # env -u SUDO_*: otherwise BleachBit tries to chown its config to root and logs errors
        run_bleachbit sudo -u "$TARGET_USER" -H env -u SUDO_UID -u SUDO_GID -u SUDO_USER \
            bleachbit --clean "${USER_BLEACHBIT_CLEANERS[@]}"
        log_msg "  [OK] BleachBit cycle complete for $TARGET_USER." "$GREEN"
    fi
fi


# 6. SYSTEM UPDATES (APT)
# ==========================================
log_msg "Step 6: Updating System Packages (APT)..." "$BLUE"

apt-get update -o DPkg::Lock::Timeout=600 >> "$LOG_FILE" 2>&1
# --with-new-pkgs behaves like 'apt upgrade': it can install new kernels
if apt-get upgrade --with-new-pkgs "${APT_OPTS[@]}" >> "$LOG_FILE" 2>&1; then
    log_msg "  [OK] System (APT) Updated/Upgraded successfully." "$GREEN"
else
    log_msg "  [ERR] Errors occurred during APT upgrade (see $LOG_FILE)." "$RED"
fi


# 7. REFRESH SNAPS & FLATPAKS
# ==========================================
log_msg "Step 7: Refreshing Snaps and Flatpaks..." "$BLUE"

# Refresh Snaps
if command -v snap &> /dev/null; then
    log_msg "Updating Snaps..." "$NC"
    if snap refresh >> "$LOG_FILE" 2>&1; then
        log_msg "  [OK] Snaps refreshed." "$GREEN"
    else
        log_msg "  [ERR] Snap refresh had errors." "$RED"
    fi
    # Keep only 2 revisions of each snap from now on, and remove old ones now
    snap set system refresh.retain=2 >> "$LOG_FILE" 2>&1
    snap list --all | awk '/disabled/{print $1, $3}' | while read -r name rev; do
        snap remove "$name" --revision="$rev" >> "$LOG_FILE" 2>&1 \
            && log_msg "  [OK] Removed old snap $name (rev $rev)." "$GREEN"
    done
fi

# Update Flatpaks
if command -v flatpak &> /dev/null; then
    log_msg "Updating Flatpaks..." "$NC"
    if flatpak update -y --noninteractive >> "$LOG_FILE" 2>&1; then
        log_msg "  [OK] Flatpaks updated." "$GREEN"
    else
        log_msg "  [ERR] Flatpak update had errors." "$RED"
    fi
fi


# 8. POST-UPDATE CLEANUP
# ==========================================
log_msg "Step 8: Final Cache Cleanup..." "$BLUE"
apt-get autoremove --purge "${APT_OPTS[@]}" >> "$LOG_FILE" 2>&1
apt-get clean >> "$LOG_FILE" 2>&1
log_msg "  [OK] Cache cleaned." "$GREEN"


# 9. HEALTH CHECKS (report only, nothing is changed)
# ==========================================
log_msg "Step 9: Health Checks..." "$BLUE"

# A. fstab entries pointing to disks that no longer exist.
#    These cause a 90-second wait on every boot.
FSTAB_OK=1
while read -r spec mnt type opts _; do
    case "$spec" in
        UUID=*)      dev="/dev/disk/by-uuid/${spec#UUID=}" ;;
        PARTUUID=*)  dev="/dev/disk/by-partuuid/${spec#PARTUUID=}" ;;
        LABEL=*)     dev="/dev/disk/by-label/${spec#LABEL=}" ;;
        *)           continue ;;
    esac
    [[ "$opts" == *nofail* ]] && continue
    if [ ! -e "$dev" ]; then
        FSTAB_OK=0
        log_msg "  [WARN] fstab: $spec ($mnt, $type) does not exist -> slow boot!" "$RED"
        if [ "$type" = "swap" ]; then
            REAL_SWAP=$(blkid -t TYPE=swap -o value -s UUID | head -1)
            [ -n "$REAL_SWAP" ] && log_msg "         Swap partition found with UUID=$REAL_SWAP. Update /etc/fstab." "$YELLOW"
        fi
    fi
done < <(grep -Ev '^\s*(#|$)' /etc/fstab)
[ $FSTAB_OK -eq 1 ] && log_msg "  [OK] All fstab disks are present." "$GREEN"

# B. Failed services
FAILED=$(systemctl --failed --no-legend --plain | awk '{print $1}' | tr '\n' ' ')
if [ -n "$FAILED" ]; then
    log_msg "  [WARN] Failed services: $FAILED" "$YELLOW"
else
    log_msg "  [OK] No failed services." "$GREEN"
fi

# C. snapd.apparmor: some snapd updates leave it disabled, which breaks snap apps
if systemctl list-unit-files snapd.apparmor.service &>/dev/null \
   && ! systemctl is-enabled --quiet snapd.apparmor.service; then
    if systemctl enable --now snapd.apparmor.service >> "$LOG_FILE" 2>&1; then
        log_msg "  [FIXED] snapd.apparmor was disabled; re-enabled it." "$YELLOW"
    else
        log_msg "  [WARN] snapd.apparmor is disabled and could not be enabled." "$RED"
    fi
fi

# D. Boot time (from the current boot)
BOOT_TIME=$(systemd-analyze 2>/dev/null | head -1 | sed 's/.*= //')
[ -n "$BOOT_TIME" ] && log_msg "  [INFO] Last boot took: $BOOT_TIME" "$NC"


# FINAL STATUS
# ==========================================
log_msg "--------------------------------" "$BLUE"
DISK_END=$(disk_summary)

log_msg "MAINTENANCE COMPLETE" "$GREEN"
log_msg "Started at: $DISK_START" "$YELLOW"
log_msg "Ended at:   $DISK_END" "$GREEN"
if [ -f /var/run/reboot-required ]; then
    log_msg "A REBOOT IS REQUIRED to finish installing updates." "$RED"
fi
log_msg "--------------------------------" "$BLUE"
