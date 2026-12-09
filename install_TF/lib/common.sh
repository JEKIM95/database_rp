#!/bin/bash

# Determine root install directory relative to this script
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="$(dirname "$LIB_DIR")"
# CONFIG_TAG lets multiple instances on the same host keep separate state
# (.install_config<tag> instead of the shared .install_config). install.sh
# picks/prompts for it and exports it before sourcing this file; a standalone
# `steps/NN_*.sh` run can set it the same way (CONFIG_TAG=2 bash steps/...).
# Unset/empty CONFIG_TAG means "the plain default file" - existing single-
# instance setups are unaffected.
CONFIG_FILE="${INSTALL_DIR}/.install_config${CONFIG_TAG}"

# 위험한 작업에 대한 확인 응답 - .install_config 에 저장하지 않고, AUTO_CONFIRM
# 모드에서도 자동 적용하지 않아 매번 다시 묻는다. 한 번 y 라고 답한 값이 남아
# 있으면 다음 실행(다른 인스턴스 포함)에서 데이터 덮어쓰기 등이 묻지 않고 진행됨.
CONFIRM_ONLY_VARS="RESTART_RUNNING_DB CONFIRM_OVERWRITE_WAL PROCEED_WITH_WARN OVERWRITE_SVC CREATE_NEW_SVC OVERWRITE_ENV_FILE OVERWRITE_OTHER_INSTANCE_SVC OVERWRITE_OTHER_ENGINE_DIR CONTINUE_WITH_OLD_HOME CONFIRM_OVERWRITE FIX_OWNER IGNORE_PORT_CONFLICT OVERWRITE_USER_LIMITS"

