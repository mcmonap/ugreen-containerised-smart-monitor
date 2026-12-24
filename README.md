# UGREEN Containerised SMART Monitor

**A small, email-first disk health monitor for Linux NAS systems.**

Runs SMART self-tests sequentially, emails a readable result for each disk, optionally sends a separate Linux software RAID report, and exits. No dashboard, database, metrics stack or historical reporting service.

Built for a UGREEN NAS running Fedora CoreOS (FCOS) and Podman, but not tied to a particular NAS model or disk brand.

> **Project status:** Short self-tests and email delivery have been tested on the hardware listed below. Extended tests and recovery from an actual host power cycle have **not** yet been fully validated. Treat this as a practical home-lab tool, not a substitute for backups or a guarantee against disk failure.

## What it does

- Discovers eligible internal rotational ATA/SATA disks and NVMe namespaces automatically.
- Excludes USB-connected drives by default; inclusion is optional.
- Uses one setting, `SMART_TEST_TYPE`, for the requested self-test: `long`, `short` or `none`.
- Skips unsupported self-tests while still sending a health snapshot.
- Runs tests **one drive at a time**, waiting for a result before moving to the next.
- Emails **one report per drive** with an `OK`, `WARNING` or `CRITICAL` summary and detailed SMART information.
- Optionally emails **one separate Linux MD RAID report**, rather than repeating RAID details in every disk email.
- Stores only a small execution queue and current test marker for recovery after interruption.
- Deletes that execution state after a successful run. SMART self-test history remains on the drives themselves.
- Logs start, completion, reporting and errors to stdout/stderr for `journalctl` or `podman logs`.

### Deliberately not included

No historical database, trending, baseline error-counter comparisons, web UI, automatic drive repair, or automatic disk replacement decisions. The email is the report; the drive firmware is the source of SMART information.

## How a run works

```text
Discover disks
    |
    v
For each eligible disk, in sequence
    |
    +-- Test unsupported? --> Health snapshot + SKIPPED email
    |
    +-- SMART_TEST_TYPE=none? --> Health snapshot email
    |
    +-- Start supported test --> Wait --> Read result --> Email
    |
    v
Optional separate MD RAID email
    |
    v
Remove execution state and exit
```

A health snapshot is **not** a passed self-test. If a test result cannot be confirmed, the monitor should report `INCOMPLETE`, not invent a `PASS`.

## Configuration

All settings are environment variables. The examples below use placeholders: substitute your own SMTP server and addresses.

| Variable | Default | Purpose |
|---|---|---|
| `SMART_TEST_TYPE` | `long` | `long`, `short`, or `none`; applies to supported ATA and NVMe self-tests |
| `INCLUDE_HDD` | `true` | Include rotational ATA/SATA disks |
| `INCLUDE_NVME` | `true` | Include NVMe disks |
| `INCLUDE_USB` | `false` | Include USB-attached eligible disks (device/bridge support varies) |
| `INCLUDE_RAID` | `true` | Send a separate Linux MD RAID status email |
| `STATE_DIR` | `/state` | Execution-state directory inside the container |
| `POLL_INTERVAL` | `60` | Seconds between self-test status checks |
| `SMTP_HOST` | `smtp.host.com` | SMTP relay hostname |
| `SMTP_PORT` | `25` | SMTP relay port |
| `MAIL_FROM` | `nas@home.com` | Report sender |
| `MAIL_TO` | `admin@home.com` | Report recipient |

The supplied script uses `msmtp` with **STARTTLS and no SMTP authentication**. It is intended for an SMTP relay that permits this arrangement. Adjust the script if your provider requires authentication or a different transport.

### Test types

| Value | Behaviour |
|---|---|
| `long` | Request an extended self-test where supported; default for monthly checks |
| `short` | Request a short self-test; useful for initial validation |
| `none` | Collect and email SMART health without starting a self-test |

NVMe device self-testing is optional. An NVMe disk can report healthy SMART information even when it does not support self-tests.

## Container image

```text
ghcr.io/mcmonap/ugreen-containerised-smart-monitor:latest
```

The GitHub Actions workflow builds and publishes the image when changes reach `main`, can be triggered manually, and includes a monthly rebuild schedule. Check the repository's Actions tab for build status.

The container requires access to the host's disk devices and sysfs. The examples use `--privileged` and `/dev:/dev` for simplicity on a trusted personal NAS. **This grants broad device access:** do not expose the container to untrusted users or run an unreviewed image with these privileges.

## Try a health-only run first

Create a persistent directory on the host:

