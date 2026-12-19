#!/usr/bin/env bash
#
# uu-brevo-notify.sh — email alerts about unattended-upgrades through the
# shared brevo-alert delivery command. Also owns pending-reboot reminders.
#
# Two independent checks:
#   updates       after an unattended-upgrades run: mails the packages that
#                 were installed (or the errors that occurred)
#   reboot-check  daily: mails once (or repeatedly) while /run/reboot-required
#                 exists
#
# Usage:
#   uu-brevo-notify.sh updates [--dry-run]
#   uu-brevo-notify.sh reboot-check [--dry-run]
#   uu-brevo-notify.sh test [--dry-run]
#
# Tuning config: /etc/uu-brevo-notify.conf   (optional, root only, mode 600)
# Brevo delivery and credentials are owned by brevo-alert:
#   /usr/local/bin/brevo-alert and /etc/brevo-alert/brevo.env
# Log:           /var/log/uu-brevo-notify.log
# State:         /var/lib/uu-brevo-notify/
#
# Exit status: 0 on success (including "nothing to report"), 1 on failure.
#
set -u
set -o pipefail

# ---------------------------------------------------------------- config ----
CONF_FILE="${UU_BREVO_CONF:-/etc/uu-brevo-notify.conf}"
STATE_DIR="${UU_BREVO_STATE_DIR:-/var/lib/uu-brevo-notify}"
LOG_FILE="${UU_BREVO_LOG:-/var/log/uu-brevo-notify.log}"
UU_LOG="${UU_BREVO_UU_LOG:-/var/log/unattended-upgrades/unattended-upgrades.log}"
REBOOT_FILE="${UU_BREVO_REBOOT_FILE:-/var/run/reboot-required}"
REBOOT_PKGS_FILE="${UU_BREVO_REBOOT_PKGS_FILE:-/var/run/reboot-required.pkgs}"

# Shared delivery command; override the path for tests with BREVO_ALERT_BIN.
ALERT_BIN="${BREVO_ALERT_BIN:-brevo-alert}"

# Set by the optional tuning config.
REBOOT_REMIND_HOURS=0

# Email content, filled in by build_*_email().
email_subject="" ; email_body=""

DRY_RUN=0
MODE=""

# ---------------------------------------------------------------- helper ----
log() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_FILE"
}

warn() {
    log "WARN: $*"
    printf 'WARN: %s\n' "$*" >&2
}

die() {
    log "ERROR: $*"
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

short_hostname() {
    hostname -s 2>/dev/null || hostname
}

# ---------------------------------------------------------------- startup ---
parse_args() {
    while (( $# )); do
        case "$1" in
            --dry-run|-n) DRY_RUN=1 ;;
            updates|reboot-check|test) MODE="$1" ;;
            *) die "unknown argument: $1" ;;
        esac
        shift
    done
    [[ -n "$MODE" ]] || die "usage: $0 {updates|reboot-check|test} [--dry-run]"
}

require_root() {
    (( EUID == 0 )) || die "must be run as root"
}

