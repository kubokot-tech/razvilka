#!/bin/sh
# Razvilka — установщик для роутеров Keenetic и Netcraze с Entware.
# Весь иностранный трафик через VPN, российский напрямую, kill switch с заглушкой, веб-морда.
#
#   sh razvilka-setup.sh install   [параметры]   поставить / обновить (повторный запуск безопасен)
#   sh razvilka-setup.sh uninstall [--purge]     удалить (--purge — и списки/настройки)
#   sh razvilka-setup.sh status
#
# Одной строкой с GitHub:
#   curl -fsSL https://github.com/kubokot-tech/razvilka/releases/latest/download/razvilka-setup.sh | sh -s -- install
#
# Параметры install (всё определяется само; задавать — если автоопределение ошиблось):
#   --vpn-if IF         основной VPN-интерфейс (opkgtun0, nwg0, ...)
#   --vpn2-if IF        дополнительный VPN для отдельных устройств; --no-vpn2 — выключить
#   --vpn2-server IP    адрес сервера дополнительного VPN (можно несколько раз)
#   --vpn2-process NAME процесс дополнительного VPN для определения сервера
#   --isp-if IF         интерфейс провайдера (eth3, ppp0, ...)
#   --vpn-server IP     адрес VPN-сервера, если не определяется сам (можно несколько раз)
#   --vpn-process NAME  имя процесса VPN-клиента — по его соединениям определяется адрес сервера
#   --vpn-restart CMD   команда перезапуска VPN для кнопки в веб-морде
#   --web-pass PASS     пароль веб-морды (логин admin); без него — спросит или оставит прежний
#   --web-port N        порт веб-морды (98)          --stub-port N   порт заглушки (8098)
#   --hostname NAME     имя веб-морды в DNS роутера (razvilka.lan), --no-hostname — не создавать
#   --alias-ip IP       отдельный адрес для неё на 80-м порту (по умолчанию .254 сети, если свободен)
#   --failmode direct|soft|kill  поведение при падении туннеля (direct)
#   --keep-bird         не удалять Bird4Static/web4static (по умолчанию удаляются: списки переносятся)
#   --yes               не задавать вопросов
#
# Файл самодостаточный: исходники пакета лежат внутри (в конце, base64 tar.gz).

set -u
export PATH=/opt/bin:/opt/sbin:/opt/usr/bin:/sbin:/bin:/usr/sbin:/usr/bin HOME=/opt/root

DIR=/opt/razvilka
VERSION="1.0.1"
PKGS="ip-full iptables ipset curl bind-dig cron flock tar lighttpd lighttpd-mod-cgi lighttpd-mod-auth lighttpd-mod-authn_file lighttpd-mod-rewrite lighttpd-mod-setenv"
OPT_PKGS="conntrack"     # необязательные: без них работает, но хуже (conntrack — сброс соединений при переключении)
REPO_HOSTS="bin.entware.net"

c_ok()   { printf '\033[1;32m✓\033[0m %s\n' "$*"; }
c_info() { printf '\033[1;36m•\033[0m %s\n' "$*"; }
c_warn() { printf '\033[1;33m!\033[0m %s\n' "$*"; }
die()    { printf '\033[1;31m✗ %s\033[0m\n' "$*"; exit 1; }

ACTION=${1:-install}; [ $# -gt 0 ] && shift
VPN_IF= ; ISP_IF= ; VPN_SERVERS= ; VPN_RESTART= ; VPN_PROCESS= ; HOSTNAME_LAN= ; ALIAS_IP= ; WEB_PASS= ; WEB_PORT= ; STUB_PORT=
VPN2_IF= ; VPN2_SERVERS= ; VPN2_PROCESS=
CONTACT= ; FAILMODE= ; KEEP_BIRD=0 ; YES=0 ; PURGE=0
while [ $# -gt 0 ]; do
    case "$1" in
        --vpn-if) VPN_IF=$2; shift ;;
        --vpn2-if) VPN2_IF=$2; shift ;;
        --no-vpn2) VPN2_IF=none ;;
        --vpn2-server) VPN2_SERVERS="$VPN2_SERVERS $2"; shift ;;
        --vpn2-process) VPN2_PROCESS=$2; shift ;;
        --isp-if) ISP_IF=$2; shift ;;
        --vpn-server) VPN_SERVERS="$VPN_SERVERS $2"; shift ;;
        --vpn-restart) VPN_RESTART=$2; shift ;;
        --vpn-process) VPN_PROCESS=$2; shift ;;
        --hostname) HOSTNAME_LAN=$2; shift ;;
        --alias-ip) ALIAS_IP=$2; shift ;;
        --no-hostname) HOSTNAME_LAN=none ;;
        --web-pass) WEB_PASS=$2; shift ;;
        --web-port) WEB_PORT=$2; shift ;;
        --stub-port) STUB_PORT=$2; shift ;;
        --contact) CONTACT=$2; shift ;;
        --failmode) FAILMODE=$2; shift ;;
        --keep-bird) KEEP_BIRD=1 ;;
        --yes|-y) YES=1 ;;
        --purge) PURGE=1 ;;
        -h|--help) echo "см. https://github.com/kubokot-tech/razvilka"; exit 0 ;;
        *) die "неизвестный параметр: $1" ;;
    esac
    shift
done

TTY=; [ $YES = 0 ] && [ -r /dev/tty ] && (exec </dev/tty) 2>/dev/null && TTY=/dev/tty
ask() {  # ask "вопрос" "по умолчанию" -> ответ в $REPLY
    REPLY=$2
    [ -n "$TTY" ] || return 0
    printf '%s [%s]: ' "$1" "$2" > /dev/tty
    read -r REPLY < /dev/tty || REPLY=$2
    [ -z "$REPLY" ] && REPLY=$2
    return 0
}

have() { command -v "$1" >/dev/null 2>&1; }

# ---------- автоопределение (работает и без ip-full: через /proc и /sys) ----------

