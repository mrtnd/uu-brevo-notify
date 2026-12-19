#!/usr/bin/env bash
#
# run-tests.sh — dry-run tests for uu-brevo-notify.sh. No email is sent.
#
# Usage:
#   ./tests/run-tests.sh
#
# The notifier refuses to run as non-root, so every case runs inside
# "unshare -r" (a throw-away root user namespace). Nothing outside the
# temporary directory is touched.
#
set -u
set -o pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$REPO_ROOT/uu-brevo-notify.sh"
FAIL=0

if ! command -v unshare >/dev/null 2>&1; then
    printf 'SKIP: unshare (util-linux) is required to fake root for the tests\n'
    exit 0
fi

T="$(mktemp -d "${TMPDIR:-/tmp}/uu-brevo-notify-tests.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT

# Offline stand-in for the shared brevo-alert command.
mkdir -p "$T/bin"
cat > "$T/bin/brevo-alert" <<'EOF'
#!/usr/bin/env bash
set -u
subject=""
mode="send"
dry_run=0
while (( $# )); do
    case "$1" in
        --subject) subject=$2; shift 2 ;;
        --dry-run) dry_run=1; shift ;;
        --test) mode="test"; shift ;;
        --config) shift 2 ;;
        *) echo "stub brevo-alert: unknown argument: $1" >&2; exit 2 ;;
    esac
done
host=$(hostname -s 2>/dev/null || uname -n)
host=${host%%.*}
if [[ $mode == test ]]; then
    subject="[$host] brevo-alert delivery test"
    body="Test message from brevo-alert on $host.
If you received this, the shared Brevo delivery settings work."
else
    body=$(cat)
fi
if (( dry_run )); then
    printf '%s\n' "--- DRY RUN: email not sent ---"
    printf 'To: %s\nSubject: %s\n\n%s\n' "admin@example.com" "$subject" "$body"
else
    printf 'stub brevo-alert: sent %s\n' "$subject"
fi
EOF
chmod 755 "$T/bin/brevo-alert"

reset_fixture() {
    rm -rf "${T:?}/state"
    mkdir -p "$T/state"
    cat > "$T/notify.conf" <<'EOF'
REBOOT_REMIND_HOURS=0
EOF
    chmod 600 "$T/notify.conf"
    rm -f "$T/notify.log" "$T/reboot-required" "$T/reboot-required.pkgs"
}

run_notify() {
    env BREVO_ALERT_BIN="$T/bin/brevo-alert" \
        UU_BREVO_CONF="$T/notify.conf" \
        UU_BREVO_STATE_DIR="$T/state" \
        UU_BREVO_LOG="$T/notify.log" \
        UU_BREVO_UU_LOG="$T/uu.log" \
        UU_BREVO_REBOOT_FILE="$T/reboot-required" \
        UU_BREVO_REBOOT_PKGS_FILE="$T/reboot-required.pkgs" \
        unshare -r "$SRC" "$@"
}

check() {
    local name="$1" needle="$2" output="$3"
    if grep -qF -- "$needle" <<<"$output"; then
        printf 'PASS  %s\n' "$name"
    else
        printf 'FAIL  %s (missing: %s)\n' "$name" "$needle"
        printf '%s\n' "$output" | sed 's/^/      /'
        FAIL=1
    fi
}

# ---------------------------------------------------------------- fixtures --
write_upgrade_log() {
    cat > "$T/uu.log" <<'EOF'
2026-11-19 06:58:30,123 INFO Starting unattended upgrades script
2026-11-19 06:58:30,124 INFO Allowed origins are: o=Debian,a=stable
2026-11-19 06:58:30,200 INFO Packages that will be upgraded: base-files libc6
2026-11-19 06:58:31,300 INFO Writing dpkg log to /var/log/unattended-upgrades/unattended-upgrades-dpkg.log
2026-11-19 06:58:33,000 INFO All upgrades installed
EOF
}

