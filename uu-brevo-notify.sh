#!/usr/bin/env bash
#
# uu-brevo-notify.sh — email alerts about unattended-upgrades via the Brevo API.
#
# Two independent checks:
#   updates       after an unattended-upgrades run: mails the packages that
#                 were installed (or the errors that occurred)
#   reboot-check  daily: mails once (or repeatedly) while a reboot is pending
#
# Usage:
#   uu-brevo-notify.sh updates [--dry-run]
#   uu-brevo-notify.sh reboot-check [--dry-run]
#   uu-brevo-notify.sh test
#
# Configuration: /etc/uu-brevo-notify.conf   (root only, mode 600)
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

# Brevo settings, filled in by load_config().
BREVO_API_KEY="" ; SENDER_EMAIL="" ; SENDER_NAME="" ; RECIPIENT_EMAIL=""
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
    require_command jq
    require_command curl
}

ensure_state_dir() {
    mkdir -p "$STATE_DIR" || die "cannot create state dir $STATE_DIR"
    chmod 700 "$STATE_DIR" 2>/dev/null || true
}

load_config() {
    [[ -f "$CONF_FILE" ]] || die "config not found: $CONF_FILE"
    # shellcheck source=/dev/null
    . "$CONF_FILE"
    : "${BREVO_API_KEY:?BREVO_API_KEY missing in $CONF_FILE}"
    : "${SENDER_EMAIL:?SENDER_EMAIL missing in $CONF_FILE}"
    : "${SENDER_NAME:?SENDER_NAME missing in $CONF_FILE}"
    : "${RECIPIENT_EMAIL:?RECIPIENT_EMAIL missing in $CONF_FILE}"
    REBOOT_REMIND_HOURS="${REBOOT_REMIND_HOURS:-0}"
    check_config_permissions
}

check_config_permissions() {
    local mode
    mode="$(stat -c '%a' "$CONF_FILE" 2>/dev/null)" || return 0
    [[ "$mode" == "600" ]] || warn "config $CONF_FILE has mode $mode (recommended: 600)"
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
# Builds the Brevo payload with jq (handles JSON escaping, incl. newlines).
send_brevo_email() {
    local subject="$1" body="$2" payload response rc

    payload="$(jq -nc \
        --arg name "$SENDER_NAME" \
        --arg sender "$SENDER_EMAIL" \
        --arg to "$RECIPIENT_EMAIL" \
        --arg subject "$subject" \
        --arg body "$body" \
        '{sender:{name:$name,email:$sender},to:[{email:$to}],subject:$subject,textContent:$body}')" \
        || { warn "jq failed to build the Brevo payload"; return 1; }

    response="$(curl -sS --max-time 20 \
        -X POST "https://api.brevo.com/v3/smtp/email" \
        -H "accept: application/json" \
        -H "api-key: $BREVO_API_KEY" \
        -H "content-type: application/json" \
        -d "$payload" 2>&1)"; rc=$?

    if (( rc == 0 )) && [[ "$response" == *'"messageId"'* ]]; then
        return 0
    fi
    warn "Brevo send failed (curl rc=$rc): $response"
    return 1
}

deliver() {
    local subject="$1" body="$2"
    if (( DRY_RUN )); then
        printf '%s\n' "--- DRY RUN: email not sent ---"
        printf 'To: %s\nSubject: %s\n\n%s\n' "$RECIPIENT_EMAIL" "$subject" "$body"
        return 0
    fi
    send_brevo_email "$subject" "$body"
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

build_test_email() {
    email_subject="[$(short_hostname)] uu-brevo-notify test"
    email_body="Test message from uu-brevo-notify.sh on $(short_hostname).

If you received this, the Brevo API settings in $CONF_FILE work.

$(date '+%Y-%m-%d %H:%M:%S')"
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
    build_test_email
    if deliver "$email_subject" "$email_body"; then
        if (( DRY_RUN )); then
            log "test email to $RECIPIENT_EMAIL; dry-run, no email"
        else
            log "test email sent to $RECIPIENT_EMAIL"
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
    (( DRY_RUN )) || check_dependencies

    case "$MODE" in
        updates)      cmd_updates ;;
        reboot-check) cmd_reboot_check ;;
        test)         cmd_test ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
