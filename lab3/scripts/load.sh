#!/usr/bin/env bash
# Генератор нагрузки на хост для проверки роста счётчиков eBPF.
# Использование: bash lab3/scripts/load.sh [SECONDS] [HOST] [PORT]

set -u

DURATION="${1:-60}"
TARGET_HOST="${2:-127.0.0.1}"
TARGET_PORT="${3:-9105}"

WORKDIR="$(mktemp -d /tmp/load.XXXXXX 2>/dev/null || mktemp -d)"

cleanup() {
    rm -rf "$WORKDIR"
}
trap cleanup EXIT

deadline=$(( $(date +%s) + DURATION ))
echo "[load] running for ${DURATION}s (target ${TARGET_HOST}:${TARGET_PORT})"

i=0
while [ "$(date +%s)" -lt "$deadline" ]; do
    i=$((i + 1))

    # Форки и execve: короткие дочерние процессы.
    ( true ) &
    /bin/echo "tick $i" >/dev/null 2>&1

    # openat и файловые операции: запись/чтение временного файла через dd.
    dd if=/dev/zero of="${WORKDIR}/blob_${i}.bin" bs=4096 count=8 status=none 2>/dev/null
    dd if="${WORKDIR}/blob_${i}.bin" of=/dev/null bs=4096 status=none 2>/dev/null
    rm -f "${WORKDIR}/blob_${i}.bin"

    # Сетевые подключения (TCP) и HTTP-запрос к экспортёру.
    timeout 1 bash -c "exec 3<>/dev/tcp/${TARGET_HOST}/${TARGET_PORT}" 2>/dev/null || true
    if command -v curl >/dev/null 2>&1; then
        curl -fsS --max-time 1 "http://${TARGET_HOST}:${TARGET_PORT}/metrics" >/dev/null 2>&1 || true
    fi

    wait 2>/dev/null || true
    sleep 0.2
done

echo "[load] done (${i} iterations)"
