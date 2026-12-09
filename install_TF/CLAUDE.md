# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A bash-based interactive installer for PostgreSQL / EDB Postgres Advanced Server (EPAS) on RHEL-family and Debian-family Linux. It is meant to be run as root on the target database host (`bash install.sh`). There is no build step, package manager, or test suite — this is operational tooling, not an application.

## Running / testing changes

- Entry point: `bash install.sh` (must run as root on Linux; steps that touch `/etc`, `useradd`, `systemctl`, etc. will fail non-root or on non-Linux).
- `install.sh` prompts for which numbered steps to run (default `2 3 4 5 6`; `all` runs 1-9; `-N` excludes step N).
- There is no CI, linter, or test harness in this repo. Validate changes by:
  - `bash -n <script>` to catch syntax errors.
  - Running the relevant step manually in a disposable VM/container, since most steps mutate system state (sysctl, limits.conf, users, systemd units, actual initdb/postgresql.conf).
- Since steps 4-8 execute real `initdb`, start a real postmaster, and write real systemd units, do not assume a step "works" from reading it — trace the state it depends on from `.install_config` and prior steps.

## Architecture

**Orchestration**: `install.sh` sources `lib/common.sh`, presents the step menu, then calls `run_step` for each selected step, which runs `steps/NN_*.sh` as a subshell via `bash`. Each step script re-sources `lib/common.sh` independently (it's not a persistent shell session — state must round-trip through files).

**State persistence (`.install_config`)**: `lib/common.sh` implements a simple key-value config file at `INSTALL_DIR/.install_config`, written with `save_config KEY VALUE` and loaded with `load_config` (called automatically at the bottom of `common.sh`, so every step starts with prior answers pre-populated). This is how steps run independently yet remember earlier answers (`DB_TYPE`, `OS_USER`, `ENGINE_DIR`, `DATA_DIR`, `DB_PORT`, etc.). Confirmation-only variables (answers to risky prompts, listed in `CONFIRM_ONLY_VARS` at the top of `lib/common.sh`) are never saved, are stripped from the file on each load, and are not auto-applied under `AUTO_CONFIRM` - so they always re-prompt. Any new prompt confirming a destructive or risky action must be added to that list.

**`prompt_default` pattern**: Nearly all user input in `steps/*.sh` goes through `lib/common.sh`'s `prompt_default prompt_text default_val var_name val_type`. It: pulls the current value of `var_name` as the new default if already set, auto-applies without prompting when `AUTO_CONFIRM=y` and the var is already set, validates by `val_type` (`yn`, `port`, `numeric`, `db_type`, `username`, `cidr`, `onoff`, `path` (optional dir: absolute path or `n`/`no` = skip, never created), `dirpath` (required dir, no `n`), `pathlist`, `token`, or freeform), normalizes it (`normalize_prompt_value`: yn/db_type/onoff lowercased because callers compare with `== "n"`; numbers stripped of leading zeros), and persists the answer via `save_config` (except the confirmation-only vars above). Any value interpolated into a `su -c` string or SQL must have a strict `val_type` (`path`, `token`, `username`...). New prompts should follow this pattern rather than raw `read`.

**Step exit-code protocol** (enforced by `run_step` in `install.sh`):
- `0` → success, proceeds to `pause_and_confirm` (asks to continue to next step).
- `99` → user aborted mid-step → whole install stops immediately (`exit 0`).
- `100` → step intentionally skipped (e.g. user answered "n" to "apply this step?") → printed as SKIP, install continues.
- any other non-zero → treated as a hard failure → install stops.

New steps must use these codes deliberately, not just `exit 1` for everything.

**Step pipeline** (`steps/01`..`09`, each independent but relying on `.install_config` state from earlier ones):
1. `01_os_config.sh` — kernel/OS tuning: `logind.conf`, grub (appends `transparent_hugepage=never` to the existing `GRUB_CMDLINE_LINUX` and via `grubby` on BLS systems — never replace the whole cmdline), memory-derived `limits.conf` (nproc/nofile/memlock) and `sysctl.conf` (shmmax/shmall/hugepages/`kernel.sem` — semaphore count formula differs for engine version ≥17 vs older), optional SELinux disable.
2. `02_install_engine.sh` — heaviest step: locates/selects a `.tar`/`.tar.gz` install package, sniffs `DB_TYPE` (postgres vs edb) and version from the filename, runs a read-only pre-check block (root check, OS/arch compatibility, required commands, disk space, existing-file conflicts) that can `WARN` (prompts to continue) or `FAIL` (aborts), then does the actual install: creates OS user/group, extracts the tarball, installs `.deb` via `dpkg`/`apt-get` or `.rpm` via a local `dnf` repo (`install-targets.txt` driven) with fallback to raw `rpm -Uvh`, then creates/chowns `ENGINE_DIR`, `DATA_DIR`, `LOG_DIR`, `ARCHIVE_DIR`, `WAL_DIR`, `TEMP_DIR`, `TBS_DIR`.
3. `03_env_setup.sh` — writes `~OS_USER/pgplus_env.sh` (PATH, PGDATA, PGUSER, PGPORT, PGDATABASE, LD_LIBRARY_PATH) and wires it into `.bash_profile`/`.bashrc`; verifies via `su - OS_USER -c "which pg_ctl"`.
4. `04_initdb.sh` — prepares/validates `DATA_DIR` ownership and emptiness (prompts before overwriting non-empty data dirs), then runs `initdb` as `OS_USER` via `su -`.
5. `05_config_db.sh` — rewrites `pg_hba.conf` auth methods and appends allowed CIDR ranges; appends a `# === Custom Configurations ===` block to `postgresql.conf` (idempotent — re-running truncates and rewrites everything after that marker) with dynamically-calculated `shared_buffers`/`effective_cache_size`/`work_mem` based on host RAM, plus logging and (optionally) archiving settings; supports free-form `key=value` overrides that take priority over the generated values, with an interactive parameter-help/search mode.
6. `06_start_check.sh` — starts the postmaster via `pg_ctl start` as `OS_USER`, verifies with `psql -c 'SELECT version();'` and `pg_isready`.
7. `07_extension.sh` — runs `CREATE EXTENSION IF NOT EXISTS` (default `pg_stat_statements` plus any user-specified) across every non-template database.
8. `08_tablespace.sh` — optional; prompts for `TBS_DIR`/`TEMP_DIR` itself (same as step 2, defaulting to whatever step 2 already set) so it also works when run standalone without step 2 having run first, then exits `100` (SKIP) if both are declined. Otherwise runs `CREATE TABLESPACE` for each `TBS_DIR` entry (comma-separated, name prompted per directory) and for `TEMP_DIR`, then optionally `ALTER SYSTEM SET temp_tablespaces` + `pg_reload_conf()` for the latter. Idempotent by directory location (`pg_tablespace_location(oid)`), not by name, so re-running or a hand-created tablespace under a different name is still detected. Requires the DB to already be running (step 6). Not included in the default `2 3 4 5 6` menu selection - must be selected explicitly or via `all`.
9. `09_systemd.sh` — detects existing related `.service` units (by regex on `postgres|pgsql` or `edb|epas|pas`) to adapt in place, or renders `templates/db.service` (a `{{PLACEHOLDER}}`-style template substituted via `sed`) into a new unit; optionally `enable`/`start`s it.

**`templates/db.service`**: systemd unit template with `{{DB_TYPE}}`, `{{OS_USER}}`, `{{OS_GROUP}}`, `{{DATA_DIR}}`, `{{ENGINE_DIR}}`, `{{EXEC_BIN}}` placeholders substituted by `09_systemd.sh`.

## Conventions to preserve

- All user-facing output/prompts are in the imperative, box-drawn (`━━━`) style established in `lib/common.sh` (`print_step_title`, `print_success`, `print_error`, `print_info`, `print_check PASS|WARN|FAIL`, `print_verification_header`). Every step ends with a "Verification Report" section that re-reads actual system state (files, `ps -ef`, `systemctl status`, `psql` queries) rather than trusting the step's own success flag — keep this pattern for new steps.
- Every meaningful action is logged to `logs/install.log` via `log_message LEVEL msg` (`log_step_start`/`log_step_end` bracket each step); `log_message` masks `$EDB_TOKEN` and strips ANSI color codes before writing — don't bypass this when adding new logging. Per-run full-output transcripts (`install_output_*.log`) also live under `logs/` (`SCRIPT_LOG_DIR` in `lib/common.sh`) rather than `INSTALL_DIR` directly.
- Destructive operations (overwriting data dirs, ignoring port conflicts, disabling SELinux) always go through an explicit `prompt_default ... "n" ...` confirmation defaulting to "no".
- Steps target both RHEL-family (`rpm`/`dnf`/`grubby`) and Debian-family (`dpkg`/`apt-get`) hosts — branch on `check_os` (`/etc/os-release`) rather than assuming one packaging system.
- Directory ownership changes walk up to chown the top-level parent (`setup_directory_with_parent_chown` in step 02) but never chown a system-critical dir itself (`PROTECTED_SYSTEM_DIRS` / `is_protected_system_dir` in `lib/common.sh`: `/opt /usr /root /tmp /var ...`; paths *inside* them are fine). Step 02 also uses it for the ENGINE_DIR parent chown and FAILs pre-check if any target path is one of them — preserve that guard if touching this logic.
