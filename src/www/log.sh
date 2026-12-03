#!/bin/sh
# Скачивание текущего журнала из панели управления.
export PATH=/opt/bin:/opt/sbin:/opt/usr/bin:/sbin:/bin:/usr/sbin:/usr/bin
logfile=${RZ_TEST_LOG:-/opt/var/log/razvilka.log}
[ "${REQUEST_METHOD:-}" = GET ] || { printf 'Status: 405 Method Not Allowed\r\nAllow: GET\r\n\r\n'; exit 0; }
error_response() {
    printf 'Status: %s\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\n\r\n%s\n' "$1" "$2"
    exit 0
}
[ -n "${REMOTE_USER:-}" ] || error_response '403 Forbidden' 'Для скачивания войдите в панель.'
[ -f "$logfile" ] && [ ! -L "$logfile" ] || error_response '404 Not Found' 'Журнал пока недоступен.'

# Журнал может пополняться и ротироваться во время загрузки. Заголовки отправляем
# после чтения, чтобы Content-Length совпадал с телом даже при смене файла.
snapshot=$(mktemp "${TMPDIR:-/tmp}/razvilka-log.XXXXXX") || error_response '500 Internal Server Error' 'Не удалось подготовить журнал.'
trap 'rm -f "$snapshot"' EXIT
trap 'exit 1' HUP INT TERM
cat "$logfile" > "$snapshot" || error_response '500 Internal Server Error' 'Не удалось прочитать журнал.'
[ -s "$snapshot" ] || error_response '404 Not Found' 'Журнал пока пуст.'
bytes=$(wc -c < "$snapshot") || error_response '500 Internal Server Error' 'Не удалось определить размер журнала.'
printf 'Content-Type: text/plain; charset=utf-8\r\nContent-Disposition: attachment; filename="razvilka.log"\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nContent-Length: %d\r\n\r\n' "$bytes"
cat "$snapshot"