```bash
sudo mkdir -p /var/mnt/data/SMART
```

Then run:

```bash
sudo podman run --rm -it \
  --name smart-monitor-test \
  --privileged \
  --network host \
  --volume /dev:/dev \
  --volume /var/mnt/data/SMART:/state:Z \
  -e SMART_TEST_TYPE=none \
  -e INCLUDE_HDD=true \
  -e INCLUDE_NVME=true \
  -e INCLUDE_USB=false \
  -e INCLUDE_RAID=true \
  -e SMTP_HOST=smtp.host.com \
  -e SMTP_PORT=25 \
  -e MAIL_FROM=nas@home.com \
  -e MAIL_TO=admin@home.com \
  ghcr.io/mcmonap/ugreen-containerised-smart-monitor:latest \
  scheduled
```

Expect one email per discovered eligible drive and, if enabled, one separate RAID email. This mode **does not start self-tests**.

Once snapshots and email delivery are confirmed, repeat with `SMART_TEST_TYPE=short` to validate actual self-test handling. Do not enable unattended extended tests until the behaviour has been checked on your own hardware.

## Minimal state and recovery

Two invocation modes are intentional:

- **`scheduled`** starts a new run. It refuses to overwrite an unfinished run.
- **`resume`** continues a saved run, or exits immediately when no work is pending.

The host directory mounted at `/state` contains only temporary execution markers:

```text
/state/active    # current drive, requested test and execution phase
/state/queue     # drives still to process
```

It does **not** contain SMART reports, historical health readings or a database. The firmware of each drive maintains its own SMART logs.

> Mount `/state` on genuinely persistent storage if you need recovery. Without the bind mount, state can be lost when the container is recreated.

**Do not manually start the monthly service with `SMART_TEST_TYPE=long` merely to test the Quadlet.** Use a separate manual health-only container run first.

### Deployment considerations

- The monthly and boot-recovery services share the same state directory. Avoid starting them concurrently; **this version does not use `flock`**. A boot that coincides with the monthly timer deserves additional systemd ordering validation before unattended deployment.
- Verify the generated Quadlet services on your actual Podman/systemd version. The `.container` files are inputs to the Quadlet generator, not persistent Podman containers.
- The data partition must be mounted before either service starts. `RequiresMountsFor=` expresses this dependency when systemd knows the mount.
- Confirm the recovery behaviour after a real reboot before relying on it for unattended long tests.
- Extended ATA tests can run for many hours. Do not confuse `TimeoutStartSec=300` (service start-up) with a five-minute self-test deadline.

## Understanding email results

A report begins with a human-readable summary, for example:

```text
SUMMARY: OK - No immediate SMART warnings detected
Self-test: PASS
Drive: /dev/sda
Serial: JEHS1ZUN
```

- **OK**: no immediate warnings detected in the fields assessed.
- **WARNING**: a concerning health indicator, missing information, or an unconfirmed test result.
- **CRITICAL**: a reported failed health assessment or failed self-test.
- **PASS / FAIL**: the self-test outcome, separate from overall SMART health.
- **SKIPPED**: the requested self-test was not supported; a health snapshot can still be reported.
- **SNAPSHOT**: no self-test was requested.
- **INCOMPLETE**: the test outcome could not be confirmed.

An `OK` summary is not a promise that a disk cannot fail. Review the details and maintain independent backups.

## Troubleshooting

**No emails:** Check the SMTP relay, network/DNS readiness, recipient address, and `podman logs` or `journalctl`. The example uses unauthenticated STARTTLS on port 25.

**A test seems slow:** The drive's recommended polling time is an estimate, not a guarantee. The script also checks periodically rather than continuously.

**`scheduled` refuses to start:** Look for `active` and `queue` under the persistent state directory. An unfinished run should normally be handled with `resume`, not by deleting state blindly.

**An NVMe test is skipped:** Check whether the controller advertises Device Self-test support. SMART health reporting can still work without that optional feature.

**Recovery reports `INCOMPLETE`:** The previous test may have been interrupted or its outcome could not be established. Read the drive's self-test log and SMART details; do not treat an older successful test as proof of a new one.

**The container appears to hang:** Check the controller's live self-test status separately and inspect logs. Avoid starting a second monitoring instance against the same devices.

## Philosophy

**Discover. Test. Wait. Assess. Email. Move on.**

This project exists to provide a useful heads-up when something deserves attention, not to become another system to administer.

---

*Use at your own risk. SMART monitoring complements, but never replaces, backups, RAID monitoring and sensible hardware maintenance.*