default_route_ifaces() { awk 'NR>1 && $2=="00000000" && $8=="00000000" {print $1}' /proc/net/route; }
iface_gw() {  # шлюз интерфейса из /proc/net/route (hex little-endian -> a.b.c.d)
    awk -v iface="$1" '
        function digit(pos) { return index("0123456789ABCDEF", toupper(substr($3, pos, 1))) - 1 }
        function octet(pos) { return 16 * digit(pos) + digit(pos + 1) }
        NR > 1 && $1 == iface && $2 == "00000000" && $8 == "00000000" {
            printf "%d.%d.%d.%d\n", octet(7), octet(5), octet(3), octet(1)
            exit
        }' /proc/net/route
}
vpn_candidates() { ls /sys/class/net 2>/dev/null | grep -E '^(opkgtun|nwg|wg|awg|tun|ovpn)[0-9]+$'; }
iface_ok() { ping -I "$1" -c 1 -W 3 1.1.1.1 >/dev/null 2>&1 || ping -I "$1" -c 1 -W 3 8.8.8.8 >/dev/null 2>&1; }

detect_vpn() {
    [ -n "$VPN_IF" ] && return 0
    # повторная установка: прежний интерфейс из конфига важнее автоопределения —
    # при упавшем туннеле живого кандидата нет, и выбрался бы первый попавшийся
    prev=$(sed -n 's/^VPN_IF="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "$DIR/razvilka.conf" 2>/dev/null | tail -1)
    [ -n "$prev" ] && [ -d "/sys/class/net/$prev" ] && { VPN_IF=$prev; return 0; }
    for i in $(vpn_candidates); do iface_ok "$i" && { VPN_IF=$i; return 0; }; done
    VPN_IF=$(vpn_candidates | head -1)
}
detect_isp() {
    [ -n "$ISP_IF" ] && return 0
    prev=$(sed -n 's/^ISP_IF="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "$DIR/razvilka.conf" 2>/dev/null | tail -1)
    [ -n "$prev" ] && [ -d "/sys/class/net/$prev" ] && { ISP_IF=$prev; return 0; }
    ISP_IF=$(default_route_ifaces | grep -vxF "${VPN_IF:-none}" | grep -vE '^(opkgtun|nwg|wg|awg|tun|ovpn)' | head -1)
}
detect_lan_ip() {
    LAN_IP=$(ip -4 addr show br0 2>/dev/null | awk '/inet /{sub(/\/.*/,"",$2); print $2; exit}')
    [ -n "$LAN_IP" ] || LAN_IP=$(ifconfig br0 2>/dev/null | awk '/inet addr:/{sub("addr:","",$2); print $2; exit}')
    [ -n "$LAN_IP" ] || LAN_IP=192.168.1.1
}
# init-скрипт VPN-клиента в Entware: S*vpn*, S*awg*, S*wg*, S*sing-box*, S*xray*, S*openconnect* ...
vpn_init_scripts() {
    ls /opt/etc/init.d/ 2>/dev/null | grep -E '^S[0-9]+' | grep -iE 'vpn|awg|wg|wireguard|sing-?box|xray|v2ray|openconnect|tun2|hev|ss-|shadowsocks|trojan|hysteria' \
        | grep -viE 'razvilka|foreign-vpn'
}
detect_restart() {
    s=$(vpn_init_scripts)
    [ "$(echo "$s" | grep -c .)" = 1 ] || s=
    [ -z "$VPN_RESTART" ] && [ -n "$s" ] && VPN_RESTART="/opt/etc/init.d/$s restart"
    # имя процесса клиента: из имени init-скрипта (S99foo -> foo), если такой процесс запущен
    if [ -z "$VPN_PROCESS" ] && [ -n "$s" ]; then
        n=$(echo "$s" | sed -E 's/^S[0-9]+//')
        pidof "$n" >/dev/null 2>&1 && VPN_PROCESS=$n
    fi
    return 0
}

resolve_host() {  # busybox nslookup: в строке Address после IP может идти имя — берём только IPv4
    nslookup "$1" 2>/dev/null | awk '/^Name:/{n=1} n && /^Address/' | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | sort -u
}

# Провайдер может душить зарубежные хостинги (Entware, GitHub) — на время установки
# пускаем их через VPN. Без ip-full маршрут ставится средствами прошивки (ndmc).
TMP_ROUTES=
ndm_name() {  # linux-имя -> имя интерфейса в прошивке Keenetic
    ndmc -c "show interface" 2>/dev/null | awk -v want="$1" '
        /^ *id: /{id=$2} /^ *interface-name: /{if ($2==want) {print id; exit}}'
}
temp_routes_on() {
    [ -n "$VPN_IF" ] && iface_ok "$VPN_IF" || return 0
    for h in $REPO_HOSTS; do
        for ip in $(resolve_host "$h"); do
            if have ip; then ip route add "$ip/32" dev "$VPN_IF" 2>/dev/null && TMP_ROUTES="$TMP_ROUTES ip:$ip"
            else
                n=$(ndm_name "$VPN_IF"); [ -n "$n" ] && ndmc -c "ip route $ip 255.255.255.255 $n auto" >/dev/null 2>&1 && TMP_ROUTES="$TMP_ROUTES ndm:$ip:$n"
            fi
        done
    done
    [ -n "$TMP_ROUTES" ] && c_info "репозиторий Entware временно через VPN (провайдер может его душить)"
    return 0
}
temp_routes_off() {
    for r in $TMP_ROUTES; do
        case "$r" in
            ip:*)  ip route del "${r#ip:}/32" dev "$VPN_IF" 2>/dev/null ;;
            ndm:*) x=${r#ndm:}; ndmc -c "no ip route ${x%%:*} 255.255.255.255 ${x#*:}" >/dev/null 2>&1 ;;
        esac
    done
    TMP_ROUTES=
}
SRC=
SETUP_LOCKED=0
LOG=/opt/var/log/razvilka.log
INSTALL_TRANSACTION=0
RESTORE_UNINSTALL_PREFS=0
installer_exit() {
    result=$?
    trap - EXIT
    trap '' HUP INT TERM
    if [ "$INSTALL_TRANSACTION" = 1 ]; then
        rollback_install || { c_warn "откат не завершён; сохранены файлы установки в $SRC"; SRC=; }
    fi
    if [ "$RESTORE_UNINSTALL_PREFS" = 1 ]; then
        for flag in $SAVED_FLAGS; do touch "$DIR/$flag" || result=1; done
    fi
    temp_routes_off
    [ -z "$SRC" ] || rm -rf "$SRC"
    [ "$SETUP_LOCKED" = 0 ] || lock_forget
    exit "$result"
}
trap installer_exit EXIT
trap 'exit 1' HUP INT TERM

# ---------- распаковка исходников из этого файла ----------

unpack() {
    SRC=$(mktemp -d /opt/tmp/razvilka-src.XXXXXXXX) || die 'нет места для распаковки'
    payload | base64 -d | tar xzf - -C "$SRC" || die "не удалось распаковать пакет"
}

# ---------- переезд со старого имени (foreign-vpn -> Razvilka) ----------

migrate_old_name() {
    O=/opt/foreign-vpn
    [ -d "$O" ] || [ -f /opt/etc/lighttpd/conf.d/85-fvpn.conf ] || return 0
    c_info "переношу прежнюю установку foreign-vpn в Razvilka"
    LEGACY_MIGRATION=1
    [ ! -f "$O/enabled" ] || LEGACY_ENABLED=1
    if [ -x "$O/fvpn.sh" ]; then
        "$O/fvpn.sh" stop >/dev/null 2>&1
        [ ! -f "$O/enabled" ] || die 'не удалось остановить foreign-vpn'
    fi
    [ ! -x /opt/etc/init.d/S81foreign-vpn-web ] || /opt/etc/init.d/S81foreign-vpn-web stop >/dev/null 2>&1 || die 'не удалось остановить панель foreign-vpn'
    if [ -f /opt/etc/lighttpd/conf.d/85-fvpn.conf ]; then
        LEGACY_SHARED_WEB=1
        save_original /opt/etc/lighttpd/conf.d/85-fvpn.conf
        rm -f /opt/etc/lighttpd/conf.d/85-fvpn.conf || die 'не удалось отключить конфигурацию foreign-vpn'
        [ ! -x /opt/etc/init.d/S80lighttpd ] || /opt/etc/init.d/S80lighttpd restart 8>&- || die 'не удалось обновить общий lighttpd'
    fi
    if [ -d "$O" ]; then
        mkdir -p "$DIR/lists" || die 'не удалось создать каталог списков'
        for f in lists/direct.list lists/vpn.list contact.txt web.users failmode ru.cidr asn-names; do
            if [ -f "$O/$f" ] && [ ! -f "$DIR/$f" ]; then cp -p "$O/$f" "$DIR/$f" || die "не удалось перенести $f"; fi
        done
        if [ -d "$O/asn" ] && [ ! -d "$DIR/asn" ]; then cp -a "$O/asn" "$DIR/asn" || die 'не удалось скопировать AS'; fi
        if [ -f "$O/fvpn.conf" ] && [ ! -f "$DIR/razvilka.conf" ]; then cp -p "$O/fvpn.conf" "$DIR/razvilka.conf" || die 'не удалось перенести настройки'; fi
    fi
    for f in /opt/etc/init.d/S03foreign-vpn /opt/etc/init.d/S81foreign-vpn-web /opt/etc/ndm/netfilter.d/50-foreign-vpn.sh \
             /opt/etc/cron.1min/foreign-vpn /opt/etc/cron.hourly/foreign-vpn /opt/etc/cron.daily/foreign-vpn /opt/etc/cron.hourly/foreign-vpn-lists; do
        save_original "$f"
        rm -f "$f" || die "не удалось отключить $f"
    done
    ipset destroy fvpn_direct 2>/dev/null
    return 0
}
finish_legacy_migration() {
    [ "$LEGACY_MIGRATION" = 1 ] || return 0
    if [ -d /opt/foreign-vpn ]; then
        legacy_backup=$(mktemp -d /opt/root/foreign-vpn-old.XXXXXXXX) || return 1
        mv /opt/foreign-vpn "$legacy_backup/" || return 1
        c_ok "foreign-vpn перенесён; старая установка в $legacy_backup"
    fi
    if [ -f /opt/var/log/foreign-vpn.log ]; then
        cat /opt/var/log/foreign-vpn.log >> /opt/var/log/razvilka.log && rm -f /opt/var/log/foreign-vpn.log || return 1
    fi
    return 0
}

# ---------- перенос с Bird4Static / web4static ----------

migrate_bird() {
    [ -d /opt/Bird4Static ] || return 0
    mkdir -p "$DIR/lists" || die 'не удалось создать каталог списков Bird4Static'
    for p in "isp direct" "vpn vpn"; do
        from=/opt/Bird4Static/lists/user-${p% *}.list; to=$DIR/lists/${p#* }.list
        if [ -f "$from" ] && ! grep -qvE '^[[:space:]]*(#|$)' "$to" 2>/dev/null; then
            awk '!/^[[:space:]]*antifilter\.(download|network)[[:space:]]*$/' "$from" > "$to" || die "не удалось перенести список Bird4Static $from"
            c_ok "список Bird $(basename "$from") перенесён в lists/$(basename "$to")"
        fi
    done
    [ $KEEP_BIRD = 1 ] && { c_info "Bird4Static оставлен (--keep-bird)"; return 0; }
    c_info "удаляю Bird4Static (его работу берут на себя ручные списки razvilka)"
    bk=$(mktemp -d /opt/root/bird4static-backup.XXXXXXXX) || die 'не удалось создать каталог копии Bird4Static'
    cp -a /opt/Bird4Static "$bk/" || die 'не удалось сохранить Bird4Static'
    for f in /opt/etc/bird.conf /opt/etc/bird4-*.list /opt/etc/bird4-*.orig /opt/etc/init.d/S02bird-table /opt/etc/cron.hourly/add-bird4_routes.sh; do
        [ ! -f "$f" ] || cp -p "$f" "$bk/" || die "не удалось сохранить $f"
    done
    # Пакеты BIRD/PHP, общий lighttpd и настройки других сайтов могут использоваться независимо.
    if [ -x /opt/etc/init.d/S70bird ] && grep -qiE 'bird4static|bird4-' /opt/etc/bird.conf 2>/dev/null; then
        save_original /opt/etc/init.d/S70bird
        BIRD_SERVICE=1
        /opt/etc/init.d/S70bird stop || die 'не удалось остановить Bird4Static'
        chmod -x /opt/etc/init.d/S70bird || die 'не удалось отключить автозапуск Bird4Static'
    fi
    if [ -x /opt/etc/init.d/S02bird-table ]; then
        BIRD_TABLE=1
        /opt/etc/init.d/S02bird-table stop || die 'не удалось остановить таблицу Bird4Static'
    fi
    for f in /opt/etc/init.d/S02bird-table /opt/etc/cron.hourly/add-bird4_routes.sh; do
        save_original "$f"
        rm -f "$f" || die 'не удалось отключить Bird4Static'
    done
    BIRD_BACKUP=$bk
}

finish_bird_migration() {
    [ -n "$BIRD_BACKUP" ] || return 0
    rm -rf /opt/Bird4Static || { c_warn "не удалось удалить Bird4Static (копия — $BIRD_BACKUP)"; return 1; }
    c_ok "Bird4Static удалён (бэкап — $BIRD_BACKUP)"
    if opkg list-installed 2>/dev/null | grep -q '^web4static '; then
        opkg remove web4static || { c_warn 'не удалось удалить web4static'; return 1; }
    fi
    return 0
}

# ---------- установка ----------

# Файлы старой установки копируем до остановки. Готовые файлы публикуем переименованием.
install_files() {
    install_file razvilka.sh "$DIR/razvilka.sh" 755
    install_file www/index.sh "$DIR/www/index.sh" 755
    install_file www/favicon.svg "$DIR/www/favicon.svg" 644
    install_file www/status.sh "$DIR/www/status.sh" 755
    install_file lib/lock.sh "$DIR/lock.sh" 644
    install_file lib/journal.awk "$DIR/journal.awk" 644
    install_file www/journal.css "$DIR/www/journal.css" 644
    install_file www/log.sh "$DIR/www/log.sh" 755
    install_file www/backup.sh "$DIR/www/backup.sh" 755
    install_file lighttpd.conf "$DIR/lighttpd.conf.in" 644
    install_file init/S03razvilka /opt/etc/init.d/S03razvilka 755
    install_file init/S81razvilka-web /opt/etc/init.d/S81razvilka-web 755
    install_file cron-1min /opt/etc/cron.1min/razvilka 755
    install_file cron-hourly /opt/etc/cron.hourly/razvilka 755
    install_file cron-daily /opt/etc/cron.daily/razvilka 755
}
save_original() {
    printf '%s\n' "$1" >> "$SRC/targets" || die 'не удалось записать список файлов установки'
    if [ -e "$1" ] || [ -L "$1" ]; then
        [ ! -d "$1" ] || die "ожидался файл, найден каталог: $1"
        mkdir -p "$SRC/original$(dirname "$1")" && cp -a "$1" "$SRC/original$1" || die "не удалось сохранить $1 до обновления"
    fi
}
install_file() {
    save_original "$2"
    [ -s "$SRC/$1" ] && chmod "$3" "$SRC/$1" || die "файл пакета отсутствует: $1"
    printf '%s|%s\n' "$1" "$2" >> "$SRC/package" || die 'не удалось записать список файлов пакета'
}
run_router() { LOCK_HELD=1 "$DIR/razvilka.sh" "$@"; }
run_web() { LOCK_HELD=1 /opt/etc/init.d/S81razvilka-web "$@" 8>&-; }

# shellcheck shell=sh
# Общая блокировка CLI, панели и установщика. В .lockf лежат только PID и ключ
# операции. Аргументы команд (в том числе пароли и адреса) сюда не попадают.
log() (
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
        update) echo 'обновление российских подсетей' ;;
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

lock_setup() {
    mkdir -p "$DIR" || die 'не удалось создать каталог Razvilka'
    exec 8>>"$DIR/.lockf" || die 'не удалось открыть файл блокировки'
    lock_take "$ACTION" 8 || exit 1
    SETUP_LOCKED=1
}
rollback_install() {
    c_warn 'установка прервана; возвращаю прежние файлы и состояние'
    failed=0
    [ ! -x /opt/etc/init.d/S81razvilka-web ] || run_web stop >/dev/null 2>&1
    if [ -x "$DIR/razvilka.sh" ] && [ "$NEW_RUNTIME" = 1 ]; then
        for cmd in stop device-clear-rules ai-off 'ipv6-block off' alias-off; do run_router $cmd >/dev/null 2>&1 || failed=1; done
    fi
    while IFS= read -r dst; do
        old_file=$SRC/original$dst
        if [ -e "$old_file" ] || [ -L "$old_file" ]; then
            mv -f "$old_file" "$dst" || failed=1
        else
            rm -f "$dst" || failed=1
        fi
    done < "$SRC/targets"
    if [ "$LEGACY_MIGRATION" = 1 ]; then
        if [ "$LEGACY_ENABLED" = 1 ]; then /opt/foreign-vpn/fvpn.sh start >/dev/null 2>&1 || failed=1; fi
        [ ! -x /opt/etc/init.d/S81foreign-vpn-web ] || /opt/etc/init.d/S81foreign-vpn-web start 8>&- || failed=1
        if [ "$LEGACY_SHARED_WEB" = 1 ] && [ -x /opt/etc/init.d/S80lighttpd ]; then /opt/etc/init.d/S80lighttpd restart 8>&- || failed=1; fi
    fi
    if [ "$BIRD_TABLE" = 1 ]; then /opt/etc/init.d/S02bird-table start 8>&- || failed=1; fi
    if [ "${BIRD_SERVICE:-0}" = 1 ]; then /opt/etc/init.d/S70bird start 8>&- || failed=1; fi
    if [ -x "$DIR/razvilka.sh" ]; then
        if [ "$WAS_ENABLED" = 1 ]; then run_router start >/dev/null 2>&1 || failed=1
        elif grep -q '^    device-apply)' "$DIR/razvilka.sh"; then
            run_router device-apply >/dev/null 2>&1 && run_router ai-apply >/dev/null 2>&1 || failed=1
            if [ -f "$DIR/ipv6_block" ]; then run_router ipv6-block on >/dev/null 2>&1 || failed=1; fi
        fi
    fi
    [ ! -x /opt/etc/init.d/S81razvilka-web ] || run_web start >/dev/null 2>&1 || failed=1
    [ "$failed" = 0 ]
}

do_install() {
    [ "$(id -u)" = 0 ] || die "запускать от root"
    [ -x /opt/bin/opkg ] || die "нет Entware (/opt/bin/opkg)"
    echo "Razvilka $VERSION — установка"
    DEFAULT_IPV6=0; [ -f "$DIR/razvilka.conf" ] || DEFAULT_IPV6=1
    WAS_ENABLED=1
    if [ ! -f "$DIR/razvilka.conf" ] && [ -f /opt/foreign-vpn/fvpn.conf ]; then
        WAS_ENABLED=0; [ -f /opt/foreign-vpn/enabled ] && WAS_ENABLED=1
        [ -z "$VPN_IF" ] && VPN_IF=$(sed -n 's/^VPN_IF="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' /opt/foreign-vpn/fvpn.conf | tail -1)
        [ -z "$ISP_IF" ] && ISP_IF=$(sed -n 's/^ISP_IF="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' /opt/foreign-vpn/fvpn.conf | tail -1)
    elif [ -f "$DIR/razvilka.conf" ]; then
        WAS_ENABLED=0; [ -f "$DIR/enabled" ] && WAS_ENABLED=1
    fi

    detect_vpn; detect_isp
    [ -z "$VPN2_IF" ] && VPN2_IF=$(sed -n 's/^VPN2_IF="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "$DIR/razvilka.conf" 2>/dev/null | tail -1)
    [ -z "$VPN2_SERVERS" ] && VPN2_SERVERS=$(sed -n 's/^VPN2_SERVERS_EXTRA="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "$DIR/razvilka.conf" 2>/dev/null | tail -1)
    [ -z "$VPN2_PROCESS" ] && VPN2_PROCESS=$(sed -n 's/^VPN2_PROCESS="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "$DIR/razvilka.conf" 2>/dev/null | tail -1)
    [ "$VPN2_IF" = none ] && VPN2_IF=
    ask "Дополнительный VPN-интерфейс (пусто — не использовать)" "$VPN2_IF"; VPN2_IF=$REPLY
    ask "VPN-интерфейс" "${VPN_IF:-opkgtun0}"; VPN_IF=$REPLY
    ask "Интерфейс провайдера" "${ISP_IF:-eth3}"; ISP_IF=$REPLY
    [ -n "$VPN_IF" ] && [ -d "/sys/class/net/$VPN_IF" ] || die "нет интерфейса VPN '$VPN_IF' — сначала поднимите VPN (или укажите --vpn-if)"
    [ -n "$ISP_IF" ] && [ -d "/sys/class/net/$ISP_IF" ] || die "нет интерфейса провайдера '$ISP_IF' (укажите --isp-if)"
    if [ -n "$VPN2_IF" ]; then
        [ "$VPN2_IF" != "$VPN_IF" ] || die 'дополнительный VPN должен отличаться от основного'
        [ -d "/sys/class/net/$VPN2_IF" ] || die "нет дополнительного VPN-интерфейса '$VPN2_IF'"
    fi
    if iface_ok "$VPN_IF"; then c_ok "VPN $VPN_IF отвечает"; else c_warn "VPN $VPN_IF сейчас не отвечает — поставлю, сторож включит, когда оживёт"; fi
    gateway=$(iface_gw "$ISP_IF")
    case "$gateway" in
        0.0.0.0) c_ok "провайдер: $ISP_IF (маршрут без шлюза)" ;;
        '') c_warn "нет маршрута по умолчанию на $ISP_IF" ;;
        *) c_ok "провайдер: $ISP_IF (шлюз $gateway)" ;;
    esac

    temp_routes_on
    c_info "пакеты Entware: $PKGS"
    missing=; core=; for p in $PKGS $OPT_PKGS; do opkg list-installed 2>/dev/null | grep -q "^$p " || missing="$missing $p"; done
    for p in $PKGS; do opkg list-installed 2>/dev/null | grep -q "^$p " || core="$core $p"; done
    # не хватает только необязательных, а туннель лежит — репозиторий наверняка душится, не ждём
    [ -z "$core" ] && [ -n "$missing" ] && ! iface_ok "$VPN_IF" && { c_warn "туннель лежит — необязательные пакеты ($missing) поставлю в другой раз"; missing=; }
    if [ -z "$missing" ]; then
        c_info "все пакеты уже стоят — репозиторий не трогаю"
    else
        # с таймаутом: при упавшем туннеле провайдер может душить репозиторий, и opkg висит вечно
        with_timeout() { t=$1; shift; "$@" & pid=$!; ( sleep "$t"; pkill -P $pid 2>/dev/null; kill $pid 2>/dev/null ) & w=$!; wait $pid; rc=$?; kill $w 2>/dev/null; return $rc; }
        with_timeout 180 opkg update >/dev/null 2>&1 || c_warn "opkg update не завершился (провайдер режет репозиторий?) — пробую дальше"
        with_timeout 600 opkg install $missing > /opt/tmp/razvilka-opkg.log 2>&1 || true
    fi
    for p in $PKGS; do opkg list-installed | grep -q "^$p " || die "не встал пакет $p (см. /opt/tmp/razvilka-opkg.log)"; done
    for p in $OPT_PKGS; do opkg list-installed | grep -q "^$p " || c_warn "не встал необязательный пакет $p — поставлю при следующем запуске"; done
    if { [ "$DEFAULT_IPV6" = 1 ] || [ -f "$DIR/ipv6_block" ]; } && ! have ip6tables; then
        opkg install ip6tables >/dev/null 2>&1 && have ip6tables || die 'для включённой IPv6-блокировки требуется ip6tables'
    fi
    c_ok "пакеты на месте"
    temp_routes_off

    detect_lan_ip
    unpack

    lock_setup
    if [ -f "$DIR/razvilka.conf" ]; then
        WAS_ENABLED=0; [ ! -f "$DIR/enabled" ] || WAS_ENABLED=1
        DEFAULT_IPV6=0
    fi
    install_files
    for f in razvilka.conf lighttpd.conf enabled .service-stopped ai_protect ipv6_block failmode contact.txt web.users csrf.token lists/direct.list lists/vpn.list stub/index.html; do
        save_original "$DIR/$f"
    done
    save_original /opt/etc/crontab
    if [ ! -e /opt/bin/razvilka ] && [ ! -L /opt/bin/razvilka ]; then save_original /opt/bin/razvilka; fi
    save_original /opt/etc/ndm/netfilter.d/50-razvilka.sh
    LEGACY_MIGRATION=0; LEGACY_ENABLED=0; LEGACY_SHARED_WEB=0
    BIRD_BACKUP=; BIRD_TABLE=0; BIRD_SERVICE=0
    NEW_RUNTIME=0
    INSTALL_TRANSACTION=1

    # остановить старое, если есть (правила снимутся, списки и настройки останутся).
    # До переноса Bird: старая версия при stop включала обратно antifilter.
    if [ -x "$DIR/razvilka.sh" ]; then
        if ! run_router stop >/dev/null 2>&1 && grep -q '^stop_main()' "$DIR/razvilka.sh"; then
            die 'не удалось остановить прежнюю Razvilka'
        fi
        # Версии до 2026.11.24 возвращают из stop rc=1 даже при успешной остановке
        # (log() без return 0), поэтому проверяем факт, а не код возврата:
        # у выключенной схемы нет файла enabled. Если он остался — stop не сработал.
        if [ -f "$DIR/enabled" ]; then
            die 'не удалось остановить прежнюю Razvilka; повторите установку после завершения активной операции'
        fi
    fi
    [ ! -x /opt/etc/init.d/S81razvilka-web ] || run_web stop >/dev/null 2>&1 || die 'не удалось остановить веб-сервер'
    migrate_old_name
    migrate_bird

    mkdir -p "$DIR/www" "$DIR/stub" "$DIR/lists" /opt/var/log /opt/var/run /opt/etc/ndm/netfilter.d \
             /opt/etc/cron.1min /opt/etc/cron.hourly /opt/etc/cron.daily || die 'не удалось создать каталоги установки'
    while IFS='|' read -r source dest; do
        # При переносе внутри /opt mv не требует места для второй копии.
        mv -f "$SRC/$source" "$dest" || die "не удалось установить $dest"
    done < "$SRC/package"
    NEW_RUNTIME=1
    rm -f /opt/etc/ndm/netfilter.d/50-razvilka.sh || die 'не удалось убрать старый хук'
    # короткая команда: razvilka status. Чужой файл с тем же именем не трогаем
    if { [ -e /opt/bin/razvilka ] || [ -L /opt/bin/razvilka ]; } && [ "$(readlink /opt/bin/razvilka 2>/dev/null)" != "$DIR/razvilka.sh" ]; then
        c_warn "/opt/bin/razvilka уже занят другой программой — команду не ставлю, используйте $DIR/razvilka.sh"
    else
        ln -sf "$DIR/razvilka.sh" /opt/bin/razvilka || die 'не удалось установить команду razvilka'
    fi

    # настройки: прежние значения сохраняются, параметры командной строки важнее
    old() {
        [ -f "$DIR/razvilka.conf" ] || return 0
        awk -v k="$1=" 'index($0,k)==1 {
            v=substr($0,length(k)+1); q=substr(v,1,1)
            if ((q=="\"" || q=="\047") && substr(v,length(v))==q) v=substr(v,2,length(v)-2)
        } END {print v}' "$DIR/razvilka.conf"
    }
    OLD_HOSTNAME=$(old HOSTNAME_LAN); OLD_ALIAS_IP=$(old ALIAS_IP); OLD_LAN_IP=$(old LAN_IP)
    [ -z "$WEB_PORT" ] && WEB_PORT=$(old WEB_PORT); [ -z "$WEB_PORT" ] && WEB_PORT=98
    [ -z "$STUB_PORT" ] && STUB_PORT=$(old STUB_PORT); [ -z "$STUB_PORT" ] && STUB_PORT=8098
    [ -z "$VPN_SERVERS" ] && VPN_SERVERS=$(old VPN_SERVERS_EXTRA)
    [ -z "$VPN_RESTART" ] && VPN_RESTART=$(old VPN_RESTART)
    [ -z "$VPN_PROCESS" ] && VPN_PROCESS=$(old VPN_PROCESS)
    detect_restart
    LAN_IF=$(old LAN_IF); [ -n "$LAN_IF" ] || LAN_IF=br+
    CAPTIVE_STUB=$(old CAPTIVE_STUB); [ -z "$CAPTIVE_STUB" ] && CAPTIVE_STUB=0
    if [ -z "$HOSTNAME_LAN" ]; then
        if grep -q '^HOSTNAME_LAN=' "$DIR/razvilka.conf" 2>/dev/null; then
            HOSTNAME_LAN=${OLD_HOSTNAME:-none}
        else HOSTNAME_LAN=razvilka.lan; fi
    fi
    [ -z "$ALIAS_IP" ] && ALIAS_IP=$(old ALIAS_IP)
    if [ -n "$OLD_LAN_IP" ] && [ "$OLD_LAN_IP" != "$LAN_IP" ] && [ "$ALIAS_IP" = "${OLD_LAN_IP%.*}.254" ]; then
        ALIAS_IP=
    elif [ -n "$ALIAS_IP" ] && [ "${ALIAS_IP%.*}" != "${LAN_IP%.*}" ]; then
        c_warn "прежний alias $ALIAS_IP вне новой подсети — выбираю адрес заново"
        ALIAS_IP=
    fi
    if [ "$HOSTNAME_LAN" = none ]; then HOSTNAME_LAN=; ALIAS_IP=
    elif [ -z "$ALIAS_IP" ]; then
        # .254 той же сети, если он свободен и не попадает в диапазон DHCP
        cand=${LAN_IP%.*}.254
        in_pool=$(ndmc -c "show ip dhcp pool" 2>/dev/null | awk -v c="${cand##*.}" '/begin:/{split($2,a,".");b=a[4]} /end:/{split($2,a,".");if(c>=b && c<=a[4])print 1}')
        if [ -z "$in_pool" ] && ! ping -c1 -W1 "$cand" >/dev/null 2>&1; then ALIAS_IP=$cand
        else c_warn "адрес $cand занят или в диапазоне DHCP — имя $HOSTNAME_LAN не настраиваю (задайте --alias-ip)"; HOSTNAME_LAN=; fi
    fi
    cat > "$SRC/new.conf" <<EOF || die 'не удалось записать настройки'
# Razvilka $VERSION — настройки (пишет инсталлятор; можно править руками, потом razvilka.sh stop && razvilka.sh start)
VPN_IF="$VPN_IF"
VPN2_IF="$VPN2_IF"
VPN2_SERVERS_EXTRA="$(echo $VPN2_SERVERS)"
VPN2_PROCESS="$VPN2_PROCESS"
ISP_IF="$ISP_IF"
LAN_IF="$LAN_IF"
LAN_IP="$LAN_IP"
WEB_PORT="$WEB_PORT"
STUB_PORT="$STUB_PORT"
VPN_SERVERS_EXTRA="$(echo $VPN_SERVERS)"
VPN_RESTART="$VPN_RESTART"
VPN_PROCESS="$VPN_PROCESS"
# 1 = заглушка при kill switch. ОСТОРОЖНО: iPhone/Mac при ней отключают через Wi‑Fi весь трафик
CAPTIVE_STUB="$CAPTIVE_STUB"
HOSTNAME_LAN="$HOSTNAME_LAN"
ALIAS_IP="$ALIAS_IP"
EOF
    mv -f "$SRC/new.conf" "$DIR/razvilka.conf" || die 'не удалось установить настройки'
    alias_edit='/^#ALIAS_BEGIN/,/^#ALIAS_END/d'
    [ -z "$ALIAS_IP" ] || alias_edit="s/@ALIAS_IP@/$ALIAS_IP/"
    sed -e "s/@WEB_PORT@/$WEB_PORT/g" -e "s/@STUB_PORT@/$STUB_PORT/g" -e "s/@LAN_IP@/$LAN_IP/g" -e "$alias_edit" \
        "$DIR/lighttpd.conf.in" > "$SRC/web.conf" || die 'не удалось записать конфигурацию веб-сервера'
    mv -f "$SRC/web.conf" "$DIR/lighttpd.conf" || die 'не удалось установить конфигурацию веб-сервера'
    if [ -n "$FAILMODE" ]; then echo "$FAILMODE" > "$DIR/failmode" || die 'не удалось сохранить режим'; fi
    [ -f "$DIR/failmode" ] || echo direct > "$DIR/failmode" || die 'не удалось сохранить режим'
    if [ "$DEFAULT_IPV6" = 1 ]; then touch "$DIR/ipv6_block" || die 'не удалось включить настройку IPv6'; fi
    if [ -n "$CONTACT" ]; then printf '%s\n' "$CONTACT" > "$DIR/contact.txt" || die 'не удалось сохранить контакт'
    elif [ ! -s "$DIR/contact.txt" ] && [ -n "$TTY" ]; then
        ask "Контакт на заглушке (кому писать, если VPN упал)" ""
        [ -z "$REPLY" ] || printf '%s\n' "$REPLY" > "$DIR/contact.txt" || die 'не удалось сохранить контакт'
    fi
    for l in direct vpn; do
        [ -f "$DIR/lists/$l.list" ] || printf '# по одной записи на строку: домен, IP или подсеть\n' > "$DIR/lists/$l.list" || die 'не удалось создать список'
    done

    # пароль веб-морды
    if [ -n "$WEB_PASS" ]; then :
    elif [ -s "$DIR/web.users" ]; then c_info "пароль веб-морды прежний"
    elif [ -n "$TTY" ]; then
        printf 'Пароль веб-морды (логин admin): ' > /dev/tty; stty -echo < /dev/tty 2>/dev/null
        read -r WEB_PASS < /dev/tty; stty echo < /dev/tty 2>/dev/null; echo > /dev/tty
    fi
    if [ -z "$WEB_PASS" ] && [ ! -s "$DIR/web.users" ]; then
        WEB_PASS=$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 14); GENERATED=1
    fi
    if [ -n "$WEB_PASS" ]; then
        (umask 077; printf 'admin:%s\n' "$WEB_PASS" > "$SRC/web.users") && mv "$SRC/web.users" "$DIR/web.users" || die 'не удалось записать пароль панели'
    fi
    [ -s "$DIR/web.users" ] && chmod 600 "$DIR/web.users" || die 'не удалось записать пароль панели'
    if [ ! -s "$DIR/csrf.token" ]; then
        (umask 077; LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 32 > "$DIR/csrf.token")
    fi
    [ "$(wc -c < "$DIR/csrf.token")" -ge 32 ] && chmod 600 "$DIR/csrf.token" || die 'не удалось записать CSRF-токен'

    # cron: нужна строка для cron.1min (в стандартном crontab Entware она есть)
    grep -q 'cron.1min' /opt/etc/crontab 2>/dev/null || echo '*/1 * * * * root /opt/bin/run-parts /opt/etc/cron.1min' >> /opt/etc/crontab || die 'не удалось обновить crontab'
    if [ -x /opt/etc/init.d/S10cron ]; then
        /opt/etc/init.d/S10cron restart 8>&- >/dev/null 2>&1 || /opt/etc/init.d/S10cron start 8>&- >/dev/null 2>&1 || die 'не удалось запустить cron'
    fi

    if [ "$WAS_ENABLED" = 1 ]; then touch "$DIR/enabled"; else rm -f "$DIR/enabled"; fi || die 'не удалось сохранить состояние схемы'
    run_router stub || die 'не удалось создать страницу заглушки'
    [ -s "$DIR/ru.cidr" ] || { c_info "качаю список российских сетей"; run_router update >/dev/null 2>&1 || die 'не удалось загрузить список российских сетей'; }
    if [ "$WAS_ENABLED" = 1 ]; then
        run_router start || die 'не удалось запустить маршрутизацию'
    else
        run_router device-apply && run_router ai-apply || die 'не удалось применить политики'
        if [ -f "$DIR/ipv6_block" ]; then run_router ipv6-block on || die 'не удалось применить IPv6-блокировку'; fi
    fi
    /opt/sbin/lighttpd -tt -f "$DIR/lighttpd.conf" > /opt/tmp/razvilka-lighttpd.log 2>&1 \
        || die "конфиг веб-сервера с ошибкой: $(head -3 /opt/tmp/razvilka-lighttpd.log | tr '\n' ' ')"
    run_web start >/dev/null 2>&1 || die 'не удалось запустить веб-сервер'

    echo
    "$DIR/razvilka.sh" status-kv | grep -E '^(tunnel|rule|failmode|ru|direct_n|vpn_n|servers)=' | sed 's/^/  /'
    sleep 1
    if run_web status >/dev/null 2>&1 && netstat -ltn 2>/dev/null | grep -q ":$WEB_PORT "; then c_ok "веб-морда: http://$LAN_IP:$WEB_PORT  (логин admin); статус без пароля: http://$LAN_IP:$WEB_PORT/status"
    else die "веб-морда не поднялась — см. /opt/var/log/razvilka-web.log"; fi
    NDM_SAVE=0
    if [ -n "$OLD_HOSTNAME" ] && { [ "$OLD_HOSTNAME" != "$HOSTNAME_LAN" ] || [ "$OLD_ALIAS_IP" != "$ALIAS_IP" ]; }; then
        for h in $OLD_HOSTNAME ${OLD_HOSTNAME%.*}.local; do ndmc -c "no ip host $h $OLD_ALIAS_IP" >/dev/null 2>&1; done
        NDM_SAVE=1
    fi
    if [ -n "$OLD_ALIAS_IP" ] && [ "$OLD_ALIAS_IP" != "$ALIAS_IP" ]; then
        ip addr del "$OLD_ALIAS_IP/32" dev br0 2>/dev/null
    fi
    # Именные записи сохраняем после успешной проверки новой версии.
    if [ -n "$HOSTNAME_LAN" ] && [ -n "$ALIAS_IP" ]; then
        for h in "$HOSTNAME_LAN" "${HOSTNAME_LAN%.*}.local"; do
            ndmc -c "ip host $h $ALIAS_IP" >/dev/null 2>&1 || c_warn "не удалось добавить DNS-запись $h"
        done
        NDM_SAVE=1
    fi
    if [ "$NDM_SAVE" = 1 ]; then ndmc -c "system configuration save" >/dev/null 2>&1 || c_warn 'не удалось сохранить DNS в конфигурации Keenetic'; fi

    [ "${GENERATED:-0}" = 1 ] && c_warn "сгенерирован пароль веб-морды: $WEB_PASS  (сменить: повторить установку с --web-pass)"
    [ -n "$HOSTNAME_LAN" ] && c_ok "по имени: http://$HOSTNAME_LAN — статус, http://$HOSTNAME_LAN/admin — панель"
    INSTALL_TRANSACTION=0
    finish_legacy_migration || die 'Razvilka установлена; не удалось архивировать foreign-vpn'
    finish_bird_migration || die 'Razvilka установлена; миграция Bird4Static завершилась частично'
    c_ok "готово. Журнал: /opt/var/log/razvilka.log"
}