write_quiet_log() {
    cat > "$T/uu.log" <<'EOF'
2026-11-19 06:58:30,123 INFO Starting unattended upgrades script
2026-11-19 06:58:30,124 INFO Allowed origins are: o=Debian,a=stable
2026-11-19 06:58:30,200 INFO No packages found that can be upgraded unattended and no pending auto-removals
EOF
}

# ------------------------------------------------------------------- tests --
reset_fixture
write_upgrade_log
out="$(run_notify updates --dry-run)"
check "updates: subject"            "unattended-upgrades: 2 package(s) upgraded" "$out"
check "updates: package base-files" "base-files"                               "$out"
check "updates: package libc6"      "libc6"                                    "$out"
check "updates: reboot line"        "Reboot: not required"                     "$out"
check "updates: no state in dry-run" "" "$(ls -A "$T/state")"

printf '2026-11-19 06:58:30,123\n' > "$T/state/last_run"
out="$(run_notify updates --dry-run)"
check "updates: duplicate run skipped" "already reported" "$(cat "$T/notify.log")"

reset_fixture
write_quiet_log
out="$(run_notify updates --dry-run)"
check "updates: quiet run" "installed nothing" "$(cat "$T/notify.log")"

reset_fixture
cat > "$T/uu.log" <<'EOF'
2026-11-19 06:58:30,123 INFO Starting unattended upgrades script
2026-11-19 06:58:31,200 INFO Packages that will be upgraded: openssl
2026-11-19 06:58:32,000 ERROR An error occurred: dpkg returned an error
EOF
out="$(run_notify updates --dry-run)"
check "updates: error text" "dpkg returned an error" "$out"

reset_fixture
cat > "$T/uu.log" <<'EOF'
2026-11-19 06:58:30,123 INFO Starting unattended upgrades script
2026-11-19 06:58:32,000 ERROR An error occurred: dpkg returned an error
EOF
out="$(run_notify updates --dry-run)"
check "updates: error-only subject" "FAILED" "$out"

reset_fixture
write_upgrade_log
printf 'linux-image-6.1.0-1\n' > "$T/reboot-required.pkgs"
printf 'linux-image\n' > "$T/reboot-required"
out="$(run_notify updates --dry-run)"
check "updates: reboot required" "reboot required"     "$out"
check "updates: reboot packages" "linux-image-6.1.0-1" "$out"

reset_fixture
printf 'linux-image\n' > "$T/reboot-required"
printf 'linux-image-6.1.0-1\n' > "$T/reboot-required.pkgs"
out="$(run_notify reboot-check --dry-run)"
check "reboot: subject" "reboot required"     "$out"
check "reboot: package" "linux-image-6.1.0-1" "$out"

printf '%s\n' "$(date +%s)" > "$T/state/reboot_last_notified"
out="$(run_notify reboot-check --dry-run)"
check "reboot: already reported" "already reported" "$(cat "$T/notify.log")"

reset_fixture
out="$(run_notify reboot-check --dry-run)"
check "reboot: nothing pending" "no reboot pending" "$(cat "$T/notify.log")"

reset_fixture
out="$(run_notify test --dry-run)"
check "test: subject" "brevo-alert delivery test" "$out"

reset_fixture
out="$(run_notify bogus 2>&1)"
check "args: unknown mode rejected" "unknown argument" "$out"

reset_fixture
rm -f "$T/notify.conf"
write_upgrade_log
out="$(run_notify updates --dry-run)"
check "config: missing tuning config uses defaults" "base-files" "$out"

reset_fixture
printf 'REBOOT_REMIND_HOURS=not-a-number\n' > "$T/notify.conf"
chmod 600 "$T/notify.conf"
out="$(run_notify updates --dry-run 2>&1)"
check "config: non-integer remind hours rejected" "non-negative integer" "$out"

reset_fixture
printf 'REBOOT_REMIND_HOURS=0\n' > "$T/notify.conf"
chmod 644 "$T/notify.conf"
out="$(run_notify updates --dry-run 2>&1)"
check "config: loose permissions rejected" "group/world accessible" "$out"

echo
if (( FAIL )); then
    echo "RESULT: FAILURES"
    exit 1
fi
echo "RESULT: all tests passed"