load_config() {
    if [ -f "$CONFIG_FILE" ]; then
        # 임시 확인용 변수는 설정 파일에서 즉시 제거 (이전 세션의 잔재 방지).
        # PROCEED_WARN 은 Step 2 가 예전에 확인용이 아닌 이름으로 저장해 두던 값.
        local v
        for v in $CONFIRM_ONLY_VARS PROCEED_WARN; do
            sed -i "/^${v}=/d" "$CONFIG_FILE"
        done

        while IFS= read -r line || [ -n "$line" ]; do
            # Skip comments and empty lines
            [[ "$line" =~ ^[[:space:]]*# ]] && continue
            [[ -z "${line// }" ]] && continue
            # Parse KEY='VALUE' safely using bash regex
            if [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=\'(.*)\'$ ]]; then
                local key="${BASH_REMATCH[1]}"
                local val="${BASH_REMATCH[2]}"
                # Reverse save_config's placeholder substitution for a
                # literal ' in the value (this parser just regex-captures
                # raw text, it doesn't shell-evaluate the file, so a real '
                # can't round-trip as-is or via bash-style '\'' escaping).
                val="${val//__SQUOTE__/\'}"
                declare -g "$key"="$val"
            fi
        done < "$CONFIG_FILE"
    fi
    if [ -n "$DB_USER" ] && [ -z "$OS_USER" ]; then
        OS_USER="$DB_USER"
    fi
    if [ -n "$DB_GROUP" ] && [ -z "$OS_GROUP" ]; then
        OS_GROUP="$DB_GROUP"
    fi
    # DB_PORT/CONF_PORT used to be two separately-prompted variables kept in
    # sync here; they always meant the same "port Postgres listens on", so
    # they were merged into DB_PORT alone. This just one-time-migrates an
    # older .install_config that only has CONF_PORT.
    if [ -n "$CONF_PORT" ] && [ -z "$DB_PORT" ]; then
        DB_PORT="$CONF_PORT"
    fi
}

save_config() {
    local key=$1
    local value=$2
    if [ ! -f "$CONFIG_FILE" ]; then
        touch "$CONFIG_FILE"
    fi
    # load_config's parser regex-captures raw text between the outer quotes -
    # it doesn't shell-evaluate the file - so a literal ' in the value can't
    # be written as-is (breaks the KEY='VALUE' shape) or bash-escaped as
    # '\'' (the backslash would end up staying in the value). Substitute a
    # placeholder instead; load_config reverses it back to ' on read.
    local escaped_value="${value//\'/__SQUOTE__}"
    sed -i "/^${key}=/d" "$CONFIG_FILE"
    echo "${key}='${escaped_value}'" >> "$CONFIG_FILE"
}

check_os() {
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        OS_ID=$ID
        OS_VER=$VERSION_ID
    else
        echo "Cannot detect OS using /etc/os-release."
        exit 1
    fi
}

get_memory_mb() {
    echo $(free -m | awk '/^Mem:/{print $2}')
}

validate_cidr() {
    local ip_cidr=$1
    # CIDR 포맷 검증 정규식 (0.0.0.0/0 ~ 255.255.255.255/32)
    local octet="([0-9]|[1-9][0-9]|1[0-9]{2}|2[0-4][0-9]|25[0-5])"
    local prefix="([0-9]|[1-2][0-9]|3[0-2])"
    local cidr_regex="^${octet}\.${octet}\.${octet}\.${octet}/${prefix}$"
    
    if [[ "$ip_cidr" =~ $cidr_regex ]]; then
        return 0
    else
        return 1
    fi
}

check_port_in_use() {
    local port=$1
    if command -v ss >/dev/null 2>&1; then
        ss -tuln | grep -q ":${port} "
        return $?
    elif command -v netstat >/dev/null 2>&1; then
        netstat -tuln | grep -q ":${port} "
        return $?
    else
        # Fallback
        return 1
    fi
}

# 지정한 포트가 이미 사용 중이면 경고 후 계속 진행할지 확인.
# 과거에는 같은 포트를 이미 확인했으면(PORT_CHECKED_VAL) 재확인을
# 건너뛰었으나, 두 스텝(3, 5) 사이 혹은 재실행 사이에 실제 포트 점유
# 상태가 바뀔 수 있어 그 사이에 생긴 충돌을 놓치는 문제가 있었다(BUG-05).
# 매번 실제 상태를 확인한다.
check_and_confirm_port() {
    local port=$1
    local step_label=$2
    local stop_msg=${3:-"Stopping."}

    echo "────────────────────────────────────────────────────────"
    echo "[$step_label] Checking requested port (${port}) availability"
    if check_port_in_use "$port"; then
        print_check "WARN" "Requested Port Availability" "Port ${port} is already in use by another process or service."
        prompt_default "Confirmed warning. Ignore port conflict and proceed? (y/n)" "n" IGNORE_PORT_CONFLICT "yn"
        if [ "$IGNORE_PORT_CONFLICT" == "n" ]; then
            print_info "$stop_msg"
            exit 99
        fi
    else
        print_check "PASS" "Requested Port Availability" "Port ${port} is available"
    fi
    echo "────────────────────────────────────────────────────────"
}

# OS_USER 로 로그인 셸을 열어 pgplus_env.sh(PATH/PGDATA 등)가 적용된
# 상태로 명령을 실행. su - 는 로그인 셸이라 보통 .bash_profile 을 자동으로
# 읽지만, 일부 환경에서 안 읽는 경우를 대비해 명시적으로 한 번 더 source.
run_as_db_user() {
    local user=$1
    local cmd=$2
    su - "$user" -c "source ~/.bash_profile 2>/dev/null || source ~/.bashrc; $cmd"
}

# 디렉토리를 만들고 DB_USER:DB_GROUP(비어있으면 OS_USER:OS_GROUP) 로 소유권을
# 준 뒤, 최상위 상위 디렉토리(/data, /wal 등)도 필요하면 같이 chown. 시스템
# 필수 디렉토리는 절대 건드리지 않는다.
# OS_USER/OS_GROUP is this run's actual choice and always wins when set;
# DB_USER/DB_GROUP (only populated once 01_os_config.sh has run) is just a
# last-resort fallback for when a later step runs without OS_USER having
# been set at all yet. Prioritizing DB_USER instead would mean a stale value
# from a much earlier Step 1 run (e.g. 'postgres') silently overrides the
# OS_USER chosen for a different instance/engine type in the current run.
# 소유권을 절대 바꾸면 안 되는 시스템 디렉토리 (그 "내부" 경로는 허용 -
# 예: /opt 자체는 안 되지만 /opt/engine 은 가능). 경로는 readlink -m 으로
# 정규화해서 비교하므로 /opt/ , //opt , /usr/../opt 같은 표기도 걸러진다.
PROTECTED_SYSTEM_DIRS="/ /bin /boot /dev /etc /home /lib /lib64 /media /mnt /opt /proc /root /run /sbin /srv /sys /tmp /usr /usr/bin /usr/lib /usr/lib64 /usr/local /usr/sbin /usr/share /var /var/lib /var/tmp"

is_protected_system_dir() {
    local p
    p=$(readlink -m -- "$1" 2>/dev/null) || p="$1"
    p=$(echo "$p" | tr -s '/')
    [ "$p" != "/" ] && p="${p%/}"
    [ -z "$p" ] && p="/"
    case " $PROTECTED_SYSTEM_DIRS " in
        *" $p "*) return 0 ;;
    esac
    return 1
}

setup_directory_with_parent_chown() {
    local dir_path=$1
    local mode=$2
    local owner="${OS_USER:-$DB_USER}"
    local group="${OS_GROUP:-$DB_GROUP}"
    if [ -z "$dir_path" ] || [ "$dir_path" == "/" ]; then
        return 0
    fi
    if is_protected_system_dir "$dir_path"; then
        print_error "Refusing to chown system directory ($dir_path). Use a subdirectory inside it instead."
        return 0
    fi

    mkdir -p "$dir_path"
    chown -R "$owner:$group" "$dir_path"
    if [ -n "$mode" ]; then
        chmod "$mode" "$dir_path"
    fi

    local top_dir=$(echo "$dir_path" | awk -F'/' '{print "/"$2}')

    if [ -n "$top_dir" ] && [ -d "$top_dir" ] && ! is_protected_system_dir "$top_dir"; then
        local top_owner=$(stat -c '%U:%G' "$top_dir" 2>/dev/null)
        if [ "$top_owner" != "$owner:$group" ]; then
            echo "Chowning top-level parent directory ($top_dir) ($owner:$group)..."
            chown "$owner:$group" "$top_dir"
        fi
    fi
}

# Every run's logs (install.log, install_output_*.log) live under a
# dedicated logs/ directory instead of littering INSTALL_DIR directly.
SCRIPT_LOG_DIR="${INSTALL_DIR}/logs"
mkdir -p "$SCRIPT_LOG_DIR"
LOG_FILE="${SCRIPT_LOG_DIR}/install.log"

log_message() {
    local level=$1
    local msg=$2
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    # Mask potential EDB token or password fields to avoid logging sensitive values
    if [ -n "$EDB_TOKEN" ]; then
        msg="${msg//"$EDB_TOKEN"/"[MASKED]"}"
    fi
    # Strip terminal color codes from logs
    local clean_msg=$(echo -e "$msg" | sed 's/\x1b\[[0-9;]*m//g')
    echo "[$timestamp] [$level] $clean_msg" >> "$LOG_FILE"
}

log_step_start() {
    log_message "STEP_START" "Starting Step $1: $2"
}

log_step_end() {
    local step_num=$1
    local step_title=$2
    local status=$3
    if [ $status -eq 0 ]; then
        log_message "STEP_SUCCESS" "Step $step_num: $step_title finished successfully."
    else
        log_message "STEP_FAILURE" "Step $step_num: $step_title failed with status $status."
    fi
}

print_step_title() {
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  $1"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
    log_message "INFO" "Title: $1"
}

print_success() {
    echo -e "[SUCCESS] $1"
    log_message "SUCCESS" "$1"
}

print_error() {
    echo -e "[ERROR] $1"
    log_message "ERROR" "$1"
}

print_info() {
    echo -e "[INFO] $1"
    log_message "INFO" "$1"
}

# WAL_DIR/TEMP_DIR/TBS_DIR 같은 선택 경로는 "n"(건너뜀)으로 답하면 빈 값으로
# 저장되는데, 빈 값은 path 검증을 통과하지 못해 AUTO_CONFIRM 재실행 때 자동
# 적용되지 않고 다시 묻는다(무인 실행이 멈춤). 저장돼 있던 빈 값만 원래 답인
# "n" 으로 되돌린다 - 한 번도 저장된 적 없는(unset) 변수는 그대로 둬서 첫
# 실행에서는 정상적으로 묻게 한다.
restore_skip_answer() {
    local v
    for v in "$@"; do
        if [ "${!v+set}" = "set" ] && [ -z "${!v}" ]; then
            printf -v "$v" '%s' "n"
        fi
    done
}

# val_type 검증 로직 단독 함수화 - prompt_default의 대화형 루프와
# AUTO_CONFIRM 자동적용 경로 양쪽에서 동일한 기준으로 재사용하기 위함.
# (예전엔 AUTO_CONFIRM=y 경로가 이 검증을 전혀 거치지 않고 .install_config에
# 적재된 값을 무조건 신뢰했음 - .install_config를 외부에서 받아오는 경우
# DATA_DIR 같은 경로 변수에 쉘 메타문자(;, `, $(), 공백 등)가 들어있으면
# 그 값이 run_as_db_user의 su -c "...$VAR..." 문자열에 그대로 끼워져 내부
# 쉘이 재해석하면서 명령 주입이 가능했음. 이제는 AUTO_CONFIRM 경로도 반드시
# 이 함수를 통과해야 적용됨)
is_valid_prompt_value() {
    local val_type="$1"
    local input_val="$2"
    case "$val_type" in
        yn)
            [[ "${input_val,,}" =~ ^(y|n)$ ]] && return 0
            ;;
        port)
            [[ "$input_val" =~ ^[0-9]+$ ]] && [ "$input_val" -ge 1 ] && [ "$input_val" -le 65535 ] && return 0
            ;;
        numeric)
            [[ "$input_val" =~ ^[0-9]+$ ]] && return 0
            ;;
        db_type)
            [[ "${input_val,,}" =~ ^(postgres|edb)$ ]] && return 0
            ;;
        username)
            [[ "$input_val" =~ ^[a-z_][a-z0-9_-]*$ ]] && return 0
            ;;
        cidr)
            { validate_cidr "$input_val" || [ "$input_val" == "n" ]; } && return 0
            ;;
        onoff)
            [[ "${input_val,,}" =~ ^(on|off)$ ]] && return 0
            ;;
        path)
            # 단일 디렉토리 경로(선택 항목). n/no = 사용·생성 안 함. 절대경로만 허용하고
            # 영숫자/_/./-/슬래시만 허용 - 세미콜론, 파이프, 백틱, $(), 공백, 따옴표 등
            # su -c 재해석에 쓰일 수 있는 문자는 거부. (예전엔 상대경로도 통과해서
            # "no" 를 입력하면 ./no 디렉터리로 처리됐음)
            { [[ "${input_val,,}" =~ ^(n|no)$ ]] || [[ "$input_val" =~ ^/[A-Za-z0-9_./-]*$ ]]; } && return 0
            ;;
        dirpath)
            # 반드시 필요한 디렉토리 경로 (ENGINE_DIR, 4~6단계의 DATA_DIR) - n 불가
            [[ "$input_val" =~ ^/[A-Za-z0-9_./-]*$ ]] && return 0
            ;;
        token)
            # 인코딩/로케일/DB 이름처럼 su -c 문자열에 끼워지는 단일 토큰.
            [[ "$input_val" =~ ^[A-Za-z0-9_][A-Za-z0-9_.@-]*$ ]] && return 0
            ;;
        pathlist)
            # TBS_DIR/TEMP_DIR 처럼 쉼표/공백으로 여러 경로를 구분하는 입력.
            if [[ "${input_val,,}" =~ ^(n|no)$ ]]; then
                return 0
            fi
            if [[ "$input_val" =~ ^[A-Za-z0-9_./,\ -]+$ ]]; then
                local item
                for item in ${input_val//,/ }; do
                    [[ "$item" == /* ]] || return 1
                done
                return 0
            fi
            ;;
        *)
            return 0
            ;;
    esac
    return 1
}

# 검증을 통과한 값을 저장 전에 정규화. yn/db_type/onoff 검증은 대소문자를
# 무시하지만 호출부는 전부 소문자로 비교(== "n", == "y", == "edb")하므로, "N"을
# 그대로 저장하면 "아니요"가 "아니요"로 인식되지 않고 진행돼 버림(예: 실행 중인
# 엔진 디렉터리 덮어쓰기 확인). 숫자는 앞자리 0을 떼서 bash 산술에서 8진수로
# 해석되는 것(08, 09 -> 오류)을 막음.
normalize_prompt_value() {
    local val_type="$1"
    local v="$2"
    case "$val_type" in
        yn|db_type|onoff) v="${v,,}" ;;
        path|pathlist|cidr) [[ "${v,,}" =~ ^(n|no)$ ]] && v="n" ;;
        numeric|port) v=$((10#$v)) ;;
    esac
    printf '%s' "$v"
}

prompt_default() {
    local prompt_text=$1
    local default_val=$2
    local var_name=$3
    local val_type=$4

    # 기존에 로드된 설정값(현재 변수값)이 있다면 그 값을 기본값으로 덮어씀
    local current_val="${!var_name}"
    if [ -n "$current_val" ]; then
        default_val="$current_val"
    fi

    local is_confirm_only_var=0
    case " $CONFIRM_ONLY_VARS " in
        *" $var_name "*) is_confirm_only_var=1 ;;
    esac

    # 만약 자동 입력 모드(AUTO_CONFIRM=y)이고 이미 기존에 설정된 값(변수가 정의됨)이 있다면,
    # 그 값이 val_type 검증을 통과하는 경우에만 묻지 않고 넘어감. 안전 확인용
    # 임시 변수들은 자동 적용에서 제외. 검증 실패 시 .install_config를 신뢰하지
    # 않고 대화형 프롬프트로 넘어감 (외부에서 받아온 설정 파일 대비).
    if [ "$AUTO_CONFIRM" == "y" ] && [ "${!var_name+set}" = "set" ] && [ "$is_confirm_only_var" -eq 0 ]; then
        if is_valid_prompt_value "$val_type" "$current_val"; then
            current_val=$(normalize_prompt_value "$val_type" "$current_val")
            printf -v "$var_name" '%s' "$current_val"
            print_info "$prompt_text: $current_val (Auto Applied)"
            return 0
        else
            print_error "Loaded value for $var_name ('$current_val') failed validation - prompting instead of trusting it."
        fi
    fi

    while true; do
        read -e -p "▶ $prompt_text (default: $default_val): " input_val
        input_val=${input_val:-$default_val}

        if is_valid_prompt_value "$val_type" "$input_val"; then
            input_val=$(normalize_prompt_value "$val_type" "$input_val")
            # printf -v, not eval - eval re-parses the assigned value as
            # shell syntax, so a value containing a single quote (e.g.
            # "x'; touch /tmp/pwned; echo 'y") breaks out of the intended
            # quoting and runs arbitrary commands as root. printf -v assigns
            # the literal string with no re-parsing, regardless of content.
            printf -v "$var_name" '%s' "$input_val"
            # 임시 확인용 변수는 .install_config에 저장하지 않음
            if [ "$is_confirm_only_var" -eq 0 ]; then
                save_config "$var_name" "$input_val"
            fi
            break
        else
            print_error "Invalid input value. Please try again."
        fi
    done
}

print_verification_header() {
    echo ""
    echo "────────────────────────────────────────────────────────"
    echo "  [Verification Report] $1"
    echo "────────────────────────────────────────────────────────"
}

pause_and_confirm() {
    local step_title=$1
    local exit_code=${2:-0}
    local is_last=${3:-0}

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    if [ "$exit_code" -eq 100 ]; then
        print_info "$step_title skipped. (SKIP)"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo ""
        return 0
    elif [ "$exit_code" -eq 0 ]; then
        print_success "$step_title completed."
    else
        print_error "$step_title failed with status $exit_code."
    fi
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""

    if [ "$is_last" -eq 1 ]; then
        return 0
    fi

    read -e -p "▶ Confirmed above results. Continue to next step? (y/n): " confirm_ans
    confirm_ans=${confirm_ans:-y}
    if [[ "${confirm_ans,,}" != "y" ]]; then
        print_info "Process stopped by user."
        exit 99
    fi
}

print_check() {
    local status=$1
    local name=$2
    local msg=$3
    
    local color=""
    local reset="\033[0m"
    case "$status" in
        PASS) color="\033[1;32m" ;; # Green
        WARN) color="\033[1;33m" ;; # Yellow
        FAIL) color="\033[1;31m" ;; # Red
    esac
    
    printf " [%b%-4s%b] %-35s : %s\n" "$color" "$status" "$reset" "$name" "$msg"
}

# install.log only records explicit log_message() calls, so verification
# reports and raw command output (initdb, dnf, systemctl) never reach it.
# Mirror everything printed to the screen into a per-run transcript file.
# The path is exported so steps launched by install.sh append to the same
# file, while a step run on its own starts a transcript of its own.
# Colors stay on screen but are stripped from the file, and carriage-return
# progress bars collapse to their final frame, as log_message already does.
if [ -z "$TRANSCRIPT_FILE" ]; then
    # A standalone `steps/NN_*.sh` run already knows its step number, so tag
    # the file with it. install.sh doesn't know which steps will be picked
    # yet at this point - it starts as "session" and renames the file once
    # the menu selection is known (see install.sh).
    script_base="$(basename "$0")"
    if [[ "$script_base" =~ ^([0-9]{2})_ ]]; then
        transcript_tag="step${BASH_REMATCH[1]}"
    else
        transcript_tag="session"
    fi
    export TRANSCRIPT_FILE="${SCRIPT_LOG_DIR}/install_output_$(date '+%Y%m%d_%H%M%S')_${transcript_tag}.log"
    exec > >(tee >(sed -u -e 's/\x1b\[[0-9;]*m//g' -e 's/.*\r//' >> "$TRANSCRIPT_FILE")) 2>&1
    print_info "Full output transcript: $TRANSCRIPT_FILE"
fi

load_config

# .install_config is sometimes produced/edited outside of this installer
# (e.g. generate_install_config.py, hand edits, copied between hosts) and is
# loaded via plain `declare -g`, never through prompt_default's validation.
# Several step scripts only call prompt_default for these path/user variables
# conditionally (e.g. "if [ -z "$DATA_DIR" ]") and skip it entirely once a
# value is already loaded - so a malicious/corrupted value could reach a
# su -c "...$VAR..." string (re-parsed as shell by the inner shell) completely
# unvalidated. Validate every already-loaded value of this kind right here,
# unconditionally, before any step runs - same character-class rules as the
# "path"/"pathlist"/"username"/"port" prompt_default val_types.
for __pv_name in DATA_DIR ENGINE_DIR WAL_DIR ARCHIVE_DIR TEMP_DIR LOG_DIR; do
    __pv_val="${!__pv_name}"
    if [ -n "$__pv_val" ] && ! is_valid_prompt_value "path" "$__pv_val"; then
        print_error "Loaded config value $__pv_name='$__pv_val' contains characters not allowed in a directory path. Refusing to continue - fix or remove this entry in $CONFIG_FILE."
        exit 1
    fi
done
for __pv_name in TBS_DIR; do
    __pv_val="${!__pv_name}"
    if [ -n "$__pv_val" ] && ! is_valid_prompt_value "pathlist" "$__pv_val"; then
        print_error "Loaded config value $__pv_name='$__pv_val' contains characters not allowed in a directory path list. Refusing to continue - fix or remove this entry in $CONFIG_FILE."
        exit 1
    fi
done
for __pv_name in OS_USER OS_GROUP DB_USER DB_GROUP PGUSER; do
    __pv_val="${!__pv_name}"
    if [ -n "$__pv_val" ] && ! is_valid_prompt_value "username" "$__pv_val"; then
        print_error "Loaded config value $__pv_name='$__pv_val' is not a valid username/group name. Refusing to continue - fix or remove this entry in $CONFIG_FILE."
        exit 1
    fi
done
if [ -n "$DB_PORT" ] && ! is_valid_prompt_value "port" "$DB_PORT"; then
    print_error "Loaded config value DB_PORT='$DB_PORT' is not a valid port number. Refusing to continue - fix or remove this entry in $CONFIG_FILE."
    exit 1
fi
unset __pv_name __pv_val
