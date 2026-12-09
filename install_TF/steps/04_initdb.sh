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

print_step_title "[Step 4] initdb Setup"

OS_USER="${OS_USER:-$DB_USER}"
OS_GROUP="${OS_GROUP:-$DB_GROUP}"

if [ -z "$DATA_DIR" ]; then
    unset DATA_DIR
    ver="${DB_VERSION:-${DB_VER:-18}}"
    if [ "${DB_TYPE}" == "edb" ]; then
        auto_data_default="/data/edb${ver}"
    else
        auto_data_default="/data/pg${ver}"
    fi
else
    auto_data_default="$DATA_DIR"
fi

while true; do
    prompt_default "Data directory path" "$auto_data_default" DATA_DIR "dirpath"
    save_config "DATA_DIR" "$DATA_DIR"

    if [ ! -d "$DATA_DIR" ]; then
        mkdir -p "$DATA_DIR"
        if [ -n "$OS_USER" ]; then
            chown -R "$OS_USER:${OS_GROUP:-$OS_USER}" "$DATA_DIR" 2>/dev/null || true
            chmod 700 "$DATA_DIR" 2>/dev/null || true
        fi
    else
        dir_owner=$(stat -c '%U' "$DATA_DIR" 2>/dev/null)
        if [ -n "$dir_owner" ] && [ "$dir_owner" != "$OS_USER" ]; then
            print_error "Warning: Data directory ($DATA_DIR) owner ($dir_owner) differs from OS user ($OS_USER)!"
            prompt_default "Change ownership of this directory to $OS_USER? (y/n)" "n" FIX_OWNER "yn"
            if [ "$FIX_OWNER" == "y" ]; then
                chown -R "$OS_USER:${OS_GROUP:-$OS_USER}" "$DATA_DIR" 2>/dev/null || true
                chmod 700 "$DATA_DIR" 2>/dev/null || true
            fi
        fi
    fi

    if [ -n "$OS_USER" ]; then
        USER_HOME=$(getent passwd "$OS_USER" | cut -d: -f6)
        ENV_FILE="$USER_HOME/pgplus_env.sh"
        if [ -f "$ENV_FILE" ]; then
            sed -i "s|^export PGDATA=.*|export PGDATA=$DATA_DIR|" "$ENV_FILE" 2>/dev/null || true
        fi
    fi

    if [ -d "$DATA_DIR" ] && [ "$(ls -A "$DATA_DIR" 2>/dev/null)" ]; then
        print_error "Data directory ($DATA_DIR) is not empty. initdb may fail."
        prompt_default "Overwrite existing data? (Warning: Existing data will be lost or corrupted) (y/n)" "n" CONFIRM_OVERWRITE "yn"
        if [ "$CONFIRM_OVERWRITE" == "y" ]; then
            # 예전엔 y 여도 디렉터리를 비우지 않아 initdb 가 "exists but is not empty"
            # 로 항상 실패했음. 실행 중인 클러스터나 시스템 디렉터리는 절대 비우지 않음.
            if is_protected_system_dir "$DATA_DIR"; then
                print_error "Refusing to empty system directory ($DATA_DIR)."
                exit 1
            fi
            if [ -f "$DATA_DIR/postmaster.pid" ]; then
                running_pid=$(head -n 1 "$DATA_DIR/postmaster.pid" 2>/dev/null)
                if [[ "$running_pid" =~ ^[0-9]+$ ]] && kill -0 "$running_pid" 2>/dev/null; then
                    print_error "A server is running on $DATA_DIR (PID $running_pid). Stop it first."
                    exit 1
                fi
            fi
            print_info "Removing existing contents of $DATA_DIR..."
            find "$DATA_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf {} + || { print_error "Failed to empty $DATA_DIR."; exit 1; }
            break
        else
            prompt_default "Specify a different data directory path? (y/n)" "y" CHANGE_PATH "yn"
            if [ "$CHANGE_PATH" == "n" ]; then
                print_info "Stopping initdb execution."
                exit 99
            fi
            DATA_DIR=""
            continue
        fi
    else
        break
    fi
