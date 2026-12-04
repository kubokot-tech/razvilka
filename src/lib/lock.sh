# shellcheck shell=sh
# Общая блокировка CLI, панели и установщика. В .lockf лежат только PID и ключ
# операции. Аргументы команд (в том числе пароли и адреса) сюда не попадают.
log() (
    [ -z "${RZ_INSTALL_STEP_LOG:-}" ] || printf '%s\n' "$*" >&2
    # Несколько пропущенных задач могут писать одновременно. Каталог остаётся
    # тем же при ротации журнала и не совпадает с файлом блокировки маршрутизации.
    rotate=0
    flock -x 7 2>/dev/null && rotate=1
    printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$LOG" || exit 1
    if [ "$rotate" = 1 ] && [ "$(wc -c < "$LOG")" -gt 200000 ]; then
        tail -n 500 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
    fi
) 7<"$DIR"

task_name() {
    case "$1" in
        watchdog) echo 'проверка VPN и маршрутов' ;;
        lists) echo 'обновление ручных списков' ;;
        update) echo 'обновление списка стран' ;;
        countries) echo 'смена профиля стран' ;;
        start|service-start) echo 'запуск маршрутизации' ;;
        stop|service-stop) echo 'остановка маршрутизации' ;;
        alias-on) echo 'проверка адреса веб-панели' ;;
        alias-off) echo 'удаление адреса веб-панели' ;;
        install) echo 'установка Развилки' ;;
        uninstall) echo 'удаление Развилки' ;;
        add_entry) echo 'добавление адреса в список' ;;
        save_list) echo 'сохранение списка' ;;
        contact) echo 'сохранение контакта' ;;
        allow) echo 'обновление исключений kill switch' ;;
        mode) echo 'смена режима при сбое VPN' ;;
        killtest) echo 'управление тестом kill switch' ;;
        vpn-restart) echo 'перезапуск VPN' ;;
        stub) echo 'обновление страницы блокировки' ;;
        backup) echo 'создание резервной копии' ;;
        restore) echo 'восстановление настроек' ;;
        ipv6-block) echo 'настройка блокировки IPv6' ;;
        ai-on) echo 'включение AI-защиты' ;;
        ai-off) echo 'отключение AI-защиты' ;;
        ai-refresh|ai-apply) echo 'обновление маршрутов AI-защиты' ;;
        dns-protect) echo 'настройка DNS-защиты' ;;
        vpn-select) echo 'переключение основного VPN' ;;
        device-set|device-apply) echo 'применение правил устройств' ;;
        device-del|device-clear-rules) echo 'удаление правил устройств' ;;
        *) echo 'неизвестная задача' ;;
    esac
}

lock_message() {
    label=$(task_name "$1")
    case "${3:-}" in
        1) printf 'Первый пропуск задачи «%s». ' "$label" ;;
        5) printf 'Задача «%s» пропустила пять запусков подряд. ' "$label" ;;
        *) printf 'Пропущена задача «%s». ' "$label" ;;
    esac
    if [ "$2" = unknown ]; then
        printf 'Блокировка занята, владелец неизвестен.'
    else
        printf 'Выполняется «%s».' "$(task_name "$2")"
    fi
}

lock_read_owner() {
    lock_owner=unknown
    read -r owner_pid owner_task < "$DIR/.lockf" || return 1
    case "$owner_pid" in ''|0|*[!0-9]*) return 1 ;; esac
    case "$owner_task" in ''|*[!a-z_-]*) return 1 ;; esac
    kill -0 "$owner_pid" 2>/dev/null || return 1
    lock_owner=$owner_task
}

lock_mark_owner() {
    printf '%s %s\n' "$$" "$lock_task" > "$DIR/.lockf"
}

# Решение о пропуске, счётчик и запись в журнал упорядочены одним коротким
# flock. При обычном ожидании основной блокировки этот дескриптор не занят.
lock_update_series() {
    "${RZ_TEST_FLOCK:-flock}" -x 6 || return 1
    if [ "$lock_rc" = 1 ]; then
        # Пока ждали счётчик, предыдущая задача могла уже закончиться.
        lock_rc=0
        "${RZ_TEST_FLOCK:-flock}" -n "$lock_fd" || lock_rc=$?
        case "$lock_rc" in
            0) lock_mark_owner ;;
            1) lock_read_owner || : ;;
            *) return 0 ;;
        esac
    fi
    skip_file=$DIR/.lock-skips-$lock_task
    skips=0
    if [ -f "$skip_file" ]; then
        read -r skips < "$skip_file" || skips=0
        case "$skips" in ''|0*|*[!0-9]*) skips=0 ;; esac
    fi

    if [ "$lock_rc" = 0 ]; then
        if [ "$skips" -gt 0 ]; then
            log "Задача «$(task_name "$lock_task")» снова запущена. Пропусков подряд — $skips." || return 1
            rm -f "$skip_file" || return 1
        fi
        return 0
    fi

    skips=$((skips + 1))
    printf '%s\n' "$skips" > "$skip_file.new" && mv -f "$skip_file.new" "$skip_file" || return 1
    case "$skips" in
        1|5)
            notice=$(lock_message "$lock_task" "$lock_owner" "$skips")
            [ "$skips" != 5 ] || printf '%s\n' "$notice" >&2
            log "$notice" ;;
    esac
}

# Дескриптор уже открыт с >>: не обнуляем сведения о владельце до захвата.
lock_take() {
    lock_task=$1
    lock_fd=$2
    case "$lock_task" in ''|*[!a-z_-]*) lock_task=unknown ;; esac
    if [ "${LOCK_WAIT:-0}" -gt 0 ]; then set -- -w "$LOCK_WAIT"; else set -- -n; fi
    lock_rc=0
    "${RZ_TEST_FLOCK:-flock}" "$@" "$lock_fd" || lock_rc=$?
    if [ "$lock_rc" = 1 ] && ! lock_read_owner; then
        # Владелец мог ещё не записать имя или уже закончить работу.
        lock_rc=0
        "${RZ_TEST_FLOCK:-flock}" -w 1 "$lock_fd" || lock_rc=$?
        if [ "$lock_rc" = 1 ]; then lock_read_owner || :; fi
    fi
    if [ "$lock_rc" = 0 ]; then lock_mark_owner; fi
    if [ "$lock_rc" = 0 ] || { [ "$lock_rc" = 1 ] && [ "${LOCK_QUIET_BUSY:-0}" = 1 ]; }; then
        if ! lock_update_series 6>>"$DIR/.lock-skips.lock"; then
            lock_notice="Не удалось обновить счётчик пропусков задачи «$(task_name "$lock_task")»."
            printf '%s\n' "$lock_notice" >&2
            log "$lock_notice"
        fi
        case "$lock_rc" in
            0) return 0 ;;
            1) return 2 ;;
        esac
    fi
    case "$lock_rc" in
        1) lock_notice=$(lock_message "$lock_task" "$lock_owner") ;;
        *) lock_notice="Не удалось взять блокировку для задачи «$(task_name "$lock_task")» (flock: $lock_rc)." ;;
    esac
    printf '%s\n' "$lock_notice" >&2
    log "$lock_notice"
    [ "$lock_rc" = 1 ] && return 2
    return 1
}

lock_forget() {
    # Не удаляем файл: процессы, ожидающие flock, уже открыли этот inode.
    [ ! -f "$DIR/.lockf" ] || printf '' > "$DIR/.lockf"
}
