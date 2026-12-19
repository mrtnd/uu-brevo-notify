# uu-brevo-notify

Email alerts for `unattended-upgrades` and pending reboots on Debian/Ubuntu,
delivered through the [Brevo](https://www.brevo.com/) transactional email API
by the shared `brevo-alert` command. No local MTA needed.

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

```mermaid
flowchart TD
    subgraph Triggers
        APT["apt-daily-upgrade.service<br/>ExecStopPost drop-in"]
        TIMER["uu-reboot-notify.timer<br/>daily, Persistent=true"]
    end

    subgraph Notify["uu-brevo-notify.sh"]
        UPDATES["updates"]
        REBOOT["reboot-check"]
        ULOG["read latest run from<br/>unattended-upgrades.log"]
        FLAG{"/run/reboot-required?"}
        DUE{"new packages or errors?<br/>run not reported yet?"}
        WAIT{"already notified and<br/>reminder not due?"}
        BUILD["build email<br/>subject + body"]
        DELIVER["brevo-alert --subject<br/>body on stdin"]
        STATE["update state<br/>/var/lib/uu-brevo-notify"]
        DECISION["log decision or failure<br/>/var/log/uu-brevo-notify.log"]
    end

    subgraph Shared["brevo-alert (shared delivery)"]
        CONFIG["read /etc/brevo-alert/brevo.env<br/>600 root:root"]
        API["Brevo API"]
        SLOG["append to<br/>/var/log/brevo-alert.log"]
    end

    APT --> UPDATES --> ULOG --> DUE
    DUE -->|no| DECISION
    DUE -->|yes| BUILD
    TIMER --> REBOOT --> FLAG
    FLAG -->|no| DECISION
    FLAG -->|yes| WAIT
    WAIT -->|yes| DECISION
    WAIT -->|no| BUILD
    BUILD --> DELIVER --> CONFIG --> API
    API --> SLOG
    DELIVER -->|success| STATE --> DECISION
    DELIVER -->|failure| DECISION
```

Delivery is delegated to `brevo-alert`, which reads `/etc/brevo-alert/brevo.env`
and posts to the Brevo HTTP API; no `sendmail`, `mailx` or SMTP credentials are
involved. This unit also owns `/run/reboot-required` alerting, so Monit does
not duplicate the reboot check.

## Requirements

- Debian or Ubuntu with systemd
- `unattended-upgrades` installed and enabled
- Shared `brevo-alert` on `PATH` (`/usr/local/bin/brevo-alert`) with
  `/etc/brevo-alert/brevo.env` configured (verified Brevo sender, API key and
  recipient)

## Quick start

```bash
# 1. Install and configure brevo-alert first (credentials live only there):
#    /usr/local/bin/brevo-alert, /etc/brevo-alert/brevo.env (600 root)

# 2. Preview, then install as root:
sudo ./install.sh --dry-run
sudo ./install.sh

# 3. Send a test message through the shared command:
sudo /usr/local/bin/uu-brevo-notify.sh test
```

`install.sh` requires `brevo-alert` and installs the notifier, units and an
optional tuning config `/etc/uu-brevo-notify.conf` (root, mode 600, copied
from `config.example.conf` only when absent; existing files are left
untouched). There is no separate credential file for this project.

## Configuration

`/etc/uu-brevo-notify.conf` is optional and holds tuning only:

```sh
# Hours between reminders while a reboot stays pending.
# 0 = notify once per pending reboot.
REBOOT_REMIND_HOURS=0
```

The file is a shell fragment sourced as root. If present it must be a regular
file owned by root with no group/world permissions (mode 600); an unsafe file
or a non-integer value is rejected at startup. Missing config uses the default
`REBOOT_REMIND_HOURS=0`. Brevo credentials (`BREVO_API_KEY`,
`BREVO_SENDER_EMAIL`, `ALERT_RECIPIENT_EMAIL`, optional `BREVO_SENDER_NAME`)
live in `/etc/brevo-alert/brevo.env` and are owned by `brevo-alert`.

## Files installed

| Path | Purpose |
| --- | --- |
| `/usr/local/bin/uu-brevo-notify.sh` | the notifier |
| `/etc/uu-brevo-notify.conf` | optional reboot reminder tuning (mode 600) |
| `/etc/systemd/system/apt-daily-upgrade.service.d/uu-brevo-notify.conf` | hook after unattended upgrades |
| `/etc/systemd/system/uu-reboot-notify.service` | daily reboot check unit |
| `/etc/systemd/system/uu-reboot-notify.timer` | daily reboot check timer |
| `/var/log/uu-brevo-notify.log` | decisions: what was scheduled/sent and when |
| `/var/log/brevo-alert.log` | shared delivery results/failures (owned by `brevo-alert`) |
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

`--dry-run` delegates to `brevo-alert --dry-run`, which prints the message
instead of sending it; no state or shared delivery log is changed.

## Troubleshooting

```bash
tail -n 50 /var/log/uu-brevo-notify.log
journalctl -u uu-reboot-notify.service
journalctl -u apt-daily-upgrade.service
```

- `brevo-alert` not found / dependency error — install `brevo-alert` so
  `/usr/local/bin/brevo-alert` is on `PATH`.
- `ERROR: config ... must not be group/world accessible` or invalid
  `REBOOT_REMIND_HOURS` — fix `/etc/uu-brevo-notify.conf` ownership/mode
  (`root:root`, `600`) or set a non-negative integer.
- `WARN: brevo-alert delivery failed for ...` — inspect
  `/var/log/brevo-alert.log` and validate the shared config with
  `sudo brevo-alert --test --dry-run`; the API key, sender verification or
  network is the usual cause.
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
           /etc/uu-brevo-notify.conf   # optional tuning only
sudo rmdir /etc/systemd/system/apt-daily-upgrade.service.d 2>/dev/null
sudo systemctl daemon-reload
sudo rm -rf /var/lib/uu-brevo-notify /var/log/uu-brevo-notify.log
```

## Security notes

- Brevo credentials live only in `/etc/brevo-alert/brevo.env` (root, mode 600),
  owned by the shared `brevo-alert` tool. This repo and its
  `/etc/uu-brevo-notify.conf` contain tuning only; no secrets.
- `config.example.conf` contains no credentials.
- Rotate the API key in Brevo if it may have leaked, then update
  `/etc/brevo-alert/brevo.env` and re-run the test. The shared command keeps
  the key out of process arguments.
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
(`unshare -r`) against temporary fixtures, with a stub `brevo-alert` binary
passed through `BREVO_ALERT_BIN`; no email is sent and nothing outside the
temporary directory is touched.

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
| `BREVO_ALERT_BIN` | `brevo-alert` |

## Repository layout

```
.
├── install.sh                  installer (idempotent, supports --dry-run)
├── uu-brevo-notify.sh          the notifier
├── config.example.conf         optional tuning template (no credentials)
├── systemd/
│   ├── apt-daily-upgrade.service.d/uu-brevo-notify.conf
│   ├── uu-reboot-notify.service
│   └── uu-reboot-notify.timer
└── tests/run-tests.sh          dry-run test suite
```

## License

Not specified yet.