done

prompt_default "DB Encoding" "${DB_ENCODING:-UTF8}" DB_ENCODING "token"
prompt_default "DB Locale (enter C for --no-locale)" "${DB_LOCALE:-C}" DB_LOCALE "token"

if [ "$DB_LOCALE" == "C" ] || [ -z "$DB_LOCALE" ]; then
    LOCALE_ARGS="--no-locale"
else
    LOCALE_ARGS="--locale=$DB_LOCALE"
fi
# The OS account executing initdb (OS_USER) and the DB superuser role it
# creates are two different things - PGUSER (Step 3's "DB Connection
# Username") is the role name actually used for connections later, so pass
# it explicitly via -U. Without this, initdb defaults the superuser role to
# whatever OS user ran it, silently ignoring a PGUSER that differs from
# OS_USER and leaving later steps connecting as a role that was never created.
DB_SUPERUSER="${PGUSER:-${OS_USER:-$DB_USER}}"
INITDB_ARGS="-E $DB_ENCODING $LOCALE_ARGS -U $DB_SUPERUSER -D $DATA_DIR"
if [ -n "$WAL_DIR" ] && [ "$WAL_DIR" != "n" ]; then
    # initdb runs as the unprivileged OS_USER and will fail to create
    # WAL_DIR itself if the path (or its parent) doesn't already exist and
    # isn't owned by that user - make sure it's ready first, same as DATA_DIR.
    setup_directory_with_parent_chown "$WAL_DIR" 700
    # initdb -X 도 비어 있지 않은 WAL 디렉터리면 실패함
    if [ "$(ls -A "$WAL_DIR" 2>/dev/null)" ]; then
        print_error "WAL directory ($WAL_DIR) is not empty."
        if is_protected_system_dir "$WAL_DIR"; then
            print_error "Refusing to empty system directory ($WAL_DIR)."
            exit 1
        fi
        prompt_default "Delete existing files in WAL directory $WAL_DIR? (y/n)" "n" CONFIRM_OVERWRITE_WAL "yn"
        if [ "$CONFIRM_OVERWRITE_WAL" != "y" ]; then
            print_info "Stopping initdb execution."
            exit 99
        fi
        find "$WAL_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf {} + || { print_error "Failed to empty $WAL_DIR."; exit 1; }
    fi
    INITDB_ARGS="$INITDB_ARGS -X $WAL_DIR"
fi

echo "※ Default initdb command: initdb $INITDB_ARGS"
prompt_default "Execute above initdb command as is? (y/n)" "y" USE_DEFAULT_INITDB "yn"

if [ "$USE_DEFAULT_INITDB" == "n" ]; then
    echo "Edit the full initdb options below. - Left/Right arrow keys can be used to navigate"
    read -e -p "initdb options: " -i "$INITDB_ARGS" INITDB_ARGS
fi

OS_USER="${OS_USER:-$DB_USER}"
print_info "Executing initdb command as OS user ($OS_USER): $ENGINE_DIR/bin/initdb $INITDB_ARGS"
if ! su - "$OS_USER" -c "$ENGINE_DIR/bin/initdb $INITDB_ARGS"; then
    print_error "Error occurred while executing initdb. Please check settings."
    exit 1
fi
print_success "initdb completed."

print_verification_header "[Step 4] initdb Execution Results"
echo "▶ [Files in data directory ($DATA_DIR)]"
if [ -d "$DATA_DIR" ]; then
    ls -la "$DATA_DIR"
else
    echo "  (Directory $DATA_DIR does not exist)"
fi

if [ -n "$WAL_DIR" ] && [ "$WAL_DIR" != "n" ] && [ -d "$WAL_DIR" ]; then
    echo ""
    echo "▶ [Files in WAL directory ($WAL_DIR)]"
    ls -la "$WAL_DIR"
fi