require_command() {
    command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

check_dependencies() {
    require_command "$ALERT_BIN"
}

ensure_state_dir() {
    mkdir -p "$STATE_DIR" || die "cannot create state dir $STATE_DIR"
    chmod 700 "$STATE_DIR" 2>/dev/null || true
}

load_config() {
    REBOOT_REMIND_HOURS=0

    if [[ ! -e "$CONF_FILE" && ! -L "$CONF_FILE" ]]; then
        return 0
    fi

    # The config file is sourced as root: verify it before executing anything.
    [[ ! -L "$CONF_FILE" ]] || die "config $CONF_FILE must not be a symlink"
    [[ -f "$CONF_FILE" ]] || die "config $CONF_FILE is not a regular file"

    local info owner mode
    info="$(stat -c '%u %a' -- "$CONF_FILE" 2>/dev/null)" \
        || die "cannot stat config: $CONF_FILE"
    read -r owner mode <<<"$info"

    (( owner == EUID )) \
        || die "config $CONF_FILE must be owned by uid $EUID (found uid $owner)"
    [[ "$mode" =~ ^[0-7]{3,4}$ ]] \
        || die "cannot determine permissions of config $CONF_FILE (mode: $mode)"
    (( (8#$mode & 077) == 0 )) \
        || die "config $CONF_FILE has insecure mode $mode (must not be group/world accessible; use 600)"
    [[ -r "$CONF_FILE" ]] || die "cannot read config: $CONF_FILE"

    # Restore runtime options so config assignments cannot override them.
    local keep_mode=$MODE keep_dry_run=$DRY_RUN keep_alert_bin=$ALERT_BIN
    local keep_state=$STATE_DIR keep_log=$LOG_FILE keep_uu_log=$UU_LOG
    local keep_reboot_file=$REBOOT_FILE keep_reboot_pkgs=$REBOOT_PKGS_FILE

    # shellcheck source=/dev/null
    . "$CONF_FILE" || die "cannot read config: $CONF_FILE"

    MODE=$keep_mode
    DRY_RUN=$keep_dry_run
    ALERT_BIN=$keep_alert_bin
    STATE_DIR=$keep_state
    LOG_FILE=$keep_log
    UU_LOG=$keep_uu_log
    REBOOT_FILE=$keep_reboot_file
    REBOOT_PKGS_FILE=$keep_reboot_pkgs

    REBOOT_REMIND_HOURS="${REBOOT_REMIND_HOURS:-0}"
    [[ "$REBOOT_REMIND_HOURS" =~ ^[0-9]+$ ]] \
        || die "config REBOOT_REMIND_HOURS must be a non-negative integer"
}

# ---------------------------------------------------------------- state -----
read_state() {
    local file="$STATE_DIR/$1"
    [[ -f "$file" ]] && cat "$file" || true
}

write_state() {
    local file="$STATE_DIR/$1"
    printf '%s\n' "$2" > "$file.tmp" && mv "$file.tmp" "$file"
}

# State changes are skipped in dry-run mode.
save_state() {
    (( DRY_RUN )) && return 0
    write_state "$@"
}

clear_state() {
    (( DRY_RUN )) && return 0
    rm -f "$STATE_DIR/$1"
}

# ------------------------------------------------------- unattended log -----
# The log is written by unattended-upgrades only; the block after the last
# "Starting" line therefore describes the most recent run.
last_run_block() {
    [[ -r "$UU_LOG" ]] || return 1
    awk '/Starting unattended upgrades script/ { block = "" }
         { block = block $0 "\n" }
         END { printf "%s", block }' "$UU_LOG"
}

last_run_signature() {
    [[ -r "$UU_LOG" ]] || return 1
    awk '/Starting unattended upgrades script/ { sig = $1 " " $2 }
         END { print sig }' "$UU_LOG"
}

extract_packages() {
    grep -o 'Packages that will be upgraded:.*' <<<"$1" \
        | sed 's/^Packages that will be upgraded:[[:space:]]*//' \
        | tr ' ' '\n' \
        | sed '/^$/d' \
        | sort -u
}

extract_errors() {
    grep -E 'ERROR|CRITICAL|Traceback' <<<"$1" | tail -n 10
}

reboot_pending() {
    [[ -e "$REBOOT_FILE" ]]
}

reboot_packages() {
    [[ -r "$REBOOT_PKGS_FILE" ]] && sort -u "$REBOOT_PKGS_FILE" || true
}

# ---------------------------------------------------------------- email -----
deliver() {
    local subject="$1" body="$2" rc

    if (( DRY_RUN )); then
        printf '%s\n' "$body" | "$ALERT_BIN" --subject "$subject" --dry-run
        rc=$?
    else
        printf '%s\n' "$body" | "$ALERT_BIN" --subject "$subject"
        rc=$?
    fi

    if (( rc == 0 )); then
        return 0
    fi
    warn "brevo-alert delivery failed for '$subject' (rc=$rc)"
    return 1
}

build_updates_email() {
    local packages="$1" errors="$2" block="$3"
    local count reboot_text pkg_list err_text

    count="$(grep -c . <<<"$packages" || true)"
    pkg_list="${packages:-(none)}"
    err_text="${errors:-(none)}"

    if reboot_pending; then
        reboot_text="required
  Packages requesting the reboot:
$(reboot_packages | sed 's/^/    /')"
    else
        reboot_text="not required"
    fi

    if (( count > 0 )); then
        email_subject="[$(short_hostname)] unattended-upgrades: $count package(s) upgraded"
    else
        email_subject="[$(short_hostname)] unattended-upgrades: FAILED"
    fi
    reboot_pending && email_subject+=" — reboot required"

    email_body="$(date '+%Y-%m-%d %H:%M:%S') — unattended-upgrades report for $(short_hostname)

Packages upgraded ($count):
$(sed 's/^/  /' <<<"$pkg_list")

Reboot: $reboot_text

Errors:
$(sed 's/^/  /' <<<"$err_text")

Last unattended-upgrades run (tail):
$(tail -n 40 <<<"$block" | sed 's/^/  /')

(Automatic message from uu-brevo-notify.sh — log: $LOG_FILE)"
}

build_reboot_email() {
    local since pkg_list
    since="$(stat -c '%y' "$REBOOT_FILE" 2>/dev/null | cut -d. -f1)"
    pkg_list="$(reboot_packages)"

    email_subject="[$(short_hostname)] reboot required"
    email_body="$(date '+%Y-%m-%d %H:%M:%S') — a reboot is pending on $(short_hostname).

Reboot flagged at: ${since:-unknown}

Packages requesting the reboot:
$(sed 's/^/  /' <<<"${pkg_list:-(none listed)}")

Apply the pending changes with:  sudo reboot

(Automatic message from uu-brevo-notify.sh — log: $LOG_FILE)"
}

# ---------------------------------------------------------------- checks ----
cmd_updates() {
    local block signature packages errors count

    block="$(last_run_block)" || { log "no readable log at $UU_LOG; nothing to do"; return 0; }
    if [[ -z "$block" ]]; then
        log "no unattended-upgrades run recorded yet; nothing to do"
        return 0
    fi

    signature="$(last_run_signature)"
    packages="$(extract_packages "$block")"
    errors="$(extract_errors "$block")"

    if [[ -z "$packages" && -z "$errors" ]]; then
        log "last run (${signature:-unknown}) installed nothing; no email"
        save_state last_run "$signature"
        return 0
    fi

    if [[ -n "$signature" && "$signature" == "$(read_state last_run)" ]]; then
        log "run ${signature:-unknown} already reported; no email"
        return 0
    fi

    count="$(grep -c . <<<"$packages" || true)"
    build_updates_email "$packages" "$errors" "$block"

    if deliver "$email_subject" "$email_body"; then
        save_state last_run "$signature"
        if (( DRY_RUN )); then
            log "run ${signature:-unknown} ($count package(s)); dry-run, no email"
        else
            log "run ${signature:-unknown} reported ($count package(s)); email sent"
        fi
    else
        log "run ${signature:-unknown} reported ($count package(s)); EMAIL FAILED"
        return 1
    fi
}

cmd_reboot_check() {
    local last now interval

    if ! reboot_pending; then
        clear_state reboot_last_notified
        log "no reboot pending"
        return 0
    fi

    last="$(read_state reboot_last_notified)"
    last="${last:-0}"
    now="$(date +%s)"
    interval=$(( REBOOT_REMIND_HOURS * 3600 ))

    if (( last > 0 )); then
        if (( interval == 0 )); then
            log "reboot already reported; no email"
            return 0
        fi
        if (( now - last < interval )); then
            log "reboot reminder not due yet; no email"
            return 0
        fi
    fi

    build_reboot_email
    if deliver "$email_subject" "$email_body"; then
        save_state reboot_last_notified "$now"
        if (( DRY_RUN )); then
            log "reboot pending; dry-run, no email"
        else
            log "reboot pending; email sent"
        fi
    else
        log "reboot pending; EMAIL FAILED"
        return 1
    fi
}

cmd_test() {
    local -a args=(--test)

    (( DRY_RUN )) && args+=(--dry-run)
    if "$ALERT_BIN" "${args[@]}"; then
        if (( DRY_RUN )); then
            log "brevo-alert test dry-run; no email"
        else
            log "brevo-alert test sent"
        fi
    else
        log "test email FAILED"
        return 1
    fi
}

# ---------------------------------------------------------------- main ------
main() {
    parse_args "$@"
    require_root
    load_config
    ensure_state_dir
    check_dependencies

    case "$MODE" in
        updates)      cmd_updates ;;
        reboot-check) cmd_reboot_check ;;
        test)         cmd_test ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
