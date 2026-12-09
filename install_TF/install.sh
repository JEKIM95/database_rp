#!/bin/bash
# On RHEL/Debian, /bin/sh is often bash itself invoked in POSIX mode (e.g. via
# `sh install.sh`), which still sets $BASH_VERSION but disables bashisms like
# process substitution (>()) used in lib/common.sh - re-exec as real bash.
if [ -z "$BASH_VERSION" ] || shopt -qo posix 2>/dev/null; then
    exec bash "$0" "$@"
fi
INSTALL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Multi-instance support: each instance can keep its own .install_config<tag>
# file instead of sharing one, so settings (DATA_DIR, DB_PORT, SVC_NAME, ...)
# never bleed between instances. This only prompts when there's more than one
# config file to choose from - a fresh or single-instance setup sees no
# change at all. common.sh isn't sourced yet, so plain read/echo only here.
if [ -z "$CONFIG_TAG" ]; then
    existing_tags=()
    for f in "$INSTALL_DIR"/.install_config?*; do
        [ -f "$f" ] || continue
        existing_tags+=("$(basename "$f" | sed 's/^\.install_config//')")
    done
    default_exists=0
    [ -f "$INSTALL_DIR/.install_config" ] && default_exists=1
    total_configs=$(( ${#existing_tags[@]} + default_exists ))

    if [ "$total_configs" -eq 0 ]; then
        CONFIG_TAG=""
    elif [ "$total_configs" -eq 1 ]; then
        if [ "$default_exists" -eq 1 ]; then
            CONFIG_TAG=""
        else
            CONFIG_TAG="${existing_tags[0]}"
        fi
    else
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "  Multiple instance configs found on this host:"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        idx=1
        menu_tags=()
        if [ "$default_exists" -eq 1 ]; then
            echo "  $idx. .install_config (default)"
            menu_tags+=("")
            idx=$((idx+1))
        fi
        for tag in "${existing_tags[@]}"; do
            echo "  $idx. .install_config${tag}"
            menu_tags+=("$tag")
            idx=$((idx+1))
        done
        echo "  $idx. Create a new instance config (.install_config<new tag>)"
        new_idx=$idx

        while true; do
            read -e -p "▶ Which config file should this run use? (1-$new_idx): " sel
            if [[ "$sel" =~ ^[0-9]+$ ]] && [ "$sel" -ge 1 ] && [ "$sel" -le "$new_idx" ]; then
                break
            fi
            echo "Invalid selection. Please enter a number between 1 and $new_idx."
        done

        if [ "$sel" -eq "$new_idx" ]; then
            while true; do
                read -e -p "▶ New instance tag (letters/numbers/underscore/hyphen only, e.g. prod1): " CONFIG_TAG
                if [[ "$CONFIG_TAG" =~ ^[A-Za-z0-9_-]+$ ]]; then
                    break
                fi
                echo "Invalid tag. Use only letters, numbers, underscore, or hyphen."
            done
        else
            CONFIG_TAG="${menu_tags[$((sel-1))]}"
        fi
    fi
fi
export CONFIG_TAG

source "${INSTALL_DIR}/lib/common.sh"

if [ -n "$CONFIG_TAG" ]; then
    print_info "Using instance config: $(basename "$CONFIG_FILE")"
fi

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "        PostgreSQL / EDB Install & Config Script        "
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  1. OS Configuration (Kernel Parameters, etc.)"
echo "  2. Package Installation & Directory/User Setup"
echo "  3. Environment Variables Setup (.bash_profile, pgplus_env.sh)"
echo "  4. Perform initdb"
echo "  5. Configure DB Settings (postgresql.conf, pg_hba.conf)"
echo "  6. Start DB & Connection Verification"
echo "  7. Install Extensions (pg_stat_statements, etc.)"
echo "  8. Tablespace Setup (only if TABLESPACE/TEMP directories were configured)"
echo "  9. Register Systemd Service"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
read -e -p "▶ Select menus to run (e.g. 1 2, exclude: -1, all: all, default: 2 3 4 5 6): " menu_input

if [ -z "$menu_input" ]; then
    menus=(2 3 4 5 6)
else
    menu_input="${menu_input//,/ }"
    menus=()
    if [[ "$menu_input" =~ ^[[:space:]]*- ]]; then
        # Exclude mode: menus starting with '-'
        exclude_list=()
        for token in $menu_input; do
            if [[ "$token" =~ ^-[0-9]+$ ]]; then
                exclude_list+=("${token#-}")
            fi
        done
        for i in {1..9}; do
            is_excluded=0
            for ex in "${exclude_list[@]}"; do
                if [ "$i" -eq "$ex" ]; then
                    is_excluded=1
                    break
                fi
            done
            if [ $is_excluded -eq 0 ]; then
                menus+=($i)
            fi
        done
    elif [[ "${menu_input,,}" == "all" ]]; then
        menus=(1 2 3 4 5 6 7 8 9)
    else
        read -a menus <<< "$menu_input"
    fi
fi

if [ -n "$TRANSCRIPT_FILE" ] && [[ "$TRANSCRIPT_FILE" == *_session.log ]]; then
    step_tag="steps$(IFS=-; echo "${menus[*]}")"
    new_transcript="${TRANSCRIPT_FILE%_session.log}_${step_tag}.log"
    if mv "$TRANSCRIPT_FILE" "$new_transcript" 2>/dev/null; then
        export TRANSCRIPT_FILE="$new_transcript"
        print_info "Full output transcript: $TRANSCRIPT_FILE"
    fi
fi

log_message "INFO" "=========================================="
log_message "INFO" "Starting PostgreSQL/EDB installation run"
log_message "INFO" "Selected menus: ${menus[*]}"
log_message "INFO" "=========================================="

run_step() {
    local step_num=$1
    local script_name=$2
    local step_title=$3
    local is_last=${4:-0}

    log_step_start "$step_num" "$step_title"
    bash "${INSTALL_DIR}/steps/${script_name}"
    local status=$?
    log_step_end "$step_num" "$step_title" "$status"

    if [ $status -eq 99 ]; then
        print_info "Installation process stopped by user."
        exit 0
    elif [ $status -eq 100 ]; then
        print_info "[Step $step_num] $step_title skipped. (SKIP)"
    elif [ $status -ne 0 ]; then
        print_error "[Step $step_num] $step_title failed with status $status."
        print_error "Stopping installation process."
        exit $status
    else
        pause_and_confirm "[Step $step_num] $step_title" "$status" "$is_last"
    fi
}

for idx in "${!menus[@]}"; do
    m="${menus[$idx]}"
    is_last=0
    if [ "$idx" -eq $((${#menus[@]} - 1)) ]; then
        is_last=1
    fi

    case $m in
        1) run_step 1 "01_os_config.sh" "OS Configuration" "$is_last" ;;
        2) run_step 2 "02_install_engine.sh" "Package & Directory/User Setup" "$is_last" ;;
        3) run_step 3 "03_env_setup.sh" "Environment Variable Setup" "$is_last" ;;
        4) run_step 4 "04_initdb.sh" "Perform initdb" "$is_last" ;;
        5) run_step 5 "05_config_db.sh" "Configure DB Settings" "$is_last" ;;
        6) run_step 6 "06_start_check.sh" "Start DB & Verification" "$is_last" ;;
        7) run_step 7 "07_extension.sh" "Install Extensions" "$is_last" ;;
        8) run_step 8 "08_tablespace.sh" "Tablespace Setup" "$is_last" ;;
        9) run_step 9 "09_systemd.sh" "Register Systemd Service" "$is_last" ;;
        *) echo "Unknown menu number: $m" ;;
    esac
done

log_message "INFO" "=========================================="
log_message "INFO" "PostgreSQL/EDB installation completed successfully"
log_message "INFO" "=========================================="
print_success "All installation steps completed successfully!"
