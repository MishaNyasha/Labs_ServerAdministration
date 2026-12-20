#!/usr/bin/env bash
# count_ps.sh — часть 1 ЛР №2: polling-наблюдение за таблицей процессов.
# В цикле снимает `ps -eo pid=,comm=`, отбрасывает ядерные потоки (имена в
# квадратных скобках) и складывает PID в накопительный файл. В конце считает
# уникальные PID (sort -nu) и суммарное число наблюдений.
#
# usage: bash lab2/count_ps.sh [seconds]   (по умолчанию 8)
set -uo pipefail

DURATION="${1:-8}"
if [[ ! "$DURATION" =~ ^[1-9][0-9]*$ ]]; then
    echo "count_ps: длительность должна быть целым числом секунд (получено: ${DURATION})" >&2
    exit 2
fi

# накопитель всех PID, увиденных хотя бы в одном снимке
if ! pid_dump="$(mktemp "${TMPDIR:-/tmp}/count_ps.XXXXXX")"; then
    echo "count_ps: не удалось создать временный файл" >&2
    exit 1
fi
trap 'rm -f "$pid_dump"' EXIT

snapshots=0
observations=0
deadline=$(( SECONDS + DURATION ))

while (( SECONDS < deadline )); do
    # awk '$2 !~ /^\[/ {print $1}' -> оставляем только пользовательские процессы
    snapshot="$(ps -eo pid=,comm= 2>/dev/null | awk '$2 !~ /^\[/ {print $1}')"
    if [[ -n "$snapshot" ]]; then
        printf '%s\n' "$snapshot" >> "$pid_dump"
        in_snap="$(printf '%s\n' "$snapshot" | wc -l)"
        observations=$(( observations + in_snap ))
    fi
    snapshots=$(( snapshots + 1 ))
    sleep 0.1
done

unique_pids="$(sort -nu "$pid_dump" | wc -l)"

printf 'duration=%s snapshots=%s unique_pids=%s total_observations=%s\n' \
    "$DURATION" "$snapshots" "$unique_pids" "$observations"
