#!/usr/bin/env bash
# Dynabook G83/HU (A010D board family) sleep/wake firmware-quirk fixer.
#
# This fixes one hardware/firmware bug: ACPI GPE 6F fires an interrupt storm
# that wakes the laptop ~2s after suspend, so it never stays asleep. It also
# optionally restores display output on resume when the desktop needs it.
# The same hardware bug occurs under macOS; that requires an OpenCore SSDT
# patch and is NOT covered by this Linux script.
#
# Modules:
#   gpe6f   Core. Mask GPE 6F only across suspend, unmask on wake (systemd hook).
#   wake    Optional. Restore display output after resume, via a desktop-neutral
#           systemd --user service. The actual command is auto-detected:
#           niri / sway / Hyprland / X11 (xset); skipped if none is found.
#   idle    Optional. Only when Noctalia is present: 5m lock -> 6m blank -> 15m suspend.
#   all     gpe6f + wake + idle detected (default)
#   status  Show current state
#   remove  Uninstall and restore backed-up files
#
# Reference: https://github.com/soimy/dynabook-g83hs-acpi-fix
# Usage: dynabook-fix.sh [all|gpe6f|wake|idle|status|remove]  (--help for details)

set -euo pipefail

# Overridable paths (handy for testing on a copy): DYNABOOK_BACKUP_DIR,
# DYNABOOK_SYS_HOOK, DYNABOOK_SYS_DROPIN, DYNABOOK_WAKE_SCRIPT,
# DYNABOOK_USER_UNIT, DYNABOOK_NOCTALIA_CONF, DYNABOOK_NIRI_RESUME,
# DYNABOOK_NIRI_CUSTOM.
BACKUP_DIR="${DYNABOOK_BACKUP_DIR:-$HOME/.local/share/dynabook-fix-backups}"
MANIFEST="$BACKUP_DIR/manifest"
SYS_HOOK="${DYNABOOK_SYS_HOOK:-/usr/lib/systemd/system-sleep/90-dynabook-gpe6f}"
SYS_DROPIN="${DYNABOOK_SYS_DROPIN:-/etc/systemd/system/systemd-suspend.service.d/90-dynabook-gpe6f.conf}"
WAKE_SCRIPT="${DYNABOOK_WAKE_SCRIPT:-$HOME/.local/bin/dynabook-resume-wake.sh}"
USER_UNIT="${DYNABOOK_USER_UNIT:-$HOME/.config/systemd/user/dynabook-resume-wake.service}"
NOCTALIA_CONF="${DYNABOOK_NOCTALIA_CONF:-$HOME/.config/noctalia/noctalia-config.toml}"
# Legacy niri-specific watcher, cleaned up automatically when migrating.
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
  gpe6f   Core: mask ACPI GPE 6F only during suspend (prevents 2s auto-wake).
  wake    Optional: re-power outputs after resume. Uses a desktop-neutral
          systemd --user service; the command is auto-detected from
          niri / sway / Hyprland / xset. Skipped when none is available.
  idle    Optional: only if Noctalia is installed, set 5m lock / 6m blank / 15m suspend.
  all     Install core + detected optional modules (default).
  status  Show current configuration.
  remove  Uninstall everything and restore backed-up files.

Usage: dynabook-fix.sh [all|gpe6f|wake|idle|status|remove]
  -h | --help | help   Show this text.

