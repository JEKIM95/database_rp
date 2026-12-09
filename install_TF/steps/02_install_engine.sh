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

print_step_title "[Step 2] Package Installation & Directory/User Setup"

# ==============================================================================
# Step 1: Configuration Prompts (100% read-only, no system changes)
# ==============================================================================
prompt_default "Path to tar file directory (enter skip to skip installation)" "${TAR_PATH:-.}" TAR_PATH
save_config "TAR_PATH" "$TAR_PATH"

TAR_FILE=""
if [ "$TAR_PATH" != "skip" ] && [ -n "$TAR_PATH" ]; then
    if [ -f "$TAR_PATH" ]; then
        TAR_FILE="$TAR_PATH"
        echo "[INFO] Using package file: $TAR_FILE"
    elif [ -d "$TAR_PATH" ]; then
        TAR_FILES=($(find "$TAR_PATH" -maxdepth 1 \( -name "*.tar" -o -name "*.tar.gz" \) 2>/dev/null))
        if [ ${#TAR_FILES[@]} -eq 0 ]; then
            echo "[ERROR] No installation package (.tar, .tar.gz) found in path ($TAR_PATH)."
            TAR_FILE=""
        elif [ ${#TAR_FILES[@]} -eq 1 ]; then
            TAR_FILE="${TAR_FILES[0]}"
            echo "[INFO] Found package file: $TAR_FILE"
        else
            echo "The following installation package files were found:"
            for i in "${!TAR_FILES[@]}"; do
                echo "  $((i+1)). ${TAR_FILES[$i]}"
            done
            while true; do
                read -e -p "▶ Select package file number (1-${#TAR_FILES[@]}): " sel_idx
                if [ -z "$sel_idx" ]; then
                    print_error "Package selection is required. Please enter a number between 1 and ${#TAR_FILES[@]}."
                    continue
                fi
                if [[ "$sel_idx" =~ ^[0-9]+$ ]] && [ "$sel_idx" -ge 1 ] && [ "$sel_idx" -le "${#TAR_FILES[@]}" ]; then
                    TAR_FILE="${TAR_FILES[$((sel_idx-1))]}"
                    break
                fi
                print_error "Invalid selection. Please enter a number between 1 and ${#TAR_FILES[@]}."
            done
        fi
    fi
    save_config "TAR_FILE" "$TAR_FILE"
fi

detected_type=""
ver_hint=""
if [ -n "$TAR_FILE" ]; then
    base_f=$(basename "$TAR_FILE")
    base_lower=$(echo "$base_f" | tr '[:upper:]' '[:lower:]')
    if [[ "$base_lower" == *"epas"* || "$base_lower" == *"edb"* ]]; then
        detected_type="edb"
    elif [[ "$base_lower" == *"pg"* || "$base_lower" == *"postgres"* ]]; then
        detected_type="postgres"
    fi
    
    # 아키텍처/OS 토큰의 숫자(x86_64 의 64, rhel8/el9 의 8/9 등)를 버전으로
    # 오인하지 않도록 먼저 제거 (예전엔 postgresql18-x86_64.tar -> 64 로 인식)
    ver_src=$(echo "$base_lower" | sed -E 's/(x86_64|x86-64|aarch64|amd64|arm64|ppc64le|s390x|i[3-6]86|x64|x86|win64|64bit|32bit)//g; s/(rhel|el|centos|rocky|almalinux|alma|oracle|ol|ubuntu|debian|deb)[0-9]+([._][0-9]+)*//g')
    if [[ "$ver_src" =~ (postgresql|postgres|pgsql|pg|epas|edb-as|edbas|as)[-_]?([0-9]+) ]]; then
        ver_hint="${BASH_REMATCH[2]}"
    elif [[ "$ver_src" =~ (^|[^0-9])([0-9]+)\. ]]; then
        ver_hint="${BASH_REMATCH[2]}"
    fi
    # 메이저 버전으로 말이 되는 범위(9~99)만 인정 - 날짜/빌드번호 같은 숫자를
    # 버전으로 쓰지 않도록. 범위를 벗어나면 버전 미상으로 처리.
    if [ -n "$ver_hint" ]; then
        ver_hint=$((10#$ver_hint))
        if [ "$ver_hint" -lt 9 ] || [ "$ver_hint" -gt 99 ]; then
            print_info "Ignoring implausible version '$ver_hint' parsed from $base_f."
            ver_hint=""
        fi
    fi
fi

# 경로에서 엔진 메이저 버전 추출: pgsql-18, pg18, as17, postgresql/16 처럼
# 엔진 접두어 바로 뒤 숫자를 우선 사용 (/engine/pg18_2 의 2 같은 꼬리 숫자를
# 버전으로 오인하지 않도록). 없을 때만 마지막 숫자.
ver_from_path() {
    local p="${1,,}"
    if [[ "$p" =~ (postgresql|postgres|pgsql|pg|epas|edb-as|edbas|as)[-_/]?([0-9]+) ]]; then
        echo "${BASH_REMATCH[2]}"
    else
        echo "$p" | grep -o '[0-9]\+' | tail -n 1
    fi
}

# .install_config 에서 불러온 (이전 실행의) 엔진 종류 - 아래에서 엔진 종류가
# 바뀌었는지 판단하는 기준
PREV_DB_TYPE="$DB_TYPE"
PREV_DB_VERSION="$DB_VERSION"

default_type="${detected_type:-postgres}"
if [ -n "$detected_type" ]; then
    DB_TYPE="$detected_type"
fi
prompt_default "Engine type (postgres or edb)" "$default_type" DB_TYPE "db_type"
save_config "DB_TYPE" "$DB_TYPE"

if [ "$DB_TYPE" == "edb" ]; then
    default_user="enterprisedb"
else
    default_user="postgres"
fi

# DB_TYPE 이 이전 설정과 다른 엔진으로 바뀌면, 이전 엔진 기준 경로는 버림.
# 경로 문자열(pgsql/edb)만으로 판단하면 /engine/pg18 같은 사용자 지정 경로를
# 못 잡으므로, 저장돼 있던 DB_TYPE 과 직접 비교하고 경로 문자열은 보조로만 쓴다.
if [ "$DB_TYPE" == "edb" ]; then
    other_type_hint="pgsql"
    other_default_user="postgres"
else
    other_type_hint="edb"
    other_default_user="enterprisedb"
fi
if { [ -n "$PREV_DB_TYPE" ] && [ "$PREV_DB_TYPE" != "$DB_TYPE" ]; } || [[ "${ENGINE_DIR:-}" == *"$other_type_hint"* ]]; then
    print_info "Engine type changed (${PREV_DB_TYPE:-unknown} -> $DB_TYPE): discarding paths saved for the previous engine."
    # ARCHIVE_INPUT/LOG_DIR_INPUT 가 실제 프롬프트 변수라 같이 지워야 이전 값이 기본값으로 안 나옴
    unset ENGINE_DIR DATA_DIR LOG_DIR LOG_DIR_INPUT ARCHIVE_DIR ARCHIVE_INPUT WAL_DIR TEMP_DIR TBS_DIR
    if [ "$OS_USER" == "$other_default_user" ]; then
        [ "$OS_GROUP" == "$OS_USER" ] && unset OS_GROUP
        unset OS_USER
    fi
fi

prompt_default "OS Username (Linux account)" "${OS_USER:-$default_user}" OS_USER "username"
save_config "OS_USER" "$OS_USER"

# 이미 만들어져 있는 계정이면 그 계정의 실제 기본 그룹을 기본값으로 - 계정
# 이름과 같은 그룹을 가정하면 (예: postgres 계정이 dba 그룹) 디렉토리는
# postgres:postgres 로, initdb 가 만드는 파일은 postgres:dba 로 섞인다.
existing_user_group=$(id -gn "$OS_USER" 2>/dev/null)
if [ -n "$existing_user_group" ] && [ -n "$OS_GROUP" ] && [ "$OS_GROUP" != "$existing_user_group" ]; then
    print_info "Existing OS user '$OS_USER' belongs to primary group '$existing_user_group' (saved value was '$OS_GROUP')."
    OS_GROUP="$existing_user_group"
fi
prompt_default "OS Group name (Linux group)" "${OS_GROUP:-${existing_user_group:-$OS_USER}}" OS_GROUP "username"
save_config "OS_GROUP" "$OS_GROUP"

if [ "$DB_TYPE" == "edb" ]; then
    engine_glob="/usr/edb/as*"
    engine_prefix="/usr/edb/as"
else
    engine_glob="/usr/pgsql-*"
    engine_prefix="/usr/pgsql-"
fi
if [ -n "$ver_hint" ]; then
    AUTO_ENGINE_DIR="${engine_prefix}${ver_hint}"
else
    AUTO_ENGINE_DIR=$(ls -1d $engine_glob 2>/dev/null | sort -V | tail -n 1)
    AUTO_ENGINE_DIR="${AUTO_ENGINE_DIR:-${engine_prefix}15}"
fi

# 이전 실행에서 저장된 경로가 다른 메이저 버전용이면 (예: PG18 패키지인데
# ENGINE_DIR=/engine/pg17) 그대로 기본값으로 쓰면 18 바이너리가 pg17 경로에
# 깔리고 DB_VERSION 도 17 로 잘못 저장된다. 경로 안의 마지막 버전 숫자만
# 패키지 버전으로 바꿔서 사용자 지정 경로 형태는 유지한다.
if [ -n "$ver_hint" ] && [ -n "$ENGINE_DIR" ]; then
    # 이전 실행에서 저장된 DB_VERSION 이 기준 (경로 숫자는 /engine/pg18_2 처럼
    # 버전이 아닐 수 있음). 예전 설정 파일처럼 DB_VERSION 이 없을 때만 경로에서 추정.
    saved_ver="${PREV_DB_VERSION:-$(ver_from_path "$ENGINE_DIR")}"
    if [ -n "$saved_ver" ] && [ "$saved_ver" != "$ver_hint" ]; then
        print_info "Saved paths are for version $saved_ver, but the package is version $ver_hint - updating version in saved paths."
        for var in ENGINE_DIR DATA_DIR ARCHIVE_INPUT ARCHIVE_DIR LOG_DIR_INPUT LOG_DIR WAL_DIR TEMP_DIR; do
            old_val="${!var}"
            if [[ "$old_val" =~ ^(.*[^0-9])${saved_ver}([^0-9].*)?$ ]]; then
                new_val="${BASH_REMATCH[1]}${ver_hint}${BASH_REMATCH[2]}"
                printf -v "$var" '%s' "$new_val"
                echo "  $var: $old_val -> $new_val"
            fi
        done
    fi
fi

if [ -n "$ver_hint" ] && [ -z "$ENGINE_DIR" ]; then
    ENGINE_DIR="$AUTO_ENGINE_DIR"
fi

prompt_default "Engine directory" "$AUTO_ENGINE_DIR" ENGINE_DIR "dirpath"
save_config "ENGINE_DIR" "$ENGINE_DIR"

# DB_VERSION 은 실제로 설치되는 패키지 버전(ver_hint)이 우선. 패키지 설치를
# 건너뛴 경우엔 이미 깔려 있는 바이너리 버전, 그것도 없으면 경로 숫자로 판단.
ENGINE_PATH_VER=$(ver_from_path "$ENGINE_DIR")
get_engine_bin_major() {
    local dir=$1 bin
    for bin in "$dir/bin/postgres" "$dir/bin/edb-postgres"; do
        if [ -x "$bin" ]; then
            "$bin" -V 2>/dev/null | grep -o '[0-9]\+' | head -n 1
            return
        fi
    done
}
if [ -n "$ver_hint" ]; then
    VER="$ver_hint"
else
    VER=$(get_engine_bin_major "$ENGINE_DIR")
    VER="${VER:-${ENGINE_PATH_VER:-15}}"
fi
save_config "DB_VERSION" "$VER"

# 이미 있는 계정의 홈이 ENGINE_DIR 과 다르면 바꿀지 확인. 기본값은 기존 홈의
# 성격에 따라 정한다:
#   - 기존 홈이 다른 엔진 디렉토리 (bin/postgres 존재, 예: /usr/pgsql-17 -> 18 업그레이드) -> y
#   - 일반 디렉토리 (예: 수동으로 만든 /home/postgres) -> n (의도적으로 정한 홈이므로 유지)
# 매 실행마다 상황 기반 기본값을 다시 넣으므로 AUTO_CONFIRM 모드에서도 그 기본값이 적용된다.
CHANGE_USER_HOME=""
EXISTING_USER_HOME=""
if getent passwd "$OS_USER" > /dev/null; then
    EXISTING_USER_HOME=$(getent passwd "$OS_USER" | cut -d: -f6)
    if [ "$(readlink -m -- "$EXISTING_USER_HOME")" != "$(readlink -m -- "$ENGINE_DIR")" ]; then
        if [ -x "$EXISTING_USER_HOME/bin/postgres" ] || [ -x "$EXISTING_USER_HOME/bin/edb-postgres" ]; then
            CHANGE_USER_HOME="y"
        else
            CHANGE_USER_HOME="n"
        fi
        prompt_default "Existing OS user '$OS_USER' home is $EXISTING_USER_HOME. Change it to $ENGINE_DIR? (y/n)" "$CHANGE_USER_HOME" CHANGE_USER_HOME "yn"
    fi
fi

if [ "$DB_TYPE" == "postgres" ]; then
    DIR_PREFIX="pg"
else
    DIR_PREFIX="$DB_TYPE"
fi

AUTO_DATA_DIR="/data/${DIR_PREFIX}${VER}"
AUTO_ARCHIVE_DIR="/archive/${DIR_PREFIX}${VER}"

# 이전 실행에서 n(생성 안 함)으로 답해 빈 값으로 저장된 경우 n 으로 되돌림
restore_skip_answer DATA_DIR
if [ -n "$ver_hint" ] && [ -z "$DATA_DIR" ]; then
    DATA_DIR="$AUTO_DATA_DIR"
fi
if [ -n "$ver_hint" ] && [ -z "$ARCHIVE_INPUT" ]; then
    ARCHIVE_INPUT="$AUTO_ARCHIVE_DIR"
    ARCHIVE_DIR="$AUTO_ARCHIVE_DIR"
fi

prompt_default "Data directory (e.g. /data/${DIR_PREFIX}${VER}, enter n to skip creating it now - Step 3/4 will ask)" "$AUTO_DATA_DIR" DATA_DIR "path"
if [ "$DATA_DIR" == "n" ]; then
    DATA_DIR=""
fi
save_config "DATA_DIR" "$DATA_DIR"

prompt_default "Log directory path (enter n to use default inside data directory)" "n" LOG_DIR_INPUT "path"
if [ "$LOG_DIR_INPUT" == "n" ]; then
    LOG_DIR=""
else
    LOG_DIR="$LOG_DIR_INPUT"
fi
save_config "LOG_DIR" "$LOG_DIR"

prompt_default "Archive directory path (enter n to skip archiving)" "$AUTO_ARCHIVE_DIR" ARCHIVE_INPUT "path"
if [ "$ARCHIVE_INPUT" == "n" ]; then
    ARCHIVE_DIR=""
else
    ARCHIVE_DIR="$ARCHIVE_INPUT"
fi
save_config "ARCHIVE_INPUT" "$ARCHIVE_INPUT"
save_config "ARCHIVE_DIR" "$ARCHIVE_DIR"

restore_skip_answer WAL_DIR TEMP_DIR TBS_DIR
prompt_default "WAL directory path (enter n to use default <data dir>/pg_wal)" "n" WAL_DIR "path"
if [ "$WAL_DIR" == "n" ]; then
    WAL_DIR=""
fi
save_config "WAL_DIR" "$WAL_DIR"

prompt_default "TEMP directory path (enter n to skip creation)" "n" TEMP_DIR "path"
if [ "$TEMP_DIR" == "n" ]; then
    TEMP_DIR=""
fi
save_config "TEMP_DIR" "$TEMP_DIR"

prompt_default "Tablespace (TBS) directory path (comma or space separated, enter n to skip)" "n" TBS_DIR "pathlist"
if [ "$TBS_DIR" == "n" ]; then
    TBS_DIR=""
fi
save_config "TBS_DIR" "$TBS_DIR"

# ==============================================================================
# Step 2: Pre-check Validation Before Installation (100% read-only)
# ==============================================================================
has_fail=0
has_warn=0

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "        [Step 2 Pre-check] System & Directory Validation Before Installation"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

# 1. Root permission check
if [ "$EUID" -ne 0 ]; then
    print_check "FAIL" "Root Permission Check" "Root permission required. Current UID: $EUID"
    has_fail=1
else
    print_check "PASS" "Root Permission Check" "Root permission confirmed"
fi

# 2. OS & Version compatibility
check_os
if [[ "$OS_ID" == *"rhel"* || "$OS_ID" == *"centos"* || "$OS_ID" == *"rocky"* || "$OS_ID" == *"almalinux"* || "$OS_ID" == *"ubuntu"* || "$OS_ID" == *"debian"* ]]; then
    print_check "PASS" "OS & Version Compatibility" "Supported OS confirmed ($OS_ID $OS_VER)"
else
    print_check "WARN" "OS & Version Compatibility" "Non-officially supported OS detected ($OS_ID $OS_VER)"
    has_warn=1
fi

# 3. CPU architecture check
sys_arch=$(uname -m)
if [ "$TAR_PATH" != "skip" ] && [ -n "$TAR_FILE" ] && [ -f "$TAR_FILE" ]; then
    arch_matched=0
    base_f=$(basename "$TAR_FILE")
    if [[ "$base_f" == *"$sys_arch"* ]] || [[ "$sys_arch" == "x86_64" && ( "$base_f" == *"amd64"* || "$base_f" == *"x64"* ) ]]; then
        arch_matched=1
    elif tar -tf "$TAR_FILE" 2>/dev/null | grep -Eiq "(${sys_arch}|amd64|x64)"; then
        arch_matched=1
    fi
    if [ $arch_matched -eq 1 ]; then
        print_check "PASS" "CPU & Package Architecture Match" "System architecture ($sys_arch) matches package specifications."
    else
        print_check "WARN" "CPU & Package Architecture Match" "Architecture keyword ($sys_arch) not found in package file."
        has_warn=1
    fi
else
    print_check "PASS" "CPU & Package Architecture Match" "Skipping package validation (skip)."
fi

# 4. Required commands check
missing_cmds=()
for cmd in tar awk grep sed su id getent df sha256sum; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        missing_cmds+=("$cmd")
    fi
done
if [ ${#missing_cmds[@]} -eq 0 ]; then
    print_check "PASS" "Required Commands Check" "All required commands exist."
else
    print_check "FAIL" "Required Commands Check" "Missing commands: ${missing_cmds[*]}"
    has_fail=1
fi

# 5. Package file existence check
if [ "$TAR_PATH" != "skip" ]; then
    if [ -n "$TAR_FILE" ] && [ -f "$TAR_FILE" ]; then
        print_check "PASS" "Package File Existence" "Package file confirmed ($(basename "$TAR_FILE"))"
    else
        print_check "FAIL" "Package File Existence" "No valid package file (.tar, .tar.gz) found in path ($TAR_PATH)."
        has_fail=1
    fi
else
    print_check "PASS" "Package File Existence" "Skipping package installation (skip)"
fi

# 6. Existing files check in target paths
existing_paths=()
for p in "$DATA_DIR" "$WAL_DIR" "$LOG_DIR" "$ARCHIVE_DIR"; do
    if [ -n "$p" ] && [ -d "$p" ] && [ "$(ls -A "$p" 2>/dev/null)" ]; then
        existing_paths+=("$p")
    fi
done
if [ ${#existing_paths[@]} -eq 0 ]; then
    print_check "PASS" "Target Paths Existing Files Check" "No conflicting files found in data/log/archive paths."
else
    print_check "WARN" "Target Paths Existing Files Check" "Paths exist and contain files: ${existing_paths[*]}"
    has_warn=1
fi

# 7. Engine directory existence check
# ENGINE_DIR 은 OS 사용자의 홈이기도 해서 재실행 시 .bash_* / pgplus_env.sh 가
# 항상 들어 있다 - 이것들만 있으면 엔진 파일 충돌로 보지 않는다.
engine_dir_files=$(ls -A "$ENGINE_DIR" 2>/dev/null | grep -v '^\.' | grep -vx 'pgplus_env.sh')
if [ -d "$ENGINE_DIR" ] && [ -n "$engine_dir_files" ]; then
    print_check "WARN" "Engine Directory Existence" "Engine directory ($ENGINE_DIR) already exists and contains files."
    has_warn=1

    # Escalate further when this isn't just leftover files but an actual
    # live instance or a different engine type's binaries - overwriting
    # those (via the cp -a below) can crash a running server or mix
    # incompatible libraries, exactly as happened when this same directory
    # was reused across engine types without this check.
    live_pid=$(pgrep -f "^${ENGINE_DIR}/bin/(postgres|edb-postgres) " 2>/dev/null | head -n 1)
    other_type_detected=0
    if [ "$DB_TYPE" == "edb" ] && [ -f "$ENGINE_DIR/bin/postgres" ] && [ ! -f "$ENGINE_DIR/bin/edb-postgres" ]; then
        other_type_detected=1
    elif [ "$DB_TYPE" != "edb" ] && [ -f "$ENGINE_DIR/bin/edb-postgres" ]; then
        other_type_detected=1
    fi

    if [ -n "$live_pid" ] || [ "$other_type_detected" -eq 1 ]; then
        echo ""
        if [ -n "$live_pid" ]; then
            print_error "A live PostgreSQL/EDB server (PID $live_pid) is currently running from $ENGINE_DIR."
        fi
        if [ "$other_type_detected" -eq 1 ]; then
            print_error "$ENGINE_DIR already contains a different engine type's binaries than the one being installed now (DB_TYPE=$DB_TYPE)."
        fi
        print_error "Installing here will overwrite files that instance depends on and can crash it."
        prompt_default "Really reuse $ENGINE_DIR anyway? (y/n)" "n" OVERWRITE_OTHER_ENGINE_DIR "yn"
        if [ "$OVERWRITE_OTHER_ENGINE_DIR" == "n" ]; then
            print_info "Stopping. Choose a different engine directory for this instance."
            exit 99
        fi
    fi
else
    print_check "PASS" "Engine Directory Existence" "No engine directory conflict"
fi

# 8. Protected system directory check - ENGINE_DIR/DATA_DIR 등은 chown -R 되므로
# /opt, /usr, /root, /tmp 같은 시스템 디렉토리 자체를 지정하면 안 됨 (내부 경로는 가능)
protected_hits=()
read -r -a tbs_check_array <<< "${TBS_DIR//,/ }"
for p in "$ENGINE_DIR" "$DATA_DIR" "$LOG_DIR" "$ARCHIVE_DIR" "$WAL_DIR" "$TEMP_DIR" "${tbs_check_array[@]}"; do
    if [ -n "$p" ] && is_protected_system_dir "$p"; then
        protected_hits+=("$p")
    fi
done
if [ ${#protected_hits[@]} -eq 0 ]; then
    print_check "PASS" "Protected System Directory Check" "No target path is a system directory."
else
    print_check "FAIL" "Protected System Directory Check" "System directories cannot be used as target paths (use a subdirectory inside them): ${protected_hits[*]}"
    has_fail=1
fi

# 9. Engine version consistency check (package version vs engine path vs existing binaries)
version_issues=()
if [ -n "$ENGINE_PATH_VER" ] && [ "$ENGINE_PATH_VER" != "$VER" ]; then
    version_issues+=("engine dir $ENGINE_DIR looks like v$ENGINE_PATH_VER")
fi
existing_bin_ver=$(get_engine_bin_major "$ENGINE_DIR")
if [ -n "$existing_bin_ver" ] && [ "$existing_bin_ver" != "$VER" ]; then
    version_issues+=("existing binaries in $ENGINE_DIR are v$existing_bin_ver")
fi
if [ ${#version_issues[@]} -eq 0 ]; then
    print_check "PASS" "Engine Version Consistency" "Engine version $VER is consistent with the engine directory."
else
    print_check "WARN" "Engine Version Consistency" "Installing v$VER, but ${version_issues[*]}."
    has_warn=1
fi

# 10. Existing OS user home change check - usermod -d 는 그 계정으로 실행 중인
# 프로세스가 있으면 실패하므로 미리 경고
if [ "$CHANGE_USER_HOME" == "y" ]; then
    user_procs=$(pgrep -u "$OS_USER" 2>/dev/null | wc -l)
    if [ "$user_procs" -gt 0 ]; then
        print_check "WARN" "OS User Home Change" "$user_procs process(es) running as '$OS_USER' - changing home ($EXISTING_USER_HOME -> $ENGINE_DIR) will likely fail until they are stopped."
        has_warn=1
    else
        print_check "PASS" "OS User Home Change" "Home of '$OS_USER' will be changed ($EXISTING_USER_HOME -> $ENGINE_DIR)."
    fi
fi

# 11. Disk space check
target_dir="${DATA_DIR:-/data}"
while [ ! -d "$target_dir" ] && [ "$target_dir" != "/" ] && [ -n "$target_dir" ]; do
    target_dir=$(dirname "$target_dir")
done
free_kb=$(df -k "$target_dir" 2>/dev/null | awk 'NR==2 {print $4}')
if [ -z "$free_kb" ]; then
    free_kb=$(df -k "$target_dir" 2>/dev/null | awk 'NR==3 {print $3}')
fi

if [ -n "$free_kb" ] && [[ "$free_kb" =~ ^[0-9]+$ ]]; then
    free_gb=$(( free_kb / 1024 / 1024 ))
    if [ "$free_gb" -lt 1 ]; then
        print_check "FAIL" "Disk Space Check" "Insufficient disk space on target (${target_dir}) (current: ${free_gb}GB, min 1GB required)"
        has_fail=1
    elif [ "$free_gb" -lt 5 ]; then
        print_check "WARN" "Disk Space Check" "Disk space on target (${target_dir}) is less than 5GB (current: ${free_gb}GB, rec 5GB)"
        has_warn=1
    else
        print_check "PASS" "Disk Space Check" "Disk space sufficient (current free: ${free_gb}GB)"
    fi
else
    print_check "WARN" "Disk Space Check" "Unable to calculate disk space."
    has_warn=1
fi

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

if [ $has_fail -ne 0 ]; then
    print_error "Pre-check FAIL: Critical issues found. Aborting installation immediately."
    exit 1
elif [ $has_warn -ne 0 ]; then
    print_info "Pre-check WARN: Some warnings identified."
    prompt_default "Confirmed warnings. Continue installation? (y/n)" "n" PROCEED_WITH_WARN "yn"
    if [ "$PROCEED_WITH_WARN" != "y" ]; then
        print_info "Installation cancelled by user."
        exit 99
    fi
else
    print_success "Pre-check PASS: All pre-check items passed (PASS)."
fi


# ==============================================================================
# Step 3: Execution & System Setup
# ==============================================================================
print_info "Pre-check completed. Starting actual installation and setup..."

if ! getent group "$OS_GROUP" > /dev/null; then
    echo "Creating OS group $OS_GROUP..."
    groupadd "$OS_GROUP"
fi

if ! getent passwd "$OS_USER" > /dev/null; then
    echo "Creating OS user $OS_USER (Home dir: $ENGINE_DIR)..."
    mkdir -p "$(dirname "$ENGINE_DIR")" 2>/dev/null || true
    useradd -g "$OS_GROUP" -d "$ENGINE_DIR" -m "$OS_USER" 2>/dev/null || \
    useradd -g "$OS_GROUP" -d "$ENGINE_DIR" "$OS_USER" 2>/dev/null || \
    useradd -g "$OS_GROUP" "$OS_USER" 2>/dev/null || true
    # 마지막 fallback(-d 없음)으로 만들어졌으면 홈이 /home/<user> 이므로 맞춰줌
    if getent passwd "$OS_USER" > /dev/null && [ "$(getent passwd "$OS_USER" | cut -d: -f6)" != "$ENGINE_DIR" ]; then
        usermod -d "$ENGINE_DIR" "$OS_USER" 2>/dev/null || true
    fi
elif [ "$CHANGE_USER_HOME" == "y" ]; then
    echo "Updating home directory of existing OS user ($OS_USER): $EXISTING_USER_HOME -> $ENGINE_DIR..."
    if ! usermod_out=$(usermod -d "$ENGINE_DIR" "$OS_USER" 2>&1); then
        print_error "Failed to change home directory of '$OS_USER': $usermod_out"
        print_info "Step 3 will then write pgplus_env.sh to the current home ($EXISTING_USER_HOME)."
        prompt_default "Continue with the current home directory? (y/n)" "n" CONTINUE_WITH_OLD_HOME "yn"
        if [ "$CONTINUE_WITH_OLD_HOME" == "n" ]; then
            print_info "Stopping. Stop the processes running as '$OS_USER' and re-run this step."
            exit 99
        fi
    fi
elif [ -n "$EXISTING_USER_HOME" ]; then
    echo "Keeping existing home directory of OS user ($OS_USER): $EXISTING_USER_HOME"
fi

if [ "$TAR_PATH" != "skip" ] && [ -n "$TAR_FILE" ] && [ -f "$TAR_FILE" ]; then
    TMP_EXTRACT="${INSTALL_DIR}/db_installfile"
    # 이전 실행이 중간에 끊겨 남은 압축 해제본이 있으면 다른 버전 rpm 이 섞이므로 비우고 시작
    rm -rf "$TMP_EXTRACT"
    mkdir -p "$TMP_EXTRACT"
    echo "Extracting $TAR_FILE and installing packages..."
    
    if ! tar -xf "$TAR_FILE" -C "$TMP_EXTRACT"; then
        echo "[ERROR] Failed to extract Tar file. Aborting installation."
        rm -rf "$TMP_EXTRACT"
        exit 1
    fi

    # OS_ID/OS_VER already set by check_os during the pre-check above
    if [[ "$OS_ID" == *"ubuntu"* || "$OS_ID" == *"debian"* ]]; then
        DEB_FILES=()
        while IFS= read -r -d '' f; do DEB_FILES+=("$f"); done < <(find "$TMP_EXTRACT" -type f -name "*.deb" -print0)
        if [ ${#DEB_FILES[@]} -eq 0 ]; then
            echo "[ERROR] No .deb files found in extracted directory."
            rm -rf "$TMP_EXTRACT"
            exit 1
        fi
        if ! (dpkg -i "${DEB_FILES[@]}" || apt-get install -f -y); then
            echo "[ERROR] Package installation failed. Aborting installation."
            rm -rf "$TMP_EXTRACT"
            exit 1
        fi
    else
        RPM_DIR=$(find "$TMP_EXTRACT" -type f -name "*.rpm" | head -n 1 | xargs dirname)
        if [ -z "$RPM_DIR" ]; then
            echo "[ERROR] No .rpm files found in extracted directory."
            rm -rf "$TMP_EXTRACT"
            exit 1
        fi

        local_orig_dir=$(pwd)
        cd "$RPM_DIR" || exit 1

        TARGETS_FILE=""
        for path in "install-targets.txt" "${INSTALL_DIR}/install-targets.txt" "/root/install_tf/install-targets.txt"; do
            if [ -f "$path" ]; then
                TARGETS_FILE="$path"
                break
            fi
        done

        if [ -z "$TARGETS_FILE" ]; then
            echo "[ERROR] install-targets.txt file not found."
            cd "$local_orig_dir" || exit 1
            rm -rf "$TMP_EXTRACT"
            exit 1
        fi

        if [ ! -d "repodata" ]; then
            if command -v createrepo_c >/dev/null 2>&1; then
                createrepo_c . >/dev/null 2>&1
            elif command -v createrepo >/dev/null 2>&1; then
                createrepo . >/dev/null 2>&1
            fi
        fi

        INSTALL_TARGETS=$(grep -Ev '^[[:space:]]*(#|$)' "$TARGETS_FILE" || true)

        print_info "Installing packages using DNF local repository mode..."
        # Some bundled deps (perl-IO-Socket-SSL, perl-Net-SSLeay, perl-Mozilla-CA,
        # etc.) are built as part of a RHEL8 DNF module stream (NEVRA has a
        # "+module+..." disttag). An ad-hoc --repofrompath repo has no
        # modules.yaml, so DNF refuses them with "No available modular
        # metadata for modular package ...". module_hotfixes=true tells DNF to
        # treat this repo's packages as hotfixes and skip modular filtering -
        # this whole dnf invocation mirrors the vendor's own bundled install.sh
        # for this repo, including disabling pathname expansion (set -f)
        # before splitting install-targets.txt into positional args, since
        # package names are one-per-line and must not undergo glob expansion.
        set -f
        set -- $INSTALL_TARGETS
        set +f
        if ! dnf \
          --disablerepo='*' \
          --repofrompath=db-offline,"file://$(pwd)" \
          --enablerepo=db-offline \
          --setopt=db-offline.module_hotfixes=true \
          --setopt=install_weak_deps=False \
          --nogpgcheck \
          -y \
          install "$@"; then
            echo "[WARN] DNF local repo installation failed. Fallback to direct rpm command installation."
            RPM_FILES=()
            while IFS= read -r -d '' f; do RPM_FILES+=("$f"); done < <(find . -type f -name "*.rpm" -print0)
            if ! rpm -Uvh --replacepkgs --replacefiles "${RPM_FILES[@]}"; then
                echo "[ERROR] Package installation failed. Aborting installation."
                cd "$local_orig_dir" || exit 1
                rm -rf "$TMP_EXTRACT"
                exit 1
            fi
        fi

        cd "$local_orig_dir" || exit 1
    fi
    rm -rf "$TMP_EXTRACT"
else
    echo "Skipping package installation."
fi

echo "Creating directories and setting permissions..."

mkdir -p "$ENGINE_DIR"

# 사용자 지정 경로면 패키지 기본 경로(/usr/pgsql-<VER>, /usr/edb/as<VER>)에서 복사.
# 복사 원본은 반드시 이번에 쓰는 버전(VER) 경로 - 예전엔 패키지 설치를 건너뛰면
# AUTO_ENGINE_DIR 이 "서버에 있는 가장 높은 버전"이라 /engine/pg15 위에 18 바이너리를
# 덮어썼음. 설치를 건너뛰었고 ENGINE_DIR 에 이미 엔진이 있으면 복사하지 않음.
COPY_SRC="${engine_prefix}${VER}"
engine_has_bin() { [ -x "$1/bin/postgres" ] || [ -x "$1/bin/edb-postgres" ]; }
if [ "$ENGINE_DIR" != "$COPY_SRC" ]; then
    if [ "$TAR_PATH" == "skip" ] && engine_has_bin "$ENGINE_DIR"; then
        echo "Engine binaries already present in $ENGINE_DIR - not copying (package installation skipped)."
    elif [ -d "$COPY_SRC" ] && engine_has_bin "$COPY_SRC"; then
        src_major=$(get_engine_bin_major "$COPY_SRC")
        if [ -n "$src_major" ] && [ "$src_major" != "$VER" ]; then
            print_error "$COPY_SRC contains version $src_major binaries, expected $VER - not copying."
            exit 1
        fi
        echo "Custom engine path specified. Copying engine files from $COPY_SRC to $ENGINE_DIR..."
        # 패키지 경로가 다른 계정의 홈(home=ENGINE_DIR 관례)이면 그 계정의
        # .bash_* / pgplus_env.sh 까지 딸려와 다른 인스턴스의 PGDATA/PGPORT 를
        # 가리키게 됨 - 엔진 파일만 복사하고 홈 파일(점 파일, pgplus_env.sh)은 제외.
        if ! ( set -o pipefail; (cd "$COPY_SRC" && tar --exclude='./.*' --exclude='./pgplus_env.sh' -cf - .) | (cd "$ENGINE_DIR" && tar -xpf -) ); then
            print_error "Failed to copy engine files from $COPY_SRC to $ENGINE_DIR."
            exit 1
        fi
    elif ! engine_has_bin "$ENGINE_DIR"; then
        print_info "WARNING: No engine binaries in $ENGINE_DIR and $COPY_SRC does not exist - install the version $VER package before Step 4."
    fi
fi

# useradd -m 은 홈(=ENGINE_DIR)을 700 으로 만들고, RPM 설치로도 되돌려지지 않으며
# 위 cp -a 는 원본의 700 을 그대로 복사한다 - 그러면 OS_USER 외 계정은 bin/psql
# 등을 실행할 수 없음 (실제로 /usr/pgsql-18, /engine/pg18 이 700 이 된 사례).
chmod 755 "$ENGINE_DIR"

# OS_USER/OS_GROUP (this run's actual choice) always wins when set. DB_USER/
# DB_GROUP (only populated once step 1 has run) is just a last-resort
# fallback for when OS_USER isn't set at all yet - prioritizing DB_USER
# instead would let a stale value from a much earlier Step 1 run silently
# override the OS_USER chosen for a different instance/engine type now.
CHOWN_USER="${OS_USER:-$DB_USER}"
CHOWN_GROUP="${OS_GROUP:-$DB_GROUP}"

echo "Chowning engine directory ($ENGINE_DIR)..."
chown -R "$CHOWN_USER:$CHOWN_GROUP" "$ENGINE_DIR"

# 상위 디렉토리가 /opt, /usr, /root, /tmp 같은 시스템 디렉토리 자체이면 건드리지
# 않음 (/engine/pg18 -> /engine 은 chown, /opt/pg18 -> /opt 는 skip)
PARENT_DIR=$(dirname "$ENGINE_DIR")
if is_protected_system_dir "$PARENT_DIR"; then
    echo "Skipping chown of system directory ($PARENT_DIR)."
else
    chown "$CHOWN_USER:$CHOWN_GROUP" "$PARENT_DIR"
fi

if [ -n "$DATA_DIR" ]; then
    setup_directory_with_parent_chown "$DATA_DIR" 700
else
    echo "Data directory: skipped (n) - not created."
fi

# LOG_DIR이 DATA_DIR 하위이면 생성하지 않음 (PostgreSQL 기동 시 자동 생성됨)
# LOG_DIR이 DATA_DIR 외부 경로인 경우만 생성
if [ -n "$LOG_DIR" ]; then
    case "$LOG_DIR" in
        "${DATA_DIR:-//none}"/*) ;;
        *) setup_directory_with_parent_chown "$LOG_DIR" ;;
    esac
fi

if [ -n "$ARCHIVE_DIR" ]; then
    setup_directory_with_parent_chown "$ARCHIVE_DIR"
fi

if [ -n "$WAL_DIR" ]; then
    setup_directory_with_parent_chown "$WAL_DIR"
fi

if [ -n "$TEMP_DIR" ]; then
    setup_directory_with_parent_chown "$TEMP_DIR"
fi

if [ -n "$TBS_DIR" ]; then
    # TBS_DIR accepts comma- or space-separated paths (per its prompt) -
    # normalize commas to spaces first so a plain word-split handles both.
    read -r -a tbs_setup_array <<< "${TBS_DIR//,/ }"
    for tbs in "${tbs_setup_array[@]}"; do
        [ -n "$tbs" ] && setup_directory_with_parent_chown "$tbs"
    done
fi

print_verification_header "[Step 2] Package Installation & Directory Setup Results"

echo "▶ [Installed DB Packages List]"
if command -v rpm >/dev/null 2>&1; then
    rpm -qa | grep -iE 'postgresql|edb' | sort | sed 's/^/  /g'
elif command -v dpkg >/dev/null 2>&1; then
    dpkg -l | grep -iE 'postgresql|edb' | awk '{print "  "$2" ("$3")"}'
fi
echo ""

echo "▶ [OS User & Group Info]"
if id "$CHOWN_USER" >/dev/null 2>&1; then
    id "$CHOWN_USER" | sed 's/^/  /g'
    user_home_passwd=$(getent passwd "$CHOWN_USER" | cut -d: -f6)
    echo "  Home Directory (/etc/passwd): $user_home_passwd"
    if [ "$(readlink -m -- "$user_home_passwd")" == "$(readlink -m -- "$ENGINE_DIR")" ]; then
        print_check "PASS" "Home = Engine Directory" "Home directory matches ENGINE_DIR ($ENGINE_DIR)"
    elif [ "$CHANGE_USER_HOME" == "n" ]; then
        print_check "PASS" "Home = Engine Directory" "Existing home directory ($user_home_passwd) kept as chosen - pgplus_env.sh (Step 3) will be written there."
    else
        print_check "WARN" "Home = Engine Directory" "Home directory ($user_home_passwd) differs from ENGINE_DIR ($ENGINE_DIR) - pgplus_env.sh (Step 3) will be written to the home directory."
    fi
else
    echo "  [WARN] User ($CHOWN_USER) not found."
fi
echo ""

echo "▶ [Directory Paths & Ownership/Permission Status]"
print_dir_info() {
    local label=$1
    local path=$2
    if [ -n "$path" ]; then
        if [ -d "$path" ]; then
            local info=$(ls -ld "$path" 2>/dev/null | awk '{print $1" "$3":"$4" "$9}')
            printf "  %-18s : %s\n" "$label" "$info"
        else
            printf "  %-18s : %s (Not Created)\n" "$label" "$path"
        fi
    fi
}
print_dir_info "Engine Dir" "$ENGINE_DIR"
print_dir_info "Data Dir" "$DATA_DIR"
print_dir_info "Log Dir" "$LOG_DIR"
print_dir_info "Archive Dir" "$ARCHIVE_DIR"
print_dir_info "WAL Dir" "$WAL_DIR"
print_dir_info "TEMP Dir" "$TEMP_DIR"
if [ -n "$TBS_DIR" ]; then
    read -r -a tbs_array <<< "${TBS_DIR//,/ }"
    for tbs in "${tbs_array[@]}"; do
        if [ -n "$tbs" ]; then
            print_dir_info "TBS Dir" "$tbs"
        fi
    done
fi
echo ""

echo "▶ [Engine Binary Executable Verification]"
if [ -f "$ENGINE_DIR/bin/postgres" ]; then
    echo "  PostgreSQL Binary: $ENGINE_DIR/bin/postgres"
    echo "  Version Info: $($ENGINE_DIR/bin/postgres -V 2>/dev/null)"
elif [ -f "$ENGINE_DIR/bin/edb-postgres" ]; then
    echo "  EDB Postgres Binary: $ENGINE_DIR/bin/edb-postgres"
    echo "  Version Info: $($ENGINE_DIR/bin/edb-postgres -V 2>/dev/null)"
else
    echo "  [WARN] postgres executable not found in $ENGINE_DIR/bin."
fi
installed_bin_ver=$(get_engine_bin_major "$ENGINE_DIR")
if [ -n "$installed_bin_ver" ]; then
    if [ "$installed_bin_ver" == "$VER" ]; then
        print_check "PASS" "Engine Version = DB_VERSION" "Binary major version ($installed_bin_ver) matches DB_VERSION ($VER)"
    else
        print_check "WARN" "Engine Version = DB_VERSION" "Binary major version ($installed_bin_ver) differs from DB_VERSION ($VER) saved for later steps."
    fi
fi

print_success "Package installation & directory setup completed."
