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

print_step_title "[Step 8] Tablespace Setup"

OS_USER="${OS_USER:-$DB_USER}"

# TBS_DIR/TEMP_DIR are usually already set by Step 2, but this step must also
# work when run on its own (e.g. selecting just "9", or Step 2 was skipped) -
# ask for them here too instead of silently doing nothing just because Step 2
# never ran in this session. If Step 2 already set them, prompt_default shows
# that value as the default instead of "n".
restore_skip_answer TBS_DIR TEMP_DIR
prompt_default "Tablespace (TBS) directory path (comma or space separated, enter n to skip)" "${TBS_DIR:-n}" TBS_DIR "pathlist"
if [ "$TBS_DIR" == "n" ]; then
    TBS_DIR=""
fi
save_config "TBS_DIR" "$TBS_DIR"

prompt_default "TEMP directory path (enter n to skip)" "${TEMP_DIR:-n}" TEMP_DIR "path"
if [ "$TEMP_DIR" == "n" ]; then
    TEMP_DIR=""
fi
save_config "TEMP_DIR" "$TEMP_DIR"

if [ -z "$DB_PORT" ]; then
    if [ "$DB_TYPE" == "edb" ]; then def_port=5444; else def_port=5432; fi
    prompt_default "DB Port" "$def_port" DB_PORT "port"
fi

# 경로 정규화 (끝의 / , // 제거) - pg_tablespace_location() 은 정규화된 경로를
# 돌려주므로 /tbs/ts1/ 로 입력하면 기존 tablespace 를 못 찾고 중복 생성을 시도했음
norm_path() { readlink -m "$1"; }

if [ -z "$TBS_DIR" ] && [ -z "$TEMP_DIR" ]; then
    print_info "No tablespace directories specified - nothing to do."
    exit 100
fi

# Look up by directory location rather than by name, so re-running (or a
# tablespace someone already created by hand under a different name) is
# always detected correctly instead of risking a second CREATE TABLESPACE
# pointed at the same directory.
# SQL 은 stdin 으로 넘겨 su -c / psql -c 따옴표 중첩을 피함
run_sql() {
    printf '%s\n' "$1" | run_as_db_user "$OS_USER" "psql -X -q -v ON_ERROR_STOP=1 $2 -p $DB_PORT -d postgres"
}

find_existing_tbs_name() {
    local path="$1"
    run_sql "SELECT spcname FROM pg_tablespace WHERE pg_tablespace_location(oid) = '$path';" "-tA" 2>/dev/null | tr -d '[:space:]'
}

# tablespace 이름은 SQL 식별자로 그대로 쓰므로 소문자 시작 + 영소문자/숫자/_ 만,
# pg_ 접두어 금지 (예전엔 /tbs/17 -> 이름 "17" 로 CREATE 가 문법 오류).
valid_tbs_name() {
    [[ "$1" =~ ^[a-z_][a-z0-9_]{0,62}$ ]] && [[ "$1" != pg_* ]]
}

# Tablespace names can't come from prompt_default here - it's built around
# one persisted value per variable name, but this asks once per directory in
# a loop, and the location-based lookup above already makes persisting the
# chosen name unnecessary for idempotency.
ask_tbs_name() {
    local path="$1"
    local suggested="$2"
    local name
    suggested="${suggested,,}"
    valid_tbs_name "$suggested" || suggested="tbs_${suggested}"
    valid_tbs_name "$suggested" || suggested="tbs"
    if [ "$AUTO_CONFIRM" == "y" ]; then
        name="$suggested"
        print_info "Tablespace name for $path: $name (Auto Applied)" >&2
    else
        while true; do
            read -e -p "▶ Tablespace name for $path (default: $suggested): " name >&2
            name="${name:-$suggested}"
            valid_tbs_name "$name" && break
            print_error "Invalid name: use lowercase letters, digits and '_', start with a letter or '_', no 'pg_' prefix." >&2
        done
    fi
    echo "$name"
}

create_tablespace() {
    local name="$1"
    local path="$2"
    local output
    output=$(run_sql "CREATE TABLESPACE \"$name\" LOCATION '$path';" 2>&1)
    if [ $? -ne 0 ]; then
        print_error "Failed to create tablespace '$name' at $path."
        print_info "Details: $output"
        exit 1
    fi
    print_success "Tablespace '$name' created at $path."
}