Common overrides (for testing):
  DYNABOOK_BACKUP_DIR, DYNABOOK_SYS_HOOK, DYNABOOK_SYS_DROPIN,
  DYNABOOK_WAKE_SCRIPT, DYNABOOK_USER_UNIT, DYNABOOK_NOCTALIA_CONF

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
# 1. Core: GPE 6F masked only while suspended.
#    Works regardless of display server / desktop environment.
# ---------------------------------------------------------------------------
install_gpe6f() {
    log "Installing sleep-only GPE 6F mask hook"
    [[ -e /sys/firmware/acpi/interrupts/gpe6F ]] || \
        warn "gpe6F sysfs entry not found; the hook will be a no-op on this kernel"

    cat > /tmp/dynabook-gpe6f-hook.sh <<'EOF'
#!/bin/sh
# Mask ACPI GPE 6F only across suspend; restore on wake.
[ "$2" = suspend ] || exit 0
GPE=/sys/firmware/acpi/interrupts/gpe6F
STATE=/run/dynabook-gpe6f-masked
[ -f "$GPE" ] || exit 0
case "$1" in
    pre)
        if grep -qw masked "$GPE"; then
            rm -f "$STATE"
        else
            echo mask > "$GPE"
            grep -qw masked "$GPE" && touch "$STATE"
        fi
        ;;
    post)
        if [ -f "$STATE" ]; then
            echo unmask > "$GPE"
            rm -f "$STATE"
        fi
        ;;
esac
exit 0
EOF

    cat > /tmp/dynabook-gpe6f-dropin.conf <<'EOF'
[Service]
ExecStopPost=/bin/sh -c 'if [ -f /run/dynabook-gpe6f-masked ]; then echo unmask > /sys/firmware/acpi/interrupts/gpe6F; rm -f /run/dynabook-gpe6f-masked; fi'
EOF

    sh -n /tmp/dynabook-gpe6f-hook.sh || die "hook syntax check failed"
    $SUDO install -Dm755 /tmp/dynabook-gpe6f-hook.sh "$SYS_HOOK"
    $SUDO install -Dm644 /tmp/dynabook-gpe6f-dropin.conf "$SYS_DROPIN"
    $SUDO systemctl daemon-reload
    rm -f /tmp/dynabook-gpe6f-hook.sh /tmp/dynabook-gpe6f-dropin.conf
    log "Installed: $SYS_HOOK"
}

