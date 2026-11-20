#!/usr/bin/env bash
#
# install.sh — install uu-brevo-notify.sh: Brevo email alerts for
# unattended-upgrades (package installs and pending reboots).
#
# Usage:
#   sudo ./install.sh [--dry-run] [--brevo-conf PATH]
#
# Options:
#   --dry-run           show the actions, change nothing
#   --brevo-conf PATH   read Brevo settings from PATH
#                       (default: ./brevo.conf next to this script)
#
set -u
set -o pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

TARGET_SCRIPT="/usr/local/bin/uu-brevo-notify.sh"
TARGET_CONF="/etc/uu-brevo-notify.conf"
TARGET_STATE_DIR="/var/lib/uu-brevo-notify"
TARGET_UNIT_DIR="/etc/systemd/system"
DROPIN_DIR="$TARGET_UNIT_DIR/apt-daily-upgrade.service.d"

BREVO_CONF=""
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
            --brevo-conf)
                shift
                [[ -n "${1:-}" ]] || die "--brevo-conf needs a path"
                BREVO_CONF="$1"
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
    [[ -f "$SRC_DIR/uu-brevo-notify.sh" ]] || die "missing $SRC_DIR/uu-brevo-notify.sh"
    bash -n "$SRC_DIR/uu-brevo-notify.sh" || die "syntax error in uu-brevo-notify.sh"

    local unit
    for unit in systemd/uu-reboot-notify.service systemd/uu-reboot-notify.timer \
                systemd/apt-daily-upgrade.service.d/uu-brevo-notify.conf; do
        [[ -f "$SRC_DIR/$unit" ]] || die "missing $SRC_DIR/$unit"
    done
}

resolve_brevo_conf() {
    [[ -n "$BREVO_CONF" ]] && return 0
    [[ -f "$SRC_DIR/brevo.conf" ]] && BREVO_CONF="$SRC_DIR/brevo.conf"
    return 0
}

load_brevo_values() {
    [[ -r "$BREVO_CONF" ]] || die "cannot read Brevo config: $BREVO_CONF"
    # shellcheck source=/dev/null
    . "$BREVO_CONF"
    : "${BREVO_API_KEY:?BREVO_API_KEY missing in $BREVO_CONF}"
    : "${SENDER_EMAIL:?SENDER_EMAIL missing in $BREVO_CONF}"
    : "${SENDER_NAME:?SENDER_NAME missing in $BREVO_CONF}"
    : "${RECIPIENT_EMAIL:?RECIPIENT_EMAIL missing in $BREVO_CONF}"
}

prepare_credentials() {
    if [[ -e "$TARGET_CONF" ]]; then
        say "Using existing $TARGET_CONF"
        return 0
    fi
    [[ -n "$BREVO_CONF" ]] || die "no Brevo settings: pass --brevo-conf PATH, or create $TARGET_CONF from config.example.conf"
    load_brevo_values
}

# Escape a value so it can be written inside double quotes in the config.
escape_value() {
    printf '%s' "$1" | sed 's/[\\"$`]/\\&/g'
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
    [[ -e "$TARGET_CONF" ]] && return 0

    say "Writing $TARGET_CONF from $BREVO_CONF (mode 600)"
    local key sender name recipient
    key="$(escape_value "$BREVO_API_KEY")"
    sender="$(escape_value "$SENDER_EMAIL")"
    name="$(escape_value "$SENDER_NAME")"
    recipient="$(escape_value "$RECIPIENT_EMAIL")"

    if (( DRY_RUN )); then
        say "DRY-RUN: would write $TARGET_CONF"
        return 0
    fi

    (
        umask 077
        cat > "$TARGET_CONF" <<EOF
# Brevo settings for uu-brevo-notify.sh (root only).

BREVO_API_KEY="$key"
SENDER_EMAIL="$sender"
SENDER_NAME="$name"
RECIPIENT_EMAIL="$recipient"

# Hours between reminders while a reboot stays pending.
# 0 = notify once per pending reboot.
REBOOT_REMIND_HOURS=0
EOF
    ) || die "cannot write $TARGET_CONF"
    chmod 600 "$TARGET_CONF"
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
    say "  $TARGET_CONF   Brevo credentials (mode 600)"
    say "  $DROPIN_DIR/uu-brevo-notify.conf   runs after apt-daily-upgrade"
    say "  $TARGET_UNIT_DIR/uu-reboot-notify.{service,timer}   daily reboot check"
    say ""
    say "Verify with:"
    say "  sudo $TARGET_SCRIPT test"
    say ""
    say "Inspect later with:"
    say "  systemctl list-timers uu-reboot-notify.timer"
    say "  tail -n 50 /var/log/uu-brevo-notify.log"
}

# ------------------------------------------------------------------ main ----
main() {
    parse_args "$@"
    require_root
    check_prerequisites
    resolve_brevo_conf
    prepare_credentials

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
