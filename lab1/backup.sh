#!/usr/bin/env bash
# backup.sh — упаковка каталога в .tar.gz и выгрузка на первый доступный FTP в подсети.
#
# Использование:
#   backup.sh <абсолютный_каталог> <IP/префикс>
#   backup.sh <абсолютный_каталог> <IP> <маска>
#
# Коды возврата:
#   0 — архив создан и принят FTP-сервером
#   2 — ошибка аргументов / валидации / конфигурации
#   3 — FTP не найден или ни один сервер не принял архив (архив остаётся локально)
#   4 — ошибка архивации
#
# Переменные окружения (в скобках — значение по умолчанию):
#   FTP_USER (backup), FTP_PASS (обязательна), FTP_PORT (21),
#   FTP_REMOTE_DIR (incoming), SCAN_TIMEOUT (2), ARCHIVE_KEEP_DIR (/var/tmp)

set -euo pipefail

readonly TAG="[backup]"

FTP_USER="${FTP_USER:-backup}"
FTP_PASS="${FTP_PASS:-}"
FTP_PORT="${FTP_PORT:-21}"
FTP_REMOTE_DIR="${FTP_REMOTE_DIR:-incoming}"
SCAN_TIMEOUT="${SCAN_TIMEOUT:-2}"
ARCHIVE_KEEP_DIR="${ARCHIVE_KEEP_DIR:-/var/tmp}"

WORK_DIR=""
ARCHIVE_PATH=""
KEEP_ARCHIVE=""

log()  { printf '%s %s %s\n' "$(date '+%F %T')" "$TAG" "$*"; }
warn() { printf '%s %s %s\n' "$(date '+%F %T')" "$TAG" "$*" >&2; }

usage() {
    printf 'Использование: %s <абсолютный_каталог> <IP/префикс | IP маска>\n' "$0" >&2
}

