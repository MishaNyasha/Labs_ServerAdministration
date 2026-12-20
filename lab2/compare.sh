#!/usr/bin/env bash
# compare.sh — часть 3 ЛР №2: одновременный замер polling (ps) и eBPF.
# В фоне поднимает bpftrace-однострочник с внутренним таймером interval:s:N
# (печатает карту и выходит), сразу после Attaching на том же окне запускает
# count_ps.sh, а в режиме --load дополнительно spawn_processes.sh.
#
# usage: sudo bash lab2/compare.sh --idle|--load [5..10]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESULTS_DIR="${SCRIPT_DIR}/results"

# считаем события sched_process_fork (каждый форк в ядре) в карте @fork_count
BPF_ONELINER='tracepoint:sched:sched_process_fork { @fork_count = count(); }'

usage() {
    cat <<EOF
usage: sudo bash $0 --idle|--load [seconds]
  --idle      замер без искусственной нагрузки
  --load      замер с генератором короткоживущих процессов (spawn_processes.sh)
  seconds     окно измерения, 5..10 (по умолчанию 8)
EOF
}

MODE=""
SECS="8"
for arg in "$@"; do
    case "$arg" in
        --idle) MODE="idle" ;;
        --load) MODE="load" ;;
        -h|--help) usage; exit 0 ;;
        [0-9]|[0-9][0-9]|[0-9][0-9][0-9]) SECS="$((10#$arg))" ;;
        *) echo "compare: неизвестный аргумент: $arg" >&2; usage >&2; exit 2 ;;
    esac
done

if [[ -z "$MODE" ]]; then
    usage >&2
    exit 2
fi
if (( SECS < 5 || SECS > 10 )); then
    echo "compare: длительность должна быть 5..10 секунд (получено: $SECS)" >&2
    exit 2
fi
# окно измерения ограничивается изнутри bpftrace: interval:s:N печатает карту и выходит
BPF_PROGRAM="${BPF_ONELINER}"$'\n'"interval:s:${SECS} { exit(); }"

if (( EUID != 0 )); then
    echo "compare: bpftrace требует root — запустите через sudo" >&2
    exit 1
fi
if ! command -v bpftrace >/dev/null 2>&1; then
    echo "compare: bpftrace не найден в PATH" >&2
    exit 1
fi

mkdir -p "$RESULTS_DIR"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/compare.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

BPF_RAW="${WORK_DIR}/${MODE}.bpf.raw"
BPF_FILE="${RESULTS_DIR}/${MODE}.bpf"
POLL_FILE="${RESULTS_DIR}/${MODE}.ps"
SPAWN_LOG="${WORK_DIR}/spawn.log"

echo "[*] режим=${MODE} окно=${SECS}с"
echo "[*] bpftrace -e '${BPF_PROGRAM}'"

# 1. bpftrace в фоне: окно задаёт interval:s:N { exit(); }, timeout — страховка с запасом
timeout -s INT "$(( SECS + 5 ))" bpftrace -e "$BPF_PROGRAM" > "$BPF_RAW" 2>&1 &
bpf_job=$!

# 2. ждём прикрепления пробы (строка Attaching) либо ~1 секунду
waited=0
while (( waited < 20 )); do
    if grep -q 'Attaching' "$BPF_RAW" 2>/dev/null; then
        break
    fi
    if ! kill -0 "$bpf_job" 2>/dev/null; then
        break
    fi
    sleep 0.05
    waited=$(( waited + 1 ))
done

# 3. в режиме --load поднимаем генератор короткоживущих процессов
spawn_job=""
if [[ "$MODE" == "load" ]]; then
    bash "${SCRIPT_DIR}/spawn_processes.sh" "$SECS" > "$SPAWN_LOG" 2>&1 &
    spawn_job=$!
fi

# 4. polling на том же окне (синхронно, bpftrace и генератор работают рядом)
bash "${SCRIPT_DIR}/count_ps.sh" "$SECS" > "$POLL_FILE"
poll_rc=$?

# 5. дожидаемся фоновых процессов; код 124 от timeout — лишь страховка
wait "$bpf_job" 2>/dev/null || true
if [[ -n "$spawn_job" ]]; then
    wait "$spawn_job" 2>/dev/null || true
fi

if (( poll_rc != 0 )); then
    echo "compare: count_ps.sh завершился с кодом ${poll_rc}" >&2
    exit 1
fi

# 6. разбор результатов
bpf_count="$(awk '/@fork_count:/ { print $NF; exit }' "$BPF_RAW" | tr -cd '0-9')"
if [[ -z "$bpf_count" ]]; then
    echo "compare: bpftrace не вывел @fork_count, сырой вывод:" >&2
    cat "$BPF_RAW" >&2
    exit 1
fi

{
    printf '# bpftrace -e '\''%s'\''\n' "$BPF_PROGRAM"
    cat "$BPF_RAW"
    printf 'duration=%s fork_count=%s\n' "$SECS" "$bpf_count"
} > "$BPF_FILE"

unique_pids="$(grep -oE 'unique_pids=[0-9]+' "$POLL_FILE" | cut -d= -f2)"
snapshots="$(grep -oE 'snapshots=[0-9]+' "$POLL_FILE" | cut -d= -f2)"
unique_pids="${unique_pids:-0}"
snapshots="${snapshots:-0}"

# доля пропущенных polling событий; при bpf_count <= unique_pids отрицательный
# процент не печатаем (типично для --idle: ps видит долгоживущие PID,
# а bpftrace считает только новые форки)
if (( bpf_count > unique_pids )); then
    missed=$(( bpf_count - unique_pids ))
    missed_pct="$(awk -v m="$missed" -v t="$bpf_count" 'BEGIN { printf "%.1f", (m * 100.0) / t }')"
    verdict="polling пропустил ${missed} событий (${missed_pct}% от счётчика bpftrace)"
else
    verdict="пропусков нет: bpftrace=${bpf_count} <= unique_pids=${unique_pids} (в простое ps видит долгоживущие PID, bpftrace — только новые форки)"
fi

echo
echo "===== итог (${MODE}, ${SECS} с) ====="
echo "polling (ps) : $(cat "$POLL_FILE")"
if [[ -n "$spawn_job" ]]; then
    echo "генератор    : $(cat "$SPAWN_LOG")"
fi
echo "bpftrace     : @fork_count = ${bpf_count}"
echo "сравнение    : ${verdict}"
echo "файлы        : results/${MODE}.ps, results/${MODE}.bpf"
