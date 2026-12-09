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

print_step_title "[Step 9] Systemd Service Registration"

OS_USER="${OS_USER:-$DB_USER}"
OS_GROUP="${OS_GROUP:-$DB_GROUP}"
target_ver="${DB_VERSION:-${DB_VER:-18}}"

if [ "${DB_TYPE}" == "edb" ]; then
    # Word-boundaried, not a bare "pas" - that substring alone also matches
    # unrelated units like systemd-ask-password-*.service ("pas" inside
    # "password"), flooding the picker with noise. \b anchors each alternative
    # to its own token (hyphens/dots count as boundaries), so "edb-as-17" and
    # "epas-11" still match but "password" doesn't.
    search_regex="\bedb\b|\bepas\b|\bppas\b"
    default_name_base="edb-as-${target_ver}"
else
    # No trailing \b after "postgres" - real unit names continue straight
    # into "postgresql-16.service" with no separator, and a boundary there
    # would reject exactly the units we want to find.
    search_regex="\bpostgres|\bpgsql\b"
    default_name_base="postgresql-${target_ver}"
fi

echo "Scanning systemd service files (.service) and registered units..."

# Discover every related service file/unit on the system (different names can
# each be a candidate, e.g. postgresql-18.service vs a hand-made postgresql.service).
declare -A svc_file_map
svc_names=()

add_svc_candidate() {
    local svc_name="$1"
    local file_path="$2"
    [ -z "$svc_name" ] && return
    # svc_file_map 에 키가 이미 있는지로 "이미 등록된 이름인지" 판단
    # (svc_names 를 매번 선형 탐색할 필요 없음)
    if [ -z "${svc_file_map[$svc_name]+x}" ]; then
        svc_names+=("$svc_name")
        svc_file_map["$svc_name"]="$file_path"
    elif [ -z "${svc_file_map[$svc_name]}" ] && [ -n "$file_path" ]; then
        svc_file_map["$svc_name"]="$file_path"
    fi
}

for dir in /usr/lib/systemd/system /lib/systemd/system /etc/systemd/system; do
    if [ -d "$dir" ]; then
        for f in $(find "$dir" -maxdepth 1 -type f -name "*.service" 2>/dev/null | grep -iE "$search_regex"); do
            bname=$(basename "$f" .service)
            add_svc_candidate "$bname" "$f"
        done
    fi
done

if command -v systemctl >/dev/null 2>&1; then
    for s in $(systemctl list-unit-files --type=service 2>/dev/null | grep -iE "$search_regex" | awk '{print $1}' | sed 's/\.service//'); do
        frag_path=$(systemctl show -p FragmentPath "$s.service" 2>/dev/null | cut -d'=' -f2)
        add_svc_candidate "$s" "$frag_path"
    done
fi

# 유닛이 관리하는 PGDATA (drop-in 까지 반영된 systemctl show 우선, 없으면 파일)
norm_dir() { [ -n "$1" ] && readlink -m "$1"; }
get_unit_pgdata() {
    local name="$1" file="$2" v=""
    if command -v systemctl >/dev/null 2>&1; then
        v=$(systemctl show -p Environment "$name.service" 2>/dev/null | tr ' ' '\n' | sed -n 's/^\(Environment=\)\{0,1\}PGDATA=//p' | tail -n 1)
    fi
    if [ -z "$v" ] && [ -n "$file" ] && [ -f "$file" ]; then
        v=$(grep -E '^Environment=("?)PGDATA=' "$file" | tail -n 1 | sed -E 's/^Environment="?PGDATA=//; s/"$//')
    fi
    norm_dir "$v"
}
DATA_DIR_N=$(norm_dir "$DATA_DIR")

