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

print_step_title "[Step 1] OS Configuration Setup"
prompt_default "Apply detailed OS settings (kernel parameters, limits, logind, grub, etc.)? (y/n)" "y" APPLY_OS_CONF "yn"

if [ "$APPLY_OS_CONF" == "y" ]; then
    prompt_default "Engine type to install (postgres or edb)" "${DB_TYPE:-postgres}" DB_TYPE "db_type"
    if [ "$DB_TYPE" == "edb" ]; then
        default_user="enterprisedb"
        engine_glob="/usr/edb/as*"
    else
        default_user="postgres"
        engine_glob="/usr/pgsql-*"
    fi
    prompt_default "OS username (Linux account for limits config)" "${OS_USER:-${DB_USER:-$default_user}}" OS_USER "username"
    save_config "DB_USER" "$OS_USER"

    echo "-- Configuring logind.conf..."
    if [ -f /etc/systemd/logind.conf ]; then
        sed -i 's/^#\s*\(RemoveIPC\s*=\s*no\)/\1/' /etc/systemd/logind.conf
    fi

    echo "-- Configuring grub..."
    # 기존 부팅 인자(crashkernel, rd.lvm.lv, resume, root= 등)는 그대로 두고
    # transparent_hugepage=never 만 추가/교체한다. 예전엔 GRUB_CMDLINE_LINUX 를
    # 통째로 이 값 하나로 덮어써서 kdump·LVM·resume 설정이 사라졌음.
    if [ -f /etc/default/grub ]; then
        if grep -q '^GRUB_CMDLINE_LINUX=' /etc/default/grub; then
            # 이미 있는 transparent_hugepage=* 값은 제거 후 끝에 한 번만 추가
            sed -i -E '/^GRUB_CMDLINE_LINUX=/{
s/[[:space:]]*transparent_hugepage=[^[:space:]"]*//g
s/^GRUB_CMDLINE_LINUX="[[:space:]]*/GRUB_CMDLINE_LINUX="/
s/"[[:space:]]*$/ transparent_hugepage=never"/
s/^GRUB_CMDLINE_LINUX=" /GRUB_CMDLINE_LINUX="/
}' /etc/default/grub
        else
            echo 'GRUB_CMDLINE_LINUX="transparent_hugepage=never"' >> /etc/default/grub
        fi
        if command -v grubby >/dev/null 2>&1; then
            # RHEL 8+ (BLS) 는 커널별 인자가 /boot/loader/entries 에 있어서
            # grub2-mkconfig 만으로는 반영되지 않음 - grubby 로 인자만 추가.
            grubby --update-kernel=ALL --remove-args="transparent_hugepage" >/dev/null 2>&1
            grubby --update-kernel=ALL --args="transparent_hugepage=never" >/dev/null 2>&1                 || print_error "grubby failed to add transparent_hugepage=never."
        elif command -v update-grub >/dev/null 2>&1; then
            update-grub >/dev/null 2>&1 || print_error "update-grub failed."
        else
            grub2-mkconfig -o /boot/grub2/grub.cfg >/dev/null 2>&1 || grub-mkconfig -o /boot/grub/grub.cfg >/dev/null 2>&1                 || print_error "Failed to regenerate grub configuration."
        fi
        grep '^GRUB_CMDLINE_LINUX=' /etc/default/grub
    fi

    echo "-- Calculating memory parameters..."
    TOTAL_MEM_KB=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
    TOTAL_MEM_B=$(( TOTAL_MEM_KB * 1024 ))
    
    # Based on 32GB (33554432 KB)
    if [ "$TOTAL_MEM_KB" -le 33554432 ]; then
        MEMLOCK=$(( (TOTAL_MEM_KB - 1048576) / 10 * 4 ))
        SHMMAX=$(( TOTAL_MEM_B / 10 * 4 ))
        SHMALL=$(( TOTAL_MEM_B / 10 * 4 / 4096 ))
        HUGE=$(( (TOTAL_MEM_KB - 1048576) / 10 * 4 / 2048 ))
    else
        MEMLOCK=$(( (TOTAL_MEM_KB - 1048576) / 10 * 5 ))
        SHMMAX=$(( TOTAL_MEM_B / 10 * 5 ))
        SHMALL=$(( TOTAL_MEM_B / 10 * 5 / 4096 ))
        HUGE=$(( (TOTAL_MEM_KB - 1048576) / 10 * 5 / 2048 ))
    fi

    echo "-- Configuring limits.conf..."
    LIMITS_CONF="/etc/security/limits.conf"
    
    write_user_limits=1
    if grep -q "^$OS_USER[[:space:]]" "$LIMITS_CONF" || grep -q "# OS User limits for $OS_USER" "$LIMITS_CONF"; then
        print_info "User limits for OS user '$OS_USER' already exist in $LIMITS_CONF."
        prompt_default "Overwrite existing limits for OS user '$OS_USER'? (y/n)" "n" OVERWRITE_USER_LIMITS "yn"
        if [ "$OVERWRITE_USER_LIMITS" == "y" ]; then
            sed -i "/^# OS User limits for $OS_USER/d" "$LIMITS_CONF"
            sed -i "/^$OS_USER[[:space:]]/d" "$LIMITS_CONF"
        else
            print_info "Kept existing limits for OS user '$OS_USER'."
            write_user_limits=0
        fi
    fi

    if [ "$write_user_limits" -eq 1 ]; then
        cat <<EOF >> "$LIMITS_CONF"

