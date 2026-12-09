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

print_step_title "[Step 5] Configure DB Settings"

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

# pg_hba.conf configuration
HBA_FILE="$DATA_DIR/pg_hba.conf"
if [ -f "$HBA_FILE" ]; then
    prompt_default "Default auth method to apply to pg_hba.conf (e.g. scram-sha-256, md5, trust)" "scram-sha-256" AUTH_METHOD

    sed -i -E "s/^(host[[:space:]]+.*[[:space:]]+)(md5|trust|ident|peer|scram-sha-256)[[:space:]]*$/\1$AUTH_METHOD/g" "$HBA_FILE"
    sed -i -E "s/^(local[[:space:]]+replication[[:space:]]+.*[[:space:]]+)(md5|trust|ident|peer|scram-sha-256)[[:space:]]*$/\1$AUTH_METHOD/g" "$HBA_FILE"
    
    prompt_default "Allow external access from all IPs (0.0.0.0/0)? (y/n)" "n" ALLOW_ALL_IP "yn"
    if [ "$ALLOW_ALL_IP" == "y" ]; then
        ALLOWED_IP="0.0.0.0/0"
        save_config "ALLOWED_IP" "$ALLOWED_IP"
    else
        if [ "$ALLOWED_IP" == "0.0.0.0/0" ]; then
            ALLOWED_IP=""
        fi
        while true; do
            prompt_default "Specific IP subnets to allow external access (comma or space separated for multiple, enter n to skip)" "${ALLOWED_IP:-n}" ALLOWED_IP
            if [ "$ALLOWED_IP" == "n" ] || [ -z "$ALLOWED_IP" ]; then
                ALLOWED_IP="n"
                save_config "ALLOWED_IP" "n"
                break
            fi

            IFS=', ' read -r -a ip_list <<< "$ALLOWED_IP"
            valid_all=1
            valid_ips=()
            for ip_item in "${ip_list[@]}"; do
                ip_item=$(echo "$ip_item" | xargs)
                if [ -n "$ip_item" ]; then
                    if validate_cidr "$ip_item"; then
                        valid_ips+=("$ip_item")
                    else
                        print_error "Input '$ip_item' is not a valid CIDR format (e.g. 192.168.1.0/24 or 10.0.0.10/32)."
                        valid_all=0
                    fi
                fi
            done

            if [ $valid_all -eq 1 ] && [ ${#valid_ips[@]} -gt 0 ]; then
                ALLOWED_IP=$(IFS=', '; echo "${valid_ips[*]}")
                save_config "ALLOWED_IP" "$ALLOWED_IP"
                break
            else
                print_error "Please enter valid IP CIDR subnets."
            fi
        done
    fi
    if [ "$ALLOWED_IP" != "n" ] && [ -n "$ALLOWED_IP" ]; then
        IFS=', ' read -r -a ip_list <<< "$ALLOWED_IP"
        for single_ip in "${ip_list[@]}"; do
            single_ip=$(echo "$single_ip" | xargs)
            if [ -n "$single_ip" ]; then
                ESCAPED_IP=$(echo "$single_ip" | sed 's/\./\\./g')
                if ! grep -q -E "^host[[:space:]]+all[[:space:]]+all[[:space:]]+$ESCAPED_IP" "$HBA_FILE"; then
                    if grep -q -E "^host[[:space:]]+all[[:space:]]+all[[:space:]]+127\.0\.0\.1\/32" "$HBA_FILE"; then
                        sed -i -E "/^host[[:space:]]+all[[:space:]]+all[[:space:]]+127\.0\.0\.1\/32/a host    all             all             $single_ip               $AUTH_METHOD" "$HBA_FILE"
                    else
                        echo "host    all             all             $single_ip               $AUTH_METHOD" >> "$HBA_FILE"
                    fi
                fi
            fi
        done
    fi
    print_success "pg_hba.conf configuration completed (Applied auth method: $AUTH_METHOD)"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
fi

# postgresql.conf configuration
CONF_FILE="$DATA_DIR/postgresql.conf"
if [ -n "$DB_PORT" ]; then
    default_port="$DB_PORT"
elif [ "$DB_TYPE" == "edb" ]; then
    default_port=5444
else
    default_port=5432
fi

prompt_default "port" "$default_port" DB_PORT "port"
save_config "DB_PORT" "$DB_PORT"

# [Step 5 Pre-check] Checking requested port availability
check_and_confirm_port "$DB_PORT" "Step 5 Pre-check" "Stopping conf configuration."

OS_USER_HOME=$(getent passwd "${OS_USER:-$DB_USER}" | cut -d: -f6)
ENV_FILE="$OS_USER_HOME/pgplus_env.sh"
if [ -f "$ENV_FILE" ]; then
    if grep -q "^export PGPORT=" "$ENV_FILE"; then
        sed -i "s/^export PGPORT=.*/export PGPORT=$DB_PORT/" "$ENV_FILE"
        print_info "PGPORT setting in environment file ($ENV_FILE) synchronized to ${DB_PORT}."
    fi
fi
prompt_default "max_connections" "1000" CONF_MAX_CONN "numeric"
if [ -z "$ARCHIVE_DIR" ] || [ "$ARCHIVE_DIR" == "n" ]; then
    default_archive="off"
    CONF_ARCHIVE="off"
else
    default_archive="on"
fi
prompt_default "archive_mode (on/off)" "$default_archive" CONF_ARCHIVE "onoff"
CONF_ARCHIVE="${CONF_ARCHIVE,,}"
save_config "CONF_ARCHIVE" "$CONF_ARCHIVE"

if [ "$CONF_ARCHIVE" == "on" ]; then
    if [ -n "$ARCHIVE_DIR" ]; then
        default_archive_cmd="test ! -f $ARCHIVE_DIR/%f && cp %p $ARCHIVE_DIR/%f"
    else
        default_archive_cmd="cp %p /path_to_archive/%f"
    fi
    prompt_default "archive_command" "$default_archive_cmd" CONF_ARCHIVE_CMD
fi
prompt_default "Additional libraries to add to shared_preload_libraries (space separated, enter n for none, pg_stat_statements is always included by default)" "${CONF_ADDITIONAL_EXTENSIONS:-n}" CONF_ADDITIONAL_EXTENSIONS
if [ "$CONF_ADDITIONAL_EXTENSIONS" == "n" ]; then
    CONF_ADDITIONAL_EXTENSIONS=""
fi
save_config "CONF_ADDITIONAL_EXTENSIONS" "$CONF_ADDITIONAL_EXTENSIONS"
CONF_EXTENSIONS="pg_stat_statements $CONF_ADDITIONAL_EXTENSIONS"
prompt_default "Configure parameters with dynamic calculations? (y/n)" "y" USE_DYNAMIC_CONF "yn"

if [ "$USE_DYNAMIC_CONF" == "y" ]; then
    TOTAL_MEM=$(get_memory_mb)
    SHARED_BUFFERS=$(( TOTAL_MEM / 4 ))
    EFFECTIVE_CACHE=$(( TOTAL_MEM * 75 / 100 ))
    WORK_MEM=$(( (TOTAL_MEM - SHARED_BUFFERS) * 8 / 10 / CONF_MAX_CONN ))
    if [ $WORK_MEM -lt 1 ]; then WORK_MEM=1; fi
else
    prompt_default "shared_buffers (MB)" "1024" SHARED_BUFFERS "numeric"
    prompt_default "effective_cache_size (MB)" "3072" EFFECTIVE_CACHE "numeric"
    prompt_default "work_mem (MB)" "16" WORK_MEM "numeric"
fi

if [ -z "$LOG_DIR" ] || [ "$LOG_DIR" == "$DATA_DIR/log" ]; then
    LOG_DIR_CONF="log"
else
    LOG_DIR_CONF="$LOG_DIR"
fi

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo " [Parameters to be applied automatically]"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  - listen_addresses           = '*'"
echo "  - port                       = $DB_PORT"
echo "  - max_connections            = $CONF_MAX_CONN"
echo "  - shared_buffers             = ${SHARED_BUFFERS}MB"
echo "  - maintenance_work_mem       = 1GB"
echo "  - effective_cache_size       = ${EFFECTIVE_CACHE}MB"
echo "  - work_mem                   = ${WORK_MEM}MB"
echo "  - wal_level                  = replica"
echo "  - logging_collector          = on"
echo "  - log_directory              = '$LOG_DIR_CONF'"
echo "  - log_connections            = on"
echo "  - log_disconnections          = on"
echo "  - log_checkpoints            = on"
echo "  - log_lock_waits             = on"
echo "  - log_min_duration_statement = 3000"
echo "  - log_statement              = 'ddl'"
if [ "$DB_TYPE" == "postgres" ]; then
echo "  - log_filename               = 'postgresql-%Y-%m-%d_%H%M%S.log'"
fi
echo "  - log_line_prefix            = '%t %u@%r %d [%p] (%e) '"
if [ -n "$CONF_EXTENSIONS" ]; then
PREVIEW_PRELOAD=""
for ext in $CONF_EXTENSIONS; do
    ext="${ext#\$libdir/}"
    if [ -n "$PREVIEW_PRELOAD" ]; then
        PREVIEW_PRELOAD="$PREVIEW_PRELOAD,\$libdir/$ext"
    else
        PREVIEW_PRELOAD="\$libdir/$ext"
    fi
done
echo "  - shared_preload_libraries   = '$PREVIEW_PRELOAD' (merged with existing)"
fi
if [[ " $CONF_EXTENSIONS " =~ " pg_stat_statements " ]]; then
echo "  - pg_stat_statements.max     = 10000"
echo "  - pg_stat_statements.track   = all"
fi
if [ "$CONF_ARCHIVE" == "on" ]; then
echo "  - archive_mode               = on"
echo "  - archive_command            = '$CONF_ARCHIVE_CMD'"
else
echo "  - archive_mode               = off"
fi
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

show_parameter_guide() {
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "                 [PostgreSQL Parameter Help]"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  Enter search keyword (e.g. mem, wal, log, conn) to search parameters."
    echo "  Type 'all' to show all parameters."
    echo "  Type 'q' or press Enter to exit help mode."
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    local params=(
        "shared_buffers|25% of RAM|Amount of memory DB server uses for shared memory buffers"
        "shared_preload_libraries|'pg_stat_statements'|Libraries preloaded into every backend at server start (pg_stat_statements always included; add others via the prompt above)"
        "work_mem|4MB ~ 64MB|Memory used for sort and hash operations per query operation"
        "maintenance_work_mem|1GB ~ 2GB|Max memory used for maintenance operations (VACUUM, CREATE INDEX, etc.)"
        "autovacuum_work_mem|-1 (default)|Max memory for autovacuum workers (-1 uses maintenance_work_mem)"
        "effective_cache_size|75% of RAM|Planner estimate of disk cache size available for a single query"
        "max_connections|1000|Maximum number of concurrent client connections"
        "superuser_reserved_connections|3|Number of connection slots reserved for superuser connections"
        "wal_level|replica|Set level of information written to WAL (replica, minimal, logical)"
        "max_wal_size|16GB|Maximum size WAL can grow to before forcing a checkpoint"
        "min_wal_size|1GB ~ 2GB|Minimum size to keep WAL files for recycling without deleting"
        "checkpoint_timeout|15min|Maximum time between automatic WAL checkpoints"
        "checkpoint_completion_target|0.9|Target completion time ratio for checkpoints (0.0 ~ 1.0, rec. 0.9)"
        "archive_mode|off|Enable WAL archiving mode (on, off, always)"
        "archive_command|''|Shell command to copy completed WAL segment to archive location"
        "max_wal_senders|10|Maximum number of concurrent WAL sender (replication) processes"
        "wal_keep_size|0|Minimum volume of WAL files retained for standby servers (e.g. 8192MB)"
        "hot_standby|on|Allow read-only queries during recovery on standby server (on, off)"
        "random_page_cost|1.1 (SSD)|Planner cost estimate for non-sequentially-fetched disk page (SSD: 1.1, HDD: 4.0)"
        "effective_io_concurrency|200 (SSD)|Number of concurrent asynchronous disk I/O operations supported"
        "max_worker_processes|8|Maximum number of background processes system can support"
        "max_parallel_workers|8|Maximum number of workers that can be used for parallel operations"
        "max_parallel_workers_per_gather|2|Maximum number of parallel workers per single Gather node"
        "logging_collector|on|Enable background process that captures stderr and writes to log files (on, off)"
        "log_destination|stderr|Set destination for server log output (stderr, csvlog, syslog)"
        "log_directory|log|Directory where log files are created"
        "log_filename|postgresql-...|Filename pattern for created log files"
        "log_min_duration_statement|3000 (3s)|Log statement execution time if it runs longer than specified ms (-1 to disable)"
        "log_line_prefix|'%t %u@%r %d...'|Printf-style pattern for prefix of each log line"
        "log_statement|ddl|Types of SQL statements logged (none, ddl, mod, all)"
        "log_lock_waits|on|Log if a session waits longer than deadlock_timeout to acquire a lock (on, off)"
        "autovacuum|on|Enable autovacuum background process for automatic cleanup and analyze (on, off)"
        "autovacuum_max_workers|3|Maximum number of autovacuum processes that can run simultaneously"
        "autovacuum_vacuum_scale_factor|0.2|Fraction of table tuples inserted/updated/deleted before vacuum"
        "autovacuum_analyze_scale_factor|0.1|Fraction of table tuples inserted/updated/deleted before analyze"
        "autovacuum_vacuum_cost_limit|200|Cost limit value for shared autovacuum workers"
        "statement_timeout|0 (disabled)|Abort any statement that takes more than specified milliseconds (0 disables)"
        "lock_timeout|0 (disabled)|Abort any statement waiting for a lock longer than specified ms (0 disables)"
        "idle_in_transaction_session_timeout|0 (disabled)|Terminate session idle within transaction longer than ms (0 disables)"
    )

    while true; do
        echo -e "\n--------------------------------------------------------------------------------"
        read -e -p "Enter search keyword (exit: q or Enter): " search_term
        if [ -z "$search_term" ] || [ "$search_term" == "q" ]; then
            break
        fi

        echo "--------------------------------------------------------------------------------"
        printf " \033[1;36m%-36s\033[0m | \033[1;32m%-15s\033[0m | %s\n" "Parameter" "Default/Rec." "Description"
        echo "--------------------------------------------------------------------------------"
        local count=0
        for item in "${params[@]}"; do
            local name=$(echo "$item" | cut -d'|' -f1)
            local val=$(echo "$item" | cut -d'|' -f2)
            local desc=$(echo "$item" | cut -d'|' -f3)

            if [ "$search_term" == "all" ] || [[ "${name,,}" == *"${search_term,,}"* ]] || [[ "${desc,,}" == *"${search_term,,}"* ]]; then
                printf " %-36s | %-15s | %s\n" "$name" "$val" "$desc"
                count=$((count + 1))
            fi
        done

        if [ $count -eq 0 ]; then
            echo " No matching parameters found."
        fi
        echo "--------------------------------------------------------------------------------"
    done
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  Parameter help mode closed."
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
}

if [ -n "$EXTRA_PARAMS" ]; then
    original_extra="$EXTRA_PARAMS"
    unset EXTRA_PARAMS
    declare -a EXTRA_PARAMS
    IFS=',;' read -r -a parsed_params <<< "$original_extra"
    for p in "${parsed_params[@]}"; do
        p=$(echo "$p" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
        if [ -n "$p" ]; then
            EXTRA_PARAMS+=("$p")
        fi
    done
else
    declare -a EXTRA_PARAMS
fi

if [ "$AUTO_CONFIRM" != "y" ]; then
    echo ""
    echo "If you want to modify settings above or add extra parameters,"
    echo "enter in 'parameter=value' format. (Appended to end of file, latest takes priority)"
    echo "Type '?' or 'help' if parameter guide or search is needed."
    echo "Press [Enter] without typing anything to complete input."
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    while true; do
        read -e -p "Enter additional parameter (Help: ?, Done: Enter): " custom_param
        if [ -z "$custom_param" ]; then
            break
        fi
        if [ "$custom_param" == "?" ] || [ "$custom_param" == "help" ]; then
            show_parameter_guide
            continue
        fi
        EXTRA_PARAMS+=("$custom_param")
    done
fi

OVERRIDDEN_KEYS=""
for param in "${EXTRA_PARAMS[@]}"; do
    key=$(echo "$param" | cut -d'=' -f1 | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    if [ -n "$key" ]; then
        OVERRIDDEN_KEYS="$OVERRIDDEN_KEYS $key "
    fi
done

PREDEFINED_KEYS=" listen_addresses port max_connections shared_buffers maintenance_work_mem effective_cache_size work_mem wal_level logging_collector log_directory log_connections log_disconnections log_checkpoints log_lock_waits log_min_duration_statement log_statement track_activity_query_size log_filename log_line_prefix shared_preload_libraries pg_stat_statements.max pg_stat_statements.track archive_mode archive_command "

get_overridden_val() {
    local target_key="$1"
    for param in "${EXTRA_PARAMS[@]}"; do
        local key=$(echo "$param" | cut -d'=' -f1 | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
        if [ "$key" == "$target_key" ]; then
            local val=$(echo "$param" | cut -d'=' -f2- | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
            echo "$val"
            return 0
        fi
    done
    return 1
}

write_param() {
    local key="$1"
    local val="$2"
    if [[ " $OVERRIDDEN_KEYS " =~ " $key " ]]; then
        local user_val=$(get_overridden_val "$key")
        echo "$key = $user_val" >> "$CONF_FILE"
    else
        echo "$key = $val" >> "$CONF_FILE"
    fi
}

if grep -q "# === Custom Configurations ===" "$CONF_FILE"; then
    sed -i '/# === Custom Configurations ===/,$d' "$CONF_FILE"
fi

echo "" >> "$CONF_FILE"
echo "# === Custom Configurations ===" >> "$CONF_FILE"
write_param "listen_addresses" "'*'"
write_param "port" "$DB_PORT"
write_param "max_connections" "$CONF_MAX_CONN"
write_param "shared_buffers" "${SHARED_BUFFERS}MB"
write_param "maintenance_work_mem" "1GB"
write_param "effective_cache_size" "${EFFECTIVE_CACHE}MB"
write_param "work_mem" "${WORK_MEM}MB"
write_param "wal_level" "replica"
write_param "logging_collector" "on"
write_param "log_directory" "'$LOG_DIR_CONF'"
write_param "log_connections" "on"
write_param "log_disconnections" "on"
write_param "log_checkpoints" "on"
write_param "log_lock_waits" "on"
write_param "log_min_duration_statement" "3000"
write_param "log_statement" "'ddl'"
write_param "track_activity_query_size" "65536"

if [ "$DB_TYPE" == "postgres" ]; then
    write_param "log_filename" "'postgresql-%Y-%m-%d_%H%M%S.log'"
fi
write_param "log_line_prefix" "'%t %u@%r %d [%p] (%e) '"

EXISTING_PRELOAD=$(grep -E "^[[:space:]]*shared_preload_libraries[[:space:]]*=" "$CONF_FILE" | tail -n 1 | awk -F"'" '{print $2}')
MERGED_PRELOAD="$EXISTING_PRELOAD"
for ext in $CONF_EXTENSIONS; do
    # Strip a user-supplied '$libdir/' prefix so it isn't doubled up below.
    ext="${ext#\$libdir/}"
    if [[ "$MERGED_PRELOAD" != *"$ext"* ]]; then
        if [ -n "$MERGED_PRELOAD" ]; then
            MERGED_PRELOAD="$MERGED_PRELOAD,\$libdir/$ext"
        else
            MERGED_PRELOAD="\$libdir/$ext"
        fi
    fi
done

if [ -n "$MERGED_PRELOAD" ]; then
    write_param "shared_preload_libraries" "'$MERGED_PRELOAD'"
fi

if [[ " $CONF_EXTENSIONS " =~ " pg_stat_statements " ]]; then
    write_param "pg_stat_statements.max" "10000"
    write_param "pg_stat_statements.track" "all"
fi

if [ "$CONF_ARCHIVE" == "on" ]; then
    write_param "archive_mode" "on"
    write_param "archive_command" "'$CONF_ARCHIVE_CMD'"
else
    write_param "archive_mode" "off"
fi

if [ ${#EXTRA_PARAMS[@]} -gt 0 ]; then
    for param in "${EXTRA_PARAMS[@]}"; do
        key=$(echo "$param" | cut -d'=' -f1 | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
        if [[ ! " $PREDEFINED_KEYS " =~ " $key " ]]; then
            echo "$param" >> "$CONF_FILE"
        fi
    done
fi

OS_USER="${OS_USER:-$DB_USER}"
OS_GROUP="${OS_GROUP:-$DB_GROUP}"
chown $OS_USER:$OS_GROUP "$HBA_FILE" "$CONF_FILE"

print_success "conf file configuration completed."

print_verification_header "[Step 5] DB Configuration File Changes Results"
if [ -f "$HBA_FILE" ]; then
    echo "▶ [pg_hba.conf applied rules summary]"
    grep -v '^#' "$HBA_FILE" | grep -v '^[[:space:]]*$' | tail -n 10
fi
echo ""
if [ -f "$CONF_FILE" ]; then
    echo "▶ [postgresql.conf custom configurations summary (# === Custom Configurations === and below)]"
    sed -n '/# === Custom Configurations ===/,$p' "$CONF_FILE"
fi
