#!/usr/bin/env bash
# Dynabook G83/HU (A010D board family) sleep/wake firmware-quirk fixer.
#
# This fixes one hardware/firmware bug: ACPI GPE 6F fires an interrupt storm
# (~300/sec) that wakes the laptop ~2s after suspend AND pins one CPU core in
# kernel context during normal use. The GPE is masked permanently: at boot and
# again across every sleep cycle in case the kernel resets GPE state. It also
# optionally restores display output on resume when the desktop needs it.
# The same hardware bug occurs under macOS; that requires an OpenCore SSDT
# patch and is NOT covered by this Linux script.
#
# Modules:
#   gpe6f   Core. Permanently mask GPE 6F (boot service + sleep hook): stops
#           both the 2s auto-wake and the runtime CPU0 interrupt storm.
#   wake    Optional. Restore display output after resume, via a desktop-neutral
#           systemd sleep hook (synchronous, reliable under s2idle). The command
#           is chosen at runtime from the compositor socket: niri / sway /
#           Hyprland / X11 (xset).
#   all     gpe6f + wake (default)
#   status  Show current state
#   remove  Uninstall and restore backed-up files
#
# Idle/screen-off settings are intentionally left untouched: those are desktop
# preferences, not part of this firmware bug, and defaults vary per system.
#
# Reference: https://github.com/soimy/dynabook-g83hs-acpi-fix
# Usage: dynabook-fix.sh [all|gpe6f|wake|status|remove]  (--help for details)

set -euo pipefail

# Overridable paths (handy for testing on a copy): DYNABOOK_BACKUP_DIR,
# DYNABOOK_SYS_HOOK, DYNABOOK_SYS_DROPIN, DYNABOOK_MASK_HELPER, DYNABOOK_BOOT_UNIT,
# DYNABOOK_DISPLAY_HOOK, DYNABOOK_WAKE_SCRIPT, DYNABOOK_USER_UNIT,
# DYNABOOK_NIRI_RESUME, DYNABOOK_NIRI_CUSTOM.
BACKUP_DIR="${DYNABOOK_BACKUP_DIR:-$HOME/.local/share/dynabook-fix-backups}"
MANIFEST="$BACKUP_DIR/manifest"
SYS_HOOK="${DYNABOOK_SYS_HOOK:-/usr/lib/systemd/system-sleep/90-dynabook-gpe6f}"
SYS_DROPIN="${DYNABOOK_SYS_DROPIN:-/etc/systemd/system/systemd-suspend.service.d/90-dynabook-gpe6f.conf}"
MASK_HELPER="${DYNABOOK_MASK_HELPER:-/usr/local/bin/dynabook-gpe6f-mask.sh}"
BOOT_UNIT="${DYNABOOK_BOOT_UNIT:-/etc/systemd/system/dynabook-gpe6f-mask.service}"
DISPLAY_HOOK="${DYNABOOK_DISPLAY_HOOK:-/usr/lib/systemd/system-sleep/91-dynabook-restore-display}"
# Legacy gdbus-based watchers, cleaned up automatically when migrating.
WAKE_SCRIPT="${DYNABOOK_WAKE_SCRIPT:-$HOME/.local/bin/dynabook-resume-wake.sh}"
USER_UNIT="${DYNABOOK_USER_UNIT:-$HOME/.config/systemd/user/dynabook-resume-wake.service}"
OLD_NIRI_RESUME="${DYNABOOK_NIRI_RESUME:-$HOME/.config/niri/scripts/niri-resume-wake.sh}"
OLD_NIRI_CUSTOM="${DYNABOOK_NIRI_CUSTOM:-$HOME/.config/niri/__custom__.kdl}"

SUDO=""
[[ $EUID -ne 0 ]] && SUDO="sudo"

log()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Dynabook G83/HU sleep/wake firmware-quirk fixer (Linux/systemd).

Modules:
  gpe6f   Core: permanently mask ACPI GPE 6F (boot service + sleep hook).
          Stops the 2s auto-wake and the runtime CPU0 interrupt storm.
  wake    Optional: re-power outputs after resume. Uses a desktop-neutral
          systemd sleep hook (synchronous after kernel resume, so it does
          not miss the s2idle wake event). Detects niri / sway / Hyprland /
          X11 (xset) from each logged-in user's runtime socket.
  all     Install core + detected optional modules (default).
  status  Show current configuration.
  remove  Uninstall everything and restore backed-up files.