# 기본 선택: 이 인스턴스(DATA_DIR)를 이미 관리하는 유닛 > 같은 버전 이름의 유닛 >
# 새로 만들기. (예전엔 아무것도 안 맞으면 1번 = 무관한 기존 서비스가 기본값이었음)
best_idx=$(( ${#svc_names[@]} + 1 ))
for i in "${!svc_names[@]}"; do
    s_lower=$(echo "${svc_names[$i]}" | tr '[:upper:]' '[:lower:]')
    u_pgdata=$(get_unit_pgdata "${svc_names[$i]}" "${svc_file_map[${svc_names[$i]}]}")
    if [ -n "$DATA_DIR_N" ] && [ "$u_pgdata" == "$DATA_DIR_N" ]; then
        best_idx=$((i+1))
        break
    fi
    # 이름의 버전이 같아도 다른 실제 클러스터를 관리 중인 유닛은 기본값으로 고르지 않음
    if [[ "$s_lower" =~ (^|[^0-9])${target_ver}([^0-9]|$) ]] && { [ -z "$u_pgdata" ] || [ ! -f "$u_pgdata/PG_VERSION" ]; }; then
        best_idx=$((i+1))
    fi
done

# "새로 만들기"의 기본 이름이 다른 인스턴스를 관리하는 기존 유닛과 겹치면
# (예: postgresql-18 이 /data/pg18 을 관리 중) -2, -3 ... 을 붙인 빈 이름을 제안
new_name="$default_name_base"
n=2
while true; do
    u_pgdata=$(get_unit_pgdata "$new_name" "${svc_file_map[$new_name]:-/etc/systemd/system/$new_name.service}")
    if [ -z "${svc_file_map[$new_name]+x}" ] && [ ! -f "/etc/systemd/system/$new_name.service" ]; then
        break
    fi
    if [ -z "$u_pgdata" ] || [ "$u_pgdata" == "$DATA_DIR_N" ] || [ ! -f "$u_pgdata/PG_VERSION" ]; then
        break
    fi
    new_name="${default_name_base}-${n}"
    n=$((n+1))
done
default_name_base="$new_name"

# If SVC_NAME is already pinned (e.g. pre-seeded in .install_config) and we're
# running unattended, skip the candidate list entirely instead of blocking on read.
guess_svc=""
if [ "$AUTO_CONFIRM" == "y" ] && [ -n "$SVC_NAME" ]; then
    guess_svc="$SVC_NAME"
elif [ ${#svc_names[@]} -gt 0 ]; then
    echo ""
    echo "The following related systemd service files/units were detected on the system:"
    for i in "${!svc_names[@]}"; do
        sname="${svc_names[$i]}"
        fpath="${svc_file_map[$sname]}"
        if [ -n "$fpath" ]; then
            echo "  $((i+1)). $sname (File: $fpath)"
        else
            echo "  $((i+1)). $sname"
        fi
    done
    echo "  $(( ${#svc_names[@]} + 1 )). Create a new service file from template"

    default_sel="$best_idx"
    while true; do
        read -e -p "▶ Which service do you want to set up? (1-$(( ${#svc_names[@]} + 1 ))) [default: $default_sel]: " sel_choice
        sel_choice="${sel_choice:-$default_sel}"
        if [[ "$sel_choice" =~ ^[0-9]+$ ]] && [ "$sel_choice" -ge 1 ] && [ "$sel_choice" -le "$(( ${#svc_names[@]} + 1 ))" ]; then
            break
        fi
        echo "[ERROR] Invalid selection. Please enter a number between 1 and $(( ${#svc_names[@]} + 1 ))."
    done

    if [ "$sel_choice" -le "${#svc_names[@]}" ]; then
        guess_svc="${svc_names[$((sel_choice-1))]}"
    else
        guess_svc="$default_name_base"
    fi
else
    echo "⚠️ No related service files or units found on the system."
    guess_svc="$default_name_base"
fi

prompt_default "Service name to use" "$guess_svc" SVC_NAME "token"
save_config "SVC_NAME" "$SVC_NAME"

TARGET_SVC_FILE="/etc/systemd/system/${SVC_NAME}.service"

# Check the path created by the package (RPM/DEB) installation first, then fall
# back to whatever the scan above found on disk for this exact service name.
RPM_SVC_FILE=""
for dir in /usr/lib/systemd/system /lib/systemd/system; do
    if [ -f "${dir}/${SVC_NAME}.service" ]; then
        RPM_SVC_FILE="${dir}/${SVC_NAME}.service"
        break
    fi
done
if [ -z "$RPM_SVC_FILE" ] && [ -n "${svc_file_map[$SVC_NAME]}" ] && [ -f "${svc_file_map[$SVC_NAME]}" ]; then
    RPM_SVC_FILE="${svc_file_map[$SVC_NAME]}"
fi

ORIG_SVC_FILE=""
IS_NEW_TEMPLATE=1

# 이 이름의 유닛이 다른 인스턴스를 관리 중이면 덮어쓰지 않음. 예전엔 실행 중/
# enable 된 유닛이면 PGDATA 확인 없이 템플릿으로 /etc/systemd/system/<이름>.service
# 를 새로 써서, 다른 인스턴스의 서비스를 이번 인스턴스로 바꿔 버렸음.
# 패키지 기본 유닛(PGDATA=/var/lib/pgsql/18/data 등)처럼 그 경로에 실제 클러스터가
# 없으면 "다른 인스턴스"로 보지 않음.
EXISTING_SVC_FILE="$RPM_SVC_FILE"
[ -z "$EXISTING_SVC_FILE" ] && [ -f "$TARGET_SVC_FILE" ] && EXISTING_SVC_FILE="$TARGET_SVC_FILE"
EXISTING_SVC_PGDATA=$(get_unit_pgdata "$SVC_NAME" "$EXISTING_SVC_FILE")
svc_active=0
if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "$SVC_NAME.service" 2>/dev/null; then
    svc_active=1
fi
if [ -n "$EXISTING_SVC_PGDATA" ] && [ "$EXISTING_SVC_PGDATA" != "$DATA_DIR_N" ]; then
    if [ "$svc_active" -eq 1 ]; then
        print_check "FAIL" "Existing Service Data Directory" "$SVC_NAME.service is RUNNING another instance ($EXISTING_SVC_PGDATA), not $DATA_DIR."
        print_info "Stopping. Use a different service name for this instance."
        exit 99
    elif [ -f "$EXISTING_SVC_PGDATA/PG_VERSION" ]; then
        print_check "WARN" "Existing Service Data Directory" "$SVC_NAME.service manages a DIFFERENT database at $EXISTING_SVC_PGDATA - not the one in this session ($DATA_DIR)."
        prompt_default "Switch $SVC_NAME to manage THIS instance ($DATA_DIR) instead? This will stop it from managing $EXISTING_SVC_PGDATA. (y/n)" "n" OVERWRITE_OTHER_INSTANCE_SVC "yn"
        if [ "$OVERWRITE_OTHER_INSTANCE_SVC" != "y" ]; then
            print_info "Stopping. Use a different service name for a new instance."
            exit 99
        fi
    fi
fi

if [ -n "$RPM_SVC_FILE" ]; then
    print_info "Existing service file found: $RPM_SVC_FILE"
    prompt_default "Modify this existing service file? (y/n)" "y" MODIFY_EXISTING_SVC "yn"

    svc_is_live=0
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl is-active --quiet "$SVC_NAME.service" 2>/dev/null || systemctl is-enabled --quiet "$SVC_NAME.service" 2>/dev/null; then
            svc_is_live=1
        fi
    fi

    # (다른 인스턴스 여부는 위에서 이미 확인함)
    if [ "$MODIFY_EXISTING_SVC" == "y" ] && [ "$svc_is_live" -eq 1 ]; then
        print_info "Service ($SVC_NAME) is already active or enabled. Creating a new service file from template instead of modifying it in place."
        IS_NEW_TEMPLATE=1
    elif [ "$MODIFY_EXISTING_SVC" == "y" ]; then
        ORIG_SVC_FILE="$RPM_SVC_FILE"
        IS_NEW_TEMPLATE=0
    else
        IS_NEW_TEMPLATE=1
    fi
else
    echo "⚠️ No existing service file found for $SVC_NAME."
fi

if [ "$IS_NEW_TEMPLATE" -eq 0 ] && [ -n "$ORIG_SVC_FILE" ] && [ -f "$ORIG_SVC_FILE" ]; then
    print_info "Using detected service file: $ORIG_SVC_FILE"
    if [ "$ORIG_SVC_FILE" != "$TARGET_SVC_FILE" ]; then
        cp "$ORIG_SVC_FILE" "$TARGET_SVC_FILE"
    fi
    
    sed -i "s|^Environment=PGDATA=.*|Environment=PGDATA=$DATA_DIR|g" "$TARGET_SVC_FILE"
    sed -i "s|^User=.*|User=$OS_USER|g" "$TARGET_SVC_FILE"
    sed -i "s|^Group=.*|Group=$OS_GROUP|g" "$TARGET_SVC_FILE"
    sed -i "s|^PIDFile=.*|PIDFile=$DATA_DIR/postmaster.pid|g" "$TARGET_SVC_FILE"

    OLD_ENGINE_BIN=$(grep -E "^ExecStart=" "$TARGET_SVC_FILE" | head -n 1 | awk '{print $1}' | cut -d'=' -f2 | sed -E 's|/[^/]+$||')
    if [ -n "$OLD_ENGINE_BIN" ] && [ "$OLD_ENGINE_BIN" != "$ENGINE_DIR/bin" ]; then
        sed -i "s#$OLD_ENGINE_BIN#$ENGINE_DIR/bin#g" "$TARGET_SVC_FILE"
    fi
    
    print_success "Updated PGDATA, User, Group, PIDFile, and ExecStart engine path in $TARGET_SVC_FILE."
else
    print_info "Creating new service file from template for $SVC_NAME..."
    template_path="${INSTALL_DIR}/templates/db.service"
    if [ -f "$template_path" ]; then
        exec_bin="postgres"
        if [ "${DB_TYPE}" == "edb" ]; then
            exec_bin="edb-postgres"
        fi
        sed -e "s|{{DB_TYPE}}|${DB_TYPE:-PostgreSQL}|g" \
            -e "s|{{OS_USER}}|${OS_USER}|g" \
            -e "s|{{OS_GROUP}}|${OS_GROUP}|g" \
            -e "s|{{DATA_DIR}}|${DATA_DIR}|g" \
            -e "s|{{ENGINE_DIR}}|${ENGINE_DIR}|g" \
            -e "s|{{EXEC_BIN}}|${exec_bin}|g" \
            "$template_path" > "$TARGET_SVC_FILE"
        print_success "Successfully created new service file $TARGET_SVC_FILE."
    else
        print_error "Template file not found: $template_path"
        exit 1
    fi
fi

if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    systemctl daemon-reload 2>/dev/null || true
    print_success "Systemd daemon reload completed."

    prompt_default "Enable auto-start on boot? (y/n)" "y" ENABLE_SVC "yn"
    if [ "$ENABLE_SVC" == "y" ]; then
        if systemctl enable "$SVC_NAME.service" 2>/dev/null; then
            print_success "Service ($SVC_NAME) has been enabled."
        else
            print_error "Failed to enable service ($SVC_NAME)."
        fi
    fi

    prompt_default "Start this service immediately? (Select n if already started via pg_ctl) (y/n)" "n" START_SVC "yn"
    if [ "$START_SVC" == "y" ]; then
        if systemctl start "$SVC_NAME.service"; then
            print_success "Service ($SVC_NAME) started."
        else
            print_error "Failed to start service ($SVC_NAME). If the DB is already running via pg_ctl, stop it first (pg_ctl stop) and start with systemctl."
        fi
        systemctl status "$SVC_NAME.service" --no-pager 2>/dev/null || true
    else
        print_info "Skipped service start."
        print_info "If needed, start directly with: systemctl start $SVC_NAME.service"
    fi
else
    print_info "Skipped systemctl daemon-reload / enable / start (systemd init environment is not active)."
fi

print_verification_header "[Step 9] Systemd Service Registration Results"
if [ -f "$TARGET_SVC_FILE" ]; then
    echo "▶ [Created/Modified service file contents ($TARGET_SVC_FILE)]"
    cat "$TARGET_SVC_FILE"
fi
echo ""
echo "▶ [Systemd Service Status & Auto-start (enable) Status]"
if command -v systemctl >/dev/null 2>&1; then
    echo "  - Enabled status: $(systemctl is-enabled "$SVC_NAME.service" 2>/dev/null || echo 'unknown')"
    echo "  - Active status : $(systemctl is-active "$SVC_NAME.service" 2>/dev/null || echo 'unknown')"
    echo ""
    echo "▶ [systemctl status summary]"
    systemctl status "$SVC_NAME.service" --no-pager 2>/dev/null || echo "  (Failed to query systemctl status)"
fi