remove_gpe6f() {
    log "Removing GPE 6F hook"
    # Never leave the GPE masked if removal happens between pre and post.
    if [[ -f /sys/firmware/acpi/interrupts/gpe6F ]] && grep -qw masked /sys/firmware/acpi/interrupts/gpe6F; then
        $SUDO sh -c 'echo unmask > /sys/firmware/acpi/interrupts/gpe6F' 2>/dev/null || true
        rm -f /run/dynabook-gpe6f-masked
    fi
    $SUDO rm -f "$SYS_HOOK" "$SYS_DROPIN"
    $SUDO systemctl daemon-reload 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# 2. Optional: restore display output on resume, desktop-agnostic.
# ---------------------------------------------------------------------------
# Print the command used to re-power outputs, or nothing when the desktop
# does not need it (most DEs restore outputs on their own).
detect_display_cmd() {
    if command -v niri >/dev/null 2>&1; then
        printf '%s\n' '/usr/bin/niri msg action power-on-monitors'
    elif command -v swaymsg >/dev/null 2>&1; then
        printf '%s\n' '/usr/bin/swaymsg "output * dpms on"'
    elif command -v hyprctl >/dev/null 2>&1; then
        printf '%s\n' '/usr/bin/hyprctl dispatch dpms on'
    elif command -v xset >/dev/null 2>&1; then
        printf '%s\n' '/usr/bin/xset dpms force on'
    else
        printf '%s\n' ''
    fi
}

cleanup_legacy_niri() {
    # Remove the old niri-specific watcher if present, so we never run two.
    if [[ -f "$OLD_NIRI_RESUME" ]] || { [[ -f "$OLD_NIRI_CUSTOM" ]] && grep -Fq 'niri-resume-wake.sh' "$OLD_NIRI_CUSTOM" 2>/dev/null; }; then
        log "Migrating legacy niri watcher to the generic user service"
        pkill -f '[n]iri-resume-wake.sh' 2>/dev/null || true
        rm -f "$OLD_NIRI_RESUME"
        if [[ -f "$OLD_NIRI_CUSTOM" ]]; then
            backup_once "$OLD_NIRI_CUSTOM"
            local tmp
            tmp="$(mktemp)"
            grep -v 'niri-resume-wake.sh' "$OLD_NIRI_CUSTOM" > "$tmp" || true
            cp -f -- "$tmp" "$OLD_NIRI_CUSTOM"
            rm -f "$tmp"
        fi
        command -v niri >/dev/null 2>&1 && niri msg action load-config-file >/dev/null 2>&1 || true
    fi
}

install_wake() {
    local cmd
    cmd="$(detect_display_cmd)"
    if [[ -z "$cmd" ]]; then
        warn "No supported display server found (niri/sway/hyprland/xset); skipping wake module"
        return 0
    fi
    log "Installing generic resume watcher (command: $cmd)"

    need_cmd gdbus
    mkdir -p "$(dirname "$WAKE_SCRIPT")" "$(dirname "$USER_UNIT")"

    # The command is generated at install time; keep the heredoc literal-ish
    # by escaping the script's own shell variables.
    cat > "$WAKE_SCRIPT" <<EOF
#!/usr/bin/env bash
# Generated by dynabook-fix.sh. Restores display output after resume.
set -u
logger -t dynabook-resume-wake "started pid=\$\$"
restore() {
    logger -t dynabook-resume-wake "resume detected, restoring display"
    /bin/sleep 3
    $cmd >/dev/null 2>&1 || true
    /bin/sleep 1
    $cmd >/dev/null 2>&1 || true
}
gdbus monitor --system --dest org.freedesktop.login1 --object-path /org/freedesktop/login1 2>/dev/null |
while IFS= read -r line; do
    case "\$line" in
        *"PrepareForSleep"*"false"*) restore ;;
    esac
done
EOF
    chmod +x "$WAKE_SCRIPT"
    bash -n "$WAKE_SCRIPT" || die "resume script syntax check failed"

    cat > "$USER_UNIT" <<EOF
[Unit]
Description=Restore display output after suspend (Dynabook firmware quirk)
After=graphical-session.target

[Service]
Type=simple
ExecStart=$WAKE_SCRIPT
Restart=always
RestartSec=2

[Install]
WantedBy=default.target
EOF

    cleanup_legacy_niri

    if command -v systemctl >/dev/null 2>&1; then
        systemctl --user daemon-reload >/dev/null 2>&1 || warn "systemctl --user daemon-reload failed"
        systemctl --user enable --now dynabook-resume-wake.service >/dev/null 2>&1 || \
            warn "Could not enable user service; enable it manually after login"
    fi
    log "Resume watcher installed: $WAKE_SCRIPT"
}

remove_wake() {
    log "Removing generic resume watcher"
    if command -v systemctl >/dev/null 2>&1; then
        systemctl --user disable --now dynabook-resume-wake.service >/dev/null 2>&1 || true
    fi
    rm -f "$WAKE_SCRIPT" "$USER_UNIT"
    # Also clean up a possible legacy niri spawn-at-startup watcher.
    pkill -f '[n]iri-resume-wake.sh' 2>/dev/null || true
    rm -f "$OLD_NIRI_RESUME"
    if [[ -f "$OLD_NIRI_CUSTOM" ]] && grep -Fq 'niri-resume-wake.sh' "$OLD_NIRI_CUSTOM" 2>/dev/null; then
        backup_once "$OLD_NIRI_CUSTOM"
        local tmp
        tmp="$(mktemp)"
        grep -v 'niri-resume-wake.sh' "$OLD_NIRI_CUSTOM" > "$tmp" || true
        cp -f -- "$tmp" "$OLD_NIRI_CUSTOM"
        rm -f "$tmp"
        command -v niri >/dev/null 2>&1 && niri msg action load-config-file >/dev/null 2>&1 || true
    fi
    command -v systemctl >/dev/null 2>&1 && systemctl --user daemon-reload >/dev/null 2>&1 || true
}

