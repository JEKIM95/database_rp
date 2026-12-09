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

print_step_title "[Step 3] Environment Variables Setup"

OS_USER="${OS_USER:-$DB_USER}"
OS_GROUP="${OS_GROUP:-$DB_GROUP}"

if [ -z "$OS_USER" ] || ! id "$OS_USER" >/dev/null 2>&1; then
    print_error "OS user '${OS_USER:-(not set)}' does not exist. Run Step 2 first."
    exit 1
fi
OS_GROUP="${OS_GROUP:-$(id -gn "$OS_USER")}"
USER_HOME=$(getent passwd "$OS_USER" | cut -d: -f6)
# 홈이 비었거나 / 이면 아래에서 /.bash_profile, /pgplus_env.sh 를 만들게 되므로 중단
if [ -z "$USER_HOME" ] || [ "$USER_HOME" == "/" ] || [ ! -d "$USER_HOME" ]; then
    print_error "Home directory of OS user '$OS_USER' is invalid ('${USER_HOME}'). Run Step 2 first."
    exit 1
fi
if [ -z "$ENGINE_DIR" ]; then
    print_error "ENGINE_DIR is not set. Run Step 2 first."
    exit 1
fi
# Step 2 에서 데이터 디렉터리를 n(지금 생성 안 함)으로 답한 경우 - PGDATA 에 쓸
# 경로만 여기서 정함 (디렉터리 생성은 Step 4 에서)
if [ -z "$DATA_DIR" ]; then
    unset DATA_DIR
    ver="${DB_VERSION:-18}"
    if [ "$DB_TYPE" == "edb" ]; then auto_data_default="/data/edb${ver}"; else auto_data_default="/data/pg${ver}"; fi
    prompt_default "Data directory path (PGDATA, created in Step 4)" "$auto_data_default" DATA_DIR "dirpath"
    save_config "DATA_DIR" "$DATA_DIR"
fi
cp -rn /etc/skel/.bash_* "$USER_HOME/" 2>/dev/null
chown "$OS_USER:$OS_GROUP" "$USER_HOME"/.bash_* 2>/dev/null

if [ "$DB_TYPE" == "edb" ]; then
    sys_default_port=5444
    default_db="edb"
else
    sys_default_port=5432
    default_db="postgres"
fi
default_port="${DB_PORT:-$sys_default_port}"

prompt_default "DB Connection Username (PostgreSQL account)" "${PGUSER:-${OS_USER:-$default_db}}" PGUSER "username"
save_config "PGUSER" "$PGUSER"
prompt_default "DB Port" "$default_port" DB_PORT "port"
save_config "DB_PORT" "$DB_PORT"

# [Step 3 Pre-check] Checking requested port availability
check_and_confirm_port "$DB_PORT" "Step 3 Pre-check" "Stopping environment variables setup."

prompt_default "Default DB name" "$default_db" DB_DATABASE "token"

ENV_FILE="$USER_HOME/pgplus_env.sh"

# pgplus_env.sh is one file per OS account - if a second PostgreSQL/EDB
# instance reuses the same OS_USER, overwriting it here silently erases the
# first instance's PGDATA/PGPORT for that account. Only the file's owning
# OS_USER's home path is affected, so this cannot false-positive across
# genuinely separate accounts.
if [ -f "$ENV_FILE" ]; then
    EXISTING_PGDATA=$(grep -E '^export PGDATA=' "$ENV_FILE" | tail -n 1 | cut -d= -f2-)
    EXISTING_PGPORT=$(grep -E '^export PGPORT=' "$ENV_FILE" | tail -n 1 | cut -d= -f2-)
    if [ -n "$EXISTING_PGDATA" ] && { [ "$EXISTING_PGDATA" != "$DATA_DIR" ] || [ "$EXISTING_PGPORT" != "$DB_PORT" ]; }; then
        print_check "WARN" "Existing Environment File" "$ENV_FILE already points to a different instance (PGDATA=$EXISTING_PGDATA, PGPORT=$EXISTING_PGPORT). OS user '$OS_USER' can only hold one instance's env vars at a time - overwriting will make that other instance's PGDATA/PGPORT disappear from this account's shell."
        prompt_default "Overwrite anyway? (y/n)" "n" OVERWRITE_ENV_FILE "yn"
        if [ "$OVERWRITE_ENV_FILE" == "n" ]; then
            print_info "Stopping. For a second instance, use a different OS account so each has its own pgplus_env.sh."
            exit 99
        fi
    fi
fi

cat <<EOF > "$ENV_FILE"
export PATH=$ENGINE_DIR/bin:\$PATH
export PGDATA=$DATA_DIR
export PGUSER=$PGUSER
export PGPORT=$DB_PORT
export PGDATABASE=$DB_DATABASE
export LD_LIBRARY_PATH=$ENGINE_DIR/lib
EOF
chown $OS_USER:$OS_GROUP "$ENV_FILE"

if [ -f "$USER_HOME/.bash_profile" ]; then
    if grep -q "pgplus_env.sh" "$USER_HOME/.bash_profile"; then
        # An earlier run may have pointed at a different ENGINE_DIR/home path -
        # always rewrite the existing line to the current ENV_FILE rather than
        # leaving a stale path in place.
        sed -i "s|^.*source[[:space:]].*pgplus_env\.sh.*$|source $ENV_FILE|" "$USER_HOME/.bash_profile"
    else
        echo "source $ENV_FILE" >> "$USER_HOME/.bash_profile"
    fi
elif [ -f "$USER_HOME/.bashrc" ]; then
    if grep -q "pgplus_env.sh" "$USER_HOME/.bashrc"; then
        sed -i "s|^.*source[[:space:]].*pgplus_env\.sh.*$|source $ENV_FILE|" "$USER_HOME/.bashrc"
    else
        echo "source $ENV_FILE" >> "$USER_HOME/.bashrc"
    fi
fi
print_info "Environment variable file created. Verifying application..."

PG_CTL_PATH=$(run_as_db_user "$OS_USER" "which pg_ctl 2>/dev/null")

if [ -n "$PG_CTL_PATH" ]; then
    print_success "Environment variables verified successfully!"
    print_info "pg_ctl path: $PG_CTL_PATH"
else
    print_error "Environment variables (PATH) not applied correctly. Please check $USER_HOME/.bash_profile."
    exit 1
fi

print_verification_header "[Step 3] Environment Variables Setup Results"
if [ -f "$ENV_FILE" ]; then
    echo "▶ [$ENV_FILE contents]"
    cat "$ENV_FILE"
fi
echo ""
echo "▶ [$USER_HOME profile file connection status]"
if [ -f "$USER_HOME/.bash_profile" ]; then
    echo "  .bash_profile connection: $(grep 'pgplus_env.sh' "$USER_HOME/.bash_profile" 2>/dev/null || echo 'None')"
fi
if [ -f "$USER_HOME/.bashrc" ]; then
    echo "  .bashrc connection: $(grep 'pgplus_env.sh' "$USER_HOME/.bashrc" 2>/dev/null || echo 'None')"
fi
echo ""
echo "▶ [Engine Binary Path Verification (which pg_ctl / which psql)]"
echo "  pg_ctl path: ${PG_CTL_PATH:-Not found}"
echo "  psql path  : $(run_as_db_user "$OS_USER" "which psql 2>/dev/null" || echo 'Not found')"
echo ""
echo "▶ [OS User ($OS_USER) Environment Variables Verification]"
run_as_db_user "$OS_USER" "env | grep -E '^(PG|PATH=|LD_LIBRARY_PATH=)' | sort" 2>/dev/null || echo "  (Failed to query user environment variables)"