if [ -n "$TBS_DIR" ]; then
    # TBS_DIR accepts comma- or space-separated paths (per the prompt above) -
    # normalize commas to spaces first so a plain word-split handles both.
    read -r -a TBS_PATHS <<< "${TBS_DIR//,/ }"
    for tbs_path in "${TBS_PATHS[@]}"; do
        [ -z "$tbs_path" ] && continue
        tbs_path=$(norm_path "$tbs_path")

        # 이미 등록된 tablespace 면 디렉터리를 건드리지 않음 (chown -R 하면
        # 같은 경로를 쓰는 다른 인스턴스 소유 파일까지 바뀔 수 있음)
        existing_name=$(find_existing_tbs_name "$tbs_path")
        if [ -n "$existing_name" ]; then
            print_info "A tablespace already exists at $tbs_path (name: $existing_name). Skipping."
            continue
        fi
        if [ -d "$tbs_path" ] && [ "$(ls -A "$tbs_path" 2>/dev/null)" ]; then
            print_error "Directory $tbs_path is not empty (another instance's tablespace?) - CREATE TABLESPACE requires an empty directory."
            exit 1
        fi
        setup_directory_with_parent_chown "$tbs_path" 700

        suggested=$(basename "$tbs_path")
        suggested="${suggested//[^a-zA-Z0-9_]/_}"
        tbs_name=$(ask_tbs_name "$tbs_path" "${suggested:-tbs}")
        create_tablespace "$tbs_name" "$tbs_path"
    done
fi

TEMP_TBS_NAME=""
if [ -n "$TEMP_DIR" ]; then
    TEMP_DIR=$(norm_path "$TEMP_DIR")
    TEMP_TBS_NAME=$(find_existing_tbs_name "$TEMP_DIR")
    if [ -n "$TEMP_TBS_NAME" ]; then
        print_info "A tablespace already exists at $TEMP_DIR (name: $TEMP_TBS_NAME). Using it as the temp tablespace."
    else
        if [ -d "$TEMP_DIR" ] && [ "$(ls -A "$TEMP_DIR" 2>/dev/null)" ]; then
            print_error "Directory $TEMP_DIR is not empty (another instance's tablespace?) - CREATE TABLESPACE requires an empty directory."
            exit 1
        fi
        setup_directory_with_parent_chown "$TEMP_DIR" 700
        TEMP_TBS_NAME=$(ask_tbs_name "$TEMP_DIR" "tbs_temp")
        create_tablespace "$TEMP_TBS_NAME" "$TEMP_DIR"
    fi

    # temp_tablespaces 에 지정돼도 CREATE 권한이 없는 일반 사용자의 임시 파일/임시
    # 테이블은 이 tablespace 를 쓰지 못하므로 PUBLIC 에 CREATE 권한 부여 (재실행해도 무해)
    OUTPUT=$(run_sql "GRANT CREATE ON TABLESPACE \"$TEMP_TBS_NAME\" TO PUBLIC;" 2>&1)
    if [ $? -ne 0 ]; then
        print_error "Failed to grant CREATE on tablespace '$TEMP_TBS_NAME' to PUBLIC."
        print_info "Details: $OUTPUT"
        exit 1
    fi
    print_success "Granted CREATE on tablespace '$TEMP_TBS_NAME' to PUBLIC."

    prompt_default "Set postgresql.conf's temp_tablespaces parameter to '$TEMP_TBS_NAME'? (y/n)" "y" SET_TEMP_TABLESPACES "yn"
    if [ "$SET_TEMP_TABLESPACES" == "y" ]; then
        OUTPUT=$(run_sql "ALTER SYSTEM SET temp_tablespaces = '$TEMP_TBS_NAME'; SELECT pg_reload_conf();" 2>&1)
        if [ $? -ne 0 ]; then
            print_error "Failed to set temp_tablespaces."
            print_info "Details: $OUTPUT"
            exit 1
        fi
        print_success "temp_tablespaces set to '$TEMP_TBS_NAME' and configuration reloaded."
    fi
fi

print_verification_header "[Step 8] Tablespace Setup Results"
echo "▶ [Non-default tablespaces (pg_tablespace)]"
run_as_db_user "$OS_USER" "psql -p $DB_PORT -d postgres -c \"SELECT spcname, pg_tablespace_location(oid) AS location FROM pg_tablespace WHERE spcname NOT IN ('pg_default', 'pg_global');\"" 2>/dev/null || echo "  (Failed to query tablespace info)"
if [ -n "$TEMP_DIR" ]; then
    echo ""
    echo "▶ [Current temp_tablespaces setting]"
    run_as_db_user "$OS_USER" "psql -p $DB_PORT -d postgres -c 'SHOW temp_tablespaces;'" 2>/dev/null || echo "  (Failed to query temp_tablespaces)"
    echo ""
    echo "▶ [Temp tablespace privileges (PUBLIC needs C = CREATE)]"
    run_as_db_user "$OS_USER" "psql -p $DB_PORT -d postgres -c \"SELECT spcname, spcacl FROM pg_tablespace WHERE spcname = '$TEMP_TBS_NAME';\"" 2>/dev/null || echo "  (Failed to query tablespace privileges)"
fi