# ---------------------------------------------------------------------------
# 3. Optional: Noctalia idle chain (only if Noctalia is actually installed).
# ---------------------------------------------------------------------------
install_idle() {
    if [[ ! -f "$NOCTALIA_CONF" ]] && ! command -v noctalia >/dev/null 2>&1; then
        warn "Noctalia not found; skipping idle module"
        return 0
    fi
    log "Configuring Noctalia idle chain"
    need_cmd python3
    [[ -f "$NOCTALIA_CONF" ]] || { warn "Noctalia config not found: $NOCTALIA_CONF"; return 0; }
    backup_once "$NOCTALIA_CONF"
    python3 - "$NOCTALIA_CONF" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1]); s = p.read_text()
def set_key(section, key, value):
    global s
    pat = re.compile(r'(?ms)^(\s*\[' + re.escape(section) + r'\]\s*\n)(.*?)(?=^\s*\[|\Z)')
    m = pat.search(s)
    if not m:
        s = s.rstrip() + f'\n\n[{section}]\n    {key} = {value}\n'
        return
    body = m.group(2)
    kpat = re.compile(r'(?m)^(\s*' + re.escape(key) + r'\s*=\s*)([^\n]+)')
    if kpat.search(body):
        body = kpat.sub(lambda mm: mm.group(1) + str(value), body, count=1)
    else:
        body = body.rstrip() + f'\n    {key} = {value}\n'
    s = s[:m.start()] + m.group(1) + body + ('\n' if not body.endswith('\n') else '') + s[m.end():]
# Timers are chained by behavior_order: 5m lock -> 6m screen-off -> 15m suspend.
for section, key, value in [
    ('idle.behavior.lock', 'enabled', 'true'),
    ('idle.behavior.lock', 'timeout', '300.0'),
    ('idle.behavior.screen-off', 'enabled', 'true'),
    ('idle.behavior.screen-off', 'timeout', '360.0'),
    ('idle.behavior.lock-and-suspend', 'enabled', 'true'),
    ('idle.behavior.lock-and-suspend', 'timeout', '900.0'),
]:
    set_key(section, key, value)
p.write_text(s)
print('Updated Noctalia idle settings')
PY
    if command -v noctalia >/dev/null 2>&1; then
        noctalia config validate "$NOCTALIA_CONF" >/dev/null 2>&1 || warn "Noctalia config validation failed"
        noctalia msg config-reload >/dev/null 2>&1 || warn "Noctalia config reload failed"
    fi
    log "Idle chain: 5m lock -> 6m blank -> 15m suspend"
}

remove_idle() {
    log "Restoring Noctalia config"
    restore_backup "$NOCTALIA_CONF"
}

# ---------------------------------------------------------------------------
status() {
    echo "GPE 6F hook:   $([[ -f "$SYS_HOOK" ]] && echo installed || echo missing)"
    echo "GPE 6F state:  $(cat /sys/firmware/acpi/interrupts/gpe6F 2>/dev/null | tr '\n' ' ' || echo unavailable)"
    echo "Wake command:  $(detect_display_cmd || true)"
    echo "Wake script:   $([[ -f "$WAKE_SCRIPT" ]] && echo installed || echo missing)"
    echo "Wake service:  $(command -v systemctl >/dev/null 2>&1 && systemctl --user is-enabled dynabook-resume-wake.service 2>/dev/null || echo unknown)"
    echo "Noctalia idle: $(command -v noctalia >/dev/null 2>&1 && noctalia msg config-get idle.behavior.screen-off.timeout 2>/dev/null || echo not-installed)"
}

# ---------------------------------------------------------------------------
case "${1:-all}" in
    all)
        install_gpe6f
        install_wake
        install_idle
        status
        ;;
    gpe6f)  install_gpe6f ;;
    wake)   install_wake ;;
    idle)   install_idle ;;
    status) status ;;
    remove)
        remove_gpe6f
        remove_wake
        remove_idle
        if [[ -d "$BACKUP_DIR" ]]; then
            find "$BACKUP_DIR" -maxdepth 1 -type f -delete 2>/dev/null || true
            rmdir "$BACKUP_DIR" 2>/dev/null || true
        fi
        log "Removed. Re-login to apply service changes."
        ;;
    -h|--help|help) usage ;;
    *) die "Unknown mode: $1 (try --help)" ;;
esac