# OS User limits for $OS_USER
$OS_USER soft nproc 16384
$OS_USER hard nproc 16384
$OS_USER soft nofile 65536
$OS_USER hard nofile 65536
$OS_USER soft stack 10240
$OS_USER soft memlock $MEMLOCK
$OS_USER hard memlock $MEMLOCK
EOF
        print_info "Applied limits for OS user '$OS_USER' in $LIMITS_CONF."
    fi

    echo "-- Checking parameters for sysctl.conf (semmni) calculation..."
    # If not already set (fresh .install_config), guess from an engine of this
    # type already installed on this host - Step 2 detects ENGINE_DIR the same
    # way, so the two steps' defaults agree instead of one being an arbitrary
    # hardcoded guess unrelated to what's actually on disk.
    AUTO_DB_VERSION=$(ls -1d $engine_glob 2>/dev/null | grep -o '[0-9]\+' | sort -n | tail -n 1)
    prompt_default "Engine major version (e.g. 15, 16, 17, 18)" "${DB_VERSION:-${AUTO_DB_VERSION:-18}}" DB_VERSION "numeric"
    prompt_default "max_connections" "1000" CONF_MAX_CONN "numeric"
    prompt_default "autovacuum_max_workers" "3" AUTOVACUUM_MAX_WORKERS "numeric"
    prompt_default "max_wal_senders" "10" MAX_WAL_SENDERS "numeric"
    prompt_default "max_worker_processes" "8" MAX_WORKER_PROCESSES "numeric"
    
    SUM=$(( CONF_MAX_CONN + AUTOVACUUM_MAX_WORKERS + MAX_WAL_SENDERS + MAX_WORKER_PROCESSES ))
    
    if [ "$DB_VERSION" -ge 17 ]; then
        CEIL_VAL=$(( (SUM + 7 + 18) / 19 ))
    else
        CEIL_VAL=$(( (SUM + 6 + 15) / 16 ))
    fi
    
    SEMMNI=$(( (CEIL_VAL + 63) / 64 * 64 ))
    if [ "$SEMMNI" -le 64 ]; then SEMMNI=64; fi

    echo "-- Configuring sysctl..."
    SYSCTL_CONF="/etc/sysctl.conf"
    if grep -q "# PostgreSQL / EDB Recommended Kernel Parameters" "$SYSCTL_CONF"; then
        sed -i '/# PostgreSQL \/ EDB Recommended Kernel Parameters/,$d' "$SYSCTL_CONF"
    fi
    cat <<EOF >> "$SYSCTL_CONF"

# PostgreSQL / EDB Recommended Kernel Parameters
fs.aio-max-nr = 1048576
fs.file-max = 6815744
kernel.panic = 10
kernel.shmmax = $SHMMAX
kernel.shmall = $SHMALL
vm.nr_hugepages = $HUGE
vm.hugetlb_shm_group = 300
vm.swappiness = 1
kernel.sem = 100 32000 32 $SEMMNI
EOF
    sysctl -p 2>/dev/null

    echo "OS detailed configuration completed successfully."
    echo "(Note: logind and grub changes require a system reboot to fully take effect)"
else
    print_info "Skipping OS configuration step."
    exit 100
fi

print_verification_header "[Step 1] OS Configuration Results"
if [ -f "/etc/security/limits.conf" ] && [ -n "$OS_USER" ]; then
    echo "▶ [/etc/security/limits.conf User limits settings]"
    grep -E "^$OS_USER|^# OS User limits" /etc/security/limits.conf 2>/dev/null || echo "  (No entries found)"
fi
echo ""
echo "▶ [sysctl status & key kernel parameters]"
sysctl fs.aio-max-nr fs.file-max kernel.panic kernel.shmmax kernel.shmall vm.nr_hugepages vm.swappiness kernel.sem 2>/dev/null || echo "  (sysctl query failed or permission denied)"
echo ""
if [ -f /etc/systemd/logind.conf ]; then
    echo "▶ [/etc/systemd/logind.conf status]"
    grep -i "RemoveIPC" /etc/systemd/logind.conf 2>/dev/null || echo "  (No RemoveIPC entry found)"
fi
echo ""
if command -v getenforce >/dev/null 2>&1; then
    echo "▶ [SELinux runtime status]: $(getenforce 2>/dev/null)"
fi
if [ -f /etc/selinux/config ]; then
    echo "▶ [/etc/selinux/config status]: $(grep '^SELINUX=' /etc/selinux/config 2>/dev/null)"
fi