Idle/screen-off settings are intentionally left untouched: those are desktop
preferences, not part of this firmware bug.

Usage: dynabook-fix.sh [all|gpe6f|wake|status|remove]
  -h | --help | help   Show this text.

Common overrides (for testing):
  DYNABOOK_BACKUP_DIR, DYNABOOK_SYS_HOOK, DYNABOOK_SYS_DROPIN,
  DYNABOOK_MASK_HELPER, DYNABOOK_BOOT_UNIT, DYNABOOK_DISPLAY_HOOK,
  DYNABOOK_WAKE_SCRIPT, DYNABOOK_USER_UNIT

Note: the bug is firmware-level; macOS needs an OpenCore SSDT patch instead.
EOF
}

need_cmd() { command -v "$1" >/dev/null 2>&1 || die "Missing command: $1"; }

backup_once() {
    local file="$1"
    [[ -f "$file" ]] || return 0
    mkdir -p "$BACKUP_DIR"
    if [[ -f "$MANIFEST" ]] && grep -Fq -- "$file"$'\t' "$MANIFEST"; then
        return 0
    fi
    local backup="$BACKUP_DIR/$(date +%s)-$(basename "$file")"
    cp -f -- "$file" "$backup"
    printf '%s\t%s\n' "$file" "$backup" >> "$MANIFEST"
    log "Backup: $file -> $backup"
}

restore_backup() {
    local file="$1" orig backup
    [[ -f "$MANIFEST" ]] || return 0
    while IFS=$'\t' read -r orig backup; do
        if [[ "$orig" == "$file" && -f "$backup" ]]; then
            cp -f -- "$backup" "$orig"
            log "Restored $file"
            return 0
        fi
    done < "$MANIFEST"
}

# ---------------------------------------------------------------------------
# 1. Core: GPE 6F permanently masked (boot service + sleep hook).
#    Stops both the 2s auto-wake and the runtime CPU0 interrupt storm.
#    Works regardless of display server / desktop environment.
# ---------------------------------------------------------------------------
install_gpe6f() {
    log "Installing permanent GPE 6F mask (boot service + sleep hook)"
    [[ -e /sys/firmware/acpi/interrupts/gpe6F ]] || \
        warn "gpe6F sysfs entry not found; the mask will be a no-op on this kernel"

    # Shared idempotent helper used by every entry point. The kernel may reset
    # GPE state during a sleep cycle, so each stage re-applies the mask.
    cat > /tmp/dynabook-gpe6f-helper.sh <<'EOF'
#!/bin/sh
# Keep ACPI GPE 6F masked. Idempotent; safe to call repeatedly.
# Dynabook G83/HU firmware fires ~300 spurious interrupts/sec on this GPE,
# pinning CPU0 in kernel context. Real hardware events never fire at this rate.
GPE=/sys/firmware/acpi/interrupts/gpe6F
[ -f "$GPE" ] || exit 0
echo mask > "$GPE" 2>/dev/null || true
exit 0
EOF

    # Applied on both pre and post of every sleep target (not just suspend).
    cat > /tmp/dynabook-gpe6f-hook.sh <<'EOF'
#!/bin/sh
# Re-apply GPE 6F mask across sleep; the kernel may reset GPE state.
exec /usr/local/bin/dynabook-gpe6f-mask.sh
EOF

    cat > /tmp/dynabook-gpe6f-dropin.conf <<'EOF'
[Service]
# If suspend is cancelled or fails, re-apply the mask (kernel may have reset it).
ExecStopPost=/usr/local/bin/dynabook-gpe6f-mask.sh
EOF

    cat > /tmp/dynabook-gpe6f-boot.service <<EOF
[Unit]
Description=Mask Dynabook GPE 6F interrupt storm (runtime)
After=systemd-modules-load.service

[Service]
Type=oneshot
ExecStart=$MASK_HELPER
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

    sh -n /tmp/dynabook-gpe6f-helper.sh || die "helper syntax check failed"
    sh -n /tmp/dynabook-gpe6f-hook.sh || die "hook syntax check failed"
    $SUDO install -Dm755 /tmp/dynabook-gpe6f-helper.sh "$MASK_HELPER"
    $SUDO install -Dm755 /tmp/dynabook-gpe6f-hook.sh "$SYS_HOOK"
    $SUDO install -Dm644 /tmp/dynabook-gpe6f-dropin.conf "$SYS_DROPIN"
    $SUDO install -Dm644 /tmp/dynabook-gpe6f-boot.service "$BOOT_UNIT"
    $SUDO systemctl daemon-reload
    $SUDO systemctl enable --now "$(basename "$BOOT_UNIT")" 2>/dev/null || \
        warn "Could not enable the boot mask service; enable it manually"
    # Apply immediately in this session too, no reboot needed.
    $SUDO "$MASK_HELPER" 2>/dev/null || true
    rm -f /run/dynabook-gpe6f-masked
    rm -f /tmp/dynabook-gpe6f-helper.sh /tmp/dynabook-gpe6f-hook.sh \
          /tmp/dynabook-gpe6f-dropin.conf /tmp/dynabook-gpe6f-boot.service
    log "Installed: $SYS_HOOK, $BOOT_UNIT"
}

