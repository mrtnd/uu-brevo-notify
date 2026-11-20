# uu-brevo-notify

Email alerts for `unattended-upgrades` on Debian/Ubuntu, delivered through the
[Brevo](https://www.brevo.com/) transactional email API. No local MTA needed.

Two alerts:

| Alert | When | Trigger |
| --- | --- | --- |
| Packages upgraded (or run failed) | after an `apt-daily-upgrade` run that installed packages or logged an error | `ExecStopPost` drop-in on `apt-daily-upgrade.service` |
| Reboot pending | when `/var/run/reboot-required` appears (once per reboot, or on a configurable interval) | `uu-reboot-notify.timer`, daily at 09:00 |

The upgrade email also flags a pending reboot in the subject and lists the
packages that requested it.

## How it works

`unattended-upgrades` writes every run to
`/var/log/unattended-upgrades/unattended-upgrades.log`. The block after the last
`Starting unattended upgrades script` line describes the most recent run, so
`uu-brevo-notify.sh updates` reads that block, extracts the
`Packages that will be upgraded:` line and any `ERROR` lines, and sends one
email only when there is something to report. The reported run is recorded in
`/var/lib/uu-brevo-notify/last_run` so the same run is never mailed twice.

A systemd drop-in runs that check after `apt-daily-upgrade.service` finishes
(success or failure). A separate daily timer checks the reboot flag.

The script uses `curl` + `jq` to POST to the Brevo API; no `sendmail`, `mailx`
or SMTP credentials are involved.

## Requirements

- Debian or Ubuntu with systemd
- `unattended-upgrades` installed and enabled
- `curl` and `jq`
- A Brevo account with a verified sender address and an API key

## Quick start

```bash
# 1. Provide the Brevo settings (never committed):
cp config.example.conf brevo.conf
chmod 600 brevo.conf
$EDITOR brevo.conf

# 2. Preview, then install as root:
sudo ./install.sh --dry-run
sudo ./install.sh

# 3. Send a test message:
sudo /usr/local/bin/uu-brevo-notify.sh test
```

`install.sh` writes the credentials to `/etc/uu-brevo-notify.conf` (root,
mode 600) and leaves an existing file untouched. Use
`--brevo-conf PATH` to read them from somewhere else, e.g. another project's
config.

## Configuration

`/etc/uu-brevo-notify.conf`:

```sh
BREVO_API_KEY="xkeysib-..."
SENDER_EMAIL="alerts@example.com"   # must be verified in Brevo
SENDER_NAME="debian"
RECIPIENT_EMAIL="admin@example.com"

# Hours between reminders while a reboot stays pending.
# 0 = notify once per pending reboot.
REBOOT_REMIND_HOURS=0
```

Keep the file mode 600; the script warns when it is readable by others.

## Files installed

| Path | Purpose |
| --- | --- |
| `/usr/local/bin/uu-brevo-notify.sh` | the notifier |
| `/etc/uu-brevo-notify.conf` | Brevo credentials and options (mode 600) |
| `/etc/systemd/system/apt-daily-upgrade.service.d/uu-brevo-notify.conf` | hook after unattended upgrades |
| `/etc/systemd/system/uu-reboot-notify.service` | daily reboot check unit |
| `/etc/systemd/system/uu-reboot-notify.timer` | daily reboot check timer |
| `/var/log/uu-brevo-notify.log` | what was sent and when |
| `/var/lib/uu-brevo-notify/` | state: last reported run, last reboot mail |

The timer can be inspected with:

```bash
systemctl list-timers uu-reboot-notify.timer
systemctl status uu-reboot-notify.service
```

## Manual use

```bash
sudo /usr/local/bin/uu-brevo-notify.sh updates --dry-run
sudo /usr/local/bin/uu-brevo-notify.sh reboot-check --dry-run
sudo /usr/local/bin/uu-brevo-notify.sh test
```

`--dry-run` prints the message instead of sending it and changes no state.

## Troubleshooting

```bash
tail -n 50 /var/log/uu-brevo-notify.log
journalctl -u uu-reboot-notify.service
journalctl -u apt-daily-upgrade.service
```

- `ERROR: config not found` — `/etc/uu-brevo-notify.conf` is missing.
- `WARN: Brevo send failed` — the API key, sender verification or network is
  the usual cause; the API response is logged.
- No email after an upgrade — check that the run is recorded in
  `/var/log/unattended-upgrades/unattended-upgrades.log` and that the package
  came from `unattended-upgrades`, not a manual `apt install`.
- No reboot mail — confirm `/var/run/reboot-required` exists and that the
  timer is active.

## Uninstall

```bash
sudo systemctl disable --now uu-reboot-notify.timer
sudo rm -f /etc/systemd/system/uu-reboot-notify.service \
           /etc/systemd/system/uu-reboot-notify.timer \
           /etc/systemd/system/apt-daily-upgrade.service.d/uu-brevo-notify.conf \
           /usr/local/bin/uu-brevo-notify.sh \
           /etc/uu-brevo-notify.conf
sudo rmdir /etc/systemd/system/apt-daily-upgrade.service.d 2>/dev/null
sudo systemctl daemon-reload
sudo rm -rf /var/lib/uu-brevo-notify /var/log/uu-brevo-notify.log
```

## Security notes

- Credentials live only in `/etc/uu-brevo-notify.conf` (root, mode 600) and in
  the local, git-ignored `brevo.conf` used as an install source.
- `config.example.conf` contains placeholders only.
- Rotate the API key in Brevo if it may have leaked, then update
  `/etc/uu-brevo-notify.conf` and re-run the test.
- The notifier runs as root (it reads root-only logs and writes `/var/log`).

## Limitations

- Only `unattended-upgrades` activity is reported; manual `apt install` /
  `apt upgrade` is not.
- A failed `apt-get update` happens before `unattended-upgrade` starts and
  therefore produces no alert; see
  `journalctl -u apt-daily-upgrade.service` for those.
- No automatic reboot is configured or offered.
- The reboot timer only runs when the machine is up; a missed run is caught up
  on the next boot (`Persistent=true`).

## Development

The test suite runs the notifier in throw-away root user namespaces
(`unshare -r`) against temporary fixtures; no email is sent and nothing
outside the temporary directory is touched.

```bash
./tests/run-tests.sh
```

For ad-hoc runs, every path can be overridden:

| Variable | Default |
| --- | --- |
| `UU_BREVO_CONF` | `/etc/uu-brevo-notify.conf` |
| `UU_BREVO_STATE_DIR` | `/var/lib/uu-brevo-notify` |
| `UU_BREVO_LOG` | `/var/log/uu-brevo-notify.log` |
| `UU_BREVO_UU_LOG` | `/var/log/unattended-upgrades/unattended-upgrades.log` |
| `UU_BREVO_REBOOT_FILE` | `/var/run/reboot-required` |
| `UU_BREVO_REBOOT_PKGS_FILE` | `/var/run/reboot-required.pkgs` |

## Repository layout

```
.
├── install.sh                  installer (idempotent, supports --dry-run)
├── uu-brevo-notify.sh          the notifier
├── config.example.conf         credential template (placeholders only)
├── systemd/
│   ├── apt-daily-upgrade.service.d/uu-brevo-notify.conf
│   ├── uu-reboot-notify.service
│   └── uu-reboot-notify.timer
└── tests/run-tests.sh          dry-run test suite
```

## License

Not specified yet.
