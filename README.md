# srvguard

A lightweight **server management, security & monitoring console** for Ubuntu servers.
It is pure Bash with no runtime dependencies. It is built for small cloud VMs and works over SSH.

```
                                           _
   ___ _ ____   ____ _ _   _  __ _ _ __ __| |
  / __| '__\ \ / / _` | | | |/ _` | '__/ _` |
  \__ \ |   \ V / (_| | |_| | (_| | | | (_| |
  |___/_|    \_/ \__, |\__,_|\__,_|_|  \__,_|
                 |___/
  Server management & security toolkit  v1.0.0   · root
────────────────────────────────────────────────────────────────────────────
  CPU ██░░░░░░░░  12%   MEM █████░░░░░  48%   DISK / ███░░░░░░░  31%
  ⚠ 3 security / 12 updates  · web1 up 12d 4h 9m
────────────────────────────────────────────────────────────────────────────
── Main menu ───────────────────────────────────────────────────────────────
   1) Dashboard & live monitor           8) Processes
   2) Security audit & hardening         9) Network & firewall
   3) SSH login analysis                10) Users & access
   4) Fail2ban manager                  11) Logs viewer
   5) Updates & packages                12) Search
   6) Filesystem & disk                 13) Reports & scheduling
   7) Services (systemd)