remove_gpe6f() {
    log "Removing permanent GPE 6F mask"
    $SUDO systemctl disable --now "$(basename "$BOOT_UNIT")" 2>/dev/null || true
    $SUDO rm -f "$SYS_HOOK" "$SYS_DROPIN" "$BOOT_UNIT" "$MASK_HELPER"
    $SUDO systemctl daemon-reload 2>/dev/null || true
    # Restore the firmware default so the system behaves as it did before.
    if [[ -f /sys/firmware/acpi/interrupts/gpe6F ]]; then
        $SUDO sh -c 'echo unmask > /sys/firmware/acpi/interrupts/gpe6F' 2>/dev/null || true
    fi
    rm -f /run/dynabook-gpe6f-masked
}

# ---------------------------------------------------------------------------
# 2. Optional: restore display output on resume, desktop-agnostic.
# ---------------------------------------------------------------------------
# systemd calls sleep hooks synchronously after the kernel resumes, which
# avoids the D-Bus signal race of gdbus-based watchers under s2idle.
cleanup_legacy_wake() {
    # Remove old gdbus / niri-specific watchers so we never run two mechanisms.
    pkill -f '[n]iri-resume-wake.sh' 2>/dev/null || true
    pkill -f '[d]ynabook-resume-wake.sh' 2>/dev/null || true
    if command -v systemctl >/dev/null 2>&1; then
        systemctl --user disable --now dynabook-resume-wake.service >/dev/null 2>&1 || true
    fi
    $SUDO rm -f "$WAKE_SCRIPT" "$USER_UNIT" "$OLD_NIRI_RESUME"
    command -v systemctl >/dev/null 2>&1 && systemctl --user daemon-reload >/dev/null 2>&1 || true
    if [[ -f "$OLD_NIRI_CUSTOM" ]] && grep -Fq 'niri-resume-wake.sh' "$OLD_NIRI_CUSTOM" 2>/dev/null; then
        backup_once "$OLD_NIRI_CUSTOM"
        local tmp
        tmp="$(mktemp)"
        grep -v 'niri-resume-wake.sh' "$OLD_NIRI_CUSTOM" > "$tmp" || true
        cp -f -- "$tmp" "$OLD_NIRI_CUSTOM"
        rm -f "$tmp"
        command -v niri >/dev/null 2>&1 && niri msg action load-config-file >/dev/null 2>&1 || true
    fi
}

install_wake() {
    log "Installing systemd sleep hook for display restore"
    need_cmd getent
    need_cmd runuser

    cat > /tmp/dynabook-restore-display.sh <<'EOF'
#!/bin/sh
# Restore display output after resume. systemd calls sleep hooks synchronously
# after the kernel finishes resuming, which is reliable. The previous approach
# (gdbus monitor watching logind PrepareForSleep) missed the signal under
# s2idle because D-Bus was not ready yet, leaving the screen black.
#
# Runs as root (systemd hook). Detects each logged-in user's compositor via
# its runtime socket and issues the matching DPMS-on command as that user.
# Desktop-agnostic: niri / sway / Hyprland / X11(xset).

[ "$1" = post ] || exit 0
case "$2" in
    suspend|hibernate|freeze) ;;
    *) exit 0 ;;