cleanup() {
    if [[ -z "$KEEP_ARCHIVE" && -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
        rm -rf -- "$WORK_DIR"
    fi
}
trap cleanup EXIT

# ---------- Сетевые проверки и расчёт диапазона целиком на awk ----------
# Арифметика без побитовых операторов: IPv4 считается как 32-битное число
# через умножение/деление, поэтому работает и в mawk, и в gawk.
readonly NET_AWK='
function fail(msg) {
    printf "%s %s %s\n", stamp, tag, msg > "/dev/stderr"
    exit 1
}
function ip_to_int(s,    n, o, i, v) {
    n = split(s, o, ".")
    if (n != 4) return -1
    for (i = 1; i <= 4; i++) {
        if (o[i] !~ /^[0-9]+$/) return -1
        if (length(o[i]) > 1 && substr(o[i], 1, 1) == "0") return -1
        if ((o[i] + 0) > 255) return -1
    }
    v = 0
    for (i = 1; i <= 4; i++) v = v * 256 + (o[i] + 0)
    return v
}
function int_to_ip(v,    a, b, c, d) {
    a = int(v / 16777216); v = v - a * 16777216
    b = int(v / 65536);    v = v - b * 65536
    c = int(v / 256);      d = v - c * 256
    return a "." b "." c "." d
}
function pfx_to_mask(p,    i, m) {
    m = 0
    for (i = 0; i < p; i++) m = m * 2 + 1
    for (i = p; i < 32; i++) m = m * 2
    return m
}
function mask_is_contiguous(m,    inv, t) {
    inv = 4294967295 - m
    if (inv == 0) return 1
    t = inv + 1
    while (t > 1) {
        if (t % 2 != 0) return 0
        t = t / 2
    }
    return 1
}
function popcount(m,    c, t) {
    c = 0; t = m
    while (t > 0) { c += t % 2; t = int(t / 2) }
    return c
}
BEGIN {
    if (action == "range") {
        if (mode == "cidr") {
            if (split(net, parts, "/") != 2) fail("ожидается формат IP/префикс: " net)
            if (parts[2] !~ /^[0-9]+$/ || length(parts[2]) > 2) fail("префикс должен быть числом 0..32: " parts[2])
            pfx = parts[2] + 0
            if (pfx > 32) fail("префикс вне диапазона 0..32: " parts[2])
            ip = ip_to_int(parts[1])
            if (ip < 0) fail("некорректный IPv4-адрес: " parts[1])
            mask = pfx_to_mask(pfx)
        } else {
            ip = ip_to_int(net)
            if (ip < 0) fail("некорректный IPv4-адрес: " net)
            mask = ip_to_int(maskarg)
            if (mask < 0) fail("некорректная маска: " maskarg)
            if (!mask_is_contiguous(mask)) fail("маска не непрерывна: " maskarg)
            pfx = popcount(mask)
        }
        if (pfx < 16) fail("слишком большая сеть: /" pfx " (допустимый префикс /16../32)")
        span = 1
        for (i = 0; i < 32 - pfx; i++) span = span * 2
        net_id = int(ip / span) * span
        bcast = net_id + span - 1
        if (pfx >= 31) {
            first = net_id
            last = bcast
        } else {
            first = net_id + 1
            last = bcast - 1
        }
        if (first > last) fail("в сети " int_to_ip(net_id) "/" pfx " нет адресов для перебора")
        printf "%s/%d %s %s %.0f %.0f %.0f\n", int_to_ip(net_id), pfx, int_to_ip(first), int_to_ip(last), last - first + 1, first, last
        exit 0
    }
    if (action == "list") {
        lo = first + 0
        hi = last + 0
        for (cur = lo; cur <= hi; cur += 1) print int_to_ip(cur)
        exit 0
    }
    fail("неизвестное действие: " action)
}
'

# Проверка, что на адресе открыт TCP-порт FTP (bash /dev/tcp с таймаутом).
probe_ftp() {
    local ip="$1"
    timeout "$SCAN_TIMEOUT" bash -c "exec 3<>/dev/tcp/${ip}/${FTP_PORT}" >/dev/null 2>&1
}

# Выгрузка архива через curl в $FTP_REMOTE_DIR/$fileName.
# Логин и пароль передаются через временный конфиг (-K), а не в argv curl.
upload_archive() {
    local ip="$1" url_dir cfg cred rc
    if [[ -n "$FTP_REMOTE_DIR" ]]; then
        url_dir="/${FTP_REMOTE_DIR}/"
    else
        url_dir="/"
    fi
    cfg="${WORK_DIR:-${TMPDIR:-/tmp}}/curl-ftp.cfg"
    cred="${FTP_USER}:${FTP_PASS}"
    cred="${cred//\\/\\\\}"
    cred="${cred//\"/\\\"}"
    if ! ( umask 077 && printf 'user = "%s"\n' "$cred" > "$cfg" ); then
        warn "не удалось подготовить конфиг curl"
        return 1
    fi
    if curl --fail --silent --show-error \
        --ftp-create-dirs \
        --connect-timeout "$SCAN_TIMEOUT" \
        -K "$cfg" \
        -T "$ARCHIVE_PATH" \
        "ftp://${ip}:${FTP_PORT}${url_dir}"; then
        rc=0
    else
        rc=$?
    fi
    rm -f -- "$cfg"
    return "$rc"
}

# Архив не принят: переносим его из временного каталога в постоянный.
keep_local_archive() {
    local target_dir="${ARCHIVE_KEEP_DIR%/}"
    local archive_name
    archive_name="$(basename "$ARCHIVE_PATH")"
    if mkdir -p "$target_dir" 2>/dev/null && mv -f -- "$ARCHIVE_PATH" "$target_dir/" 2>/dev/null; then
        log "архив сохранён локально: ${target_dir}/${archive_name}"
    else
        KEEP_ARCHIVE=1
        warn "архив сохранён локально: ${ARCHIVE_PATH}"
    fi
}

main() {
    if (( $# < 2 || $# > 3 )); then
        warn "неверное количество аргументов: $#"
        usage
        return 2
    fi

    local src_dir="$1"

    if [[ "$src_dir" != /* ]]; then
        warn "каталог должен задаваться абсолютным путём: $src_dir"
        return 2
    fi
    if [[ ! -e "$src_dir" ]]; then
        warn "каталог не существует: $src_dir"
        return 2
    fi
    if [[ ! -d "$src_dir" ]]; then
        warn "путь не является каталогом: $src_dir"
        return 2
    fi

    local mode net_arg mask_arg=""
    if (( $# == 2 )); then
        mode="cidr"
        net_arg="$2"
    else
        mode="mask"
        net_arg="$2"
        mask_arg="$3"
    fi

    local summary net_cidr first_ip last_ip host_count first_int last_int
    if ! summary=$(awk -v action=range -v mode="$mode" -v net="$net_arg" -v maskarg="$mask_arg" \
                        -v tag="$TAG" -v stamp="$(date '+%F %T')" "$NET_AWK"); then
        return 2
    fi
    if ! read -r net_cidr first_ip last_ip host_count first_int last_int <<< "$summary"; then
        warn "не удалось разобрать результат расчёта сети"
        return 2
    fi
    log "сеть ${net_cidr}: перебор ${first_ip}..${last_ip}, адресов: ${host_count}"

    if [[ -z "$FTP_PASS" ]]; then
        warn "FTP_PASS не задана (экспортируйте переменную или задайте в /etc/backup.env)"
        return 2
    fi
    if [[ ! "$FTP_PORT" =~ ^[0-9]+$ ]] || (( FTP_PORT < 1 || FTP_PORT > 65535 )); then
        warn "некорректный FTP_PORT: $FTP_PORT"
        return 2
    fi
    FTP_REMOTE_DIR="${FTP_REMOTE_DIR#/}"
    FTP_REMOTE_DIR="${FTP_REMOTE_DIR%/}"

    # --- архивация содержимого каталога без полного пути ---
    if ! WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/backup.XXXXXX")"; then
        warn "не удалось создать временный каталог"
        return 4
    fi

    local base archive_path
    base="$(basename "$src_dir")"
    archive_path="${WORK_DIR}/backup_${base}_$(date +%s).tar.gz"

    log "архивация ${src_dir} -> ${archive_path}"
    if ! ( cd "$src_dir" && tar -cf - . ) | gzip -9 > "$archive_path"; then
        warn "ошибка архивации каталога ${src_dir}"
        return 4
    fi
    if [[ ! -s "$archive_path" ]]; then
        warn "получен пустой архив: ${archive_path}"
        return 4
    fi
    ARCHIVE_PATH="$archive_path"

    # --- перебор адресов, остановка на первом принявшем FTP ---
    log "поиск FTP: порт ${FTP_PORT}, каталог /${FTP_REMOTE_DIR}"
    local ip uploaded=0
    while IFS= read -r ip; do
        if ! probe_ftp "$ip"; then
            continue
        fi
        log "FTP отвечает на ${ip}:${FTP_PORT}, выгружаю $(basename "$ARCHIVE_PATH")"
        if upload_archive "$ip"; then
            log "готово: архив принят сервером ${ip}:${FTP_PORT} в /${FTP_REMOTE_DIR}"
            uploaded=1
            break
        fi
        warn "не удалось выгрузить архив на ${ip}, продолжаю перебор"
    done < <(awk -v action=list -v first="$first_int" -v last="$last_int" "$NET_AWK")

    if (( uploaded == 0 )); then
        keep_local_archive
        warn "ни один FTP-сервер в ${net_cidr} не принял архив"
        return 3
    fi

    return 0
}

rc=0
main "$@" || rc=$?
exit "$rc"
