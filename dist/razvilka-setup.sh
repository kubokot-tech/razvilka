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
VERSION="1.0.2"
PKGS="ip-full iptables ipset curl bind-dig cron flock tar lighttpd lighttpd-mod-cgi lighttpd-mod-auth lighttpd-mod-authn_file lighttpd-mod-rewrite lighttpd-mod-setenv"
OPT_PKGS="conntrack"     # необязательные: без них работает, но хуже (conntrack — сброс соединений при переключении)
REPO_HOSTS="bin.entware.net"

c_ok()   { printf '\033[1;32m✓\033[0m %s\n' "$*"; }
c_info() { printf '\033[1;36m•\033[0m %s\n' "$*"; }
c_warn() { printf '\033[1;33m!\033[0m %s\n' "$*"; }
c_error() { printf '\033[1;31m✗ %s\033[0m\n' "$*"; }
die()    { c_error "$@"; exit 1; }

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

install_router_step() {
    install_error=$1
    shift
    RZ_INSTALL_STEP_LOG="$SRC/routing-step.log" run_router "$@" > "$SRC/routing-output" 2>&1 && return 0
    c_error "$install_error ($1, код $?)" >&2
    cat "$SRC/routing-output" >&2
    exit 1
}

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
    install_router_step 'не удалось создать страницу заглушки' stub
    if [ ! -s "$DIR/ru.cidr" ]; then
        c_info "качаю список российских сетей"
        install_router_step 'не удалось завершить обновление российских сетей и маршрутов' update
    fi
    if [ "$WAS_ENABLED" = 1 ]; then
        install_router_step 'не удалось запустить маршрутизацию' start
    else
        install_router_step 'не удалось применить правила устройств' device-apply
        install_router_step 'не удалось применить AI-защиту' ai-apply
        if [ -f "$DIR/ipv6_block" ]; then install_router_step 'не удалось применить IPv6-блокировку' ipv6-block on; fi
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