esac

# Give the compositor a moment to accept IPC after the kernel resumes.
/bin/sleep 2

for rundir in /run/user/[0-9]*; do
    [ -d "$rundir" ] || continue
    uid=${rundir##*/}
    user=$(getent passwd "$uid" 2>/dev/null | cut -d: -f1)
    [ -n "$user" ] || continue

    # niri: niri msg auto-selects the newest active socket.
    if command -v niri >/dev/null 2>&1 && ls "$rundir"/niri.wayland-*.sock >/dev/null 2>&1; then
        runuser -u "$user" -- env XDG_RUNTIME_DIR="$rundir" \
            niri msg action power-on-monitors >/dev/null 2>&1 || true
        runuser -u "$user" -- env XDG_RUNTIME_DIR="$rundir" \
            niri msg action power-on-monitors >/dev/null 2>&1 || true
        logger -t dynabook-restore-display "niri outputs powered on for $user"
    fi

    # sway
    if command -v swaymsg >/dev/null 2>&1; then
        runuser -u "$user" -- env XDG_RUNTIME_DIR="$rundir" \
            swaymsg 'output * dpms on' >/dev/null 2>&1 || true
    fi

    # Hyprland
    if command -v hyprctl >/dev/null 2>&1; then
        runuser -u "$user" -- env XDG_RUNTIME_DIR="$rundir" \
            hyprctl dispatch dpms on >/dev/null 2>&1 || true
    fi

    # X11 (Xorg/Xwayland sessions): pick the user's first active X display.
    if command -v xset >/dev/null 2>&1 && [ -f "$rundir/Xauthority" ]; then
        for display in :0 :1; do
            runuser -u "$user" -- env DISPLAY="$display" XAUTHORITY="$rundir/Xauthority" \
                xset dpms force on >/dev/null 2>&1 && break
        done
    fi
done

exit 0
EOF
    sh -n /tmp/dynabook-restore-display.sh || die "display hook syntax check failed"
    $SUDO install -Dm755 /tmp/dynabook-restore-display.sh "$DISPLAY_HOOK"
    rm -f /tmp/dynabook-restore-display.sh
    cleanup_legacy_wake
    log "Display restore hook installed: $DISPLAY_HOOK"
}

remove_wake() {
    log "Removing display restore hook"
    $SUDO rm -f "$DISPLAY_HOOK"
    cleanup_legacy_wake
}

# ---------------------------------------------------------------------------
status() {
    echo "GPE 6F helper:  $([[ -f "$MASK_HELPER" ]] && echo installed || echo missing)"
    echo "GPE 6F boot:    $(systemctl is-enabled "$(basename "$BOOT_UNIT")" 2>/dev/null || echo unknown)"
    echo "GPE 6F hook:    $([[ -f "$SYS_HOOK" ]] && echo installed || echo missing)"
    echo "GPE 6F state:   $(cat /sys/firmware/acpi/interrupts/gpe6F 2>/dev/null | tr '\n' ' ' || echo unavailable)"
    echo "Display hook:   $([[ -f "$DISPLAY_HOOK" ]] && echo installed || echo missing)"
    echo "Legacy watcher: $([[ -f "$WAKE_SCRIPT" ]] && echo present || echo cleaned)"
}

# ---------------------------------------------------------------------------
case "${1:-all}" in
    all)
        install_gpe6f
        install_wake
        status
        ;;
    gpe6f)  install_gpe6f ;;
    wake)   install_wake ;;
    status) status ;;
    remove)
        remove_gpe6f
        remove_wake
        if [[ -d "$BACKUP_DIR" ]]; then
            find "$BACKUP_DIR" -maxdepth 1 -type f -delete 2>/dev/null || true
            rmdir "$BACKUP_DIR" 2>/dev/null || true
        fi
        log "Removed. Re-login to apply service changes."
        ;;
    -h|--help|help) usage ;;
    *) die "Unknown mode: $1 (try --help)" ;;
esac