```

## Install: single file (easiest)

`dist/srvguard` is the whole tool in **one file**, with all modules and the default config inlined. Upload it and install it:

```bash
# on your computer
scp dist/srvguard user@your-server:~
# on the server
sha256sum srvguard          # compare with dist/srvguard.sha256
sudo bash srvguard install  # add --cron for a daily report
rm srvguard                 # the uploaded copy is no longer needed
sudo srvguard
```

`sudo bash srvguard install` puts it in `/usr/local/bin/srvguard` (root-owned, 755). It also creates `/etc/srvguard/srvguard.conf`, the log and state directories (700), log rotation and bash completion.
`sudo srvguard uninstall` removes it again (add `--purge` to also delete config, logs and reports).

Rebuild the single file after changing the sources: `./build.sh`. CI fails if `dist/srvguard` is stale.

## Install: from the repository

```bash
git clone <this repo> && cd my-first-repo
sudo ./install.sh            # installs to /opt/srvguard, command: srvguard
sudo ./install.sh --deps     # + recommended packages (fail2ban, ufw, unattended-upgrades, ...)
sudo ./install.sh --cron     # + daily report at 06:15
sudo ./install.sh --uninstall   # or --purge to also remove config/logs/reports
```

Then run `sudo srvguard` for the interactive console, or `srvguard help` for the commands.

Requirements: Ubuntu 20.04+ / Debian 11+, bash ≥ 4.4 and coreutils. Everything else is optional and detected automatically.

## Features

| Module | What it does |
|---|---|
| **Dashboard** | CPU, memory, swap, load, disks and inodes as colour bars. Pending and security updates, reboot-required, SSH failures, fail2ban bans, failed units, top processes. A **live monitor** with a network rate per interface. |
| **Security audit** | About 45 checks with PASS/WARN/FAIL, a **score and grade**, and a fix hint for every finding. Covers effective `sshd -T` config, firewall, exposed DB/admin ports, auto-updates, UID 0, empty passwords, NOPASSWD sudo, critical file permissions, `~/.ssh` permissions, `ld.so.preload`, sysctl hardening, NTP, AppArmor and logging. **Full mode** also scans for world-writable files, missing sticky bits, orphaned files, unexpected SUID/SGID binaries and executables in `/tmp`. |
| **Hardening wizards** | **SSH**: a drop-in `00-srvguard-hardening.conf`, validated with `sshd -t`, rollback on error, and **anti-lockout** (passwords are only disabled if the admin user has keys and sudo). **Kernel sysctl** (only non-compliant keys). **UFW** setup (the SSH port is always allowed and rate-limited, and verified *before* enabling). |
| **File integrity** | A SHA-256 + permission baseline of `/etc/ssh`, `passwd`, `shadow`, `sudoers`, `/usr/bin`, ... and a check that reports modified, new and removed files. Also `dpkg --verify`, Lynis and chkrootkit integration. |
| **SSH logins** | Parses `auth.log` (and rotated `.gz` files) or journald. Shows successful and failed logins, top attacking IPs with fail2ban status, targeted usernames (and whether they exist), activity per day with a graph, and IP lookup. **Alerts on a successful login from a brute-forcing IP.** |
| **Fail2ban** | Status per jail, banned IPs, ban/unban/check an IP, and recent activity. A guided install writes a `sshd` + `recidive` jail with incremental ban time, **whitelists your own IP**, and verifies the jails really started. |
| **Updates** | Check, upgrade, **security-only** updates, full-upgrade (with a preview), autoremove/clean, reboot status (kernel, needrestart), automatic security updates (optional auto-reboot time), apt history, and package search/install/remove. |
| **Filesystem** | Usage, largest dirs/files, recent changes, inspect (perms, ACL, attrs, owning package), a cleanup assistant (apt cache, journal, rotated logs, old tmp, snaps, docker), mounts and disk-error detection, `/etc` backups with retention. |
| **Services / Processes** | systemd running/failed/enabled units, start/stop/restart/enable (with extra confirmation for critical units), logs, timers and cron, memory per service. Top CPU/RAM, process tree, find, safe kill (TERM, then KILL), zombies, OOM history. |
| **Network** | Interfaces, routes, DNS, traffic, listening ports with PUBLIC/local exposure, connections per remote IP, ping/DNS/port/trace tests, and UFW allow/deny/delete with SSH protection. |
| **Users** | Login accounts (password state, last login), sudoers and NOPASSWD, SSH keys with fingerprints, add a key (validated), full lock (password **and** expiry, which also blocks keys), create an admin user. |
| **Logs / Search** | Errors since boot, kernel warnings, **sudo command history**, view/follow logs with highlighting, a journal size limit, boot history. Search by name, content, attributes, log text (incl. `.gz`), and package ownership. |
| **Reports** | ANSI-free reports (mode 600) with retention, a comparison of the last two audits, and a daily cron job with a syslog summary. |

## Command line (scriptable, cron friendly)

```bash
srvguard status                 # dashboard once
srvguard monitor 2              # live monitor, refresh every 2s (q to quit)
srvguard audit full             # exit code 0 = ok, 1 = warnings, 2 = failures
srvguard ssh ips --all          # top attackers incl. rotated logs (summary|ok|failed|ips|users|days)
srvguard f2b banned
srvguard unban 203.0.113.5
srvguard updates check
srvguard ports | disk
srvguard find '*.conf' /etc     # find files by name
srvguard grep PermitRootLogin /etc/ssh
srvguard integrity init|check
srvguard report --quiet         # for cron; summary goes to syslog
```

`NO_COLOR=1` turns colours off and `SG_ASCII=1` uses ASCII symbols only. Settings live in `/etc/srvguard/srvguard.conf`.

## Security design

- **The config is parsed, never sourced.** Only whitelisted keys with validated values are accepted, and the file is ignored if it isn't root-owned or is group/world-writable.
- **Every user input is validated** (IP/CIDR, port, unit, username, path, pattern) and passed as data (`--`, `-e`). There is no `eval` and nothing is built into a shell string.
- **Fixed `PATH`**, a sanitised environment and non-interactive apt (`--force-confold` keeps your config files).
- **It refuses to run as root unless its code is root-owned and not group/world-writable.** A user-writable script run as root could be edited by that user mid-run. The only exception is `install` from the uploaded copy. The installer sets files to `root:root 755/644`.
- **Hostile environment is neutralised**: shell functions imported from the environment are dropped (an exported `grep()` cannot shadow `grep`). `LD_PRELOAD`, `PYTHONPATH`, `LESSOPEN` and similar are removed. Pagers run with `LESSSECURE=1` (no shell escapes). The locale is fixed, so validation regexes behave the same everywhere. Test hooks (`SG_AUTH_LOG`, ...) are ignored for root.
- **Never writes into user-controlled paths as root**: SSH keys are installed *as the target user* (`runuser`), and symlinked `~/.ssh` or `authorized_keys` files are refused. This prevents the classic "symlink to /etc/shadow" privilege escalation.
- **Untrusted text is sanitised before display**: file names, log lines, process arguments and file contents have their control characters replaced. A file named with terminal escape codes cannot rewrite your terminal, clipboard or output.
- **Updates can't be broken by a dropped SSH session**: apt/dpkg runs detached and ignores Ctrl+C and hang-up, writing to a log, so it always finishes cleanly.
- **User input is never glob-expanded** (`*` stays `*`), so file names in the current directory can't become package names or ports.
- **Anti-lockout everywhere**: SSH hardening only disables root login after verifying the admin can log in (key or password, account not locked, allowed by `AllowUsers`) **and** can actually use sudo (a sudo rule plus a password or NOPASSWD), UFW always keeps SSH open, fail2ban whitelists your IP, the tool won't ban your IP, and it asks for a typed confirmation before denying or deleting SSH rules, stopping `ssh`, or locking your own account.
- **Changes are backed up, validated (`sshd -t`, `fail2ban-client -t`), applied atomically and rolled back** on failure.
- **Audit trail**: every change is logged to `/var/log/srvguard/actions.log` (mode 700 dir) **and** syslog (`authpriv`).
- **Lock file** prevents two runs from changing state at the same time. The tool also waits for dpkg locks (unattended-upgrades).
- Read-only mode for non-root users. State-changing actions require `sudo`.

## Built for small servers

- Metrics are read from `/proc`. The pending-update count is cached, because `apt-check` is slow on small VMs.
- Heavy scans (`find`, `du`, hashing, apt) run under `nice` + `ionice -c3` and never cross filesystems (`-xdev`).
- Results are capped (`MAX_RESULTS`), and content search skips binaries and files over 10 MB.
- About 200 KB on disk. In testing, `status` took about 1 s and the menu header about 0.2 s.

## Testing

```bash
sudo bash srvguard/tests/run_tests.sh   # 134 checks as root (112 as a normal user)
```

The suite covers shellcheck, syntax, validators, **config-injection tests**, **security regressions** (symlink attack on key install, terminal-escape injection, exported-function hijack, env injection, glob expansion, refusal of non-root-owned code), the SSH parser (ISO and legacy syslog formats, `message repeated`, IPv6, `sshd-session`, malicious usernames), table rendering, CLI exit codes, scripted runs of every menu, integrity detection, reports, locking, and the self-check. GitHub Actions runs it on Ubuntu 24.04 for every push.

## Project layout

```
install.sh                 installer / uninstaller (repository mode)
build.sh                   builds the single-file dist/srvguard (+ .sha256)
dist/srvguard              single-file build: upload this to your server
srvguard/srvguard          entry point (menu + CLI)
srvguard/lib/ui.sh         colours, boxes, bars, tables, menus, prompts
srvguard/lib/core.sh       safe env, config parser, logging, validation, locks
srvguard/modules/*.sh      system, security, sshlog, fail2ban, updates, services,
                           network, users, filesystem, search, logs, report
srvguard/conf/             default config
srvguard/tests/            test-suite + fixtures
```

## Roadmap: optional add-ons

- **Alerts** to Telegram, Discord, Slack or e-mail (ntfy.sh) for brute-force success, low disk, failed units and integrity changes.
- **Docker module**: containers, resource usage, logs, restart, image cleanup.
- **Web server module**: nginx/apache status, `nginx -t`, top IPs and status codes from access logs, TLS certificate expiry (certbot).
- **Database helpers**: MySQL/PostgreSQL status, size, and scheduled dumps with retention.
- **Off-site backups** with restic or borg, plus restore tests.
- **Swapfile wizard** and **SSH 2FA** (TOTP via `libpam-google-authenticator`).
- **GeoIP** country for attacking IPs (offline database).
- **Multi-server mode**: run audits on several hosts over SSH and compare scores.