do_uninstall() {
    if [ -d "$DIR" ] && have flock; then lock_setup; fi
    if [ ! -d "$DIR" ]; then c_info 'Razvilka уже удалена'; return 0; fi
    SAVED_FLAGS=
    for flag in enabled ai_protect ipv6_block; do
        [ ! -f "$DIR/$flag" ] || SAVED_FLAGS="$SAVED_FLAGS $flag"
    done
    RESTORE_UNINSTALL_PREFS=1
    CLEANUP_FAILED=0
    if [ -x "$DIR/razvilka.sh" ]; then
        if ! run_router stop >/dev/null 2>&1 && grep -q '^stop_main()' "$DIR/razvilka.sh"; then CLEANUP_FAILED=1; fi
        # rc старых версий ненадёжен (см. do_install) — проверяем факт остановки
        [ -f "$DIR/enabled" ] && CLEANUP_FAILED=1
        if grep -q '^    device-clear-rules)' "$DIR/razvilka.sh"; then
            run_router device-clear-rules >/dev/null 2>&1 || CLEANUP_FAILED=1
        fi
        if grep -q '^    ai-off)' "$DIR/razvilka.sh"; then
            run_router ai-off >/dev/null 2>&1 || CLEANUP_FAILED=1
        fi
        if grep -q '^    ipv6-block)' "$DIR/razvilka.sh"; then
            run_router ipv6-block off >/dev/null 2>&1 || CLEANUP_FAILED=1
        fi
    fi
    [ "$CLEANUP_FAILED" = 0 ] || die 'не удалось снять правила Razvilka; файлы оставлены, повторите удаление после завершения активной операции'
    if have ip && ip rule show | grep -E '^300(16|17|20|22):.*lookup (1019|1020|1022|103[0-6])' >/dev/null; then
        die 'в ядре остались правила Razvilka; файлы не удалены, устраните причину и повторите'
    fi
    if have ip6tables && ip6tables -C FORWARD -i 'br+' -j RAZVILKA_IP6 2>/dev/null; then
        die 'в ядре осталась IPv6-блокировка Razvilka; файлы не удалены, устраните причину и повторите'
    fi
    if [ -f "$DIR/razvilka.conf" ]; then
        hn=$(sed -n 's/^HOSTNAME_LAN="\(.*\)"$/\1/p' "$DIR/razvilka.conf"); ai=$(sed -n 's/^ALIAS_IP="\(.*\)"$/\1/p' "$DIR/razvilka.conf")
        if [ -n "$hn" ] && [ -n "$ai" ]; then
            for h in $hn ${hn%.*}.local; do ndmc -c "no ip host $h $ai" >/dev/null 2>&1; done
            ndmc -c "system configuration save" >/dev/null 2>&1
        fi
        [ -x "$DIR/razvilka.sh" ] && run_router alias-off
    fi
    [ ! -x /opt/etc/init.d/S81razvilka-web ] || run_web stop >/dev/null 2>&1 || die 'не удалось остановить веб-сервер'
    rm -f /opt/etc/init.d/S03razvilka /opt/etc/init.d/S81razvilka-web /opt/etc/ndm/netfilter.d/50-razvilka.sh \
          /opt/etc/cron.1min/razvilka /opt/etc/cron.hourly/razvilka /opt/etc/cron.daily/razvilka || die 'не удалось убрать автозапуск'
    [ "$(readlink /opt/bin/razvilka 2>/dev/null)" = "$DIR/razvilka.sh" ] && rm -f /opt/bin/razvilka
    if [ $PURGE = 1 ]; then
        rm -rf "$DIR" || die 'не удалось удалить файлы'
        SETUP_LOCKED=0
        RESTORE_UNINSTALL_PREFS=0
        c_ok "удалено полностью"
    else
        find "$DIR" -mindepth 1 -maxdepth 1 ! -name lists ! -name backups ! -name .lockf ! -name .lock-skips.lock ! -name contact.txt ! -name web.users ! -name csrf.token ! -name devices.conf ! -name failmode ! -name kill-allow.presets ! -name razvilka.conf -exec rm -rf {} + || die 'не удалось удалить файлы программы'
        c_ok "удалено; списки и настройки оставлены в $DIR (полностью: uninstall --purge)"
    fi
    c_info "пакеты Entware (ip-full, iptables, lighttpd, ...) не удалялись"
}

# исходники пакета (base64 tar.gz) — подставляет build.sh
payload() { cat <<'__RAZVILKA_PAYLOAD__'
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
__RAZVILKA_PAYLOAD__
}

case "$ACTION" in
    install) do_install ;;
    uninstall) do_uninstall ;;
    status) [ -x "$DIR/razvilka.sh" ] && "$DIR/razvilka.sh" status || echo "не установлено" ;;
    *) die "действие: install | uninstall | status" ;;
esac
exit 0
