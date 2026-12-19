#!/usr/bin/env bash
#
# install.sh — install uu-brevo-notify.sh: alerts for unattended-upgrades
# package installs/errors and pending-reboot reminders.
#
# Usage:
#   sudo ./install.sh [--dry-run]
#
# Options:
#   --dry-run    show the actions, change nothing
#
# Prerequisite: the shared brevo-alert command must already be installed and
# configured (https://github.com/mrtnd/brevo-alert). Brevo credentials live
# only in /etc/brevo-alert/brevo.env; this installer does not handle them.
#
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

TARGET_SCRIPT="/usr/local/bin/uu-brevo-notify.sh"
TARGET_CONF="/etc/uu-brevo-notify.conf"
TARGET_STATE_DIR="/var/lib/uu-brevo-notify"
TARGET_UNIT_DIR="/etc/systemd/system"
DROPIN_DIR="$TARGET_UNIT_DIR/apt-daily-upgrade.service.d"
ALERT_BIN="${BREVO_ALERT_BIN:-/usr/local/bin/brevo-alert}"

DRY_RUN=0

say() { printf '%s\n' "$*"; }

run() {
    if (( DRY_RUN )); then
        printf 'DRY-RUN: %s\n' "$*"
    else
        "$@"
    fi
}

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

# ---------------------------------------------------------------- startup ---
parse_args() {
    while (( $# )); do
        case "$1" in
            --dry-run|-n) DRY_RUN=1 ;;
            -h|--help)
                say "Usage: $(basename "$0") [--dry-run]"
                exit 0
                ;;
            *) die "unknown argument: $1" ;;
        esac
        shift
    done
}

require_root() {
    (( EUID == 0 )) || die "must be run as root (use sudo)"
}

check_prerequisites() {
    command -v systemctl >/dev/null 2>&1 || die "systemctl not found; systemd is required"
    command -v "$ALERT_BIN" >/dev/null 2>&1 \
        || die "shared delivery command not found: $ALERT_BIN (install and configure https://github.com/mrtnd/brevo-alert first)"
    [[ -f "$SRC_DIR/uu-brevo-notify.sh" ]] || die "missing $SRC_DIR/uu-brevo-notify.sh"
    bash -n "$SRC_DIR/uu-brevo-notify.sh" || die "syntax error in uu-brevo-notify.sh"

    local unit
    for unit in systemd/uu-reboot-notify.service systemd/uu-reboot-notify.timer \
                systemd/apt-daily-upgrade.service.d/uu-brevo-notify.conf; do
        [[ -f "$SRC_DIR/$unit" ]] || die "missing $SRC_DIR/$unit"
    done
}

# --------------------------------------------------------------- install ----
install_script() {
    say "Installing $TARGET_SCRIPT"
    run install -m 755 -o root -g root "$SRC_DIR/uu-brevo-notify.sh" "$TARGET_SCRIPT"
}

install_state_dir() {
    say "Creating $TARGET_STATE_DIR"
    run install -d -m 700 -o root -g root "$TARGET_STATE_DIR"
}

install_config() {
    if [[ -e "$TARGET_CONF" || -L "$TARGET_CONF" ]]; then
        say "Keeping existing $TARGET_CONF"
        return 0
    fi

    say "Installing tuning config $TARGET_CONF (mode 600)"
    run install -m 600 -o root -g root "$SRC_DIR/config.example.conf" "$TARGET_CONF"
}

install_units() {
    say "Installing systemd units"
    run install -d -m 755 -o root -g root "$DROPIN_DIR"
    run install -m 644 -o root -g root \
        "$SRC_DIR/systemd/apt-daily-upgrade.service.d/uu-brevo-notify.conf" \
        "$DROPIN_DIR/uu-brevo-notify.conf"
    run install -m 644 -o root -g root \
        "$SRC_DIR/systemd/uu-reboot-notify.service" "$TARGET_UNIT_DIR/uu-reboot-notify.service"
    run install -m 644 -o root -g root \
        "$SRC_DIR/systemd/uu-reboot-notify.timer" "$TARGET_UNIT_DIR/uu-reboot-notify.timer"
}

reload_systemd() {
    say "Reloading systemd and enabling the daily reboot check"
    run systemctl daemon-reload
    run systemctl enable --now uu-reboot-notify.timer
}

# Do not report the unattended-upgrades run that predates this installation.
seed_reported_run() {
    local log="/var/log/unattended-upgrades/unattended-upgrades.log" sig
    [[ -r "$log" ]] || return 0

    sig="$(awk '/Starting unattended upgrades script/ { s = $1 " " $2 } END { print s }' "$log")"
    [[ -n "$sig" ]] || return 0

    if (( DRY_RUN )); then
        say "DRY-RUN: would mark run $sig as already reported"
        return 0
    fi
    printf '%s\n' "$sig" > "$TARGET_STATE_DIR/last_run"
    chmod 600 "$TARGET_STATE_DIR/last_run"
}

print_next_steps() {
    say ""
    say "Done. Installed:"
    say "  $TARGET_SCRIPT   notifier"
    say "  $TARGET_CONF   reboot tuning (mode 600)"
    say "  $DROPIN_DIR/uu-brevo-notify.conf   runs after apt-daily-upgrade"
    say "  $TARGET_UNIT_DIR/uu-reboot-notify.{service,timer}   daily reboot check"
    say ""
    say "Brevo credentials and transport are provided by the shared brevo-alert"
    say "command (/etc/brevo-alert/brevo.env)."
    say ""
    say "Verify with:"
    say "  sudo /usr/local/bin/brevo-alert --test --dry-run"
    say "  sudo $TARGET_SCRIPT test --dry-run"
    say "  sudo $TARGET_SCRIPT test"
    say ""
    say "Inspect later with:"
    say "  systemctl list-timers uu-reboot-notify.timer"
    say "  tail -n 50 /var/log/uu-brevo-notify.log"
    say "  tail -n 50 /var/log/brevo-alert.log"
}

# ------------------------------------------------------------------ main ----
main() {
    parse_args "$@"
    require_root
    check_prerequisites

    install_script
    install_state_dir
    install_config
    install_units
    seed_reported_run
    reload_systemd
    print_next_steps
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
