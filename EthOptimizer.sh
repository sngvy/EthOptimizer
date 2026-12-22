#!/bin/bash
# Тихий запуск неинтерактивной операции. INSTALL_VERBOSE=1 — полный вывод.
# Рабочая команда остаётся на переднем плане; отдельный процесс только рисует спиннер.
run_with_progress() (
    trap - EXIT ERR
    progress_label=$1; shift
    progress_start=$SECONDS
    progress_log=''
    progress_pid=''
    progress_finish() {
        progress_rc=$?
        trap - EXIT INT TERM HUP
        if [[ -n $progress_pid ]]; then
            kill "$progress_pid" 2>/dev/null || :
            wait "$progress_pid" 2>/dev/null || :
            printf '\r\033[K'
        fi
        if ((progress_rc == 0)); then
            printf '[OK] %s (%s с)\n' "$progress_label" "$((SECONDS-progress_start))"
        else
            printf '[ERROR] %s (код %s)\n' "$progress_label" "$progress_rc" >&2
            [[ -z $progress_log ]] || cat -- "$progress_log" >&2 || :
        fi
        [[ -z $progress_log ]] || rm -f -- "$progress_log" || :
        exit "$progress_rc"
    }
    trap progress_finish EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    if [[ ${INSTALL_VERBOSE:-0} == 1 || ${SNOWY_INSTALL_VERBOSE:-0} == 1 ]] || ! progress_log=$(mktemp "${TMPDIR:-/tmp}/installer-progress.XXXXXXXX"); then
        printf '[INFO] %s...\n' "$progress_label"
        "$@" || exit "$?"
        exit 0
    fi
    if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
        progress_parent=$BASHPID
        (
            trap - EXIT ERR
            trap 'exit 0' INT TERM HUP
            frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
            i=0
            while kill -0 "$progress_parent" 2>/dev/null; do
                elapsed=$((SECONDS-progress_start))
                printf '\r\033[K\033[0;36m%s\033[0m %s [%02d:%02d]' "${frames[i]}" "$progress_label" "$((elapsed/60))" "$((elapsed%60))"
                i=$(((i+1)%${#frames[@]}))
                sleep 0.12
            done
        ) &
        progress_pid=$!
    else
        printf '[INFO] %s...\n' "$progress_label"
    fi
    "$@" > "$progress_log" 2>&1 || exit "$?"
    exit 0
)

# Главное меню: только при интерактивном запуске без аргументов.
if [[ $# == 0 && -t 0 ]]; then
    if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
        printf '\033[1;36m%s\n%s\033[0m\n%s\n\033[1;36m%s\033[0m\n\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'EthOptimizer' 'Оптимизация сетевого интерфейса' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
    else
        printf '%s\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'EthOptimizer' 'Оптимизация сетевого интерфейса' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' ''
    fi
    printf '%s\n' '  1. Установить / обновить' '  2. Удалить' '  0. Выход'
    read -r -p 'Выберите действие [0–2]: ' _ui_action || exit 1
    case "$_ui_action" in 1) ;; 2) set -- --uninstall ;; 0) exit 0 ;; *) printf '[ERROR] Неверный выбор.\n' >&2; exit 2 ;; esac
    unset _ui_action
fi
# EthOptimizer: настройка NIC с проверкой результата и повторным детектом при старте.
export LC_ALL=C
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
BOLD='\033[1m'; B_CYAN='\033[1;36m'; B_GREEN='\033[1;32m'; B_YELLOW='\033[1;33m'; B_RED='\033[1;31m'; NC='\033[0m'
if [[ ! -t 1 || ${TERM:-dumb} == dumb || -n ${NO_COLOR+x} ]]; then
    BOLD=''; B_CYAN=''; B_GREEN=''; B_YELLOW=''; B_RED=''; NC=''
fi
WORKER=/usr/local/bin/eth-optimizer.sh
UNIT=eth-optimizer.service
UNIT_FILE=/etc/systemd/system/$UNIT
RULE=/etc/udev/rules.d/99-network-txqueuelen.rules
TCP_CONF=/etc/sysctl.d/90-tcpoptimizer.conf
SYS_NET=/sys/class/net
CPU_ONLINE=/sys/devices/system/cpu/online
CPU_STATUS=/proc/self/status
OK=0; SKIPPED=0; FAILED=0
INSTALL_BACKUPS=()
info() { printf '%b\n' "${B_CYAN}[INFO]${NC} $*"; }
ok() { OK=$((OK+1)); printf '%b\n' "${B_GREEN}[OK]${NC} $*"; }
skip() { SKIPPED=$((SKIPPED+1)); printf '%b\n' "${B_YELLOW}[WARN]${NC} $*"; }
fail() { FAILED=$((FAILED+1)); printf '%b\n' "${B_RED}[ERROR]${NC} $*" >&2; }
is_uint() { [[ $1 =~ ^(0|[1-9][0-9]*)$ && ${#1} -le 10 ]]; }
# Только явно неподдерживаемые операции считаем пропуском, остальные ошибки видимы.
command_error() {
    local label=$1 detail=$2
    if [[ ${detail,,} =~ (not[[:space:]]supported|operation[[:space:]]not[[:space:]]supported|not[[:space:]]implemented) ]]; then
        skip "$label: не поддерживается${detail:+ ($detail)}"
    else
        fail "$label: ${detail:-команда завершилась с ошибкой}"
    fi
}
valid_iface() { [[ $1 =~ ^[a-zA-Z0-9_.-]{1,15}$ && $1 != lo && $1 != -* ]] && ip link show dev "$1" >/dev/null 2>&1; }
select_iface() {
    IFACE=$1
    if [ -z "$IFACE" ]; then
        IFACE=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev") {print $(i+1); exit}}')
        if [ -z "$IFACE" ]; then
            IFACE=$(ip -6 route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev") {print $(i+1); exit}}')
        fi
    fi
    valid_iface "$IFACE" || { fail "Не найден корректный сетевой интерфейс (${IFACE:-нет маршрута}); задайте --interface"; return 1; }
}
# Разворачиваем реальные номера CPU, а не предполагаем непрерывный диапазон 0..nproc-1.
expand_cpu_list() {
    local part lo hi i
    local -a parts
    IFS=, read -ra parts <<< "$1"
    for part in "${parts[@]}"; do
        [[ $part =~ ^([0-9]+)(-([0-9]+))?$ ]] || return 1
        lo=${BASH_REMATCH[1]}; hi=${BASH_REMATCH[3]:-$lo}
        is_uint "$lo" && is_uint "$hi" && ((lo<=hi && hi<=1048575)) || return 1
        for ((i=lo;i<=hi;i++)); do printf '%s\n' "$i"; done
    done
}
load_cpus() {
    local online allowed expanded cpu
    local -A available=()
    online=$(cat "$CPU_ONLINE" 2>/dev/null) || return 1
    allowed=$(awk '/^Cpus_allowed_list:/{print $2; exit}' "$CPU_STATUS")
    expanded=$(expand_cpu_list "$online") && [ -n "$expanded" ] || return 1
    while IFS= read -r cpu; do available[$cpu]=1; done <<< "$expanded"
    if [ -n "$allowed" ]; then
        expanded=$(expand_cpu_list "$allowed") || return 1
    fi
    CPUS=()
    local -A seen=()
    while IFS= read -r cpu; do
        if [[ ${available[$cpu]+x} && ! ${seen[$cpu]+x} ]]; then CPUS+=("$cpu"); seen[$cpu]=1; fi
    done <<< "$expanded"
    NCPU=${#CPUS[@]}
    ((NCPU>0))
}
# Маска Linux: 32-битные группы, старшие группы слева; работает и для CPU >=64.
cpu_mask() {
    local cpu word bit i max=0 result='' segment
    local -A words=()
    for cpu in "$@"; do
        word=$((cpu/32)); bit=$((cpu%32)); words[$word]=$(( ${words[$word]:-0} | (1 << bit) ))
        ((word>max)) && max=$word
    done
    for ((i=max;i>=0;i--)); do
        if ((i==max)); then printf -v segment '%x' "${words[$i]:-0}"; else printf -v segment '%08x' "${words[$i]:-0}"; fi
        result+="${result:+,}$segment"
    done
    printf '%s\n' "$result"
}
normalize_mask() {
    local m=${1//,/}; m=${m,,}; m=${m//[[:space:]]/}
    [[ $m =~ ^[0-9a-f]+$ ]] || return 1
    m="${m#"${m%%[!0]*}"}"; printf '%s\n' "${m:-0}"
}
# Достаём точное поле из секции максимальных или текущих параметров ethtool.
section_value() {
    awk -v section="$2" -v field="$3" '
        /^[[:space:]]*Pre-set maximums:/ {s="max"; next}
        /^[[:space:]]*Current hardware settings:/ {s="current"; next}
        s==section { line=$0; sub(/^[[:space:]]+/,"",line); if(index(line,field ":")==1){sub(/^[^:]*:[[:space:]]*/,"",line); split(line,a,/[[:space:]]+/); print a[1]; exit} }
    ' <<< "$1"
}
coalesce_value() { awk -v f="$2" '$1==f ":" {print $2; exit}' <<< "$1"; }
# Читаем ethtool в текущем shell, чтобы сохранять счётчики ошибок.
read_ethtool() {
    local out
    if out=$(ethtool "$1" "$IFACE" 2>&1); then ETHTOOL_OUT=$out; return 0; fi
    command_error "ethtool $1 $IFACE" "$out"; return 1
}
apply_channels() {
    local max current target detail after
    read_ethtool -l || return 0
    max=$(section_value "$ETHTOOL_OUT" max Combined); current=$(section_value "$ETHTOOL_OUT" current Combined)
    if ! is_uint "$max" || ! is_uint "$current" || ((max<1 || current<1)); then skip 'Combined-очереди недоступны'; return; fi
    target=$max; ((target>NCPU)) && target=$NCPU
    # Не уменьшаем уже настроенное число каналов: это может нарушить RSS/IRQ/сетевой трафик.
    if ((current>=target)); then ok "Combined: $current (без изменения)"; return; fi
    if ! detail=$(ethtool -L "$IFACE" combined "$target" 2>&1); then command_error "Combined=$target" "$detail"; return; fi
    if ! after=$(ethtool -l "$IFACE" 2>&1); then fail "Не удалось проверить Combined: $after"; return; fi
    current=$(section_value "$after" current Combined)
    if [ "$current" = "$target" ]; then ok "Combined=$target"; else fail "Combined: ожидалось $target, фактически ${current:-неизвестно}"; fi
}
apply_ring() {
    local field=$1 max current target detail after
    read_ethtool -g || return 0
    max=$(section_value "$ETHTOOL_OUT" max "${field^^}"); current=$(section_value "$ETHTOOL_OUT" current "${field^^}")
    if ! is_uint "$max" || ! is_uint "$current" || ((max<1 || current<1)); then skip "Ring $field недоступен"; return; fi
    # Сохраняем исходную политику увеличения ring до аппаратного максимума.
    target=$max
    if ((current>=target)); then ok "Ring $field=$current (без изменения)"; return; fi
    if ! detail=$(ethtool -G "$IFACE" "$field" "$target" 2>&1); then command_error "Ring $field=$target" "$detail"; return; fi
    if ! after=$(ethtool -g "$IFACE" 2>&1); then fail "Не удалось проверить Ring $field: $after"; return; fi
    current=$(section_value "$after" current "${field^^}")
    if [ "$current" = "$target" ]; then ok "Ring $field=$target"; else fail "Ring $field: ожидалось $target, фактически ${current:-неизвестно}"; fi
}
apply_coalesce() {
    local direction=$1 target=$2 current adaptive detail after
    read_ethtool -c || return 0
    # Не отключаем адаптивную модерацию, если она включена драйвером.
    adaptive=$(awk -v d="${direction^^}:" '/^Adaptive / {for(i=1;i<NF;i++) if($i==d) {print $(i+1); exit}}' <<< "$ETHTOOL_OUT")
    if [ "$adaptive" = on ]; then skip "Adaptive ${direction^^} coalescing включён; сохраняю"; return; fi
    current=$(coalesce_value "$ETHTOOL_OUT" "$direction-usecs")
    if ! is_uint "$current"; then skip "Coalescing $direction-usecs недоступен"; return; fi
    if [ "$current" = "$target" ]; then ok "Coalescing $direction-usecs=$target (без изменения)"; return; fi
    if ! detail=$(ethtool -C "$IFACE" "$direction-usecs" "$target" 2>&1); then
        # Допустимое значение зависит от драйвера; EINVAL не означает поломку NIC.
        # Считаем отказ пропуском только после подтверждения исходного значения.
        if [[ ${detail,,} =~ (invalid[[:space:]]argument|not[[:space:]]supported|not[[:space:]]implemented) ]]; then
            if ! after=$(ethtool -c "$IFACE" 2>&1); then
                fail "Coalescing $direction-usecs=$target: $detail; не удалось проверить исходное значение ($after)"; return
            fi
            local actual
            actual=$(coalesce_value "$after" "$direction-usecs")
            if [ "$actual" = "$current" ]; then
                skip "Coalescing $direction-usecs=$target: отклонено драйвером ($detail); сохранено $current"
            else
                fail "Coalescing $direction-usecs=$target: $detail; исходное значение $current, фактически ${actual:-неизвестно}"
            fi
        else
            command_error "Coalescing $direction-usecs=$target" "$detail"
        fi
        return
    fi
    if ! after=$(ethtool -c "$IFACE" 2>&1); then fail "Не удалось проверить coalescing: $after"; return; fi
    current=$(coalesce_value "$after" "$direction-usecs")
    if [ "$current" = "$target" ]; then ok "Coalescing $direction-usecs=$target"; else fail "Coalescing $direction-usecs: ожидалось $target, фактически ${current:-неизвестно}"; fi
}
write_knob() {
    local path=$1 expected=$2 kind=$3 label=$4 actual a b detail
    if [ ! -e "$path" ]; then skip "$label: параметр недоступен"; return 1; fi
    if ! actual=$(cat -- "$path" 2>&1); then command_error "$label: чтение" "$actual"; return 1; fi
    if [ "$kind" = mask ]; then
        a=$(normalize_mask "$actual") || { fail "$label: некорректная маска $actual"; return 1; }
        b=$(normalize_mask "$expected") || { fail "$label: некорректная целевая маска"; return 1; }
    else a=$actual; b=$expected; fi
    if [ "$a" = "$b" ]; then ok "$label=$expected (без изменения)"; return 0; fi
    if ! detail=$( { printf '%s\n' "$expected" > "$path"; } 2>&1); then command_error "$label=$expected" "$detail"; return 1; fi
    if ! actual=$(cat -- "$path" 2>&1); then fail "$label: не удалось проверить ($actual)"; return 1; fi
    if [ "$kind" = mask ]; then a=$(normalize_mask "$actual") || a='?'; else a=$actual; fi
    if [ "$a" = "$b" ]; then ok "$label=$expected"; return 0; fi
    fail "$label: ожидалось $expected, фактически $actual"; return 1
}
# Глобальный бюджет совместим с TCPOptimizer; не уменьшаем существующую таблицу.
apply_rfs() {
    local count=$# target current detail per=1 path
    ((count>0)) || return 0
    target=$((NCPU*8192)); ((target<8192)) && target=8192; ((target>65536)) && target=65536
    # rps_sock_flow_entries тоже округляется ядром до степени двойки.
    local rounded=1; while ((rounded<target)); do rounded=$((rounded*2)); done; target=$rounded
    if ! current=$(sysctl -n net.core.rps_sock_flow_entries 2>&1); then
        if [[ $current == *'No such file'* ]]; then skip 'Глобальная таблица RFS недоступна'; else command_error 'RFS: чтение глобальной таблицы' "$current"; fi
        return
    fi
    if ! is_uint "$current"; then fail "Некорректный размер глобальной таблицы RFS: $current"; return; fi
    if ((current<target)) && [ ! -e "$TCP_CONF" ]; then
        if ! detail=$(sysctl -w "net.core.rps_sock_flow_entries=$target" 2>&1); then command_error 'RFS: глобальная таблица' "$detail"; return; fi
        if ! current=$(sysctl -n net.core.rps_sock_flow_entries 2>&1) || ! is_uint "$current" || ((current<target)); then fail "RFS: не подтверждён размер глобальной таблицы ($current)"; return; fi
    fi
    ((current<target)) && target=$current
    if ((target<count)); then skip 'Недостаточно глобальных RFS-записей; сохраняю текущие настройки очередей'; return; fi
    while ((per*2<=target/count)); do per=$((per*2)); done
    ok "RFS: глобальная таблица $current, бюджет интерфейса $target"
    for path in "$@"; do write_knob "$path" "$per" number "RFS $(basename "$(dirname "$path")")" || :; done
}
apply_steering() {
    local qdir="$SYS_NET/$IFACE/queues" path i j n mask
    local -a rx=() tx=() flows=() group=()
    for path in "$qdir"/rx-*/rps_cpus; do [ -e "$path" ] && rx+=("$path"); done
    for path in "$qdir"/tx-*/xps_cpus; do [ -e "$path" ] && tx+=("$path"); done
    n=${#rx[@]}
    if ((NCPU<=1)); then skip 'Один доступный CPU: RPS/XPS не меняю'; return; fi
    if ((n==0)); then skip 'RPS недоступен'
    elif ((n>=NCPU)); then info "RX-очередей $n, CPU $NCPU: сохраняю текущие RPS/RFS (лишние IPI не нужны)"
    else
        for ((i=0;i<n;i++)); do
            group=(); for ((j=i;j<NCPU;j+=n)); do group+=("${CPUS[j]}"); done
            mask=$(cpu_mask "${group[@]}")
            if write_knob "${rx[i]}" "$mask" mask "RPS $(basename "$(dirname "${rx[i]}")")"; then
                path="$(dirname "${rx[i]}")/rps_flow_cnt"; [ ! -e "$path" ] || flows+=("$path")
            fi
        done
        apply_rfs "${flows[@]}"
    fi
    n=${#tx[@]}
    if ((n<2 || n>NCPU)); then info "TX-очередей $n: сохраняю текущий XPS"; return; fi
    for ((i=0;i<n;i++)); do
        group=(); for ((j=i;j<NCPU;j+=n)); do group+=("${CPUS[j]}"); done
        mask=$(cpu_mask "${group[@]}")
        write_knob "${tx[i]}" "$mask" mask "XPS $(basename "$(dirname "${tx[i]}")")" || :
    done
}
# Единый с TCPOptimizer расчёт txqueuelen по объёму RAM.
# EthOptimizer самостоятельно применяет и сохраняет твик в общем udev-правиле.
apply_txqueuelen() {
    local target ram current detail rule_tmp
    ram=$(awk '/^MemTotal:/{print int($2/1024); exit}' /proc/meminfo)
    if ! is_uint "$ram" || ((ram==0)); then fail 'Не удалось определить RAM для txqueuelen'; return; fi
    if ((ram<1024)); then target=5000; elif ((ram<4096)); then target=10000; else target=20000; fi
    safe_target "$RULE" || return
    if ! current=$(cat "$SYS_NET/$IFACE/tx_queue_len" 2>&1); then command_error 'txqueuelen: чтение' "$current"; return; fi
    if [ "$current" != "$target" ]; then
        if ! detail=$(ip link set dev "$IFACE" txqueuelen "$target" 2>&1); then command_error "txqueuelen=$target" "$detail"; return; fi
        if ! current=$(cat "$SYS_NET/$IFACE/tx_queue_len" 2>&1) || [ "$current" != "$target" ]; then fail "txqueuelen: ожидалось $target, фактически $current"; return; fi
    fi
    # Сохраняем правило даже когда значение ядра уже совпадает или systemd отключён.
    rule_tmp=$(mktemp) || { fail 'Не удалось подготовить udev-правило txqueuelen'; return; }
    if ! printf '# Managed by EthOptimizer\nSUBSYSTEM=="net", ACTION=="add", KERNEL=="%s", ATTR{txqueuelen}="%s"\n' "$IFACE" "$target" > "$rule_tmp" ||
       ! atomic_install "$rule_tmp" "$RULE" 0644; then
        rm -f -- "$rule_tmp"
        fail "Не удалось сохранить udev-правило $RULE"; return
    fi
    rm -f -- "$rule_tmp"
    ok "txqueuelen=$target (udev-правило сохранено)"
}
run_optimization() {
    local requested=${1:-} driver_info coalesce=0
    OK=0; SKIPPED=0; FAILED=0
    select_iface "$requested" || return 1
    if ! load_cpus; then fail 'Не удалось определить доступные CPU'; return 1; fi
    driver_info=$(ethtool -i "$IFACE" 2>/dev/null) || driver_info=''
    DRIVER=$(awk '/^driver:/{print $2;exit}' <<< "$driver_info")
    info "Интерфейс: $IFACE; драйвер: ${DRIVER:-неизвестен}; CPU: ${CPUS[*]}"
    # Сначала каналы, затем ring/coalescing: изменение каналов может пересоздать очереди.
    apply_channels
    apply_ring rx
    apply_ring tx
    case "$DRIVER" in
        ena|ixgbe|i40e|ice|mlx4_en|mlx5_core) coalesce=20 ;;
        r8169|e1000|e1000e|igb) coalesce=30 ;;
    esac
    if ((coalesce>0)); then apply_coalesce rx "$coalesce"; apply_coalesce tx "$coalesce"; fi
    info 'Offload-параметры сохраняются без изменений'
    apply_steering
    apply_txqueuelen
    info "Итог: подтверждено $OK, пропущено $SKIPPED, ошибки: $FAILED"
    if ((FAILED)); then return 1; fi
    if ((OK==0)); then fail 'Ни один параметр не подтверждён'; return 1; fi
    return 0
}
# --- Установка и управление автозапуском ---
require_root() { if ((EUID!=0)); then fail 'Запустите от имени root'; return 1; fi; }
lock_optimizer() {
    umask 077
    # Общая блокировка с TCPOptimizer исключает одновременные изменения интерфейса.
    [[ ! -L /run/lock/tcpoptimizer.lock && ( ! -e /run/lock/tcpoptimizer.lock || ( -f /run/lock/tcpoptimizer.lock && $(stat -c '%u:%h' /run/lock/tcpoptimizer.lock) == 0:1 ) ) ]] || { fail 'Небезопасный lock-файл'; return 1; }
    exec 9>>/run/lock/tcpoptimizer.lock || return 1
    flock -n 9 || { fail 'TCPOptimizer или EthOptimizer уже запущен'; return 1; }
}
ensure_ethtool() {
    command -v ethtool >/dev/null 2>&1 && return 0
    info 'Установка ethtool'
    if command -v apt-get >/dev/null 2>&1; then DEBIAN_FRONTEND=noninteractive run_with_progress 'Обновление индексов APT' apt-get update -qq && DEBIAN_FRONTEND=noninteractive run_with_progress 'Установка ethtool' apt-get install -y -qq ethtool || return 1
    elif command -v dnf >/dev/null 2>&1; then run_with_progress 'Установка ethtool' dnf install -y ethtool || return 1
    else fail 'Установите ethtool вручную'; return 1; fi
    command -v ethtool >/dev/null 2>&1
}
# Выделенные файлы EthOptimizer обновляем без проверки маркера, но не следуем ссылкам.
safe_target() {
    local path=$1
    if [ -L "$path" ] || { [ -e "$path" ] && { [ ! -f "$path" ] || [ "$(stat -c %h -- "$path")" != 1 ]; }; }; then fail "Небезопасный целевой файл: $path"; return 1; fi
}
atomic_install() {
    local src=$1 dest=$2 mode=$3 backup staged
    safe_target "$dest" || return 1
    if [ -e "$dest" ] && cmp -s -- "$src" "$dest" && [ "$(stat -c %a -- "$dest")" = "${mode#0}" ]; then return 0; fi
    if [ -e "$dest" ]; then
        backup=$(mktemp "${dest}.ethoptimizer.bak.XXXXXXXX") || return 1
        cp -a -- "$dest" "$backup" || { rm -f -- "$backup"; return 1; }
        INSTALL_BACKUPS+=("$backup")
        if [[ -n ${NET_TX_DIR:-} ]]; then printf '%s\n' "$backup" >> "$NET_TX_DIR/backups.list" && sync -f "$NET_TX_DIR" || return 1; fi
        info "Временная копия: $backup"
    fi
    staged=$(mktemp "${dest}.tmp.XXXXXXXX") || return 1
    if ! install -m "$mode" "$src" "$staged" || ! mv -fT -- "$staged" "$dest"; then rm -f -- "$staged"; return 1; fi
}
make_worker() {
    local requested=$1 fn
    # declare -f не зависит от того, запущен ли исходник через bash <(curl ...).
    {
        printf '#!/bin/bash\n# Managed by EthOptimizer\nexport LC_ALL=C\nexport PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n'
        declare -p BOLD B_CYAN B_GREEN B_YELLOW B_RED NC RULE TCP_CONF SYS_NET CPU_ONLINE CPU_STATUS
        for fn in info ok skip fail is_uint command_error valid_iface select_iface expand_cpu_list load_cpus cpu_mask normalize_mask section_value coalesce_value read_ethtool apply_channels apply_ring apply_coalesce write_knob apply_rfs apply_steering apply_txqueuelen run_optimization require_root lock_optimizer safe_target atomic_install; do declare -f "$fn"; done
        printf 'OK=0; SKIPPED=0; FAILED=0\nINSTALL_BACKUPS=()\nrequire_root && lock_optimizer || exit 1\nrun_optimization %q || exit $?\nfor backup in "${INSTALL_BACKUPS[@]}"; do rm -- "$backup" || exit 1; done\n' "$requested"
    } > "$WORK_DIR/worker" || return 1
    bash -n "$WORK_DIR/worker" && atomic_install "$WORK_DIR/worker" "$WORKER" 0755
}
purge_optimizer_backups() {
    local p
    local -a candidates=()
    shopt -s nullglob
    for p in /var/backups/ethoptimizer-uninstall.????????; do
        [[ -d $p && ! -L $p && $(stat -c %u "$p") == 0 ]] && ! mountpoint -q "$p" && rm -rf --one-file-system -- "$p" || return 1
    done
    candidates=(/usr/local/bin/eth-optimizer.sh.ethoptimizer.bak.???????? /etc/systemd/system/eth-optimizer.service.ethoptimizer.bak.???????? /usr/local/bin/eth-optimizer.sh.bak.???????? /etc/systemd/system/eth-optimizer.service.bak.???????? /etc/udev/rules.d/99-network-txqueuelen.rules.ethoptimizer.bak.????????)
    for p in "${candidates[@]}"; do
        [[ -f $p && ! -L $p && $(stat -c '%u:%h' "$p") == 0:1 ]] || return 1
        rm -- "$p" || return 1
    done
    shopt -u nullglob
}
# Проверка каталога временных снимков.
tx_dir_safe() {
    local p=$1 m
    [[ -d $p && ! -L $p && -O $p ]] || return 1
    m=$(stat -c %a -- "$p") || return 1
    (( (8#$m & 0022)==0 ))
}

NET_TX_ROOT=/var/backups/network-optimizer-transactions
NET_TX_DIR=''
net_tx_start() {
    local kind=$1 action=$2 backup=${3:-}
    tx_dir_safe /var/backups || return 1
    if [[ ! -e $NET_TX_ROOT && ! -L $NET_TX_ROOT ]]; then mkdir -m 700 -- "$NET_TX_ROOT" || return 1; fi
    tx_dir_safe "$NET_TX_ROOT" || return 1
    NET_TX_DIR=$(mktemp -d "$NET_TX_ROOT/$kind.$action.XXXXXXXX") || return 1
    printf 'kind=%s\naction=%s\nbackup=%s\n' "$kind" "$action" "$backup" > "$NET_TX_DIR/operation" || return 1
    sync -f "$NET_TX_DIR"
}
net_tx_remove() {
    local d=$1
    tx_dir_safe "$d" &&
    awk -v p="$d" '$5==p || index($5,p "/")==1 {found=1} END{exit found?1:0}' /proc/self/mountinfo &&
    rm -rf --one-file-system -- "$d"
}
net_tx_finish() {
    local kind=$1 action=$2 d
    [[ -n $NET_TX_DIR ]] && net_tx_remove "$NET_TX_DIR" || return 1
    if [[ $action == uninstall ]]; then
        for d in "$NET_TX_ROOT"/"$kind".install.???????? "$NET_TX_ROOT"/"$kind".uninstall.????????; do
            [[ -e $d || -L $d ]] || continue
            net_tx_remove "$d" || return 1
        done
    fi
    rmdir "$NET_TX_ROOT" 2>/dev/null || :
}

uninstall_optimizer() {
    local f answer backup fragment dropins was_enabled=0 was_active=0
    local -a files=() removed=()
    lock_optimizer || return 1
    for f in "$WORKER" "$UNIT_FILE" "$RULE"; do
        safe_target "$f" || return 1
        [[ ! -e $f || $(stat -c %u "$f") == 0 ]] || { fail "Чужой владелец $f"; return 1; }
    done
    if [[ -f $WORKER ]]; then
        grep -Fxq '# Managed by EthOptimizer' "$WORKER" || { fail 'Чужой воркер'; return 1; }
        files+=("$WORKER")
    fi
    if [[ -f $UNIT_FILE ]]; then
        grep -Fxq 'Description=Apply NIC tweaks on boot (EthOptimizer)' "$UNIT_FILE" && grep -Fxq "ExecStart=$WORKER" "$UNIT_FILE" || { fail 'Чужая служба'; return 1; }
        fragment=$(systemctl show -p FragmentPath --value "$UNIT") || return 1
        dropins=$(systemctl show -p DropInPaths --value "$UNIT") || return 1
        [[ $fragment == "$UNIT_FILE" && -z $dropins ]] || { fail 'Служба имеет стороннюю конфигурацию'; return 1; }
        files+=("$UNIT_FILE")
        systemctl is-enabled --quiet "$UNIT" && was_enabled=1
        systemctl is-active --quiet "$UNIT" && was_active=1
    fi
    if [[ -f $RULE ]]; then
        if [[ ! -e $TCP_CONF && ! -L $TCP_CONF ]] && grep -Eq '^# Managed by (TCPOptimizer|EthOptimizer)$' "$RULE" && [[ $(wc -l < "$RULE") == 2 ]] &&
           grep -Eq '^SUBSYSTEM=="net", ACTION=="add", KERNEL=="[A-Za-z0-9_.-]+", ATTR\{txqueuelen\}="[0-9]+"$' "$RULE"; then
            files+=("$RULE")
        elif [[ ! -e $TCP_CONF && ! -L $TCP_CONF ]] && [[ $(wc -l < "$RULE") == 1 ]] &&
             grep -Eq '^SUBSYSTEM=="net", ACTION=="add", KERNEL=="[A-Za-z0-9_.-]+", ATTR\{txqueuelen\}="[0-9]+"$' "$RULE"; then
            warn "Найдено старое правило без маркера: $RULE"
            read -r -p 'Подтверждаете, что это правило старого оптимизатора? [y/N]: ' answer || return 1
            if [[ $answer == y || $answer == Y ]]; then files+=("$RULE"); else skip "Неотмеченное правило сохранено: $RULE"; fi
        else
            skip "Общий или неотмеченный udev-файл сохранён: $RULE"
        fi
    fi
    # При отсутствии активных файлов всё равно можно очистить старые копии.
    info 'Удаление автозапуска и собственных файлов. Текущие параметры NIC не сбрасываются на лету.'
    read -r -p 'Подтвердите удаление [y/N]: ' answer || return 1
    [[ $answer == y || $answer == Y ]] || { info 'Удаление отменено.'; return 0; }
    [[ -d /var/backups && ! -L /var/backups && $(stat -c %u /var/backups) == 0 ]] || return 1
    backup=$(mktemp -d /var/backups/ethoptimizer-uninstall.XXXXXXXX) || return 1
    for f in "${files[@]}"; do cp -a -- "$f" "$backup/${f##*/}" || return 1; done
    net_tx_start eth uninstall "$backup" || { fail 'Не удалось сохранить журнал удаления'; return 1; }
    if [[ -f $UNIT_FILE ]]; then
        if ! systemctl disable --now "$UNIT"; then
            ((was_enabled==0)) || systemctl enable "$UNIT" || :
            ((was_active==0)) || systemctl start --no-block "$UNIT" || :
            return 1
        fi
    fi
    local rc=0
    for f in "${files[@]}"; do
        if ! cmp -s "$backup/${f##*/}" "$f" || ! rm -- "$f"; then rc=1; break; fi
        removed+=("$f")
    done
    if ((rc==0)); then systemctl daemon-reload || rc=1; fi
    if ((rc==0)) && { systemctl is-enabled --quiet "$UNIT" || systemctl is-active --quiet "$UNIT"; }; then rc=1; fi
    if ((rc)); then
        for f in "${removed[@]}"; do atomic_install "$backup/${f##*/}" "$f" "$(stat -c %a "$backup/${f##*/}")" || fail "Не восстановлен $f"; done
        systemctl daemon-reload || :
        ((was_enabled==0)) || systemctl enable "$UNIT" || :
        ((was_active==0)) || systemctl start --no-block "$UNIT" || :
        fail "Удаление не завершено. Копии: $backup"; return 1
    fi
    purge_optimizer_backups || { fail 'Не удалось очистить собственные копии'; return 1; }
    net_tx_finish eth uninstall || { fail 'Не удалось очистить журнал'; return 1; }
    ok 'EthOptimizer и собственные копии удалены.'
    info 'Для сброса оставшихся временных твиков запланируйте перезагрузку.'
}
main() {
    local requested='' policy=ask choice existing=0 enabled=0
    require_root || return 1
    if [[ ${1:-} == --uninstall ]]; then [[ $# == 1 ]] || return 2; uninstall_optimizer; return $?; fi
    while (($#)); do
        case "$1" in
            --interface) (($#>=2)) || { fail 'Укажите интерфейс'; return 2; }; requested=$2; shift 2 ;;
            --systemd) policy=yes; shift ;;
            --no-systemd) policy=no; shift ;;
            -h|--help) printf 'Использование: %s [--interface IFACE] [--systemd|--no-systemd] | --uninstall\n' "$0"; return 0 ;;
            *) fail "Неизвестный аргумент: $1"; return 2 ;;
        esac
    done
    local -a missing_deps=() rpm_deps=()
    local pkg
    missing_deps=()
    if ! command -v ip >/dev/null; then missing_deps+=(iproute2); fi
    command -v sysctl >/dev/null || missing_deps+=(procps)
    if ((${#missing_deps[@]})); then
        printf '[INFO] Установка недостающих системных зависимостей...\n'
        if command -v apt-get >/dev/null; then
            DEBIAN_FRONTEND=noninteractive run_with_progress 'Обновление индексов APT' apt-get update -qq && DEBIAN_FRONTEND=noninteractive run_with_progress 'Установка зависимостей' apt-get install -y --no-install-recommends "${missing_deps[@]}" || { printf '[ERROR] Не удалось установить зависимости.\n' >&2; return 1; }
        elif command -v dnf >/dev/null; then
            rpm_deps=(); for pkg in "${missing_deps[@]}"; do case $pkg in iproute2) rpm_deps+=(iproute);; procps) rpm_deps+=(procps-ng);; esac; done
            run_with_progress 'Установка зависимостей' dnf -y install "${rpm_deps[@]}" || { printf '[ERROR] Не удалось установить зависимости.\n' >&2; return 1; }
        else printf '[ERROR] Установите недостающие зависимости штатным способом.\n' >&2; return 1; fi
    fi
    for cmd in ip awk flock mktemp install stat cmp cp mv sysctl systemctl; do command -v "$cmd" >/dev/null 2>&1 || { fail "Не найдена команда $cmd"; return 1; }; done
    lock_optimizer || return 1
    safe_target "$WORKER" && safe_target "$UNIT_FILE" || return 1
    ensure_ethtool || { fail 'Не удалось установить ethtool'; return 1; }
    [ ! -f "$UNIT_FILE" ] || existing=1
    systemctl is-enabled --quiet "$UNIT" 2>/dev/null && enabled=1
    if [ "$policy" = ask ] && ((existing==0 && enabled==0)); then
        if [ -t 0 ]; then read -r -p 'Создать службу systemd для применения настроек при старте системы? [y/N]: ' choice || choice=''; [[ $choice =~ ^[Yy]$ ]] && policy=yes || policy=no
        else policy=no; fi
    elif [ "$policy" = ask ]; then policy=keep; fi
    WORK_DIR=$(mktemp -d) || return 1
    trap 'rm -rf -- "$WORK_DIR"' EXIT
    trap 'exit 130' INT; trap 'exit 143' TERM
    # Экран установки.
    if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
        printf '\033[1;36m%s\n%s\033[0m\n%s\n\033[1;36m%s\033[0m\n\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'EthOptimizer' 'Оптимизация сетевого интерфейса' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
    else
        printf '%s\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'EthOptimizer' 'Оптимизация сетевого интерфейса' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' ''
    fi
    select_iface "$requested" || return 1
    requested=$IFACE
    net_tx_start eth install || { fail 'Не удалось сохранить журнал установки'; return 1; }
    printf '%s\n' "$IFACE" > "$NET_TX_DIR/interface" || return 1
    ip -details link show dev "$IFACE" > "$NET_TX_DIR/link.before" || return 1
    for option in -k -g -l -c; do
        ethtool "$option" "$IFACE" > "$NET_TX_DIR/ethtool.${option#-}.before" 2>&1 || :
    done
    for knob in /sys/class/net/"$IFACE"/queues/*/rps_cpus /sys/class/net/"$IFACE"/queues/*/rps_flow_cnt /sys/class/net/"$IFACE"/queues/*/xps_cpus; do
        [[ -r $knob ]] || continue
        printf '%s\t%s\n' "$knob" "$(cat "$knob")" >> "$NET_TX_DIR/steering.before" || return 1
    done
    sysctl -n net.core.rps_sock_flow_entries > "$NET_TX_DIR/rfs.before" 2>/dev/null || :
    run_with_progress 'Сохранение исходных настроек' sync -f "$NET_TX_DIR" || return 1
    if ! run_optimization "$requested"; then fail 'Оптимизация завершена с ошибками; автозапуск не обновлён'; return 1; fi
    if ! make_worker "$requested"; then fail 'Не удалось сохранить воркер'; return 1; fi
    if [ "$policy" = no ]; then
        # --no-systemd не удаляет и не отключает уже настроенную службу.
        info 'Воркер обновлён; состояние автозапуска не изменено'
    else
        cat > "$WORK_DIR/unit" <<UNIT_EOF
[Unit]
Description=Apply NIC tweaks on boot (EthOptimizer)
After=network-online.target systemd-sysctl.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$WORKER
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNIT_EOF
        if ! atomic_install "$WORK_DIR/unit" "$UNIT_FILE" 0644 || ! run_with_progress 'Обновление systemd' systemctl daemon-reload; then fail 'Не удалось обновить службу systemd'; return 1; fi
        if [ "$policy" = yes ] && ! run_with_progress 'Включение службы' systemctl enable "$UNIT"; then fail 'Не удалось включить службу'; return 1; fi
        # Твики уже применены; не перезапускаем unit под общей блокировкой (deadlock).
        info 'Служба обновлена; настройки уже применены к текущему интерфейсу'
    fi
    local backup; for backup in "${INSTALL_BACKUPS[@]}"; do rm -- "$backup" || { fail 'Не удалось удалить временную копию'; return 1; }; done
    net_tx_finish eth install || { fail 'Не удалось очистить журнал'; return 1; }
    printf '%b\n' "${B_GREEN}[OK]${NC} Готово. EthOptimizer: $IFACE (${DRIVER:-неизвестен})."
}
main "$@"
