#!/bin/bash
# On RHEL/Debian, /bin/sh is often bash itself invoked in POSIX mode (e.g. via
# `sh <this script>`), which still sets $BASH_VERSION but disables bashisms
# like process substitution (>()) used in lib/common.sh - re-exec as real
# bash. (Same guard as install.sh, needed here too since this script can be
# run standalone.)
if [ -z "$BASH_VERSION" ] || shopt -qo posix 2>/dev/null; then
    exec bash "$0" "$@"
fi
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../lib/common.sh"

print_step_title "[Step 6] Start DB & Connection Verification"

if [ -z "$DATA_DIR" ]; then
    unset DATA_DIR
    ver="${DB_VERSION:-${DB_VER:-18}}"
    if [ "$DB_TYPE" == "edb" ]; then
        auto_data_default="/data/edb${ver}"
    else
        auto_data_default="/data/pg${ver}"
    fi
    prompt_default "Data directory path" "$auto_data_default" DATA_DIR "dirpath"
    save_config "DATA_DIR" "$DATA_DIR"
fi

OS_USER="${OS_USER:-$DB_USER}"

# Capturing pg_ctl's output through a command substitution ($(...)) blocks
# forever, because the detached postmaster inherits that pipe's write end
# and never closes it - the substitution waits for EOF that never comes.
# Running it directly (no -l, no $()) avoids that: output streams straight
# to the screen/transcript in real time, and $? still gives pg_ctl's real
# exit code since it's the last command in run_as_db_user's su -c string.
START_RC=0
if run_as_db_user "$OS_USER" "pg_ctl status -D $DATA_DIR" >/dev/null 2>&1; then
    # 이미 떠 있으면 예전엔 그대로 성공 처리해서 Step 5 에서 바꾼 설정
    # (shared_buffers, shared_preload_libraries 등)이 적용되지 않았음.
    # reload 로 반영 가능한 값은 반영하고, 재시작이 필요한 값이 남으면 재시작.
    print_info "PostgreSQL is already running on $DATA_DIR - reloading configuration..."
    run_as_db_user "$OS_USER" "pg_ctl reload -D $DATA_DIR" >/dev/null 2>&1
    sleep 1
    PENDING=$(run_as_db_user "$OS_USER" "psql -p ${DB_PORT:-5432} -d postgres -tA -c \"SELECT string_agg(name, ', ') FROM pg_settings WHERE pending_restart;\"" 2>/dev/null | tr -d '[:space:]')
    if [ -n "$PENDING" ]; then
        print_info "Parameters requiring a restart: $PENDING"
        prompt_default "Restart PostgreSQL now to apply them? (y/n)" "y" RESTART_RUNNING_DB "yn"
        if [ "$RESTART_RUNNING_DB" == "y" ]; then
            run_as_db_user "$OS_USER" "pg_ctl restart -m fast -D $DATA_DIR"
            START_RC=$?
            sleep 2
        else
            print_info "Restart skipped - the parameters above are NOT applied yet."
        fi
    else
        print_info "No parameters pending restart."
    fi
else
    print_info "Starting PostgreSQL as OS user ($OS_USER)..."
    run_as_db_user "$OS_USER" "pg_ctl start -D $DATA_DIR"
    START_RC=$?
    sleep 2
fi

CONN_RC=0
# Connect to the "postgres" maintenance DB explicitly - initdb always creates
# it, but DB_DATABASE (Step 3's "Default DB name") may be a custom name that
# was never actually createdb'd, which would make this a false failure.
VERSION_OUT=$(run_as_db_user "$OS_USER" "psql -p ${DB_PORT:-5432} -d postgres -c 'SELECT version();'" 2>&1)
if [ $? -ne 0 ]; then
    CONN_RC=1
fi

# pg_ctl start fails with a nonzero exit code if a postmaster is already
# running against this DATA_DIR (e.g. re-running this step, or the DB was
# started by an earlier step/session) - that's not an actual failure as
# long as the DB is reachable, so CONN_RC is the real source of truth here.
if [ $CONN_RC -eq 0 ]; then
    if [ $START_RC -ne 0 ]; then
        print_info "pg_ctl start reported an issue, but the database is already reachable (likely already running)."
    fi
    print_success "DB start successful."
else
    print_error "DB start verification failed!"
    if [ $START_RC -ne 0 ]; then
        print_error "pg_ctl start failed (exit code $START_RC). Please check database logs."
    fi
    print_error "psql connection failed. Database is not accepting queries on port ${DB_PORT:-5432}."
    exit 1
fi

print_verification_header "[Step 6] DB Start & Connection Verification Results"
echo "▶ [1. pg_isready Health Check]"
run_as_db_user "$OS_USER" "pg_isready -p ${DB_PORT:-5432}" 2>/dev/null || echo "  (pg_isready check failed)"
echo ""
echo "▶ [2. DB Process Status (ps -ef)]"
ps -ef | grep -E "postgres|edb" | grep -v grep || echo "  (No running processes found)"
echo ""
echo "▶ [3. DB Connection & Version Verification (SELECT version();)]"
echo "$VERSION_OUT"
