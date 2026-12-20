#!/usr/bin/env bash
# spawn_processes.sh — генератор короткоживущих процессов для части 3 ЛР №2.
# В цикле запускает пачку фоновых /bin/true и сразу дожидается её (wait),
# так что каждый потомок успевает родиться и завершиться внутри окна замера.
#
# usage: bash lab2/spawn_processes.sh [seconds] [batch_size]
#   seconds     длительность генерации, по умолчанию 8
#   batch_size  размер пачки, по умолчанию $SPAWN_BATCH или 60
#   пауза между пачками: $SPAWN_PAUSE (по умолчанию 0.02 с)
set -uo pipefail

DURATION="${1:-8}"
BATCH="${2:-${SPAWN_BATCH:-60}}"
PAUSE="${SPAWN_PAUSE:-0.02}"

if [[ ! "$DURATION" =~ ^[1-9][0-9]*$ ]] || [[ ! "$BATCH" =~ ^[1-9][0-9]*$ ]]; then
    echo "spawn_processes: seconds и batch_size должны быть положительными целыми" >&2
    exit 2
fi

spawned=0
waves=0
deadline=$(( SECONDS + DURATION ))

while (( SECONDS < deadline )); do
    for (( i = 0; i < BATCH; i++ )); do
        /bin/true &
    done
    wait
    spawned=$(( spawned + BATCH ))
    waves=$(( waves + 1 ))
    sleep "$PAUSE"
done

echo "duration=${DURATION} batch=${BATCH} waves=${waves} spawned=${spawned}"
