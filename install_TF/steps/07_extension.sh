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

print_step_title "[Step 7] Extension Installation"

OS_USER="${OS_USER:-$DB_USER}"
# Step 3 을 건너뛰고 단독 실행하면 DB_PORT 가 비어 psql -p 가 깨지므로 그때만 물음
if [ -z "$DB_PORT" ]; then
    if [ "$DB_TYPE" == "edb" ]; then def_port=5444; else def_port=5432; fi
    prompt_default "DB Port" "$def_port" DB_PORT "port"
fi

# 확장 이름은 SQL 에 큰따옴표로 감싸 넣으므로(uuid-ossp 처럼 '-' 포함 이름 때문)
# 영숫자/_/- 만 허용 - 따옴표·세미콜론 등으로 SQL 이 바뀌는 것을 막음.
while true; do
    prompt_default "Additional extensions to install with CREATE EXTENSION (space separated, enter n for none, pg_stat_statements included by default)" "${INSTALL_ADDITIONAL_EXTENSIONS:-n}" INSTALL_ADDITIONAL_EXTENSIONS
    if [ "$INSTALL_ADDITIONAL_EXTENSIONS" == "n" ] || [ -z "$INSTALL_ADDITIONAL_EXTENSIONS" ] \
       || [[ "$INSTALL_ADDITIONAL_EXTENSIONS" =~ ^[A-Za-z0-9_\ -]+$ ]]; then
        break
    fi
    print_error "Extension names may contain only letters, digits, '_' and '-'."
    INSTALL_ADDITIONAL_EXTENSIONS=""
    [ "$AUTO_CONFIRM" == "y" ] && unset INSTALL_ADDITIONAL_EXTENSIONS
done
if [ "$INSTALL_ADDITIONAL_EXTENSIONS" == "n" ]; then
    INSTALL_ADDITIONAL_EXTENSIONS=""
fi
save_config "INSTALL_ADDITIONAL_EXTENSIONS" "$INSTALL_ADDITIONAL_EXTENSIONS"

INSTALL_EXTENSIONS="pg_stat_statements $INSTALL_ADDITIONAL_EXTENSIONS"

# SQL 은 stdin 으로 넘겨 su -c / psql -c 이중 따옴표 중첩을 피함.
# 세 번째 인자는 psql 추가 옵션 (예: -tA)
run_sql() {
    local db="$1" sql="$2" opts="$3"
    printf '%s\n' "$sql" | run_as_db_user "$OS_USER" "psql -X -q -v ON_ERROR_STOP=1 $opts -p $DB_PORT -d $(printf '%q' "$db")"
}

DB_LIST_OUT=$(run_sql postgres "SELECT datname FROM pg_database WHERE datname != 'template0' AND (datistemplate = false OR datname = 'template1') AND datallowconn;" "-tA" 2>&1)
if [ $? -ne 0 ] || [ -z "$DB_LIST_OUT" ]; then
    print_error "Failed to get the database list on port $DB_PORT (is the DB running?)."
    print_info "Details: $DB_LIST_OUT"
    exit 1
fi
DB_LIST=()
while IFS= read -r db; do
    [ -n "$db" ] && DB_LIST+=("$db")
done <<< "$DB_LIST_OUT"

has_error=0
for db in "${DB_LIST[@]}"; do
    print_info "Installing Extensions on DB [$db]..."
    for ext in $INSTALL_EXTENSIONS; do
        OUTPUT=$(run_sql "$db" "CREATE EXTENSION IF NOT EXISTS \"$ext\";" 2>&1)
        if [ $? -ne 0 ]; then
            print_error "Error occurred while installing '$ext' Extension on DB [$db]!"
            print_info "Details: $OUTPUT"
            has_error=1
        fi
    done
done

if [ $has_error -eq 0 ]; then
    print_success "Extension installation completed."
else
    print_error "Some extensions failed to install."
fi

print_verification_header "[Step 7] Extension Installation & Registration Results"
for db in "${DB_LIST[@]}"; do
    echo "▶ [Installed Extensions list on DB: $db (SELECT extname, extversion FROM pg_extension)]"
    run_sql "$db" "SELECT extname, extversion FROM pg_extension ORDER BY 1;" 2>/dev/null || echo "  (Failed to query extension list for DB $db)"
    echo ""
done

if [ $has_error -ne 0 ]; then
    exit 1
fi
