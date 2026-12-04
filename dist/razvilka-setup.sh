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
#   --vpn2-restart CMD  команда перезапуска дополнительного VPN после выбора его основным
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
VERSION="1.1.1"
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
VPN2_IF= ; VPN2_SERVERS= ; VPN2_PROCESS= ; VPN2_RESTART=
CONTACT= ; FAILMODE= ; KEEP_BIRD=0 ; YES=0 ; PURGE=0
while [ $# -gt 0 ]; do
    case "$1" in
        --vpn-if) VPN_IF=$2; shift ;;
        --vpn2-if) VPN2_IF=$2; shift ;;
        --no-vpn2) VPN2_IF=none ;;
        --vpn2-server) VPN2_SERVERS="$VPN2_SERVERS $2"; shift ;;
        --vpn2-process) VPN2_PROCESS=$2; shift ;;
        --vpn2-restart) VPN2_RESTART=$2; shift ;;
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
    # При двух туннелях имя init-скрипта не указывает, какой интерфейс он обслуживает.
    [ -z "$VPN2_IF" ] || return 0
    s=$(vpn_init_scripts)
    [ "$(echo "$s" | grep -c .)" = 1 ] || s=
    [ -z "$s" ] || detected_restart="/opt/etc/init.d/$s restart"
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
ROUTER_SCRIPT=$DIR/razvilka.sh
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
run_router() { LOCK_HELD=1 "$ROUTER_SCRIPT" "$@"; }
select_cleanup_runtime() {
    ROUTER_SCRIPT=$DIR/razvilka.sh
    # В ранней сборке DNS команда stop могла очистить чужую таблицу 1009.
    if grep -q '^    dns-protect)' "$ROUTER_SCRIPT" && ! grep -q '^    dns-clear)' "$ROUTER_SCRIPT"; then
        [ -n "$SRC" ] || unpack
        [ -f "$SRC/cleanup.sh" ] || cp "$SRC/razvilka.sh" "$SRC/cleanup.sh" || return 1
        chmod 700 "$SRC/cleanup.sh" || return 1
        ROUTER_SCRIPT=$SRC/cleanup.sh
    fi
}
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
        for cmd in 'stop cleanup' device-clear-rules ai-off dns-clear 'ipv6-block off' alias-off; do run_router $cmd >/dev/null 2>&1 || failed=1; done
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
        select_cleanup_runtime || return 1
        if [ "$WAS_ENABLED" = 1 ]; then run_router start >/dev/null 2>&1 || failed=1
        elif grep -q '^    device-apply)' "$DIR/razvilka.sh"; then
            run_router device-apply >/dev/null 2>&1 && run_router ai-apply >/dev/null 2>&1 || failed=1
            if grep -q '^    dns-apply)' "$DIR/razvilka.sh"; then run_router dns-apply >/dev/null 2>&1 || failed=1; fi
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
    # Пока скачиваются пакеты, из панели могли выбрать другой основной VPN.
    previous_ifaces=$(sed -n '/^VPN_IF=/p; /^VPN2_IF=/p; /^ISP_IF=/p' "$DIR/razvilka.conf" 2>/dev/null)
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
    current_ifaces=$(sed -n '/^VPN_IF=/p; /^VPN2_IF=/p; /^ISP_IF=/p' "$DIR/razvilka.conf" 2>/dev/null)
    [ "$current_ifaces" = "$previous_ifaces" ] || die 'во время подготовки изменились сетевые интерфейсы в настройках Развилки; повторите установку с новым выбором VPN'
    if [ -f "$DIR/razvilka.conf" ]; then
        WAS_ENABLED=0; [ ! -f "$DIR/enabled" ] || WAS_ENABLED=1
        DEFAULT_IPV6=0
    fi
    install_files
    for f in razvilka.conf lighttpd.conf enabled .service-stopped ai_protect ipv6_block dns_direct servers.last failmode contact.txt web.users csrf.token lists/direct.list lists/vpn.list stub/index.html; do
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
        select_cleanup_runtime || die 'не удалось подготовить остановку прежней версии'
        if ! run_router stop cleanup >/dev/null 2>&1 && grep -q '^stop_main()' "$DIR/razvilka.sh"; then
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
    ROUTER_SCRIPT=$DIR/razvilka.sh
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
    old_primary=$(old VPN_IF); old_secondary=$(old VPN2_IF)
    if [ -s "$DIR/servers.last" ]; then
        run_router vpn-cache-migrate "${old_primary:-opkgtun0}" || die 'не удалось сохранить адрес прежнего VPN-сервера'
    fi
    saved_role() {
        [ -n "$1" ] || return 0
        case "$1" in "$old_primary") echo VPN ;; "$old_secondary") echo VPN2 ;; esac
    }
    primary_role=$(saved_role "$VPN_IF"); secondary_role=$(saved_role "$VPN2_IF")
    if [ -n "$primary_role" ]; then
        [ -n "$VPN_SERVERS" ] || VPN_SERVERS=$(old "${primary_role}_SERVERS_EXTRA")
        [ -n "$VPN_PROCESS" ] || VPN_PROCESS=$(old "${primary_role}_PROCESS")
    fi
    if [ -n "$secondary_role" ]; then
        [ -n "$VPN2_SERVERS" ] || VPN2_SERVERS=$(old "${secondary_role}_SERVERS_EXTRA")
        [ -n "$VPN2_PROCESS" ] || VPN2_PROCESS=$(old "${secondary_role}_PROCESS")
    fi
    restart_setting() {
        # Сохраняем shell-кавычки команды из уже установленного конфига при смене роли.
        if [ -n "$1" ] && [ -z "$2" ]; then
            saved=$(sed -n "s/^${1}_RESTART=//p" "$DIR/razvilka.conf" | tail -1)
            if [ -n "$saved" ]; then printf '%s\n' "$saved"; return; fi
        fi
        printf '"%s"\n' "$(printf '%s' "${2:-${3:-}}" | sed 's/["`$\\]/\\&/g')"
    }
    case "$VPN_RESTART$VPN2_RESTART" in *'
'*) die 'укажите команду перезапуска VPN одной строкой' ;; esac
    detected_restart=
    detect_restart
    primary_restart=$(restart_setting "$primary_role" "$VPN_RESTART" "$detected_restart")
    secondary_restart=$(restart_setting "$secondary_role" "$VPN2_RESTART")
    LAN_IF=$(old LAN_IF); [ -n "$LAN_IF" ] || LAN_IF=br+
    CAPTIVE_STUB=$(old CAPTIVE_STUB); [ -z "$CAPTIVE_STUB" ] && CAPTIVE_STUB=0
    DIRECT_COUNTRIES=$(old DIRECT_COUNTRIES); [ -z "$DIRECT_COUNTRIES" ] && DIRECT_COUNTRIES=ru
    case "$DIRECT_COUNTRIES" in ru|ru+by|by) ;; *) c_warn "неизвестный профиль DIRECT_COUNTRIES=$DIRECT_COUNTRIES, использую ru"; DIRECT_COUNTRIES=ru ;; esac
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
VPN2_RESTART=$secondary_restart
ISP_IF="$ISP_IF"
LAN_IF="$LAN_IF"
LAN_IP="$LAN_IP"
WEB_PORT="$WEB_PORT"
STUB_PORT="$STUB_PORT"
VPN_SERVERS_EXTRA="$(echo $VPN_SERVERS)"
VPN_RESTART=$primary_restart
VPN_PROCESS="$VPN_PROCESS"
# Страны прямого доступа: ru, ru+by или by
DIRECT_COUNTRIES="$DIRECT_COUNTRIES"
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
        c_info "качаю список сетей для профиля $DIRECT_COUNTRIES"
        install_router_step 'не удалось обновить список стран и применить маршруты' update
    fi
    if [ "$WAS_ENABLED" = 1 ]; then
        install_router_step 'не удалось запустить маршрутизацию' start
    else
        install_router_step 'не удалось применить правила устройств' device-apply
        install_router_step 'не удалось применить AI-защиту' ai-apply
        install_router_step 'не удалось применить DNS-защиту' dns-apply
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
    for flag in enabled ai_protect ipv6_block dns_direct; do
        [ ! -f "$DIR/$flag" ] || SAVED_FLAGS="$SAVED_FLAGS $flag"
    done
    RESTORE_UNINSTALL_PREFS=1
    CLEANUP_FAILED=0
    if [ -x "$DIR/razvilka.sh" ]; then
        select_cleanup_runtime || die 'не удалось подготовить снятие правил'
        if ! run_router stop cleanup >/dev/null 2>&1 && grep -q '^stop_main()' "$DIR/razvilka.sh"; then CLEANUP_FAILED=1; fi
        # rc старых версий ненадёжен (см. do_install) — проверяем факт остановки
        [ -f "$DIR/enabled" ] && CLEANUP_FAILED=1
        if grep -q '^    device-clear-rules)' "$DIR/razvilka.sh"; then
            run_router device-clear-rules >/dev/null 2>&1 || CLEANUP_FAILED=1
        fi
        if grep -q '^    ai-off)' "$DIR/razvilka.sh"; then
            run_router ai-off >/dev/null 2>&1 || CLEANUP_FAILED=1
        fi
        if grep -q '^    dns-clear)' "$ROUTER_SCRIPT"; then
            run_router dns-clear >/dev/null 2>&1 || CLEANUP_FAILED=1
        fi
        if grep -q '^    ipv6-block)' "$DIR/razvilka.sh"; then
            run_router ipv6-block off >/dev/null 2>&1 || CLEANUP_FAILED=1
        fi
    fi
    [ "$CLEANUP_FAILED" = 0 ] || die 'не удалось снять правила Razvilka; файлы оставлены, повторите удаление после завершения активной операции'
    if have ip && ip rule show | grep -E '^300(16|17|20|22):.*lookup (1019|1020|1022|103[0-8])' >/dev/null; then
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
H4sIAKMuE2sAA+y9a3Nb15Uo2J/xK7aO4JCQCBAAH5JAgQ4jUTYnssQhaScdWWYdAgfkiUAAwYOS
LLLLjyROxmm7ncmdO9UznZt+VN2p6qkaWhZtRg+6yr+A/Av9S2Y99vscgJTt9PTMNNNt4Zyzn2uv
vfZaa69HYfKv/uJ/xWLx0syMoH9n+d9ieZr/lX+iNDNVnJ4tXypPT4liqTxbKv+VmPnLD+2v/mrQ
64ddGMrDaKfX74b99k56OSjWaIxoR85D//v/kr/CZNyK+39ZJHj59Z+amZn5z/X/9/grTDbjza1+
v1Mv1NqtURP89n8Aj9np6aHrP1Oc8td/pnxp9q9E8S8yGu/v/+frf150w3d34ua9sCJO3j9+fHx0
/Gdx8rfHT4+/Oj44fn789fGzk09P3hMKS8T48YvjAwFf96HwIVQ5PPlAHB/hf56cvHfy4fEX8OZX
Aj4eHH+ehxaOTt47fiKg1r6AX0cnH558cHwAvw5ymfNCiB+urr35o/Xl2ytrPxT/9t4fYBAnH8DX
fahwePLr4/08dfUFDOPDk9/AsPbFvbjZFL37cb+2BaP5HPr5SsA497F1HO2EgP9+Ah9wKsdfY4cn
vxP5eRG36tGDwlZ/uym7/smi6pm6xkZwdlD9dwJm8jWN4/HxM3iFo/lUjG+EvbgmwkF/a0Jce22J
p9XbiprNCUGlP0dQwL8HCirddrufy/Si7k7ULWy364Nm1BNVMS4CeFjHloIJ87u13oibkXrTje53
475+7EX9qLWjnmqbcSB0y512tw/NWtBUXzZg2vAl+OHNhVvrS8s/DNSHers22I5a/TwOEUtMtjv9
SYUOk73+YEOX7cT1PI5MF9sJu5PdQUsXz9+PNrCUrhF1u+1us73p1IBntwa80DX6IRVW34MMrRd1
W2iF2wpsZhVx+tvxdtR/2IkKYa8Xb7a4iPxanRdBP3rQn8THOVHbCrsAwuqg38hfRigWejubXCre
DjejSXi8+AAq4qdar2c1QE+5zKDbLMg1ybdbtYh7e2eycIHLTrpj4/UqhPV6vhv1Ou1WL8pvRWE9
6nLFa2FtK8pfa7f63bYcbqud7/Xb3WhCwK8afp8Q20CioIGdsBnXQ8aG5W64uR3qKlQQe8xkVxdX
3lpcuRP02rV7UT+4K6rW0lcMxgfiUQa2gDgbLty/fz+g4qOWpLeFQ8BSgJrueuAnAhC2Cgg5acoC
Xe3HNW4yelBrDupRHkAetXoxAMyqz8VxkxQ2QpgcY3WnGcatIPGpQO8LA5ieg7ZmRoB8+LXHdc8n
6A69AKLyAdCP9+FxEgc66DGhSCM6UBp//Q5o1JE4+QipHLZ1fEAdDEMdbnXy1fG3Xy1cyL2alXDi
1zDvbAnX+53JsL4NYPOLKcCrUjj7QSdRjF9b5XAf1tv3W812WFeF4J0F5+zra2vLdwIYNuDQub/B
SuNqrLv8407hbm9rtxHuxMA54MPO5u7P24NuK2zCE2yZXFZhmV6ebvSLQdyVs5+knpESRv2tdp3H
QRQWR9mNwuY2v9MkgV5TC/yB9kQe1xHGLUe+l9nLZM4v3FxaWF3/0eJrS7d4yZAsP2Hafvzi5GM8
GvbxxAJK/T6T8ctFOK5wUeHEwmUX43jiVSY10hSaYStXEbjAWA+a+Z0+shSmTAheqsSBMmxr8kBx
c14u/uemdDblsD2jETE3fNuU/3PbvPy2kbtm8db1zP/TfOl//v37/BUMdett/YX6GCn/TYP0Vyx5
8t/0pdlL/yn//Xv8nT8nST9IRCsSE/jseownF4hcyMOASEjM0ckv4eEpcDcswQEP9NbyrQkUHEHe
OT6ESnCyfi7ZKDhlQRA0fBWdsihUnXx6/BzOyk+woi3NFWAMx/9I4hOKlh9A1U8FdPiCD1iQw1AW
/YBO3yM4qse1KAGcNhHq3AR1IvsE+Q/O6kOajnvQaJxHnQd0ix3/Nzr3PwUm4QimqIW/w+NnAqRY
YPROfoPyLc4TRVLgEQ+h7XE44xEWKDgfICCO4Cce+08U+8dAOTz+Amp/DB9JNsxVSAJF1J9F0bQf
bsCBWIK98G/v/c/wz2X4iDOHZg5pEE9AHt3XzMsBsSkAkEMaDkyyIupA3mv9CdHpgjTTfTjZi2By
dfjFa9QI42a+1mz3orru+pLddekKvF1YInn75LfU8n4F6wo4Z7og9ZaK4iKzR+/TInzKawzI0em2
t+KNuG9KFlUf5aLdBzwJQVD8SM4DIPY1qRFoDs241+9N8kwK+EDqBgdpYIm51E6nJYu46Jibo77T
/0iZwB0yXtByP8e1mhBLyxMM1yeM0MDe4fIjXgMmEH//gkojin0qSPfxPvH5gB9ifGG1NFWeupzT
Uy87Uy9j997+IACo/XHyMXSHM8hT94hT8N+UXQNDOkJNCKMDIR49AtYeUHO/mxBylewyMBhonJH9
7+HNFzD3fVpg1HVgUQDlL+HfP8MvRJftdj0iiDB0n6JaBWBNCMx787Gv5zk+kJhN25rVKtYOr9AC
kJoIRagv5ciADCDvrDYtjfyxYEXT1yR/4fQOkDv3gFEQyHDRLiSuHZj4nLv8UlN1ROTrI9pNpilP
6jv50NM2nXyYCslx7HQVV+vkg8Lx14UctoOtfAVSA4yWVhhefaw6K3hj+ieLmALQniEsFZgJATWw
leYJl4nIwGeoWPKgMCeut1/Hz4jISvNkSTtQxN7/gqbzOZEPmDMPjjedkZU8uKctW2IxCLeEsDgK
lCS6fbEL/7Y7FgAe6wke0j6b5K3hvkTIU1eP5RwApL/C4aBs5lEqwhZbK4l7MpcYThiDJAHDwX8b
DTUcGzZOo9eaIYg+4hpsBBjita2w/9ryWqLRQQf1MglSY/YNIt4+TUmTOzxj5LF5gLLo6IPzULem
dwmBKDGUWnvQAhIMMmB3sNsdXNx4uLvx0KY7chQ2zZErSBThiAgifSeakOgAqC6ctk1EFXPACCab
REbxhPbWjhWxh0xr+dx6QQC2pXGiQ1KZAi0dJnqut3p5OGj62HW7tauWjyk6geYDBsqk3IrvEfsi
UclM8s/i+q1VPt8PabMSLhNl9HqkcyZ5hKiV+IiRhCE67EwD0qRPGAA20GA8ZRZW8Zd91hwf5qQG
+Sskq4Qw7w8ZUTdqdCN4Un94MgnYlQfE/Rx57WJnvJM1FhLMeHGOlEL/SzwNFHZ8SIfd0+T+ub/1
ECaQAMkhjpqOIF5r+5RVoJH4ZQFnH+nAV7Asz/g00fqY5LzbbZDE/Z4Bq98/+YyX8siqXvEYtgln
RQBIfzr+FzxE4efJRye/g64BROOKDrsH2snHKUAI4SirtzddIJjFQ/QlioVKJIJNrdtuJZrB41WS
3d1eu9HfxYMyUQpf9iNgc24B2dI0i5YYAf6VvaTWuQXFzTAUtsMiHxKn+py22zhDjvkMbC05VbwE
SOwAixhB7TSyMuQwlef0+3ijgmuidgWhzQs6lZ7if5PjaEX9Rgxw6KaTWJoeN2dteMW/A6LFHeLD
esDh/Aoo21PRqm9P6kYL9WSPSOhgl9HxldIjUx1iWmSPDNGntNn3iXMn5mp9ZXF1bWFljRHBETzS
wE065l35I39vJ5NZWfjZW0s3f7yw/tbiyurS7VvVsVIB/jeWiRvijgiyj0qV/F4gqiKf34m6qKAT
d+dEfytqkV4HxIFWvyHGtHD3Su/t1hjU89tlnVv0ANj4YqYRZzLRA7pUWl5Ye72qdIQV+tHTvwa9
Lr/mV/QffNfTv+CHeP32G4vcBGoyM5nrSytVRyDLACTy+Xya8IYYgwzqczoaPpLYBSyPXoojJv+S
3/kUGAjNnTrgJuw7BEwkDilVrMzhKDKo3lvvtgeAGetYMd4cz0mNHC7o0o1qu3Nvsz9oFdW7Mr40
D6zpXV1f/OnayoL1fnnl9rXF1VXrjUQOfrO0uoztRP2tKXqmW5sb1bGN7sUxB+/PE+lDqv05If4T
3NgVJcvso9AOM/qUztwvJP96gLwoSy10LJgelqulK+VCafYyohW91peI1cvFK5fplbo4qspnBIQ7
zSBQY9OEmHeAI84Q0denJYszB0QRDiXDP2w5sTliDFT3CpqyYw0aIATET9Nt86+JZVIjQQYTZXIm
NhVGLniUB9MRdXtIrCSx3VJMAK4TeXKtkjAXB+7UaGhKoe+Oi4c2+hJiyAH0MrcTNILXb6+u3Vp4
Y3EdltcZhQGO7OqFnDtsFWSKnPt5ns21heW1pbcW1xElqkVnNiWgOfJgsa/kpQBjM4M4Up7FEPHP
uXoDfti/9AdiUBDHfzz+x+N/gv/+Cf7/fzn+h+M/VjJi1N95ES9vtVvR5BthTY6UVDK4RT5BGnCA
3AP0JL75V0BKWmRivqT0/80zn/NWFbVwxOee0T/8JP639z67EYvj3x//Fxjt/+nozTTmql3vY657
eCTPGuKZSBKU6/eUIPg1E8oUYZx6BGq7eG1t/drtN2+trSwtrla7A90l/NwVJCfAvxsPqfwdcU7k
G3BCQEVXUxaIu2J3VxRSv2X2MmsLP7q5WEVdR2Z5Zel2lZQgmRu3V64trutvRflClyhmFpb059IV
fFLfSpfwafEWfrxepU7DeF1KAfgJIHn75lvmWwGO7HZzJ6rjxxsLS1a1Akp5/AFwff2NhWX9BUSL
wnbYwU9v3V6CsSWa3WnHtchpHNtYW7tZvTw7XSyaRn+6/sbS6ioAecq09ubKzeoY7oEebNd2J2pB
g7X29mQN5MnNTj/Pjf+8126NZa4vvgVVVtdvwNC593q0A597BGT8bIAzS49yeRUAp4r0FtFMvyqp
V2XzboreLdy8aV5Nq1dWMe7j5tKq1cMl/c4qeJlfLr62cO2v+S1QZnhfRq3mTEBf1eusP26Rdcas
H8v2sx6rfnQ+mzGaZ7eAPbYgs7q4VlUYvC61Hzbp6PSivlHOONykR51AyENmtiBIp4KSvUUPcxkc
yCqvJclvGTlzfF/N0ldb5ZlBMNjflKIzs/KmfE+bb1CoxfWuQz+QGf+f1Bl28pnWzzpaB58czKlD
Qen+SC0GFORXkiYfsFDJkJAa7ueSHh4SraFfmYXVW7iocs/0Wh5tO/nbk9+4oukBn3+OZlWqPoxm
VetVabo56kXvu+QBC0vAgu0zefZYMjXLtU/lUBeWl6qB2pXIbxe6cScqgFAwWQ/74WTYarUHrVpU
z3dA4I4fRD16T/v0VaQEg24tqgYZhzrB3t5AIgP0fU3uX2w6cgbpCKdCC2EI/CeKR0oqgk8+pvsS
sj4gZhWW9jmpMJRGCJcOnn7n6PfgHGd6aw2p0Yahr9PAMkgkJXYigew5I+XVolsRYhbg4H5CegRe
J0d+JI0Wqo1eSJOHTzNv3L6+aFEypVOmtmmL7Er5N/PjJdjcN24uvMYl8eN6WOvHO1FmDQ7LdcDV
pZvmGwrE64NWP25mrt2+tbZwTW4KoJF9qFboP+hnbt5+rZpqeIZGZ5kMa8oe4mGCxgiaw6+FvQil
Kn+bVPLdAYhZIM1YmrWciGpb7RHF5+bEhZzoRv1BtwUMEzxGvbAGR6XqvhluRE2/85LsRzY/BhzP
EXGxwJKOYSO657HjzxDWzFTh2tNnGl5aZbzASasweow1WLMzDPFfvKH96K+Tg1l586J8PbrL7bh1
So9TeMtq9zdTPFOz6/12PzwN4kMat6cyVTxLh0wleqndaeYVu1ViOkvnmlu4f/9+Ie7Uo9ZD4hji
zkazXbvXkxRqc7MbbcImrsNpkDdPhXeB6bUa6Yb3C5txf2uwgSYfuEeiVl+2hyqDaLIbd/NxZ3I7
7IHMOykHD41igWm7ZdhYuHp66AiO7zj0jYd/gaFvPDx16O7CsfKDFw8vyP4B5RKmq1+oO5CUazfS
IAMfgNpXefQcVER/q9u+rzW8pHdUtPIJqb+/dC/RttEsClnmt5BEB8UC/W/yMrBO1s9iYXaaHkpF
USpfMl9mrxTKM/LTrChdQmGen4D5kqK9/FguT8t606I8rVqfDmjO/43kMjw1lCYbeNqKVpXzJeFj
VKBIBeIpl3MTfIWN58VBygUf8Rkoen1FKguUruFE++YZDAWF0fGFVr3bjusT4hqAczuCrdOHFv/p
+Pc5FoNJTGUFAS3Ee4rOYQd4zLOSEY5VbLmQkUz9CvKlBfqfKBEASuJygf5H/04XpsWVAv1PlKav
FEqlsvp/US5eLsxeKpTLZfx/81jE/xdXpgslgGkJ/9EPM/B/AN6l5bemq2Pv3Cnmr9y9+HYh/d/s
WAaOrWs/ts7MAm6aBr99ffEmsBmP9O9KvriXwe/r3agZAWXRZAb1groY6gZLLLlJhGe9FdUEVmAz
6tNzA1+I/EBcEeV5FDsmW4NmU2oFo5q4Mv+DPGuN9GCKGTmAsEbmZaMH8IMfuAPYvgenv8h3WJwM
sAoyvPhjHL6gLSM181qQY+VkRczPq4YRRAHO6ZFAK/MxUh4xf4IblfggQpKnyCkxK6gutxWfDjjH
/Av8GpvT5GBO7Nmznrd7NJDrh/ckKb9CwzDkvFbNvqqfXNDhn9TbdmsIlzLDhRS51MvK4vLNv8aV
lVBjVa5HZIMsDaF9vxV1gznRiE3nPAdqXtr1uUvGGr5+N+yIMRt3xsTiT5fWrI+kCS6NidffXBZL
t9bE2uLKG0wcSSmBVwnP9cWCbfFy6LGByjRFjKsLG9+kAxXe7QYW+IquAGjBjo8mUGp4j2/PiF/M
h81m+z4WJ+7RKy7vg3KZXm0r2o7Wu4NWK26R7hbgSxoNyasHCuiWoqOARrcgaKP9facT1QME/V5G
8azUynY1O14L+1BDc7aBvVdyc+qA3yZ+wrrc0ZzitmIK6ZnmIdkG7I714PJPoFgGx89TssDCohU2
LD8SzhWnFNCS1PeptvJwVuR3glxaviTXHdNdBiTq2z9xRE8DdDa1sWQD6Sx06F72ObedSYsavHJb
WM3JnpaBIi8q0djqCuQtkL17WgrRxgJapJW2B5+zGDQh9bh4upIYidduqsqHjqHHEV5Dye6vL95Y
ePPmWjWoNduDeqMZdiMR3gvhMBYNOGuaD8XPe814oyc2G8B39GBpOyDPh3xWWt1XdGe79PorkuXI
9mvXBk5GzstiBvvi6tWx5bGMGcHuNTMYtMW4dp0u8vj2FB2rksccC8x0zCEx20V5eWpqJsNz2V2Q
/6yWi1emiwD+0uxseSbDU9y9wf8srM5Ml0pTGZ7xLvX6OXRB7ACftcDDjNfqrZ/3JgAu16NmvNOd
EINW595mbpfeF8wskEMT8BKE5TqVRLFaQtV9Rw1g8QxDeff4/0CKcvJLPLNJ/ZoYBrx8rd3ebEa7
VKOwSQ9hJ+5Rt/Ilm7DTm/Dn4QOvVEYu5u7x39Ou+QgNuLoRaruvvb4wIbau8ffcLrKxsIv5kYbs
PuF3u7Mt9REfACj2cyZshc2HUBKm+XeEK8aCb19Nihqkn3ldnBozH/ro/dMKN6MutboMZFni1nq7
ZdM7Z59JqscEzPsCBxjRo6yzNYDQ9rtiDP8Hp46kT85+53so9vfzNim+1LsEEROET000gDfmva5U
qmJcqrqRPX7MZwvdFUgV1MGEvvNOEDO61c5lNgZxs75OzeotZk5lYHTEPSTK2XEDKyDY9bZQ9GZX
hPeBAboxtjsm8jviXjXI3gvEWLZUrd4Tj+gEFtmpvTEfLHWQWXQ/DuSRikqwo21RPhJjvcnzhQuT
k2Py4c6dSq8T1qLK3buTk5tjXs1dAeJLBwcz9g4wh3Sei3l5YjEAe+qgRwK9vh12El/lvMbUDEo0
gx7e7QKz57bWipRPCTIp+V6yMXNy9hI1nYtn4ka2zQHrdWAxK8ySSCZmeyfZrP1CIQzeN2TiXme9
FT3ob7U7esnPi+Xl5fZiRQT1qBEOmn0Bx7PodDpF0au1OxEAqnUvKJC4w5asqCEl5AO0AoRiox48
Tr6S0gsJaxPq7PWsgdn07OSDAsOtI+jmWPS2QARk408U74QajESyHYBwiPrDLN/6Ap5psGRL5Bok
a9DmlK/kXG3/EPzbvA+8Is4SigTOF8T68bhanhPx1Vs34L8XL+a8ynK1x7MxdbETh0GOW8yOxxdL
uVGFoU8ozD2nlN7L+PWoaJXnPmwg0Pc5nIjWLOCYxCuAbhMwrkQVxmocighwKIkCyMgOGdbemMIi
WjRWiQImjWcYrNWkjogGE1xAEIEsVjqPj3tz/LR5/5VXxIU9rQfCytKynG1eHMOZr0hWYfNOQk/7
5ppvR5nuAcX7lG6Jj4yAg8peHxXhwJSXlO8pY75DuulGOfmXqG5HPqHgmIXAuAGy98PWOoBO/ST/
KHhAcrRJ+w8mev6C2CPRjA6Qyd7D3mStGfZ6aEYzKbF4Mm5QXZcrDjI5BjIr0hnWxAYheCROT3ha
6wlLXGPzPrpD5fsHdi3jfQR1q7Q48LsPv8qBJnUBb0UgoU3AN0AP2EYwBawC/+XNCf/u4TynAhZu
6vEmgZzkyVaPLc8qYmPQe7jRfqDfKGPGQ2PmS7p8vdRLy3o90fBneW0l7zCDko4RFKBPcREIBlDk
i/14O6pOwb9oxVktMd4t2PDUp8IifES9gntOlMqX3i7QYU1uXuudwUYzrq2jOkzTSEWCJOTG2E/S
bEfchkDJzv2NmDxNZTGZY5uhkq7c6zTjPlSfaE8EhQCOWEmESnPx1er0HJEg7KB9J74rrooi0jf6
PS/KMzOJ5rhoidwlZVl+KLlP5Uv6cb6Kiq6RLZWKRTzI2nfKVHx2Wj9dpbZGV569oovDY3nmlL4u
le2+SrN2X1Ol0XWvlO2uSrOXTyl+GYuP6/KXGSjy6UrOqU3kz8ES3qEaTzrVbAkOjU4LiFvnlckL
QOg24n4Pn85fmNzTqh58CRtwM4IVuuvgqtRtyAKw36bKyRIJRIUa0KnckcAqj7Qn0m4cqFdlLwqo
8AEbFA1XSBIt/gAVFMAL/K/Sp+UjktvQFyVzPtUi6Cx2RWLcMk/KTYioVe+0YxQhF7Zb0btx+JPX
Jn8Sd6PXBmG3PpE0pSpk7EODhNpDJfL+WapZpBTMFOWITT3ZOgWVyhVb9idNrRb4J4ZM6wXzOEj5
LJMkVtjIy2/WMkhl94tChjxz13c6rXUKQKDPTXoCzFHn3383vvC+Vz2Z9X0pfRb03a004bTtyLRw
/5gORzb1fEFmW2zo+gXZ2fyaVuHPBVuh+UDMkHxj8J7YVzzSZeAE0o1Kxt1+ZVXpb8NeGN++14+2
O6pU4afyD1gVrzRp0BT3C3UDS70m9X/nYT9Ev0AFoMc0kybeM9e1RZ6UdSf1O0vHANjfMrrY4HO3
TEH35asV4fCclyPGjQnMuJ6Bhg3rRpu9yBmx4XFI6YprbIIovEemh/Iem28ipcOBNqfgc1EaM/NC
+/Zxj6VjfK8AfEffTKIZbYa1h/K23SphTiSQ0/N51JpSScMiaw2gveq69A+9OePfzWtoeFK9puUn
KnYqzEj3LdHBHgQIPTkxgypm0kGi0TGjFqJukMlsx5vdMHWTsfjA1r82l0rviVMdG9u9c24h/7Mw
/y4c1et3L+xesJ8LF/N30y4vGS5abLMBGqTcItwxfQLTnmUDWVlwlGqezfEeA2nWJuxsIgItVNLc
R3xOlvgqZfPNLgQpOnyPRnmT4pHz3JBJxXLymz4D40aLwSznBmcgcKzdEF6W+Z1DvOFzp9uuwdcp
/irPgT2bNHpjaBl0bcY78H38kYWieVTnY5tS+AZ+G+UUke8PWh2PMZSMHfB1k7LKGDHk49lbNyZE
J0dcAC6N+3Yezu1HzLdlZyZEOCGCCnJuzEaHwFzsGfEU2bk+Ilh4f1Pc30T9hyNe1drb22GrjuPI
9oU1vPL8D0o4AXhL0jEiTiuwjsfkXLTSokxKi9oApl2vAHYa9kdrX/ZGMcaLwBmPF98u7BJ7vFui
n1fKb+Pl6NuFnKURyVn6D4Q8rkhgbmn4EQVUdRcgd7gj8SSIehIPZTXZoiSq1K1Pk2TPBCxnjyUP
jj8a+yfryKV7zjIbiCsZVEb6Mk4Y7HxFRllMofJGAEOS/oL2pLaBfurvUdS6w8gMWU7BdY3mUtnz
KAXI8p6E3wCmDgNyxmBjj/R6tCtJoSeb6AVzp2GHXHNkNGE3taLmevve8J2vaGNLrQYNGAQlVCk5
OO1jvaGajLiduLUp8kuqeL4GfED+J2JKqJvplG3jkN2hDairbK8BnKEKXaLPkHrU68sZStvCPakc
IJsovO1yraRyhqoHxIwc0m0H2wJKg3bmj39JNNn2CaqIrG8kFSTptcs5sU2XdGm0dYFyXGmvas0o
bKmXaCVJzxb/VdE6T69pf5EQtWSrrDiWeCWBEUg98EXSBOccOqjghuhXLerX23Er3h5sW4DFUEGA
3fwU5BwiO+BePVsiu3iC9pLQopSWZMlpbNNdtXklxfDQYcefkHXrofYus8322c3xV8r0E9r8Qjpm
2ONH1RhOL58HEh518agVmngFQWLwku7WBt2myPcaN0V+W8wWRZY0btkBYHk7bfktmuARRPuPTpOh
/gKnqTnenlTqDtyJ53pR1LqTLd69eDFFh2n/yTO1OBFOTN4pvD15dzKpT/WmP47H7cXi1Wp5ZgY7
C0F4dx6n3Mdp93EGHuerJfNwtTpVlqrUoV2TBiwB2Pn0neVvE/8PiOb4/RoI++JqagO5U1uQEhLS
tU0k/nLbJE88/4/PipQxzw/f8qOY1IRgciYLa0PzUhjS1GHb1CIdJPi30Y3Ce6Kc+t0yAbH/mFIf
utoNkR1IWYyk+WfKZeeILAosx2ypYSZV83i2hdFVmGYY/5dPgkS/3lCc2zHnQS6zPXvirEqp66wP
HX+VPOdmeykqFvkkS1ubeFqhHdhc/BMtruKauhNL4KucpZ6QkQdT0GzeP44SWyC5aXTZ5H7Rd2Sm
vSCLh3myXYYa+SsQASfVjYuuBkRo6GudbzkAX8uKUsAQ0WwIyEvM1Q4zpVbCiOQmWNWsASh1zoKP
SGt3TL6T8FiahHJIGs9h4Zy68kkUezsIVG8ieDuQ7F8V9h5eMlhdPJJNmDeLt65/uz5kG4qAev5S
86RTQeZLYwSGcdUcGGCHUpT5eMqIYwlESKqYA3F5rIptkQ5VflCek7ooRXPazXp1iIk6C8nt7j2j
3crXlUmUweJT9VxdZNewneBshmT4OQFbnDPjWHvQBwZ3vdcHhn04aWaU/koyKUNo8OgAF2NCccVy
/JMwBnI1Cby5GrWcI0B9KEnIC2lIeGDiAH9kPEutkAcHJ79lGzi8MxbH/2g8bWCQB8qmTnlVGF2v
47h73tb2SR9OGyk+tcLKHLGHDVJ7VqV8TRT8Y/aFmRAE1y9Rc+c64vKh8ELHZ2AHXCPjKVkVOVIp
PljSKqEvSquAfMmDWynJPIhbDSH/0uk0H2rqwreGugVaGWlnKWmxVutao0EBssM2pvqt7BYGlrrQ
ivvACZwbOgPVasqmt6dFL2AuqZRS9ZKo4A5ITq8BXFBvS7dR2wpbm4bYMmnuDZp92/qUdmDe7Eiz
K1P2ozV5bonmX/SMJb0lSzuqkxsbQOiUYPVKI7kUyt7VQRDz2aziHKmgtVLVvG7EMNwEU5KGS67Z
rvobymdQFKn3ne1uxZrgC3tSvKddyvMOn9OX2nhNdSQpiYold/xYMAlNjMm78cM/l5tkFnaY6K1D
aekoGci6TiQGnhJ9ITnnZ6wvsvSBlvWxcxK4e1UjVcYMn1ExFbGtY+RbE4skBf97CjSCEPpCJFaS
vTEongIySSaePRJlvI74SorLz91gz9atvxOJRN2t2YYNBWveKVswZZcZv+skHCS5SaFB7swZp130
GHkspjHOSKpyTpQQ4ADJ6M7cF3fjNhC6h+vhThg32b4ii/7KOEpyvE1yqHj+2vcYaIBCywcciWXf
ldMfyUhHfrTMdhAwqqpUpEi1I5S1FPs5m8hj50Tl8EeClklVn2nWvtYI+AhPMQdLj1jCdsjK3Ctd
MPRUiUpXkqJN9MaQYuejVS1DuiIK/C6qSRku6aTc6MEfrfxsfenW6hq6Ya+uLS6v37z9GkWeGSaU
DyekTogPSUSXlnem89ZtX1rgEGZp1LwSHXqOaHgnqVkfkmotgnfyCa6IFXABI/f5vBwzR3gvzb7f
jzHGDgVAQ4jBkNeBffsvx3+iaA9/Ov67wph4O1UM57E8UdIm2Rge0JStWPIU2ON4H3jCP9A8tYkA
mkFrywEiySCo/w7vfnlS1hXpoWyKGliUFyujhqXIFSr/pId3AgrcLEHuGQc/TUvnURnai5AqvUZv
9aZQnn3s1UeufPcGG+177X6+D9KNFaOV/VJ6k80Q3X114G2TQEJFfUU9/hbyofm8iFtADGCfjF6o
MZSSnME699n/Thg8wVLME2m7f5C0BPGMOV3FyjCVBP7dSbDlQDO0pJNQdMfqfPyj7T/P0gjH5Do0
QRid4JEKfxvNQW8LUPe/ksZsX94MWaFh7ZAC2LQ6b7XwIT2JjlDpDI2iJLURUlRgHJvh01gEdi37
dC/KytYEopVmfvL0sQCUIP7aCP60xtNbRI13hzT20pEzod9Oa5xdRbOdIY0m9WWJEymF+po7MUnb
rVsxt/tsb3KqLEx77jA803aGW1Liw+tk37rTHaQ+/E29dKxVi3Lamtim3XI3WWGKk7A0VvOEU0qT
BbxSDeQwM2ZTwox5zLno3PcYOgojZZAWQ82JPDUxltxnuEn4AjhjECKrmRqLYWFvDMWysCKJIjgo
D0SgTO4w5HydGBjEgu6T/smfrObZCFgGAtICqFTYiACNoiS/hjG6pSWPpBA6aquMKKhNdSfkmuSU
7fzx5yQO6cBQlr4VnalJReLGvWUfE8vkywk4XVAj+j2r5n9L19cOXGT87a/YShfa/q0Mg6YDib9I
2KF9oaNRWaFoP5Jq9Kcc45f8WCgABx2fH9BB+pRDlBVs9ae0SYZf7LNTh+dH08Q5WTLUoFXrY+i+
e9HD8c7ENloF9wYb45Nvw/7MTk6IIEBDDc3KdUSwG4hti59DZ0QM+oUWHgsrr72FBqGucMv7szqe
nSLbfQVD9i/gd0SNAvGqyE4LEAGmoENeQesOUxGY8RiNedGrQFv0ZuNqNeAKQU7VTPELAITv36GZ
0pAmJJbcVZpaXdhM79aNYbMppcym5M2mjLMpnTKb8recDZaVS8uOC3RFyAY2aG2uvgXowEAvmFDB
z1zOna9q7tx4EjpIzxFwOa2bZpJYR+FMgsNuXP/Qdu4GrKitLgXONudN342228oahS/T9Du+Qysl
CQIRu3WSv1Wzypj++B+IDlGQN+XCwPwrbWoMtMyG84u3bi+CHKxYUJvF+HjCinnDdoRGhSocTwri
nbXQfmDTZYwnPG6FnaZ2jogJ+ZD++wFx+Ac61FNOKk0cw2KkJF8Qa/REBYiXgdcpJxDRqadkK7PP
psKSl06cGYWMTXYtoz4BKIv0X9sZpjkUEZRREswlBVaU6LANeTD7Bp70iQ8fm+OVxoNcMXa5iQvB
jaUfyZ7rbTgkWu0+agB6/cDYDxbt0BpUyw8Molqn+wk/8gYNSFkfolGkhA/pIDR4JGy8E6uUckNm
pFsJC6lWpGO1KHWH6ePbFXQPN8fD4CObevwWw0iuh15OathaT1SmnBd4tvBG2Rc/jqJW1IctrKL6
6yBarsYBdljF0UHZ2Q+9qOFSqydvDF6Q9HGUCFlPKQQy553wHfZJbfmd0xlNdsoczEpuTRUL+iCv
PPPpCD/5NGPxQOT74gGEreMckw6iJCsKzZBYh7CQD8JaX3QHzWgCsAiWO9zoRa3+hCirEoMWSJAY
+YVKCSBm/a24p1VUhQy+XudAu2ZpMT0jEvkO18JNZy/rlFJzuYiDtQLL/LKLl50VdknCFdYsQC9q
4vE/Rcc/PMNka/ckQ4DRHOrw2kjRUKDekeHyUIvGLdaBo+CIdhzKTtDbTSz42psLK9etomgqioX5
/a3FNSycuIJ19m2vW6uOwzAF+v40uu1tMQknKL6oiICeQbwOBBWp0mn3Kv6nQicbvMy5h2P0oBPV
YBGqnS6X6OKRJH2o5NmUctzzCQ513ME141ZUzbqn9ybxSZYf7cXJCT5rsbQ7Gir6jpD8FH2f45ci
a79MHMj4FkekppMDLBu06p6xBlEVLA4Dh8L1DnICwLnAb7LOAT4EQYZQJCYBuC7jYXWncHfYD7Y6
Ap4MazPsqD7zGPX+BEI2OzOMo/CGtWkN69KQYeEzrbPpt9+2+kTEsnulcrP++LKX6A36vwbDxoXc
R7zZsiCZdikvS5H/Om4ZYrSIBgTSo0ldep+jhUHXplwmqY7WUo+1+QWZ8PsGliiLvmqFznlkKdEP
jUoRaB7gKgfUR6EGBZ0P7eAoKmrk0fFzTxO7xxQoavUG3f9QAyOklwQwrNcF0yt9VpUDTUTTGcLE
FFx9ddIVgHSjH0gt2RMpcqkRQA+pcGO2VMPt/hZeqFYcpYs7EOJMy+TNyvSXzxAanA1U1ZunmKfB
ILP9suAgHcpexmKT9aAb5F+33dusZgF/G7DjMOdglXtQjIxWKEDzDeT78F/MrxtIpkahhw4ERKDO
QrN4jYMZZ0V+SleSVqukIhdj8kJH6pXUCFxHj5LCCDMMXY5HIx9l+3q1cQiwd+XXnDcat5I7KH/F
ZWYwYlJ+JfXSqHgh/zTjmW9cno5kEJYjk01DmigbSwodrcZETFehnyfY5v0xPX2cGrzs+PmEMomw
FeE5yTjJTD0yMM3nJx/LHBgJ9QRSxwn2YXuOvJj1VWdkozuBpJEGjnvfkyyEDFL3pVGxfm0FOuCE
Vuzc+EzfftDAJpIB5E9MHiznghDN/+1Jc5SdA50djMjLExktexxjoBUrSlMMLOwH8s7RCRv+grLN
0LXpE93KkfLzS1HrcJai95T5nvJTUGuG8bDt+XxC9n1qPgnbZ0r1dOjMCmPTSXtHqaZ/9s2zXCFj
uCwKw3w5Y9grDHk8LGTftwvTF2Q28Q5IBnZhqqE1zabjJN3jc0VYPCEHooCDXGQ7Q8mU7K3ReMnu
mBy/dHe0sUn6OOJw+p5rKqKstYqs39PpBnUSH3nhnriMrRgpCvD28bEM4+9fcj1z7axS3GMfC7rY
+Fo6M5I7zPEBSWyktZQZgUmFMH5jAQPwr+UIo0jDeOgISXRBbCI1ULwq12jkQyvcDU9MhjqDjvyE
CGaDWTLgY1+TmjnvbLfXYHGaODyZ1Op0yU2oLAia+jgx3IBE/XNahMcPeMpfWtEvVFg+nougCFZ2
SqKCFBIbTZCbTbQs41ZWa7da/S6cHSP8bIoad1uIu94Gs3epvRHposQ0n7+Olx3Zlt+PdTGiuyNc
7m1FzSZzqPSzSok18VpN6p1TQg/ui2s3lyasZNF04+qhKDn1PiUN1+8FB4VUTt0YrMaxR1leuk6I
JzEgcz5hagSt/B08fUFWCuS1rrLwyNtw1JVxo88Fa75V/BKZ8ZzHaPsYUxK8TzhzgbYf/NqcA4UM
8ARa0JaakeFGBWnKqwuBvrflEK289SxDHG2d/lu1oxVuUdxq6XWsdqFj2J/qXl5Ak6F9mSYGamqT
cTzdcRfKwchY5fZNJuH3B8a460vo9b3jF9IvR1lZntgZQ1kXinRQhWJH+KdFqxyRkrQgdVRkJSN3
gXKEv+RHXpDFSp5aQycJGqfMdmMXX7khXlkDvkwuAkfhfG2I5SQ3akX9xJdk3V4j63aO6Em+HWXO
lutfYvaROAFHOgPfZE+yy4LlZm294EJaeyguXeWYoplMP+zdW8dQoqNjMKucXjqetZcaSyZgTNG9
OUGFKcC/bsO/iSNvTJ0pjuP2KctgvyVOKji6Kduu2HI6sZvRJtyqJX1Y7vsWw0NaoBRYuyY6Jjzp
UVmZSUZgpNdcu7Nrx9o0U/TsTvbP2mTYjMNevt0aunZuJAmZJMUit2mtNRoaYkpc1Ql9X6Y5aZBi
GkvO8k/HHDQST9anXvVBK9GAP5pR1UF8B0aw3zXR4I0909AJOZb07uKFO9E64riFTW6iCB8vPWSk
8PwjK/u54Ly1ofivI/ZE8hJZhk6VjI/THAZ2TdkXJzq+rdokbqJIpw2VjsBaHy2UGIh8IH1kkZ4P
G42Vcc5gcjIFUGIEmKPvFDrh5OX7OD3+sRPWHZifQcdeJxOtTOr/4QVbNkmngqd02vtbE+fT7hoy
NsScOGl+fOBhXtzZmc1TBHndlm+tvJ9+Ui4t78y6SBTbtMJjlGEcTmbZk48TdQ1lkKFOXqq6TN65
Cz9JFzQamxOnzcjmrRSpI6B0/dbq8CZMftcEDvoT9fz/UaD3UZNzF6Gh3q786c45YS1tXcAiPUtR
vKS1X4+aqn10h+vm6UJmOMV8iR4uWID03N2Zn9e8pUWqVB4Biq+9HfV6oeWoQebUdH0oGRO+O7RZ
E6mftNiTkrlNPf5vvPEsb3tzBpvRHIpv/vWV3jfPCuSaRp0G9sRmrBb/q5mDrOU0TEfvM6aFn5ps
o8oJFLHSzhQzrMcL9hw8Rn3fAeSIoetLYslrlpHNHLTutdLst3V3n6UIXUY1jsEGadvtS3vOg5Nf
i8R6Y8irseTNue7j97AgMrmxZd8oZ0K8tL3iZWVKD+yqwpRuFNY5prtBFh3mvSonKYVO1KJ2BX1Z
78R1+Qt70A6kLCUmNS8SyXRdFSyoiPGB8L5pWFQgpyJ2pWpCvTD/7vrweEJ05OWLbq9l17nRc1vV
87b6M3sq7N7zIJUivGQpugrH6sfBzruAkdqnP5m7bCJqvo/zAap5MawxrOhH5D7tBD0nxyBHuuNM
GUe8GaQb4Av29+FQbs+luYg8PuAFjINktIL2MbRVxs8FGacd6hP4MCU+UtrRx6pWCubAsjKR26/Z
lMbSK9EuKDBoWe5AZ4nYMhJkSZ1SMd3AXAKVPI0XL7EfiNl08wsJe85zkPTp5qBhvBW/VFFNPVBr
F6UnsLmeELXwia4dSIz9m6WujNhIab+HW9GKF8bDsqzARkyvpebRqNNWUpUtJzu5L/RsPfuZYk54
SOvbypRkCUMAsKdKiklNmrWNbTeD//TuxZ11jt+isT2PL3t5sxt0yZ4Eg/HI0/VT4jlLukMVidBY
hTF0mtWgBRl6rcnMBYvOyAoOscDcw+lIlFQUyDKyA9QoJMvwkuPlo3vOuQTZ0IkcHH96d+2bs06e
VHKPHg09/yggJQ+pMDxahnJcdAE4yqbfVWxKIDEAs+PjvCQXAZdyqTYqEkTzdpccnMCKWed9GTk6
f20Nr7I74xpQtNr9GGPVjdv8kEuanYQmulW3GWuhz6FBRaqKkPsKEv4dfB+pvibzPf0hhUAqcmJl
kUHl3Px8Racq/pwjaEhLaDILPlCJUMjC0GEsgBD9WtoUckidX7G1FdoD6pwy7tmP4FERAiQZqmbL
9gJYUEyexqYNxSPZO01lEKfsMD9ZWFrjvDPONlLhEPP3hcyDgwWV+6362LLunm3iOpywyvCKI0hr
6iFCtrU+tUyeLL/3ubnnrL21LEeTwV10uOZnnO4q/Swx/v0fnHz4LQ+V+6J0+rEy4hBNPS7mjKP4
afTTP5DmRtYxJhLJtTD48z++ubS4tv6jN1fd7EV7SYot18/hNMSsDoJpziuOgplKzqG+JCsB52pL
OGi5wWR9Fu7rJAl3ZacRp0PBdctKTc00mg7ZRdJI/ekcxTCz25L+VB7FI4zoQDEjL0u1c56sd/oa
PT7+SsmTCe4Vr0RlBIszr4sYpw1WEWpeuUJSbjzTag1ZpfQtoOBtXweWtKjCCdas7BQOKNTBIe97
VFA2FV6ajN8170/OKyik0DQnkucTEy7F9Metdj0qyIHbma6kXOicn2Mp0tGw60w7Q1XadSYJJQfy
uh7VQqiCsxNNYTa82fUfeanuUMW3Tio+/n7t9YWlW9WVhZ+9tXTzxwvrS8uzmQyVIe1O0jyhEV0u
VipoatGoFfHXJdFo0I/LjrkCe13lF0TWdINBb7Idkf+5WFlce3PlFq+3vuRNr9JhrWRc207UTK/w
c3F95fYyZy7Rk7UtOyQH7oEnLeyudRsed2bJFq033E98DFcgn7ZYFas6H4tWlPGU8GWclJcspFW1
/KoaMk3TE+w58Q0wJpPvADgmH/UmCXAAM8CJSReIk3Odub0xx0Gf+1MBV83yp4RYJVM5Pahr4sbt
lZ8srFwX+Rg5lwV2pYc1GDrYlIPmvLh2+403ltaEvCf/lG9oYXuSiP8Re4P9WnpG0wU6yAd/tNwB
iVv4SmZB2vdCjsmkESdOFA4n13jBGY4MADV2AVjyftSF9ZGIdsNGtGBOGEDJIjyNOQyD6rRIgFNQ
y0t1PezVVpvt8U9LsOgfsy5kSPeeHn8g4XAt9QFPjIvOsUwqekR2M5/4jcMxrpZ4WDgOOt6/lrRI
xrlQodOfGfMeF8gWEt0ahdm7YsQeGKHbSunnhld7eBW1rOimQhavSiTHt2S9YpolvwRzRc9GK6Ok
TMUEfqddBB1kUqa4dLaWfNpo2aGdleQ5dJKB9F3pgnV6WE1dP2NTqaZvSYo1AoXY5sildsOxh2IS
668/9QAsF/pMxztmv8zXmm2k4ebKCC2WmuGgHolrGDBwUtuQ2Ud8GK/HiXR0S+smAycSAyhUb6OZ
YCIp4vWxTNiJC+1O1Apjzp036G/5z0X7RQ1GYT/H7V7Bf4fPmx3KIJ3BfHrOc895DDecx04z7AOr
se20Vm8Vhr3nx+0IuD961w5jkyWQSzhvUMnSw3deomsCQ9hCX9aOqkzAL4QxT0E/yV96buZRD9J6
1+u17cftWgfvDh889DpTQSN6Vkcb3biO06IXifH2MJlealsYX9Lu83qGUEBeiZq4kRJ1Epu51b5f
lSZJF1+xA/mc0/h1/dbq+hsLy6nB0f93O00IG1A6dpjaJ07eZduBUBOB/Cia+v7JZxwiQ5tPkBaI
LmufSitJ37/hS50o98CcO2aDyCzVKket9CjDmaP66r6V3IqjtO9yViv4p4Uxg3aLAXn3Oi3Ne7Ah
5bL30j4ATIRsQGikAVHdJO7baYM8tN6+VzUWli8T6Nlpm9oq/LzXbgU2G6ciQGMA6LIOAA2Dfev2
0rXF9TdXblqxoN1mkvycGTCQUAqhO5cI3iqZTVXS0W+YPIduRz6CcXD59qIYCzCF0TI5ZAcV8Wow
OrS0jCwdjKV3s2s1jCULusZYggfoJEKOpCR3gm7Ygk5Gn8DETlPlPTfmSFqCSDUuJ4VjGnw4FaQ2
0kt+s9ZSI6mNf07aSBccw8aCaFjneOnmUHHjo8uMa9BEPUiALu60iHsalorKAhg+zo2AEmBvF4ih
g9FuwkxTJvWyQvZTt8JWp+xD9Ye0N24NDDNt6ZGcfKYYeKIeeNQEPVT76JMqScHa2k0Zq+LBdtzr
VS0a8dP1N5ZWVxdX2XGVJ1BNzsgNsq6i/DK0x8c3oz75UgIQxVXVCiUgyQmKqg4f7lZLXnhDdget
D8tcWcaFx9o5Hdm3TiQRvtiUcY67yJbvVouJmMDqj6adnb6YjMNNgR7gKwxcggcpKTSez07BO4Cj
Cs0gKbLsHr5StA6okGgz4RTpDigZqBj/2C+Sw1Z0WmbyOEANxJwDCSxng8Jqccw7HSycq7d6LsLZ
G1p9TDlHXMLqor6Fxwnsd/D1NCwdAyijWkDmU/LX4i8wLZW1xFUljZVmi4VLVwql4nShOFmeEqWZ
qcJsqUBOPJPlspcvOOXM90ihk6c5nVC6wHKy5CSHvSe1MGO9XYwms7ubmv831ql1DWxsuDhfPQ4j
UdheZCp6Y2HppiqoGDi3b+IBOa8vUHBKwzI+jB1M8zOFTlSkSfg5JNikPK48PivRMMV0SIZ40O0m
Iz0kY0lgHSsmANqaoqN/qaJM9MjZ30oErBgmgyGnx/TBHX/rRmq0IIp3041+MYi7Uf1OtkTRdcgc
/OJFj56cNeZOPWo9TEbcoTxRHIwHCzjxdpIxjKhk0sH+nIx2g8RMDTrNlx2z1CJHKcPxDEt3bCL5
DEt2XK2a7MVpUX2ckmeIApSW6xiAgUwQ16mWinDGkVoD1oNne3dYAIFzqjKOrkoY4jZFT4BS56qB
bBJGhzmTRrbcIvZmuK99clkIYThhGNVNZB/VYE9Zv1SA2isth07baZx2SDXgxE94zWsVxJe5XKJz
E3vf2dH5TA5piOtrPVSqTA1a+92oiRFqR5eTqlXHppdESxnW1fFnti/EtO1uUrl6XgZhpIrGeZkD
JJE1wqGMhKYjMCZymh+R95eVLogCsbkhHE0DMnKjDHbvWttasdCGZGXW4RVleuZE6MYxawnGhki3
+tiRPuUyhl/CZqUzvKz+MKQurClhqMRZo8A7S8hen8+RbSFau+f5DlM43Y4MIGdwcHRua50F3Qak
l+naBd78qRM3pgHnhoVMNJWdoSbxOjVQ4pyJU4Qupl+yN/m+xgxgcNB/ulgcSzUhVLp+5eR/KM0m
ERs5YAH7MjrO45YfoLmR2Ve2gikx3E0eLee+5s9uzrvh8Emi20hApV626IHKyxb71iMJrFRNfxoW
K6nb8hofTgBHkazEiK3gyXZMjxSq5YfGJBYQ7/94vKO79hfrWIe7R3x7pjzFtUvYyYcpIyBLlhIZ
3oNUgTtT5QW2RqE+SCbVup3Qpj+ON7yEotAwpEWpVe14oH1z5FjnjFvGAEYOGzjMWjDS5/gPZL1I
Maalvw7eeTEEjtjJa19Hf7fDHhgTR0IwcrAVMtvwAd/L4bbh8BOHAgPIyuDAH7CrlBO9r5AhgQ0n
hhzQFXrUsRNm5OPttdvV8nSZnt5cXl1bWVx4A4MpyGyIVwr0v4C+y+wSxnAAJLb1OjActT59v/2T
W4sr0vYVPWIorlYmg6XsGwllEeG2KC8mMmRDloxT+M2/HjvRtr2o6+g4weZjTkG1N9GlAc0/vLSJ
dLf5S7ogfs7BRb2UMDgaGWfwK1ZQKze5X/K9M8cNjzv5Bh44ThY/4+6nbG1SohWSBbmxhzvEEffb
eOb3au1OVCDgcaz9e9FDc1mjQpyGaONCkcacBXSCjSWkCSJBqeJEWK93q+P0fbQ0gQVdLjMhH8yh
djo94Cemtkc5QYwUFGh0ZxQVONzV6cKCVwNGyHFL+VFmPIAWcOij0n5gGxyQSy4BBxhFsOiwXOdQ
ew7/jkuAajGCcgGjTILM9zn9EZkHHcbULpnLJSchEwRDfxNCL5gVjLWCzXkR4XToRRFgropmXLN0
pXtKN0EJSwHrVMQ1F/FI3YsbmgOTOFiXYuyTlWX1wGwlDMYhKAV2rGlVHMMyElIZXa80F8Y46co3
1I65xZ79bLrF7rgyVL4XNN06jmxOOpGf19mUSSZdbkw0CLA1JiS0oYoTRZtqVlFcDTmpNBwBNgxE
6mhXsKVAkksVyxsju1BTULrZTrPTvMOgBXSKtjv9hxLGSQGSB5wd55wjlhW7QphEq696NqjcC1sL
pXZjacUZKuPj+K/I67600hLW9/+SwWpVthQ82oC5OdAhnV7I4xBDHyXC1SYSasUdMsWgpf1IxpOQ
eTukyfFXottnTqCng1r/bxTHkxxesG0TlElj134ipq2M8nakfAMd7My57tFyDJYheuLsxpGwO2hU
98Ji6gBoBiX89HAU9yHhiCCbU7qxMTwYWhcv7rEKgilD62JxD8NNoNUX4QTsT46QqtwfVVBd5Vct
X7wvLa2eJm2tnnEChsckeshQZjImFR13yvmKfbSk+ZG7cTPnPVMjHYwLT9kDN6EI225qOqFNumRM
8/fTU0XpcCDsDSUji+BvFRNEhhjHnR/W253+OivA7dAqSu5AXbaUN/zbTPzkyyT+vqFYUKgHHUk0
RidNIAqRTMdgkIav0nIGYUwS15QxSpzgkSVHzKBYjxswaEKu7LRU9CkV+cwcFtcJbw2EfORVJtKq
RXKvuHDn3EL+Z2H+3WL+ynrhIvlYcB3HsUJWooZPA593VH1bMPonmjXuoVkUqFFKoaBLJ7MoeF2M
XCxnjWwgJFfKPrgU3fapBznflZJ1N9rtvqRGydDY1gnFXCyWJk6oH25uajJ2hopBVgsnCexAbqSa
JG4Y/lG4zHIunRSqGjg6PFh5cCnVGZj4MwkIk5MSPVE/IimPzTGl9s3X4uko7Mp2XDlPHtlpGRQ1
s5kPWwGSkHushJBqqGywm+DgHMxMMeI1DQypP4bHQtoBb7a+rdQ4I7ujECKplOTb/yRCJDejg0HJ
8Q3Zl4muZY+kw7NLjxrC6SPQzE2/PaAQnlpSpsjjCOdaM4y3TwlyPvyst+2wTNvpDpvJwOyuDGeT
BmYccfcmBk42GZyJTtNQn1f0T0ndcbKuxJioCWN0htAJu/049M3DJXmyYrt77cHm/BfDPSqR+muX
xaDAvDK+2lEyG5IKjqHCmUp38K9d7QwF/EMGkvroGXVke9DtfT/0bgTNU2Hz08ieRRYS9XBwp9I7
cvfza/JHZRn1iwdCyZEqyj8thO8PR049bvAT1B76WXQ0WJQqJ8lHA6OGyqvpSVJhWT70pChWYZZV
Vc348SvZqBeoEr9ZuRVLalNaUp1WYElOzt9pJLyfeqqevq+59TTc5ha+P6Tim+9vc5Miq8pCeqWH
63BpPlQpOSEdoz79vOJaQ47xERuAEVm1xgvknHMvtyOshqQk9M+uD5nrAyHJDLrOqTCRv9VhlpCG
OJqFF4S02s4VA758rfXAVvSr9GBAFF1Uu8V+RN2QWtjclByo+EDsWk/Uz45kynkmKDYiiE3a617d
YXKgZzsaqQ7EqJUnjxV3cyDVIqSD91OsvOy5NpLMf39b4WyokGa2iJyCw8xIwQWFHt9xFJgnbS/o
e44qlien9ClVDLcmU2j7NoaatquZY2D0749pSol84fTk8Eg00W/NHaV6yRK3JCmwsiLQGXrOGUos
iRER6kZjTiUlNwbGRMENUXKZDs10+fm+/0PwrJpjTOwlJqwJ/P12mkb31vEMasYUxuQ0hR4t2re6
qLdu39Txaq2nQZxkMvqXV5kYaVwmNOQFNOs3SjaXBsnqNt9S/CTYdDdfl1d6LMkgpd7syvDP1t2u
pthYwrkwx6hwLwVXb59YmykFD6Gs3RrFUtg86zxsofe0LO7uhDRLeVaI2bHuJMQS99YY1O1zGarR
jqmXxhjS3bMmSmeRvYBl+MxYMByqu0QZwMaLsyQDrStt6mEizYDP3WrGwso17/IfHyT8XU5XRBpx
6mUPbodap4mAp0meHvvsXiEOESbSV/44Lb9JIjCMd0v0cap2z0IEvZccKee7EWJpt/CXIsTJLRxy
HGqPHmgHEIPMQ5EFNkS6DUSmdz/srGPmdxQPYxN7vNcPWQ+4fa8fbSuTsAKGvsSShZ/KvwRK9bth
R4zpyE3UTDAmFn+6tMYq4w76s3NzKkt1AZsMTPGkBu8f/et+1ub96ljFJD/gOeVP/pYCFHEc1/e0
TuDQu3gQaVFjlSe5zlAWb4fdh66hWQ+Nl+r6ddmzRk7LFsYXd71OM+6PB3BkOdmrBZxa1xZXV8XK
4urawspaMAFIGjXrfEvt3grrK/n4apUaHWa9uxM2B1HvToDjDmR7d+K7d6vB2/A/vO43BcppJZwW
3et0u22YO9UIFKxESvOmkIadcPow7U++gzVeXR9furHrQGlXQmlXQilXnfRTnbZ7Vb7lzxYngipa
SMhR9AYbvX4XX5cmoFS+lLtbNe/gzUU0mxhi3s03IqMsgM+8KJ2qvx5zoldNLEGyHt3JwJapBnpK
d+fk6579unN3yLoZE+CUXTdv7Ts7zJl8lVYHz1fijYhydNt2qBGjbufIjXiRqwzN4Nz+kDdvMsbx
oUkV+iUdr59weNGvJPv0Pt0DpyVXH5UdneyE3qd4Y5QXhTe4HrUJRqVMoQ1/BTTIKWeuZM5WkGLt
yrLpReCI6AE93gZCP2i14tamd9puDOJmHYPj1KIhLchWVHztdT6OUw5tLCHtuoc0QyrdPowjgoL3
UpowwQ9/vHTz5vqNmwuvpaumTX+NhhaDhvTKPfeSQjPNnY45PHJHjhz/LMsFmoil5FI6rpSRjgIF
KZ/QRYcCoJOujO3nUls6C3y9WfLEAETD67hci7ZqtEuTfSO+YJMBY96SlsBBUml5HevExdK0Oae0
Ofp0k1b4Vmx8FRrE8v6mSMuU/0EFyLGzU41xRlsVY2PPDf4v3aH9SIY0ikdlk+okxShGhjemizR1
SqcxxlbZ6vC5Je7sBKn0kPX8Dc8qOTVldUhhvYfPUsXIDgYYIqwiskUrjLhamF29CrvGSZwEcNNu
WpDnc2bjWpPz0HRUbkFXX6nTubvhc6HdilCtq+iOkmWXhjKetO/Yxm/Hm12MZUfMJjGxZskS8ve4
hbNoUKh02PxvVY2CXpTpDZZLqeSwEVzfeSWbShYr++WGdCA5E25aPshG7U9l881pyDtGhfZ2oDsG
jztPVRBQBihvlUcu3ZwYtYkrOiqBu5aOmgFzCbsDP+PQhkfKJ9qB6GQi3R9NnKpwGJYs4eTjlDDk
w0M0DWVHhpgg2eGTWP7/dKja3ygn1OWp0lGcJXYcr9Ih3TY8VVzVE7NgmCAnEZ3fCTLD3vropu+b
JMeYDhlOiDFfaiGT2Y44ZxLvDgvMkJ1M+JuxoBN3JtoTQQH5cJtDnmbuGDtoA7MrrsIpBJuffs+L
8syM09zeGJxukpGKOEWPHwbu+uJbS7CthsaAsxyAHeNqdgpFo92pNId0RZDRMd05wq2K07LisO8z
Iz3dszNyiv4k9JR767R0QDO/w6T14HhMRTjsPJ9++ADH55TMdww/p83PGTwb+dhx8k6fCTPS6j6S
6JEtfTf0sIdT5uGMM3u2CyQJ/z8fNpv0L6XiSR8NTHJezhdW5RxZ2NO6B9YrfSYHaU1wsITS3YsX
/a/DF5ZtWJGxT+TbqiCHYnFsPKeK5h4opbl0xZAqJzcxScXweKYCEvT00hbb55Yvp1dAqKZ2gcnp
htdI7wbqDOsGFy21n5tLq0NmznXSe8JaflcysLWzJL1OVBudA80HqEp9glgnx+vkRkkA1K6gB5tS
xQDUqkFIPbwbC6B+pWRX7vzjBlCbriGvUgKiK06jt/FFHwliyVjspvBSuw4rFCQPZdOEaiGlAbc+
pwPBy32tL1CRqfg2/Jfk70OJusj0WSqY2Qr65NPjF1JeUbeBFZ3BynPMxbM7nxQLKAuvMRPUl/Vs
K+4wC/aViGNniOmTX7CV/IHjjaTYiD9z+lb0jPjJwi2ZEPVDKvmM+G3kLj4pqAVE7Gcs1jIgPVH2
bGkJAkJEkyKTTs2J+2Grmp2eExyFQmpBpDEuaZH5DCpkqRXWI7NmuD3oQn+cPAHXBjfXnE6MYL7K
k8kur+8R7ZZ6g+1qdry3FZZnZuE3p0ywmhlpRQcjBRTXgTcC449oWleGlsYOF6vw9wJ9twJipdhb
Sjd1YnYRzP5VtLx6i3ro0A9T8XBb3znXo0Y4aPatG2YrsLVOILy8svTWwtqidQWK4eHuY4JgK6Uq
/hk99Q4mqAxUVSdihrTngTe09EGWYwe4EYgag1atH7dbojXY3oi6yL2JMKdPa3gM5Wkt+Yzx8fBO
6e4FWLGL4Z3y3Zz8NaV/Td/19Ma6C2lr0knVkbLLk+Xu3nG83YNEDWQV1BUnh4Agv6ycUZtKT2/+
aDU2SsmdpsbHv5ZU40uQT7TQnWzyzp1KrwOtV+7evTiZ9P/Cc17yNy2pHJZwxerA2iBwJxG4G3Di
wHNVrgKCGD364nfpbfmd8alynsDtDdd9SjgR4p9mu1RfwPx73XSAInAf49hJtRoE4lUxhZ6F1OlZ
ZhY3xrGdq1U5aI6zOV+VM+PHq/LpoiyUEsKEl5baqsKgpsoINIk5gcpLXCKElC9L5cv26yGBq4ZE
gOE2sn64krFUCpN6hSrVVUBVNf2Qu1ftevxmYZ+2f7HJG/MdMmxY4h6XHhPk8LxwTatcd1Y6U8hB
dcJyWO3W5tBFim+mX3CwizQDOXr4VPkxH5DDlCuQaqv2RwnzLEkQAxWAuQoYNZcopWKiUdhldnYy
rH0RqmA1aD2s9QdhE/1RvaU9x18wflrY6t/JFu+mFErsCQKYPBsFrDx0Yjwy0c0U3xDhBYBzYYYx
+o5m3XwFCaSikom7Oy/ojg6cYzxbpRuOftBesokBxPxP0muWo8dwSThNECQUEqbf9b1k61EzgkIE
NCpvbo+8+y4W0bq6Pa3hpH+p7YtFJfWkmxcPww0T+wkjeDCCjwjfUcQAHVagDry7GmbCkxqIQweW
UF0llSeJGBzJDIxsjmnyCqcY7wy3PEtwAdrMTI4pSV8kiwdNhXF33SsepNWQXJ3DoLiRQGQqV1Rm
pcS1kQFfgUuW6bcPKKu9NX/KoCCj2aTktNdOM4fGClUHDnksbiysrt1aWCtkrOlJDY+231y6sVpF
HYZtx9lpN+PaQxT3BGa3cIwzkOnj7yi0KInQyq7tS99WebpUUU5ZErDpVp0YetUE2YbPMOqwdm+I
Cbb5nr/OfoVkdpgSkbuSjLiKg+aFlElmyK6JJ8F3g4rfZ9rWJ3omxUMM5ooMvxbe6AUrs2AXr0sC
OM2cOMi9VQ9A+A6BEVgxhMkpBT8kmeR7catelREmzIqoQ5G7cyI6BUO23osUKUpGCE6Rf1hAyi6t
LvOVhx+xxJE1fYzCMRMuXb26ePtGhmaWwV+qAorEBi5SRlbIMpfE0EaLySHu9ppqFes4rSrvXloR
s1xzHF8X8cORuekiwK5iL6kPaxiCkrusKkWr7+5OBJNydo1V1HIZV0Wz43y/SE+qC7S1h4kGZAbV
rlmWKsMbVPjDLQXJmRWdRnB11E7WVtaPlH/uypskeMrJqgjc2rQxHbnspN1Wyme2NHjChIoyUwKZ
w5SWFK6AjfiAlVKBYJyS+yrkGKoKUlTxRCbJPAGNH55wOKWvpAWDnWhkn24tdKyf1DCawzxfk5Kl
sn7tn03EdNtVAqdpxJM8lRejXKERF+NpzdscMROGpNWuNe7EzTlOpEcTkahEE0kjNjogsWdF3EPP
C6v7YfNMQUWNymmdJXETBZ5eR4aVNnyIVRFJrFUn0Xf6XhoFV7KPRlo0CqoSwfaMObRW+CijQfw+
JFhXorCcxhnYKR3STG0cPbZEMC5H/sn2jTebGHvHx/1kKK9RtQnD3SquKlh6lb3kwfo9nKMSs6Yl
8vgioMUxb7Xx/m7a1+XIWEESLCg6gSyjBB1lIofiw4SRTQNsjKPhYBibHGyxARznfohplgaI1TxH
JfCGTn1kQNrEK23s33oBE/VTlhArvdQZ//2f79/72a6ytw47Uc2h7yHSKOgF7yRoReGC0U0kgOqQ
YLQTG7kydttKHjR8mTFq0jvOFmy8TWexquWzbrH/oIemu+1HnCLf8cxMJem+QfjZaHsyIOMZibyq
+JI0/gxEYghN9OmCdYtuEfLUMLZ4c6bCOCavV5PxbI0kaUmsNZHHq4N89AsReDGA1OAARd/RnVWC
nHtz71iNfldRuO/vkFRp15BuJ4yVDQ9c7ka3vS1Ybk3xftOb2I0k7JswWLEp09FHYR1aOrHK4YlM
BXPIAUglcqHFr3QPB2Za2gGjkMiJH/9MGoal5bnRKeOcAILSYCgpPFYSO4kcX0zs9+9puUzSjN0z
aSk09FNi1A8ZqQ48n/ye9iH4vrZLK4rqdCk2NBJ/sm9rVpwVAHWG8D+dtFuxYUWPC7OztCNh5c5T
jkbXWpJMEIGuWC07IUk8a1ikQCnmlnyUW6NxlG/WOTaOAoGMX5hTH1H9SR/YkRk3Y+QcDTmH/zS/
PT7UfrIkeMIwR5DP5dTncup3e2ZBysW+fquu5qHB7kClnsp3bTEI8xjYV6xqszulXaMmv4o6sUjv
JRf6DgOoL+PgWGGWJDoRFBO3u4yj3JCM1gDYIdkPqRnBfdenY59xKM15vJ9wHU+YqKiZWrfzSt7T
qZ+stQxcZsDaS76zd9KsZXRXah1t9Dh7bxdyLoiCrP0oWR1PeFKdu7M7rX+5KsMdzvUGD7KytJP0
2+HbeAHtoSZyP7HzY0Kl+rKDH+IFMURvPxzwiRYk9RnG7qaxEBoCxiVCQ84WzNDLUO18RidCpNXA
SsWyqxLNuvyMMjyoBhY/g2+gxeCd8axuP5flFDQgVHbIpG5G/A0UUhEMtSnk3tiQ8wu4jV4/bm3y
9h9+uva9mwAWizqtYVp826NezyGV30lkpST7lCEH5lkHqILy3FCnfj/9FKYB2LGyv4+hekA1O8Xg
QAp3oiihcORI1KtQ326Y7hQ+38sTLQm3v+pMsXlcVlBvzWTWmlHY/T7Zee0A9v/RPfEy6FOrqvy3
3wVv0lFBt81Qt5LXnbL0VNyN507+wFYwHOeGVrkHc0pktPIjD3vy0fesFwryQtRYBXIgWRU2/JCy
H5hcmHZ+axQzcCD7pN+nyyr2WHAtKJ7SlcETSvhOrgSe+3oyQoAMOmglJLGcGrS1H15BxsbbC11K
4vagJ63ybFaKvtsvqll9Re74KKpUhCU++KwG/ePNbc0p6t8QXFtYXlt6a3F9de3NH7l6qzM4EtbC
DrozSr+6R+YZw8icPd/262tryxSCAO+jAa6/YSHSuHBQmAf3ej+xKEmRdczO1G0dtmmuL451vix7
GhR9B9IRsvPQiAqPCbXfY0PTlOAao0TkMWenlgJ7J6L3ihxfL+obo+FOizXlJK+SljycqmYfTVXy
e/BzGn5O888Z+DkDP0foCth++exqgQkO3CzngAEFESgyIDBFxQLgfcSpBKSnni/vG1cZxT3Y3oEv
yLfHSQpA9AXTR+StTAapyJLeoZQklHwft5Sea3eUMwOG0VUeAWOeQRZpUk5twhuOE5dXjimcSnMd
NXbkrtnRDq58OOW8I6MwygwyLe0XdKqQac2071l60HDG2M6hjgRanJljrxr5iPbKsedWiV3L0c2p
clMJL0mtfj/n6t9N4Lu/gL+rv9w8OiukHeo/8KXkL/J1YC/e7qK6Y1ds0VFeE5eLDGrH7tomHt/K
9trJIkmOYITvMl9k3Bnz2/N5EYoCQuqjNA2pscNRimsaj5n5rvo/tgejzn1FlwbO/Nk7J8XRsMKp
zWANadbpcoYpPIpuyqbQfBa/TNPDzF+OOHbMOE07V/GNLfeFBNAEYR7ByLDG9ag5UvvqjMChdKXU
rG0v52hmuxPaOOS2cPZ1PBW2qbVGALZUoZjMZMaGJxwqj/dl5vJ9dt90Ye34guyTn72MRWDyGeGz
DjfqQMYRMDm9kclt5GQOM7zunMM77GVUhAC3P62nV0KOCj0UiOhBWOsrKxmT/0ERIkWGHJHgu4zN
pAoaNTLslhUXfBPjXczLrofdTUo9GTZyBn9ZfchLw0Vlo3nouMSeV/GmtIHPPrNKMmUFO01jyBHC
Hwym+TGgz9OTvz35jcxVovPXT5APEjvAU2J7sbK0vIigEONuzE4vOlouE/Za0jDE8msNjfxZUmJn
mH8XBM+F/M/G0F+yml1YvYVi7WQ2LNTiepcV/PfgvOfQSvIzE6lwE4+ccSFVrRdf6eVEXtiK10ZC
26pj4RdzImeZLcgkxQ3LywaaByl3sy+7paTD9qn6CN+uLN5YWVx9nSM5pCjqMPsO8D5BPm/CHhgF
aZCmtasNuk0YTUPkt8VsEWghNMFDWFheyoYwJoRgY1jC+4SizcpM3/k2WekbZ0pFb1/WNJJpyjWg
GcxO/mcWzhrqxqYRsAgEK1CB1aT7RxLbG0HOxW602h9XOJmDahvdKLw3Z4ss6k83qFGYuRsOyobx
b58l20b218swm6J5tE/Uhs5T78HgjotfejhD5ZtntNsPtYef2dJOMmp5mjWcrNENmRrOjeBvm3Xn
54U+SZ76+cpMtZPfffNMjBOjqEyq7WRyFDpRRvBFrz5KwTghFlYpGjB2RXbWj90wve5schnS6m+H
Hd8VvJR2LGMi63wkxnqT5wsXJifH5IPlpzQ5ualTMTDC7oixd7JjieC57kUlIKekTZGlBgRUP8UZ
fFzugdyr2THHOSYLGz2yTf3Se4ixi4VV6VmumrDpp6qAUw96u29nd4Wmo1EKHd117QuFdO9Jayba
DVzbbEYbGeVKRlsmLkEmibMDUF2/taruq/WmSiavs7PY7nsqJJnQVufpwcahtgrnbBDWSUZBsa58
x0UT3e978+GkbLFOhYSHpeLU7BQ0EpuHFJ633tMM/PpKW1LVxaAxPX71NVBChyzsjrzidLMd93px
azNtsCo5OZeoDqmTzEherabnIyd3IdyY6CwEB/omvbA3J33wT7zxfht4rwij1uUEBjwIeyYGR7ZY
7bcHnQ5/TlRtRq3N/hZ+yskbefaTcgoOCYHnTad8Fx2CcFHuZMvkakVCXcLjajxbxjOde+Mke/IV
Vc6RPg9YubrTTLrrUWS3xB5OkdUStU0vuMWc8v7EWL9ykbwYeD7GJfDNxiIHT8LOMBzRdg0lx3HQ
1EjYath+hWmtuj7Rp+0U49Cc1hYCsoEwkmMSdufCQmfhtkUqfW09YhgQfrJ6GaLePw3S6NNiBbob
fbdz4/bKtUV9u8NPQy52RhpcnOKYYskN37tDCvZJVx3VU+w9Uggl3mOxRYUWpEnHh+up9LNJV3U3
Q3c6olrtpNkU8VftAkstWbF0TjNwdxZqRJOSXKXcDigfLpO4otXubofN1HsDydA8uGEpcLzuUjag
54vojPmMadkt10SXpflWcdW/l6nUk3nSzzIzN1X6kKklXAhoB5/BwtQu56PHmLf7DDN1aFwHkmbf
Le0uzekx3VZzSe2erZ8xZEXY1WybxQRJ+A55vCVb2mJjXmmkNK+HvLqGMRxSL0KZPA3TcbiCYBqu
5GxGk0Kayxj16N2EFyMTiSYcvMp5OgwQe5LOo9lWzrksKvKVbUoaRzVyHVz9iLI6PmFRaMK+Pk0P
xKKjpdB0vqKan8nLWUIy2/jX1VG9xFFyh/Uk9uowRVJCEtoyiF4IEFpHJ/+rfuE0DbkuLq3XkmeB
c2yl2/pIp/iXQ31S21BF1NzIU4eSh+4poPk6R6UsHLFRUhSHfefUHgJc18zjLDo+jLUqevdjdCGy
tHrnMxS7XzvVqVS0LoIeUix6vs//t/f+oJKb2lef5J98e+UnCyvX6X6eS4DI9SFpBVpRHwSdftQt
1GXuH7pBpbSzMlvx+9Q8qQREaaZQKuZI5ahCDH0txTgOuGBiArGqxWSefUaXSpxIwnVRlNdMSlFp
Zx04EKViuVwxoTk5TKKQ+ol9SpH7CYZRJt0C5nf4UMZRt1J5sUPin/my9eTDCRz/oaDEFR/yFkRt
iLNlj59xZvevjN8kDoeTr2PfBWhEiLw8SniUStWbnzeH6Tgt0Xtk3H0gMy4diNSLVRXE4it5oS8V
QjIQkwxAjct7hJGYOGDTfm5ODsTR/Hzzry5p05PR1BZDLbo0CxVEyr3TGr7UmR1qCCP4nwNheo8v
IxLLrkekbIo4ewC2vx0Cyz7Ojqoc1woHsa99Ue0lASxBlL5+a3XChJEiPVJqtE1Cf4/+u7DR9hKY
RDk9qa9t4FEtTQznitEWxx7FPt5vyej9ruXBkWiFfRpdv9aZvFykQdKwhPBRg85AR3lilHbc9a+P
9/P+ZGDf/oPcUpgw62v33HEyj3PQTX3wsDCA4JDGKKIDvHLYzKH1gRxjvLwFgtDkG2FNUMLRQ5WC
y2w5QLYPaHU+l44LFFrlsdyH+4B7tDhIP2Cb2e/pjuJQJxCReQu4dYO/P4n/7b3PbsQU2JTCrv+W
L6kPCfiANxMKnl5mbM5M8z47UhCWHwBC2/CgwKySqkkDKg4F8VzuwbTVx9m4+PMcRmGysPJ1utmw
ilSolSQAPGbzBrVH+m1xlZWp0hLjQBOeedg87XuDjtw9lGkD0xBezmm4alL4qdTM8kb1aJzj6Q19
KKjJSPPPKPk47ef3HUOyQxm5jXV1DoEuZDIk2OAhWsVBXcmoPXTt9YWlW9WVhZ+9tXTzxwvr8jWe
iXGnF/URFYjxZBL4BUfU8Hcq0MZvnlW8NDkSOmpbwIlwkVtzNj+g10V2Y39f5g9HGFwkHeZFMQTW
uFTH/8BWa8cvhuguZZKOL/ytvk9bfdza52fb4f6GBlqytIxDeiYH8rkk2C67q07hM+7tAtpeRYVa
e3uCAnlEGF0/7j8k5qSwiXxaXMPPhUIhp60DjRbfCzlI1oH2AfIcx0PGhpSz5IBhC6OGuRDeyF2O
a0r4CstdSOVxJGshN+IInmeC24w7bI5akKoX24jL956sAZcL/Gj20eri2t56f7sjtsLeVgXYINhe
D6JmtC1KU6XipbLIk4Fo4NUnBs+qfjbfyrBet7vMdlTrnlMltkGRibIri6u3b6J/yohWuiNa2aFW
HBeZES3tDGnJ1q9QpbGAqwVjVFEK1rIy6V+0m0yaJb8T6TAh+pNE8C26HKqBMbI8kRz82m93U5wU
mCIp3IDeTsGKIQ3I9rW06fVK4eKwHAZCd+CPPeqvdSjfbT+0CqAoYcxHrUuzdJPUpHmpkl21pZ6J
+cN9poTwce7gzsvjmbbkn7XP4uekHfDMkqtJdksLtr+im8EPVP6wz4F2k0ErcYF/TkmJJhlVHdtE
n73SDlkKPG6Hh2xDELfibYrGSZJk9+E6vFnvt4HBMQrIa7ffvLW2srS4OkS0lI0AwhGXX5R2f6pt
fJOwKHCDuZCLrdFCqI85btLqwVf+cfB7D5SVxDWZHfiF2eMjkCDes837mEXZV0nf1V23LTES8wjb
PxVt7NtnTWItFXPKIF+oUFu8ks/oDGFcO3O3ClsVfRf5Pp2w+Vsi63AZtkVEeo0bXg2F1P8sGErw
/4/pZDkiwYN0MZKV+Jgy/CAeSuA+J5SFsy5xuiu+kSyy4NWRzXrABxM9By22PuP4uEe+sdZBqs3t
v09wsTTvoqQdMZEqD8ILFjEiEAdWhLD8z8XK4tqbK7dSfK6Hk6vSUARY8BEg30HxCs1nEMNgH+a3
UbOaxyeirnWYHozi+q2FNfjYb+eRysbQGAZxDbI3F26tLy1XskhG15dvr8jINYmOr4nllcWV22+u
Ld16TeRjwRVv6P7zdZSgBLB/0NlwJBVva+jC7BO9LH37XuCosECpjwpGk7/UdLwstV4n179DJ0P9
rk7d4e74EsV/ejoJcc5ixCG/iKURRt5XBwbk5JkoXO6Tvkjyq+Tkr6RNTEmBHVyEjfE/wEFkqelY
rLPjcB8/nzA6CiAGT4jofKHjgWc4zeW6ylOll13zkwFO+szL8O12UcomsvCc/gLWNWqFZMowTutb
giuf70Y/B44vfz/ub2FNeIaiL9Xjt+oqrm138sAY5gctoLa1LYqu6IereNR95RVxYW+OZHt8PH/B
sgVIbkZyLIPdmCVdgLezUkpelyWt7WFx7tYmeSkclmm/Rl9ae3a6/gbdHITduvRxGnpFJW9DuSnS
aoyxjjB5E3ammDcyHosckuL5cToFGo99iZfMhZwoJ8YspfyQLMKuQxvfkalxJWfhTv4UENIyYJ62
qpWy7XQrAKrWizdhNw66rmMGeyXodoP0Gxrrtp5K2LKjbdUoRTiXyzXGHSnB3+64vaPTSrvRV+yx
JRKGzWb7vi8R2k2nFLJmD7uxtanD/+uwfjZc3Oj51qV8SliFc35sHrVgfnwe4cfL5Xx/GMYxVQx2
BusE1njJYE8O4uuqeD0JrOsXeA4Bm4+9VYS8WUAh7Dcnn8nblgMxfu36rQmByhVA4l+iAMYm4MD+
fnS8Tyoe1LoeOtcLuVRt+7Dl1qs9MtLgcBRwKfpZQhA6thlegzaUvtYhd9QFNCoH0+Ym3S3Q+j2d
PUeR4Zt/paP+N1Iofv7NM2pvfKFV77bj+oS4BsiyHdXCXp/TZZA+63O6iTvMOQMj5TEKDZ+yDv9Q
nFVCts2P00A9WsXkRZbspoSVtLPP250NS2ABfX5bu490jhn/vnfjlj332Dj9wEg/KlJDQybPA98S
wvUNdjVLFhWTJCM9Rkgqubfo3rxL79Lo0tAUfM4krb1tk64kJ2ExopZMkriHfwlu4ExZW6XLJxpX
YS6NvURgG3ybkzTa4aDsFLXSImtEHBlG4ZyT+vTbttXrwzEuKqmRYghe2/60vUVLcWsatoL69tLK
P+Tl3CXHJgnptcXVtfU3b60t3bQs14z7Daqx+uZEtUpz7hmSjWyfptOuMx3fpq3+dnM96gH68JiM
L8APJt/+QbjdmUPTf35zFd40+9aLeXixab8I4MUvBm16RSPbDu8h/zPY0IhqOR7hVsdvDCYM08hT
vHb71trCtTWXPO0Ka6jS5B56zE5e3ejOT45pQ02MmagCJtaqwfEfmZCj6ocoPllIPBXqDhIPY/xt
++TuywwXz5TH7r65K3Eu0A8Kcugw7HlrQpMUN7WAAw5k2M+r5+rtWv8hDB3fzmeu4j+iGaKFeHcQ
zF9F/935q9tRPxRAhbogV1SDQb+RvxxAYXpN7sDBThzdRzkyID0SJv4I7sf1/laVNVd5epiIW3E/
Dpt5gBbIRyWvjVq72e7mOZm01U4z3twC1ifs3sPy/bjfjOaP/2CuNIWyJsBT8kO8p/tCIxrd0l+d
5EqZq73+Q/y30m23+4/y+Y3NyvnGRmM2iuby+RoIAvDYaMDvBnwoh+XZchketgf9yvnZjdnyTAhP
zbgVVc5HjWimfhkew1oNBgkvipfCqcZcJg/j72Iz0VTtCnzv78BDOZye3aAH6KF25dLUVB07QTv5
85fC6bCMDW802xtQth5dqU9jO+178BhdasxE+LV9rwlVG/Bxlp4alfOl+uzG1CUc+Vbc4ZFDta2o
yQ9TVBIfoSY8NcIN+Qx1Z6Lp2VIRy8NKbEM/YaPU2JjjxwZOfjq8ND1nr0iF1mEv88PtqB6HeB8N
QOj28k4ZXKXcIxu+pbB0qTSt4VueLhdLNQnixlRUi6YViDcaG1PhrAbxVDg1Va5ZIG4Uw/KlKQ3i
6XBqtnxJgrh25fLMTFmB+EpttkyQYRA3GvUrG5c1iMu18nSprkFcmi1foRERiMvT01PlugLxlY2o
uFHUIC7VASmKBsowwCvFhoHydG0qKl0xUAYsKF8JDZRLG+WZqWkD5Y1afboxM5eA4N5e5sKjjfaD
fC9+N25tVjba3XrUzcObPaKMj/L3o417cT/fB0EQC0X5sP7zQa9fKRWLr+xlNtr1h4+2w+5m3KoU
57bjFgwIFw8/72zNYUjTzS5GPtbob73aCbvjuHQ5HpfeCPzEXxvwNdOADVopXek8mCwVZkWerpnz
vYe9frQ98SM0FH4jrK3S4w0oORGsRpvtSLy5FEystDfa/fZE8HoE/F4/roXiVjSIgomFLhCHiV7Y
6uVBAI0bexlkC2AmD5h+VGani50Hc2pmIhz023OdsF5HIJUvdx6I0iz8BwvtZQqIcI+cucIOSUwU
S+XmGMKVEtQGJjSuC/6ImKg+5rthPR70qB+30/I0vMnQem2FIPzByMo4DPj/7uZGOD5bnJguTpSL
E4XidG6iKEpYaRr/ky8Xk4XK5RyMHg7mR3WQeJrhwwrgbe3eHIOgXGQQKJBcKr4yJ1eXwOEAR1wm
SCAPUEDkf9RAmVCuMDzn9vhbf8f+0t8x7+vuh7r6AlvQ/gKPOdVRs8VfWiAozKEK6l5k1Zdv5Oin
1SNCGo7QCi2Nagm377C2KNe629hUYWZkc7DBonv2qJmy5ObanbAW9x9WClMzquy776YVJJS/VOQl
nCx5SJ/EcBuVocnSo7AVb5PWtAK8GhzPU4VyT0TAuOZhk4LgAixrAw/JaA+Kl08vXrjcM1UyP7wX
PWx04SztCSr/qPjKBFKER/0uDAR40u0K/WoCE/fX40Vr4lf2ZoYVy890HlglZ4A4bZUeISSI8vB+
QHhrIlMozyg0xO0I0EKUJVoVwiHSqiAwo+5cM+rDP3l0GMO9lC8US9E2AKoJPMejZHGry5JNBYpi
lrAcq4mNRzadAiKOaIl6iJQGJX2TR7tdD86jnN1BuUw9wBZ/5BGDokUMaF+Xi+7YStOqqtgq22Ar
JsA25dRjIta+55AwyQ8kqBicZEOJGJxrOWoJB5ACHTzbeua4ULMpzuHdYJ5YJtp/qijIUZoyxS2a
AhMoPXpcdYSFaQzfICQ8WnrlyhV8l6DJ0M3I6TAu3GfAzRaLRO2b249SqHtzO+csLR29OVlBdPS8
4Q2e2v6BgVxUolUsqMdX9sZHvIDbJ7EDOdmDvwr64/2tto0f0K4zTSA7Hr5MzyQOZZCruygF5u93
gfqRj3z+PoyTmxeh7DlubQFR6iOxq6WvJbSDB3NT7pj8tMbqfJe6p5OlB+Ktf0wN22fWzjKzLFnt
gihMu8KwmMi5qFMOPuQeETsgcYrKz+5s7fFBrzBtSnMADpWawm1Ih6o8RqewSFpXpfJl6ouYKHc9
9jx25NJsoh/qmSmYVXcGXyZJwBS+9pZ91hvnJXeciuvuRvVBLarnt9t0PPBj7hEeMhPe0UF7dy9z
dZKln6uTLNPh/ECygxnNX63HO6LWDHs9EMIAmChn9XY21SsYTSBQwPtR+0E1IHqIR+ClYiC6bZDj
gnh7MxAhMG/5ZrgRNUG8/SffuIJtV47YtJMtU1DV+YTsK8jSHTutxd1aM1L9IocCciD0iUlTRe1h
NbhShj6rwaXZYBKKd8L+lircbAXoJvbG5aKYKjbLeES/USrTQ56eqIbbAfAj3P5l2Xz5CjU/A2WH
FYU2E2XTR3IJiT/0fhm40jdKU/yED1SDcg3pxgMBTU/NBgIanr4cCJadMR1oIHi/w9ynoUMoVi4n
GgD2i1qYKVILsyXTAkJOtTB7mVsoTScGzfl1adjT4kr5F5fELIxXFN8olcrO8xU8mi7/olQUlwEN
RDEFrMRnMbQulRlYpeI0QWs2CVmrNE3XLw4iP/pky9LvvisAxWmypZkyw6sYzL8LMj6Umk+WLXPZ
WYZtGdqlbQAzdoiQaQI3ys4mqkJKSTWDMRI/ReMAlQHAGiVgxwXzZK7vamps03XyJxBXN+YTSbWe
ylD/bv7C/5u9d19u67jyhedvPkVrCzYIibiTlAQKdBiJivnFpnRI2clEkjEgLiIiEIABkLIscMqJ
T+KkMjP+kpqqMzVVM99czn+pU0XLkk1bslzlJ5BeYZ7kW5e+794gFF8yZ8ZQYgJ7971Xr169eq3f
Quu7j5Sjx8X8zmruYn5g14piD9T6b9Cyz9kw3tPB8YXDhybGqrT4ZTvcX5BVOHtZKMM/BKFSYBEq
qWOHHG/6MTdrzmYyyAr7pM7ZLa06rKahKRenShEufncZ0KLAZyiiVyNkcDitKPkDPXEo1ku46ain
WVVmblk/kkeEakQ7u/P45/1OTz8nvrbbaTZb8Gw8hHOqoWCiWUmyzJmKuCB4ZdFiyi2JYim31C2L
sljOEvkTeT37R5qVYzaX0zc8HEFds0cCVcE7ZiCoEk7t6rN/1Yljxmq+E+MTmt+shY/5iO3UPH8A
2+ci7jdFjib/QDgwfPf0icEX1VQh7d5kwEwOD/eFwvL4mMxWPuXbciQx26rlmGButeU9EJsk4zzQ
S4BsUGyLaCi+U7opfSN0o+kCmGq5fkFcQEEf/g/fHLKB1+cOkGhKNsEo41fXueMBO7u4VgkeMXgO
rwvEZRyEWceglGB93yeWgr4xMqc1k58noMkK49pBXkGKp0yfUpSA/xy84Bue0yWxtFtcrBdpRnFe
4d/BBfM7C992s+e72UVRPsiWX12yX2WLby7bWbPFd62pZweLJ7zXWBcHvJwkc7BGFWTKaDXVkAOu
x53E9dVn/4d2LX+6hZTP0FrgdxxKG+nI8jKiLccmPmgelShruJhnaTLPomWerxTwmmE2l1jpZoIU
9YmPdEfCogNbaqNYuY6hZORsUPHYfWd3PB5U8vlh/d2DTvdOPdet98jJ8UicL2Qlq0TXRhwZ1xsR
UXphzyOzXXT0+kj8uNXqod4yMwfnnLqGD5TXPGuvbaxt1zauSWsSvA5eFHA6GTJwws6woC1JrhD4
vMqQj2R6Sow+EKawfLnEQAaQHa+wZMV81aru/O2ayVaXS2q2ugkluSZntv21cuqRHMdy9JQgZYw6
TS5RkiyO2GlWQjM/exx3J3tE3sSPY5IIbWYyuDL6AqIn1Fd/LE4K4mJr0G/srn71eO76G5ub66+x
LzoDJsnwNWTGNAdnyDs1fmLwQ+Vdpb4Eg8UxrhEFqshAEq6aM+JN3/5YZJuIkJ9tF/Fa06rVtRXS
ngJeIdLQKIhophARhXOPuhqrx7/+VgDLbk0VrMS64j5TKWQY58Eg+ir3aelNnLYvmguVokwPQsUD
mKJP0cDtFyzvxXcVCSGadkCJgVDuoqlDs3/b2BzLBzUdlUCtEuyY/Vb50Bws10h3kJjktNqGHqBR
jid2ejDo7j51bA3E5+h8gkdO5m646B+yPKvYDrn2PeXikQ5zyvqAL2dqQxh4BBdSt+HaTI9mXQWQ
JSgnC1Y1FmOazC3DPVUIbR5sejxhvTPtbbM3mvYaeuTd/L9IG8kwQQUzsF47ZiEUk8YdNj+4fDts
asCwm2FjDzKYqJGxCJoowhjFmuhgQp7YTGVgYTUhZs8amCWJyoFvbYOPpMHWkba8IbC4lmWOw6Cl
jKWytvHa9kmwQnJolPGNa49iDYZvjMOLNSlolwfccUIYLqeNyoCSB8gEuLJNMAMsNRw/IWavE387
bfStuab5ZvDjcFonQGhbAs5yc3kikuBlz4LIlsmsKAbfjhInj14iXknpBEp3emnTScF5IwtN4EQJ
MLEnru7YYLg5gcZkDVNLMOPNRJmc0g480XGWZ3D9snhiyX8W9gFLrS70KPnEo3Qi4yigd7R05z6K
JZTAyBIwlUxxvpTeXE+VIzOiXbxCLtxf8uZK+yTVrLEYcDMqzSGycY3cDEhQg53MPEEPacQlFDdA
iL7FXJ2tGxUIOXyt46mGg0/Y8Izt/V6DvC968/UFkGTISGrQ7Yzx52BBRDkEZZTDNz8/uFG8daa0
tAyUOrhRupXR38vW98VblrPCD9d/tLEJhb4jqlBHByow71RVqeKCaEBdeaxrBxLONxBZEQM3R+IV
US6JisAn8HYEb0viLTEPD7NixwZ35IjO4/l3RF6MKHQz/upBWcVbGXqGnWPrTgRfVMWDHFURqVKG
Y0LDOPGbDDuaHQryES45a1ZSzgOY399LKcKmIwmr8Fhi4Dz7KIv6DHj5kJCznSP1AhHZ56zFcUFV
jtDp/Vj6+HEKcp61LKkh9788+98CVSALcDiHc9yHYm17jgEfTCQSHQPyfikIO+246JXCxp2w8Q5b
I+TbiDlBxrG3W+PY0EjT2vTmVrVaFPeBo853YDPtXNy8stI5exYRK+dTnWo1ggxRRmHvzXfOFpHv
wYgfHqYz1lZDEit73MQMMc9AcTKFbB1FDYFucoaXzh5Gr5xxIoREo0Z/0Kru9+70+nd7UTzqRyDa
3w27/KrVHDs2RmLBGNUj0SwTRvO1S7W1116rXhLesMKypYhUNMBo0Go1An2szSDZ9Te6nVZPog44
nPeEqpJLpIRDR9iRYz6k0T4TXWsNCS2zjwFbep1WMzozOaMMpvXAk2SO/gqRMx/qcSFy4q4AdRjo
96GC8Et/HXoa73RfsEiSPqYXysVRa7EBauumnNUUVGnCg3Upog3vdyDzkNW8xcRlrClCEu0y9mSd
lpOJ/so4zPm38pSjlupW87YhvQqPGC/Uchq3Y2rvVznYhf5ZiNSZQMdxSC50baMmXQAuewXXO07B
8FMWTKCVZQVauTPstNqB4+1pxcn0ZooM1Qok4CkhOQ6RPJo9JfAhqT04QmBxjlSg4yIzHh51kw7q
FnK+sCH3raCkqPMZVfJ5rD437AwQvHWch6N3PQ9f7vaHdyBfu09PCM39FfRBQJTXKq+toOOujbJf
H/VGiLF/88aNt27dOnPzVjqGnc+Y+RwHp5jx+Ho9ztPl2I8wFJERHnehz1Ru9FaqLrSPy6iXRdvZ
UcwomauDb7ZGo5Q1rILbgPqq3bDMufsNjHJ9lEWLBFTXhgZ5bRsHINnbIzbcu/1uE3gaBTV4K7p1
JkqbHkbYw0UZgqjRJIT0evZdmAGRW5jPvJzP6sSNYnbZw5eW87HrrAcYaXyiA/eY4Q4dLTgPN7Ga
2rWs7Al3Di9XwsKARmdTaGg2fD8IIp8+/1ACKRhZBRVkkifdAQaeG+5/9Rhkpa/+iH7/a9vl0oXy
4leP5+7ummDmfzp3UGGk6h1xqVvfb7bEJThqQHWXduvjH127nvZjsySwzZDbkOKZYQyCuDyM0nDX
loSpvm9bGsbPNIkYP9+sVCzX6MyScXdBYKQ6W/a1hpf3Zo61LnkDgcsgQIpClbCdP4qukFSwJnjl
TwrM0BA5Dn5DUHK/kJAk6pRF4CbqcPZoRaFVW+c1OGsV6B5SxyhgPLLPYdeQ105f/VGhreh4eRZr
+epxBWrf2R/dwyun0W7g6GaF4eMWkO+vvTDf4xv45yp0Hi5PMRrDgh/i7uWwMr6yIfXpQ7zapYOh
hsJ6SOhh8tp9Di+aePyNhqdoNDsGRaYYyVByalraHdLWY/jy2ub69drl9TerqftbP6uRQst+XMnm
QbZr5Ik5tw4O58bDervdadR27o1l5Wq1tXsmBhYSXRt4RSXSsV1LHNu1WCAqs+vwYtRAw9C9pD9U
MZOYRV79MZzbzlAwJPn6bn3YsxL8ZG1r00+CCg4rCepWZJLLVy9dv7pVwyfVosmh+Z79XnsIvwiW
tdCdEFECgq8sgCMq/ZbxGVBZTYZNcsqsjpxYDgpFHJ3JK8loVz2dotXINKHfeVc23k2AhKnz7DfS
blNxWsKlhS4XEos0bY4FKfRVwrFZKYWmBfcka05Oim6YNNClxBlD1udM19eqImEyda/1TNpddro4
QwDH2SbD6hhP7oyRIWcrPX56faEuBGNQencKJ90o+LcuNp0ozE2OFkcaHonG9CDBo17B3tshsk2E
txSHx3YrYnrxqvqUg+SwR59EcSHLFw0UdUz2XU+8eD72VEV0JcV3cezD71XyRULA5WdPI+caYGqX
DDZ2JXdG4o86jtZThtXC1Q4Orl3MrENstWf6QNuVfyPDHSxZ3l5PQVOeaRoS14g9xdJi71cUmOko
gD3srA0MHUBihK02UKsGNn6OkqQh8eSTjH8hNRU7T2ayovqgYqCnQucZRDufQfOFKgI/4+5hCidz
YbvgBRunzkO8g+2+F/kMzIQ5QTFySskJXFjbsJ0EoUe1J06e3CVwf0SD5wdyP5GWKm73fQRCKDkG
SuhxPXV082YLHsPwumO9tkGe1bClHbOAekSS6jGTlBtcwTnrxYIqHDtXIzgjsX0xHavNM2dlvAs3
ajcreIwo/JggMQjQ6vnfTd9D4tVNXRN0FelHkfXG0OnO7HG6Nd081Fgi70kUbEKdhrWLIQVVd0yY
egPhp7hczm+RbLA/tekTw7lzkx84MOAgiNi9Ssem8ORS4ytHgpPwCBD2L1A3QeSTBQ+8tTqezNzh
xOCw9vCkMPGEGoCj/ptnobDvMYMxZNSxnp0gsCQE2mVIZge7MThqdIb16VEe7jauvblc++FrVy/9
WEUljknCywr865INYmYuMRA0j4qJowyS7ZfOv52YzkxGNivSCPC2dfVaOg68Yw/KA+qXsgYEGl92
jL6Nzac3I7D4j8WWtL6LUyEWlA0avk9jKe58x0nEH320xVu2bPHopkTc7vZ36t2EkUnDnjpe9oGe
Tp5JT8z+mHr2kaEhPXgB6sYhRMBXZ6id6AnhIV+gIrP9XveeYE4Opb4H//2dG3hD2n2nk6WftLQO
ZphTNs1O7IOakfDs+Ry6wnj+nypbdzT+Y2PLD9he6wntFE/xTJA+WWJKHlg+uPjdcEgCPRxbPbZq
gWmma4psd9yLW/qREOUC7ejMRsu1LqL5ws2c/F9lUqlUMqn7P1lnWMRDS0Nmn2nDzE8K/V+SFMnH
boaGB4pQVg64NYv40ZPAvKQ9q0ip6iPDkk/N0pkrwuCjqjLEye2WopDdboUKbDc+VnSycMUiZPI4
OGj9CeUaHoCmcSFhCp/HpCllDfApw4KRfI7CkW8iDKLn5c3t2hvXtq9vra+9vh08AZhi5OwpbOGj
kzwwAgqJpGDCD+VJ/T1SVOIlHDQsG4tbFWtx8vBLQuSR8LpJW+xn7q6MFuq/08hq8YhZztD5EY7p
VkKFsW3s1se3B2MMTmBdocXOF2nJd2wWgABsNvSdJBWrxIAuJFwMMxLmVkRudrE8xHaxrGrv3BZn
YYsZjsXZcWevVS3DX5T7qkWMb78nIzKINfGDYo7+Bbefdd5gFh0NmNme3VFQBZmYSRwHCqVtogGL
iAOdZ5U7JTQF8MYqZNHcN+9SsC9M07KvijRiJQzGFYHmp50GuaDmYW1l8eovLdLqtlAWSa/e3m8N
771CIEDW4LyMuETVtXTCBaHbeWw3XjVmEaN7215PsWHRttD+EMxQhr+L6g1FG6pZ2mYyVONQbbU7
Bza8KrFeNJyEwakqFqxDpiA238bVzcgyVGj1UJhrwjYVt0SmFEXLHNHOyEC080YtdmIObQtv1JIn
ZUGrQMiQEPHyxKxohgzZPYvkE7Mqk0cbLtV/P6rOZMDpjBhBS3rR6Fgx6I1sSOPipqg1OUQqWftT
+D2Nnpo++9IV8dKrlZdeT7tGsJJGEhQ2TlqOC80pOz064FrVc07kOVoLYpu+wHYHj8etBo693hRP
HHWyLKcJktlmoA+0FO60q+qWxXuDcTLqw7FBG2ZSkhcFqKG4vrZ1fRZigtJKqqJSvKaS8fOIXURg
2Ul6+BP7NnyHL9GQaOxLNetiSZspTMi1JFbE+EWLKDlFkPl2chEyju/UVmARU1oRLiLeChx+mdan
gAHbIDreUOrCK2CJmMeTl8jrW0dpwZV2quzWuWCW+uw3iHhXQ0i6qo/uLwmZTBNqPbXGtGbGDVLs
1EaYsjVb1RoCJo5z09qo02u0PP+i0lT/IreTym9JszPPnSkxa69/t2p7G3lzEuo9zki86+zyEGaO
lmLfHa6OxWJs85OpKwo9WxSD0RrOk3LohqmJce1Y3MS4M9BmaiXG/SGQlJa322mJPYyZZNxQbeOA
BoWKpGNFyajWVLGZxHonp18kT6PxkaLsibqHE4eKChogZn5vLJfjCylEGoL0Ie6WIBWWSEzxQCWo
bQ4kr6FIoqySY+rBhqseDFZndiFHYTq1+1O9T8h0DNdmGgSyGX1W3ciUDLDNkeVC7tG2U2sP/Zl3
+sORCVJbv8uejfpVDh7Rqwo5lMAvFZ9EUBoetADvTC2Kvxb5t7pdnNpUXptuFNl0Ywn+4N/lwzRb
t5mSrXhG+FDjdA+FMR+pDwcxhaVdLZo91rPtteyVyq2z8doXrdrdQt22mDO7Fbeq19xrnBBynJIA
CaVpdGCsmruNgegibtooHRotR9+ZfwtIctIZZHHoWqPRRP2V7rTwNVPJ38dNp3To59yrNybwf50X
vtuZ4Gco125/NMbTzwS/TPAbJqbzUDy1pUQ6g2NLRmID8q2KMtIYDH7jSGPt+JfjAEGLsX7GWo3c
Ytc3L89cksnpE4+cMDIjukICwgFiyVaVHinowEJiK9S7IPoLvYyFhE9TWWWbOnjdX0ArPuctNriH
7V3MuJbIupL+EFJUiyu9i9XFlR7biIv5/o3eLXFRFJBJ0PdVUVpaSiiDMxTJgK9YyITd0NxEBVwz
fTT6W62K5UX96yK8LJ2bpYhzJbuI4rJdRLk4SwkXTAn4c/l8QqZYn830svUXOspjUASep1QRbbDQ
LdBK6M5lDYhlfm9B1OPTiS3stnq3x7vzexmcuOI5iqomTgXYRsJ8KJLYW6gvRJUkiliegSKWDUXI
RtWBGKhdpYTssSE0g3DKdD5VwkFKlapRNnLcpm6P9nfm8zcmN4c3e7fyC1G0kCpnVkSqXIUXo/Fw
PlVeKC6cL0ifplGr1buRKt7CVuKQrwiXkUpDvLJiq1xVWrFurTKTseqUryut18OZEBkY+INtJtjo
hK77vtQ6/iN1/Xac7DOO7+2dD45ztR9ubFZT9+W3SjbfH4zzO51eHk6Ch3M/XLv04zeu1WAr5P0Q
Afj2ByP1HGWd7WpaQznQba1zdav0AWRQDHJCbgz0ere1k9sftYYj0RgN27lx/06rJ4yIavmhC6lu
IZ2wtrLuIhgeSvokPo1HdHswUhENKJAaP8FgBtZPKyc+SKtubK3/jzfgoHHZ74lufLDBJ1WaJmvz
P/DNwJccOZUVzw9l0Fx5YSvnif77hC/70TidtH458ex/Kft01LcbTdiwhVsAQzv8ihEc2IZVWDBD
dF2lbHBVmGETIiFMRM8/zM3BsI47vdsjOFgM0HB9nreVYX+vmsJdvg/7IT0a7XbaY1GSWmOQV15D
z1pIl6fR0GKLfDPuO88tsHfzxo1Qh3wChdh77Jj2AzfU02gI+zhVl6JEKxg6qoqF8W+dULcAcviN
gizSytqqV2dqOSmkwJ+YxdxHckUBf47xHp6/9+6MW3uy4zkc5dxP6cNhML1SZcmnBAvNVDRu+Bj/
lgPl7B1wrfSE2yevPxWzwTfSLN31RqeLqBvc0cRGew2K+SSrWmhg4h1QaAroaZUx1AWyZKfdGo01
hTWa0lo9mQZS3qolNzA55pTImRjLuytYCrGwkEuEXVTMG4JY9YjMs+zgSJwnNIHmlk8oLbMqI9IZ
7SFiTltTI6UHaH+vProjCufOuSvOMOr4yrLfYdCDXeBpArGT3Vduo9Eny1BptukkBoLFSL3QsCSi
HQ/rA5FGohjiYGJpUVqs/3TjuvWa06fFq29cExub18X19a3XmanY3IeP55EqxZ05r9oYYelcq/Jb
Xr2JTPjUNA92JdG+Bi/SPiR7J9tY1rOR/UzZbUu6O1QtQpsOVesMhGgCclF7HUKUpSEb1FRjUTgG
XqJ9PBKNd3UJ9WFjF87nFN9ODQeV4I6dTFajYwmPSFYrrP7ypb2XmtmXXn3p9Ze2M9nUfSzl9Okz
ucMcyAm52+9SCcCD/CodqknZVfjVU5AUNRF0ufspb5QiuYg5d2nxukpOnZmTkaBr+z04uN3Ri0om
o62NCb8ELLA+vN2CvYQ61Gvx8R929H+27ZmU/Ys0vsYdmIOAwBb9/H1Mw2hKWJoXnej5B0RNEsCP
rjYfkinTJxL5gEEHOV4z44uR+EAKDfKZ+Q2R4RM85jE+jnZPtghhTISgJ0SvA+mt+PLLmkcFcx8k
ZMcrwdheLd1WqOhq5C5Us+7M0VM5cqmTBGXE04RAjy06IbBfcbXHfsUkvLWaN+o3OrduVYv2EalA
x2UWwYjPnZqHZ7DAZB7yWKGmWrlYri+AXO+/TXvjFO9oWp0UCnBSKNJhBU8ZVLP3Cj3OmvQqtXmF
fsl22o1KTx1aW1IiwgxLSyYasQ5FrOQiN/iw5CrQaG5KwkZ3GglX2fAdkRm5Y+ThmmbS3fwjkFn/
wABPvEoQVmzBmIkdsUGrEojJHRMNE37FUXWUPaqxU+UQbIReqNtlkeg7V10S1X1bNWOlHgWCH190
JzpxG+GSrBUg9f1ukZp3y4oN1fP44l46Cr12CrU4lTKWreGJRCsogQ39KzGW93gf0uOnoEsZ+dOZ
nSNGVWFuxbbRT+VeRlBetpfc+zpgvLRVeJ+dYBcEW28FghnqAISnRcx84wmZNJM92Rd0kvmlRE5k
sK8njGsq5FlVon/ZNOEbkCCPdcjwNzLwLxuLYBQGIW8zmWaub72xfX39MmqxX1/b+suqucxTb7bX
L13dvKzflZyX8uqz6l2Eeq9LKqtO4Co1tXZGsiR14TrfQU/uBaCOpq+nkWoOeFOtRhGTUJNUuzfx
pH4z3xo3buaxvzdzzZv5bfJz5/9or+ta9tZZNRqpPJTh1IAfbsAprAF41Dz/rFbXN9/c2Lq6eSPy
Ri/i4FnYplgS1fVbmeSKAtn06M9QdgkKzxhtU0D7hTgs8yNUfHVCii/ebGijyUWZU9WpSku5AS0q
YAsxj5vPqb9mLRlp1WFW8NlqsupyirYqpkeG0vJvnc6L+6hosnRWToGD/qhKQcRwj4mqkdRTnYLn
mdDh8U7V3pIgVRaBOA6sp/CMwDneVs8OaO+KDx5umXdIExY+pM6/DaR6k4kVvo5YPpuPXmpEC+UL
GX9CVC6p+DvIXCyRpKsaoZ/DRL0drBM/B6bVJZMlW/Idubmu+TvQRGclQ43ymVm9GaRE2ZlQq/HT
bDX6zVYTVk7wtU1BulVMSeHy8NPYNZ3p+FPgdwUSQwNvJjYwVOjZs1OLdYpm9QKTGtRzM0r9VbTQ
2M0kzoT6HLIts2mjZF/4PWW+/lV0YklqjOVfyBdMehh8eqCyxd5aDeTuHSy8TcdYTcAw/QfIa2+k
/urmzVv5cJ+tYg6k9txw3lzlZv4HZ7O4rhOXy4y0GJ/edqfVbY5gLVYPklqE5agbH1mshqZNWoin
5p1kNApICLQc5k8Rbz2ggcLHhRz9i04cHNXN7fUtNKurrf/0+taa21n3Vah96qBwMO2QQJ2gZiJX
nqlh2kRZtccYqiQN04G/BRycLVwsyi+ry0tL5aVZar60du36xpvrNawwoS6oCsaZJwK+FcMrxis3
5sg2pezhvi58uH92557+tXPv5LpIGJlnX5gJC1UTNjuaSDGKniI4wfr2Nj9TP169un19c+319Rpk
z+ASSRjqqpRMplSWSVhhZrpkGTxvZonaglJuylLFzwkrzstlGBJd6sYW/ilfDJTFR1I0vbVgP5gu
WE0rqxQrrGSVFuusOf8W8XIqdhCJqSSVokSdgOwDjnOhIlWTwaNNYhb3fHV5/c0NIB3SKVRVDvvG
iQ92nqdh6PS+uUXXnvgKdQdEWHyZM8FwHRO8LMrgtf5OvVktHuIc3qcy5uEB5trcOlUtZujYLtuh
7oscrUpSZYbs2DJj9mrMHVS8olNQ8FsVI1CereSmln5qc8spW9902WdQeIhDud8yc043gsUV0e3X
m2yHNaRp7Nz2xtpo5ybW/1hTp3amyLiIkEXQG+aH2YailM0t7OYNhq1BnZup28daPCtm9SkDdETh
U8eDJtFLrtOLX3jckL4PXu+1pqB1FxGZqompUF+N3hHmugQHJPUKa3/5KmS8N+hWg+0xA6xqm2Gc
DaaHhT0vb4AY9bvV7Iyr0Sj/A5XgB3kDRX9bYaNYadNwDOEEpKfLL+jfQEb5pnEJkzBEWDZPKZTM
X6Bc9UZNMbxTX623etLhtf6u3qdMoyK+yOraiszWXXcIfZ4RGRie1zZ+hC4Fl+U99wgvulXeQ6hs
PLY07/GCLaIjTG9NbgoQXpEcKuDQ7Ebp4PB9De036AvQCn9By1j+Rj3kr2h6JINCJ5CXqi3KUEwH
rLDfbdbIAhfBkol2VKIg7QAXNgtTL8UrsWucE8lOXftJMz5eYIofE4C1PxvmgnR9E402L8eXH1uh
E7a4m1fdVLatQchLE4FQMQqh3C/Fdq3y8N29zdCBb7dvJE9CBLCZjt9RYWxQcSZsAHnvejbYYWMp
4ZQosZ29EgL5jXmFRpVDhmdISOKDOyCtujMhN9tDr/PzgvNWrUJXnPAC0Faf1lSDnSAEeJOpQsSH
CIm7xctHNtuLvSG5op0s5uLdniE2iCkgr27W3bAeVgI7sEd8SmIoTF6LT71QpJI4cNMJQUsSKdkd
zUlKcyNvYCfuThwaztCg+5PBJYdsDfBMR1yw4yUGTq5/vZQ7c5gDMql36QZU25pGvT4OAuVP8X/t
ZoQMA6xhmDox8un03sc74KaHPtgPErvh9cE0ZYYeGLtbiocsmHXvD8kHUIzqB630FCoIC0qaV5wy
txiapXgpg9nJTCWe1UicMpt5EGcsp8Wz/402U3hPQJp+VYd3gUo+vnQ5L2PjPFXXqOQoy3erz46f
fcl3EMFoeewxL0MwEZ7II7qYuPTahrmHIj746vprl6tFW85ACWdjc+O6lDNa4wbp6HPN/Pb5ojrg
YOx4EDrkiU1cWH05G56Vdnd/tFvDaLIjSwI50TTE4Efaxk4eoGRaFlexLlwMABg7PuNgMsRILEQh
oqY+e0KII1/wDVJarL5c8q0gAtYkZEYiK/92rEgaAyGhVF2bBOsIynYAAasFtpKwTleJx2D7UGAX
bZ1KdHk47OZMMHX4JazJU2vsYyg40geWr+fIyfhJklmKPSnUAp4X1Vj0SQTh1b6wp/fQqZrxgDz5
TIJXNx6uVXjXtgrW0Ui8jLbgYXt2xjjutMtQ/wbUg4BSgBlI75c2Lm/loCiKG/ABXzya2EQqntbz
31n10rXkR3Q7zhwC4w94wHmfr3BcySfCAcgi3LIjFwDrgVDRIj8xkZLI5miBrUWeGoyf42cfGy7k
K/uq3gA3+3d7OFv2yWa4n0PMYY8oNWFGhjATAQ6QHVKLH0jve7eHFn6YhCxwGgUU6VabpD1ziTRK
Ob+F6ofNMF0LqsABUUKmTyvXO/lhsVPM0vIg6IJY5hbhUr5Dpp85M6mCXGhUPAlmYaJxmvB5MP5s
R/GFMR5Shr06jqQy92auoWK6vceA12yphIz7ODfjru8OKPQ1lspbk8R7A6UllxDc+fY6t4fIbNH5
r1Fv7Npw595BVI98rzPanbdVyfBqvzuuSvWL3jiytJHEtw2LS3FOYlCFoKDHsbU8sjD0IEkkThan
hKNHsPeQhEhB/qLUzMEK78oTS/YYK4LsLBjVRPrBSTtwyRWV0TgzNWQ+VsP9tYkfx0DPsWSzOBWC
Qk2p2Kkl3se41t0SalUbjLWmbece2vUUvtEDsjb5LffUMsewglE5IoarttNkYO2bUjBxaM4STIIU
QQJCmCIsscGhB5qLuJmkGYFwl0O+H9jxTKKnybN/t3MQdB5B6z0g6fcpga95Jjf07Ai2AIkZqLI4
cN0M9/YbSveU9zfE635fC9OueVFuDsUJGDk477dM9B37IZunSjUbOR9YLOxdKYNvbG5fX3sNvbnX
r9Veu/ojO2SPYB8CaZGRekUfy8kktrQKgka8ACnZWZYdTpvQCeEVT93NKu5Y083aYlP+YGUqicYy
8WpTeCZSS6YHih/paI+WzaDcqlCA2sYveNVB/iPwDGrMxCMWKc0eyekyxF8WVWqDlly64/4+RSvQ
6i2/iHD4vG7rdr1xr6YCmMVGkxFwYhLHQwkupmQNH3ZO4kN5pmcMCyvlkLQTTNBp6vTobSfEkZyh
9QY6j1uPvReju51xA/iGFQXOaZQKvXZy8TYfkMMTO9HC4kQ4tnQ8zKcmG32DpyYe1W55so7IYQxh
JTid2CBjvy3lQj/CMcUGldhhdD5xtHxeg2YYABvWVMqiGhqYIc8Uei3U5YUq/CZqOxG7Mx3TNL94
tU6ccHxgcGKPhIPICtzeVjJ/Q510q3g/7Wiuv4kKFDiWqcHRv3tVTAnnOS08pyNQzLR0A2Hd8UUM
yc3Evg0sbzccqBExYo5Usy0uGXucAwpoqGqy5KWWMhIurTWnnZgufUIozz+Bnzn0/9RpEx06nDYB
cVrRP2NNsOWyFx4MXuQG5ZLOR7w3OJPCPICsJgKkxWwwSqnH6giASUkO9rBQn1qQjrNHAf229g03
bN0MlVjIoInVOKFGY3M2C/fiwM9fm2gSFtILTdcCqljQzN0LpzEvo6Qj4/5EaIA5ua1m3IDFSjjT
tYJURryqplRZDFBjW+3/f3RS18HZnZ3piN175MnpfRJccNuWFvl7CF9owx9Kudt4B5GUw9qjHCsb
ZE+evy/r50g9rF5i9kuhASRKMFv8+4LEdPayIGj/kQpKhKAktZaOI+GD9OVe5NrYF9FmjGIdCMn8
bS01veqTdqLvWfrsjPFbnqVR68/HpvzL3+9KyNTDQAdGaQ9hnRf7A3NcpNiSRTorV3VQdxb491xD
BmcN+wHb9XaBpfPeyrUUk49/1oi5qeWBLfSKb8U4okkk48UEUnGA+FABgXOQ/Tour9tvXdHXKbZt
jyQQeaPbqvf2BwaP3JVpZV5NIbxhvVD8kRUPBR+ZcQAH/1j4YRtc9AgZpoAk3t/zO94OP2QVW+Tv
e32tjJABbYs6wjCjrU74T/bOwYRD2Ezu7t6bSNiOCWO+TjTIFnwbtzvdcWs4SaczKubvmYygOao3
3t4HdiEcfIDUK5iMgt7i7kpKbkTRwPvJ97QzHIdHOCaoc72cGKedBo72Xsv/jYORS5hrzPqJXJpH
QHXQltzcVMOo+GjoLhqvC/1IP5H9ZeWeSeghAfjJpeLQpPfvhwXGP/ZzIe1nifZjoaJLsSjR/V5G
K3t885+VuMEOqSiD4Qk+lYzS1kvAKKf9kNGwXDOav0yvERb2tCp9P8VYVTqM8v6ofrtVQfNcMzbQ
8wnUoGEzEsNQy+cHg1521OrClmZGFa8u+JnQ0cNVDN9QfrrmyMqLD1NM6CaES/MLQRxnaR8249xq
Vd/mdk1eJbJpFyI7a2alh/kPLvMRbiCYmGgSgGjXKM7H4kKO/gVJIHZBMAU03v4oWo31Jwysoj6E
ocsbxf3ZxsQ3c7A/sYN9oJpEN4Pg5QuMvM/4v52xD6wJi6hedFFgVhotM596AENpcbscummVnGCn
bLFCumURudyxRxSSvYTLrExrbVEtuiX1ZTm4cLjIZqsbK5It/OJsVGbxu2dJDgk5qJNZQt6M5aN3
fr56JwtL1bCDF1Dtr+gFsbZRc0Q4LlipCe2TlBJvpMhiWSCtMC2eFG+q4gQoBmKTEYqtcFOf4bFW
hjBE0RbEjCd42lGxLwNQRdZg2PxBLVarfyshk9gZehEOY+XWLccrExhDuzo1hoESPIJJSmmuXerD
cby7yVczchYTDK0tA2s51Hcx8HSzfzs02HYFpg2ax4bagEzSWF/Lt7Fy3U6ZNsUT2hUr8bokDyq+
dG3qlW9kF/XzUB/3B01nt9WI7ZKZhMPCWQXoDMllhHdrQt+wplYdxvDj9FMRGF1GrW2jQ9iVrfXt
Vy2NZYKGxL/vcLSc0yKiXXlbpCcok2AjJ2l1SOeGkCRCsHeySD+0pR8W19O4xrLEjq52M90Vxnnt
I1hMc4tKQNIB+gMOBxAz3PAjyNf5sGLSyfibcldh4U3vLLH1jZbGDrdm/5V+jLJlSpuVyaTxDU8e
mkzKfq8aidS8fE5HWIJNxotn+JcRpmEKJ3Fi4cPY7il3RE+0yPxYyon9HgqK4gxUcEdEIA/A8EJD
BH0r4Dfc6VcUlvOdSaoxSfUmqVbkGSXrjsKsW0calxQUw+TSHKyPRwZiSQIjPjSmTbbu9kM3oGII
Dd6Lq5iPBVWMkYrkiha9yCd+StJonSxso9KDvQtZ8RWXcOWAlti/6fWrl9fVoYfUAtLgBY0xwmPy
5jWM112C9KqpMwh3hHHp+z7OLN+paCExFl3CFYhbcLLlVIhbxTaOBEmZFXpxJZTV9bjvhfrwaP6S
td22ElFr1W3jGTc6rVOQFwVGY8qpME2qDhAunFocPSZbe3oqX6nwef5+lHTM2Ov0qrRBlA9XFNHt
dXjpptOTMzdOoXcpTDgmLJtVe0Olw2ix5YIEDMQ0LmoJ0Ulqfl5YcQvEWUwpzojlgshkiEp9BeAM
Y4xHF2wCx5j7IoqtEptZBkSS8f6OJQsr0wE/mVYnmbQVQdcgvwLO8bl5n2uivQTZNiHPkTLqMd3N
sMXTp1Y4xXm8vslpCwu7Zxm/Cbh7SgN/O1YvWyrx1i6tnOV6MfaNt2xiCqAxsaqajZJ//+yLSlwx
jXcw+qoJ7Z1/wUhzRzoyQoiywhFfTFusF5btIUP1wYnTdd8OVZDcI+ZednAamu1dcohxW3TRYMf7
MemtVT/qtkCQWVpJZNysgrSOYPQ7IKqyFtMRVzmaVDjttIRjjBsHY3xentBsIHy/tDOmIJ9rZ7My
btWEyGuCfHPCguxEy55iuH9zQqAONyc79yZGQYWWanv1ITwetWCmmvS104PFgAhNICFM3CP/TTzz
T0haFTekKHZrQqfSCR/HJuZkNFFHnAkrLydSJylwL7P0vY6mjWsw53qxcQ1kwnZ9vzu+KffLm9gB
+g/CON/Usqm4Ee/NLXEDfaxuTcyxHkqc2Cd2pYBGKRBeKRqZBPfDidrnxCY1FBmOpbC2FrpUekcr
/q6lNNV/8f3nv/Mnl797927+262jUCicW1oS9HeZ/xZKi/xXfkRxqVxYXC6dKy2WRaFYXiwv/4VY
+nabxZ99XCbQlHutg9F4WB/3D8LpIFm7PaUc2Q/99/+STy7fGPZ72SLIP99aHTAey4uLyfNfXFr0
5n+xvFj4C1H41lpkff6bz//pUxRgYbQ713oHw6KxE+n/eGNj/Xrth29s/2W1OEdeo0qSMog4IAlp
QeYEx1LWp32/1fwn/OTy3c7Ofz7+X14ufM//v4uP5P9NOAbc+7bqOIn/F5bKPv9fOrf4Pf//Lj6G
/yezeT7Hfc++/yt+5Prf7e8PvzUGcPL6L3nrfwm2gO/X/3fxmWX9k6Ll++X/X/LD8h+qk2Cmv6U6
pq//8tJiKbb/Ly8tf7/+v4vPDOH+7MsSK2DfaTRy/b0xoFTAIa7d1zGZtPyaXJ/+472/x4sKDBhn
W4+jov7K1a2frG1dJmgJTsHXIs+O7IuRHPuskJv98w/x/kDDR+BVCGGjFJdyxQI6l8s7SfL1gJro
/vaJc0+L1wXm6otMarUHq+svwugpXwRs7KGMYqFUkiAID+hehqAFyEcYxwID4/wd3aHRy79Ba+hf
STf2xxx9RBmffsboMM/fX8D2HzsGc+KrP8qUX8objsdfPeaIJfLWGNL/mm2E2Xw4B4UIkRVslc6t
lDpskV0Vg2F/t7OD8Ks0RTh/H0kEg6fkCxQy25aAH59yUI6n5DSLQyddgAh5Aaf3KRpvf0g33EeZ
FdkQvl6hq6xj6I4VP/DNa5u6M9pVlt2llUMSGhBCq8mUEF2GrOZ/wRN5rEcYh//J899DUb8kxAB/
2nWLVJTpTqctun0sn+5652VMEMRD+Vwi5shIIJ4NI5L05c3tBROixIn8rANd4u0Xkb9nXuaOjXFC
PsI22AAHyq/JhuiuFtlkHGn8CSX+QLo1/13AeCxTkd5cyobBeJH06mNq3bgxyJ8vUCOpWUL4pCFB
jSxXX5wTx6P62VHW7wys23+SS+r575lwJBFzSDMraBXjRhxTBEr8+QWHnhTzjfoAA3sLVFLVuxmE
9pBt7Fzb7fda+dfrDWwJ32EfKfcBJgggtl/S7HxEUdR+y0BAD+Q6PALao8lB/gHLzH5OAG/HOg6Q
xIbg0g39/qTzH+/9/kqHMT7Qeeq3fHF7TIMPdLOgxtPiN3gh/x7786KNuKTyR0DQ9niw0QlzNeR/
kOFvGZlJrsHQ7GNvXPp5wuAYhO3zhYxMYxasYhU6Gs6vJPDcUUWvkXFfXNQwUdqTnRjPqrJJ4tUz
GHb6olwoFM9n9LhqVvghA7XJherxOMdBD+Gt5KhJ8xIYOLoafxL3Bzlm3IHfEOqVzaBzc3Pkgoch
46vYqAtzag1denVtY7O6tfazNzde+/FaTT7GSKmdAd75ASmQLxSzwI+VP5xL3MAbv3pc4fX2kVwF
anTUsoAd4SyX5ix+IK+zyBkcqCV4BAwF/psw1jhVz/5JYzH5MCiEOyGXOYOauH5auNTnrXU+2wr3
FzTwko1r2KTHsiEfSYbtWjWpXXjGtZ3Di9BWrtHfW0CUyF6rAU8743sknORu401mp4Gvc7lcRvjx
uKTLu6YJ8qx1NpAn2B5CuiLExUc8ttBq6ItCS9PmwE94unNBGUeKFn+rINISZZ4FLrMzoE14lJtj
azOgLu335oHwRRTNsiVS97fXrx/WxnsDsVsf7VZADILl9U6r29oTxXKxcK4ksq134GQWefnJsNjK
bt4jEuiAwjzCYnhz7fo6WdlxLoRotapMDVTpPrAnlDGkMrbWt6++hiEyppQynFLKAZUyzy4pQzQf
yEwp6SChJAKav88BsClTOuJsUZoyRhQWW2UmdHmN3Rf23LbA2WU8ZW21x6Ynf0KVocKoykMyWsLX
xHIUBmXA4Zg4kqINqO0EqkgoQNk+XAzX+vLLMt3obn3gjD/WqN82If2wf89KwG53tIprfePTiZZE
TlARgYEHpAGPTt9uawikgrLNgVW+V+81MYIj1xkwrHEwkE4LDT1JwHJSuP6IEUjwyRcSH/E9aERM
3NIO579icFaF5PMR8G5Eac+SFPiZlO5dXk+CquL1Zu/9mH335IHHA5lhS81Or7NHgXuVkz48qY37
IOCE7LwzsUmVxnNYCBAcSfkFCTWgysYnTADtEHylsveyzFXVywwXadXg206y8ZQ3lBXCjjR8194I
FVbjU7KpPTYRbFlEIYdjG6vRPjGS8BithMmGmiRt8zSLtW3W4o2UgAfS1V0apDGtzVytolbF30V2
TDtsdlOkHCkjZlYVy3HFy6GI+t8ZSQFNPx/QzvKUDh5wPNOiBMU0fIB0KAf3CZEsOlgFjnYkN2JR
aKj71BY9CIJCHq8UGgOLmJ5H76PA0RAB07DJMfP9sJV3Z9ADUb7badxDs0SK0hoLC8rvkWdo26pw
YFDCwa1hlCXIBSVLRuaN8JrFjGiII14MlCH7c7G1fv2NrU3PwJfCciayq2IiAaz5BJAd4PFKZPco
bjKsw+we3p6TcRlx1yZ0D1pxeXPtOrwc97PIZTs9hslW8UkqVkSScMWXxLWt9a2rb1zf2PyRyHaE
RM7X9WebdM0P4h9Ulkyk4qYeXeh9rJaNP70W2CqsodRbBZPJt9Udh7ZilVz+GpX4LFlLJyeucLd9
seQ/PZmFOHsx0pCfRLPHQzzVGIwW9srHw+UR6YukvMrArvK0Kea5grOwMP4f2IgsNR0f68jA95jY
9qNnTyzsFWAGD4npfCwkgsvfzHlIC3ratTwZYadnnoY/bRUFFpFF5/SJWNeoFZKBZpxUtxyubHbY
+jlIfNm7nfEu5syS48sL1fgnVdVp7A2yIBhm93vAbRu7SFaRswDG1dT94UsviTOHK3S2x5+nz1hW
0fHFGKXGFLM9RboAb2UFUl6WKR3YEb02rEXyQjQsrfE19aCmYQgnxFr9oN7pSvQNPOlHDgqHs0AT
YRcJ+KPVG+0TroNWGkSs1UizjjAdBpaMCH4BXgy6aLGslZNK38o6WNUkJfPTtQu1J7eD88ssnb5q
7NVgOpG2lPJhVGwpC7swcapd8V64nT9hCGka0DC5amHoSC+lHiNRwJvOaFDDsLG7ymOSso06t2E1
QjVVdBdzAUp1ueQ6jPmprBqBMMEjXTrKppF7dows0UEe4Vwpd7RbLy0tj/b3rDeOuGHVfqoq0Nba
izYT8OOKFx1y9jK9h9XYu91qVi2RXFasx0VD0BMkqwUfZS0MhUd/iglLYntZEyadJt8W6bfGu8P+
XZH2RHdGaEIs9uAx2GmsAwDqqytehPB11tOon/8QBPLPCR0Da6sEwnizOvTS5c0FDKqNB4b/iQew
BUFayy9RQ7YgMWJw27GuFzJBbXvSdOvZNnFVDKnpx8kk4HJ0lD2BdAfDVrvzjpkaq0Q9T8EC7VH6
kkT3x6RIZtUcKgdDfauQZo2QjsPiOR4ZvvojbfW/kYfiJ189pvLm13rNYb/TXBCXgFj2Wo36aMzR
CEif9RHdxB1nnIaR8hgPDYzUw5BrM52Qfecef6inq5hceksNhcnvEpunKLImENiGM31QJy+Xg3eu
TFH+hDKHJWb8sJ4oewCbbZSCvf3Sek1OutYdJSwdqT+SYFJifJj2VEW0HZy8YYS3ChsrHUM7Uar4
fsDwBATuwvoYrdxJgiu2WYbU83g8J8juLb636vK7IBynFX1GPaMDvtNJa23brCsuSViCqHUmMRvi
sLXXP3ghaWAmsFfpHomoXF2o8zDmm4tPM3EUvRXHe77XH+7Vu/Z7371WOvYmgMC9WFkEfCAqiQ64
yvnVdNubNKKllZlmUN9e6uk7nFMeT7U63gq0cN7USFs+n4pZR5aXKKqxxmZHtVJnOGDcnGvvcOJ1
pm0FMYdQ1LXWCMiH2yTjT6ZH+ZfzN1+u7w1W8rfT8slFeNIdWw9W4cFt+0EED97e79Mjapn2J9WE
6qKtECo2D1Ojqrp46erm9bVL1132NBFWU+EXNhRqTOUv7gxX8+mMVCiSN2hDDmSjGj37Z4UFyfo6
tpD4XKg7SNyMORqMwf0+kgFrHivkzSNzV+JcoD/KyaZDs1dFAsw3h5+8eAod5O5B0/Hp6txF/CO6
wG4oZvTqxd1Wvbl6ca81rgvgQkM4V1Sj/XE7ez6CxPSY0Pqjg07rLp4jI9IjtXqQ7G6nOd6tSm88
+rGAjgydejcLowXno6JXRqPf7Q+z7G5tlUNRRESzPryD6cedcbe1+uzvzZWmUNYEuEu+j/d0H2tC
o1v6i3nONHdxNL6HfyvDfn98P5vduV053d5pL7daK9lsAw4C8LPdhu9teFGql5ZLJfixtz+unF7e
WS4t1eFXt9NrVU632q2l5nn4WW80oJHwoHCuXm6vzGWh/UMsplVuXID34wP4UaovLu/QD6ihceFc
udzESjB+7+lz9cV6CQve6fZ3IG2zdaG5iOX078DP1rn2Ugvf9u90IWsbXi7Tr3bldLG5vFM+hy3f
7Qy45ZBtt9XlH2VKiT8hJ/xq13fkb8i71FpcLhYwPczEHtRTbxfbOyv8s42dX6yfW1yxZ6RC83A4
94O9VrNTx/toGIThKOukwVnK3LfHt1gvnisu6vEtLZYKxYYc4na51WgtqiHeae+U68t6iMv1crnU
sIa4XaiXzpX1EC/Wy8ulc3KIGxfOLy2V1BBfaCyXaGR4iNvt5oWd83qIS43SYrGph7i4XLpALaIh
Li0ulktNNcQXdlqFnYIe4mITiKJgRhkaeKHQNqO82Ci3ihfMKAMVlC7UzSgXd0pL5UUzyjuN5mJ7
aSU2goeHc2fu7/TfyY4673Z6tys7/WGzNczCk0PijPfR/edOZ5wdw0EQE7Wy9ebP90fjSrFQeOlw
bqffvHd/rz683elVCit7nR40CCcPXx/srqDH7m0Qk3pNTf7Wo4P6cB6nLsPt0guBf/HbNryda8MC
rRQvDN7JF3PLgvxtW1kOR7jwQ5jDO6/XG9v08wqkXIi2W7f7LfHGRrSw1d/pj/sL0astkPfGnUZd
bLb2W9HC2hCYw8Ko3htl4QDaaR/OoVgAPXmH+UdlebEweGdF9UzU98f9lUG92cRBKp0fvCOKy/Af
THQ4l0OCu+/0FVZIrKOYKrPCI1wpQm4QQjtNwS+REtXL7LDe7OyPqB630tIiPJmj+dqtw+EPWlbC
ZsD/h7d36vPLhYXFwkKpsJArLGYWCqKImRbxP9lSIZ6oVMpA62Fjvt+EE0+3fq9C/tMrPASlAg+B
GpJzhZdW5OzScDiDI87TSKAMkEPiv9/GM6GcYfidOeR34wP7zfjAPG+6L5rqDSxB+w38zKiKuj1+
04ODwgqqoO60rPzyiWz9ovqJIw1baIWmRpWEyzepLHznFVbOLU0tDhZY647dauYsmZX+oN7ojO9V
cuUllfbdd0MJieTPFXgK80WP6OMUbpMyFFm8X+919khrWgFZDbbncq40Ei0QXLOwSOHgAiIrhhoa
tw4heenk5LnzI5Nl7gd3WvfaQ9hLR4LS3y+8tIAc4f54CA0BmXSvQt+6IMT95XzB6viFw6WkZNml
wTtWyiVgTrvF+zgSxHl4PeB4ayaTKy0pMsTlCKOFJEu8qg6bSK+Cg9karnRbY/iTxUD2uJayuUKx
tQcD1QWZ4348uVVl0eYCBbFMVI7ZxM59m08BE0eyRD1EoEDJ3+TWbueD/ShjV1AqUQ2wxO97zKBg
MQNa16WC27biosoqdkv2sBViw1Z28jET699xWJiUB2JcDHayRCYG+1qGSsIGBEYH97aR2S5Ubwor
eDeYJZGJ1p9KCucozZk6PeoCMyjdepx1HAtTGD7BkfB46YULF/BZjCdDNVO7w7RwlwduuVAgbt/d
ux/g7t29jDO1tPVmZAYx0P2GJ7hr+xsGSlGxUjGhbl/Jax/JAm6dJA5kZA3+LOiXd3f7Nn1AuU43
ge149LK4FNuU4Vw9xFNg9u4QuN/OsFW/k70L7eTiRV3W3OntAlMaI7NrhOcSysGNuStXTHZRU3V2
SNXTzjKC462/TSWtM2tlmV4WrXLhKEyrwoiYKLmoXQ5eZO6TOCBpitIvH+we8kavKK2sJQCHS5Vx
GdKmKrfRMiYJVVUsnae6SIhy5+PQE0fOLcfqoZqZg1l5l/BhnAWU8bE37cteO8+57VRS97DV3G+0
mtm9Pm0P/DNzHzeZBW/roLV7OHcxz6efi3k+02H/4GQHPVq92OwciEa3PhrBIQwGE89Zo4Pb6hFC
hQk84P2w/041In6IW+C5QiSGfTjHRZ2925Gog/CW7dZ3Wl043v6bb1whJNISmXayZQqqOh+SfQVZ
umOljc6w0W2pelFCgXMg1AmbGHy5V40ulKDOanRuOcpD8kF9vKsSd3uRaFaj188XRLnQLeEW/Xqx
RD+y9ItyuBWAPMLln5fFly5Q8UuQNikplBlLG27JOWT+UPt5kEpfL5b5F/6gHBQVQRceCSi6vBwJ
KHjxfCT47AyVwXde79D3RagQkpVKsQJA/KISlgpUwnLRlIAjp0pYPs8lFBdjjUZxSjZ7UVwovX1O
LEN7ReH1YrHk/L6AW9P5t4sFcR7IQBQCw0pyFo/WuRIPVrGwSKO1HB9ZKzV1108OR37gKCr1u+8K
IHHqbHGpxONViFbfhTM+pFqNpy1x2mUe2xKUS8sAeuwwIVMELpSD26gKKcbVDMZI/ASNA2SGAdYk
ASsuWiVzfVdTEwPVFRd3VgOhyhnHn3xnjp/JsLBoffeRcvS4mN9ZzV3MD+xaUeyBWv+NAsLICAOO
Do4vHPyA38oO9xdkFc5eFsrw7wEu3Adk4/BEJXXskANR1rlZczaTQVbYJ3XObmnVYTUNTbk4VYpw
8bvLgBYFPkMRvRohg8NpRckf6Gl/OIR95xJuOuppVpWZW9aP5BGhGtHO7jz+eb/T08+Jr+12ms0W
PBsP4ZxqKJhoVpIsc6YiLgheWbSYckuiWMotdcuiLJazRP5EXs/+kWblmM3l9A0Ph/7R7PFzjHCA
d8xAUCWc2tVn/6oTx4zVfGzwJzS/WSuI6iO2U/P8AWyfi7jfFDma/ANycXn39ImJuqWpQtq9yWAM
CvNZAsd9TGYrnzoxGbRVCwFdmijIQGySjPNALwGyQbEtoqH4Tumm9I3QjaYLYKrl+gVxAQV9+D98
c8gGXp87QKIp2QSjjF9d545g8DqPGITrFbZAXMaJNegYlHIMImIp6BtjUPzUTH4ejE0jnZGE8QpS
PGX6lKIE/OfgBd/wnC6Jpd3iYr1IM4rzCv8OLpjfWfi2mz3fzS6K8kG2/OqS/SpbfHPZzpotvmtN
vQxdwnuNdXHAy0kyB2tUQaaMVlMNOeB63ElcX332f2jXikfslHFSnn1KIYGl+6HlZURbjk180Dwq
UdZwMc/SZJ5FyzxfKeA1w+Hcfy9Hd/b/xkvtb839+yT8h+XluP/3Uul7/+/v5BP2/55D/w8O70Lx
hOYzYl4BiqJFUGp+7864tafuIHMUKwZS5n4qP+yrYNlRyyDl8pKYi4msKOVoWKmKc1FbTXKvyNMC
RAwrYhTHG7QCvpNMSH3KPv9bcvliFqJj/XCodivWkgghwSrLdmnPIdE9qwYcFx5qpE9+XKLnJlzD
D9d/tLFpmU5Rj9HlozoadDvj+Wjjithe30JTl9r6T69vrYlrW1cvrW9vC4UxuwC7RqvbHC0IGBAX
qhvtZeY71eJK52KVCl3pnD2b8WrDz0G9u98a3SDQ3EiWd6Nz61Y1ugn/ohU7QSmUwinRhX+2y4a+
U45IjZUIFG8S6bETTh2m/PxbmOOV2vzGlYkzShM5ShM5Splq3uv2oD+q0l3yfKqwEFWjjG7FaH8H
1js+Li5Aqmwxc6tqnsGTs0VIjPaLgRaxBY/5vb552at45kmBrdybjxUxqsamIJ6PbIhgyVQj3SXI
yo9H9uPBrYR542/p8KpbtdYdInIfOCs3mGcuMydjjiLnQIVLINyocjpmoHGW4Un+IieWpPDGn5M0
/5DAyOl08Cn7tJLr9JNgWMqHfADQzsPG8OmRdB+mQyoW9hkvcN1qE4ZQh3XQMfSABznppNW/jkx1
UkIvsEQgyUmxRb0IGoESZCmeyUwA+N6KUZlQzInxRGeObm3qa7fJwGlKrVxzIGYVm0QBPVoBPqeU
YaG166ifOqoktSHU0mlDMXtA5VnH1w+5bdlqJeTxoneqEIh2aoqDaKK96f07FgwQP5JLZ3hzLdgm
Xpo3Zywo9pINCU9WmWkSvtlJ7Avbr488L1X4XdtEiPBU0mL15ZKFym7XrOG/3c1OtsKGqw+EY5AI
9qdiEPbcw1DaanLftMf68/9JQYV/EQLo97rGLItQ5Kf1MhAAIw6LbnDEHVD0yC5XFapt8iimhV64
VueCPpzBmK9SFPIC0AaA/RknH0uXg6GwcCQ0jOWibuZKkm8olqCaMndyoUfzFs22Dqoy4Yrgv1XV
CnpQoieYLpDJESM4v/NIFhVPVvLTJVQgJRMuWv6QhdqvSuadU5C3jRKvopcZCmflSufejCZaWE6f
uhUxbREHQiFYa0nOJcZqcxs+Y9PSMWKzgXNMbAkdMN0oCkmEd1RIZH8eEyQodsrz37FM7nBdbkA4
vnOCOPIAhYdAtYRAQcBSrJO2Ipm7PYMXyBnswZOUnvlu9Q98/qc4sn8m/Lficrl4Lo7/9j3+63fy
ScJ/I7Pf39JdTPCS59JrGwteXOJjz+cMAxlK9Kc/iBySWFvQMvwEpX8XuebaBmO/yUVCzqpy5UjP
VCjl/4VfHxPaES5lWnD22X0ecQekkfEHdDR4zHAuR9Ru2UYb2iaDqsW/Y5gGDf1iIVNhaGWj+1CR
crZ+VtvYhPMmSLvb19ev1V67+iMjjPg+Dmdol1ZHoH+iej+3IXskphsM3W8VNBMi0cgwNs8/cC4q
2LtJ4hApHYe85FIAdTBQ/0jHK2Jk6IOr3H5/zypu2Rji70+EfUYijekvjS/wJ1Dre+RoRFgYxxZo
wgMNQ/eIgLYEyEZ4EfOYb3MCl2uJKDmIaYRNGvbRzU8evCi0tci+I845Ruwo+XMylgnMcAs14mz4
nz770hXx0vU0OQriJKyqADcxoYIi9FGhCp5EuRAgJkaDMDE4eCnFqCrxAvfFfRVIZwneyZpklTkE
4ZFnaOsBJ1I7QEacu8jhU+fmxvXRnRoamlvOKQGxXUeEU3Kqe8V5JK9DA5F4nSC7HPRRlWGuWh7r
PXgKJJ9TkgxcObUok/vI0us7xZjwlbIkHTbqSC4XAuZ77FwTOyXIyDdOwFLVKidoVSJFesX1BxMn
8qjuoiMcfB4Pe5xUpA7LmDR3DgIXobZ9lLXZbag0DFQuR0wJMmrcX6i4Tg+GrNs1hcV7+S94+SJB
xT73su/3YgX4rZmWvd5sEnrIvYx9tvyI9D2JHTKEBVzHnbz6QYtCg1rUpJXGQbr0iLE3rjemZ2ZM
MRoidIU58uYGo01OWxOyXlvu/cwGXXWKI7VDfF0817EY1SJxzSKcMnSQRDM/CiTOWqkqViDy86TW
2BHlNCWHY6l5K2p/5wQ+4Vz5/S64ozhFcnAve56gBQ+1ll82ibFu+PRD0/ZlbGlKMCzdvISjBE+d
e+p3Kc8EFNNl2ck/45UU2ik3rh0su0TUsXnFg9gpyQkdDYccP6/hDFL9+kLZ/UBq06k5Hvd9WvFW
YLcpo3R5czu5CKMwidGg31HvBIz4iD5pmphvTng2h1EfW6fRYyU+KTTjuLVBqPxmqzsJhF9P5Jgv
UMMZayAf0Q70QC7lL1ie17KlxapIb3Q4N4fkWttrjVAdpcUPtpVMzWvBhGSRjC2ayDDElnhSzGjp
TFpmPGAcNiPx/kIiVMnWICjwS6OvHufoToIqjeyOLVkl/i/TB5nLKdgAuH35/EMD26lu9JAqZcRd
tEp6mFTjGbsPnqB+5AzklKbbKjmtbNzv3ekh+EKSj7SNOmm23U/5phN50YKgZcfxdoFQnv9axOYb
mpkLKDx0HX+ACZH6HsuqTvaEZGl7xktRxvLHZUpBOK8a9KM1NMSCz+lRVXZSqqkZ+Ive1AadpvyG
NWg4Qj4lxl2/VSRolVdFlS1YcWUtx2Uz5E5GrMqKR1vPvlvLJuakLS9bcGt1/Gm9Nlr9tuoza6o+
vOONVODwksJzAaXnxq66AyNxnP5Fh6NmpuatqWePFggJmQ58HxCGtQOPIRGyrdMdo6Q/5cUAfz9g
ZZk6Y5Ll2+eEPMfbxzFhqdIZLWcu9hAsEc8JfAR8SvKI2oGP44rj4NbHdqtszkNnZWK3X9LD9yxL
PVoFOR5aPncgEkzHunHkkzp5e1/BoGaVLLUXmBScKpeTUAyYqhthAIPThL/MS/ETyaGPvaHWysmH
sLgeErfwma480hN/YnNCfs1i5AfGXCpn6SipWVVzdTGlez3VjzbbTKjMqVeMWMvrQvfWwx8oZIRH
tD4cQFGmMAwAa6r4yczqcq6V9CqTus/Rnc6g1u4gEpWm9iw+HGXNatApRzZ8Dt9Kq/zxq0fFdygj
MRorMWL3WAVaI0OPNZs5Y/EZmcFhFtCNBCKKKwpkGlkBahTiaXjKUWXv7nMuQzZ8IgPbn15dR2av
kzuVXKNPE/c/QpThJuXCwBs0lHux0Q5idHSswXfhOa0pTM3P85ScBVrKePyQmaEcolW7ylyvddc1
SHDfTG2dP7dGVpksudeMvf4YRDNopC0PuaxZ/iDaj3Sp/m2lru1UVSyFVYRcl9ETOgSg33pyGrCi
vw8wSMVOLJNsVM6trlbUzRxBdb/PZvQMpP6A7CC0pfRTR7AARoQxLggWkCRwhY97JJnvuH6n5e79
ODzVlLUptpvVVMmeAGsU47uxKUPJSPZKU5f4FKbyJ2sb1yvZwqG3jAg0L5sV2bukZJMJMQQySEH6
ZW9FUarLXJMZa5T6QTSdtQY3EaTWUz63jO8sf/CluSesvX30/LcYNEHvfI4O+JidG9i6PXEvYWgt
vI/65fP3/8RN5S505cRtZcomGtwuVjxbhin809+QVqbm4fv78FwY+jFhTpmKZHMP4xxbzp8jaYjl
1dXI36/oq3/HrgdbspUILwJit42OlTtOmifCfRln4e7ZacrukHNt93wWZDUuiQ/ZSUKs/mSJIiQI
4KeoX5WmyQhTKlDCyIty7Yx31jt5jh48+1SdJ2PSKxudPXaFvRPmRczTAqsI1a9MLn5unGm2EmYp
vATUeMuTmdwi1VGl3R/etgIU8L2VHgq1ccj7norSyf+aDp2/IHg+LftTsBU8pFA3F+L7EzMuJfR3
ev1mKycbbqEuqnOhs3+mA6ejP/d16v91H77/R2+IP9f9f2lxubAcv///Pv73d/JJvP//9/hVPgHH
k8cNRy97Eos+c0xAaV/IezGZBRH035fsUN4h/obSPeUL+0eYjI4qH0sh07a8R5DETu92bTRuDTRL
sh8SX1Xy5mi30x5bh8PpF/ZSskC5TkO6p17RkgXJeyXY4wMFRBYbLcTbZMQin3nHmm5YOIO3BStT
SbSxp1cbaYboHqaGa1kPFD/SMp6LHUd30Bvb17cJTBfeyB1KXnbHIIL3LIZsX4cOFGjpuL/f2IUU
65uIdHk5XgTppQvEt6+sbby2zdk8bPDYaCZYZ5lrQWmV5UY6UnvxY+krJk3Z+ApbBphIJ6NBT7f1
ZZmebHU7I8juKx1Obr25xOHWO1dslt2wi8rZmXVw7DuU42SBhW+a8KaqtsOCEVWqyUaFGdETH0Pn
oy355AaZCzkl23oufV58lLTQyIeBBs0wAPY9jToEKTMG98IX6vJM6r+J2jxqDN3Z+L4AL16tf2Rw
bsVj1271Tk1e5X1TnXSreD9t/CW+oQq8iz+owXhaxKuY4qows5vCTEs3wSx0ij1oYHm7eKzm3BPz
CJhtcUlnW89EO+gaEzAIimHNvvigeHbibojJmPbfaRMQp+XQMVWj+MKDEbOuwE2B9wZnUpgHkLlG
gLTUWUo9pt1AKhpYU+veyj+N5L3bC/mMfFv7hkNTs1RiBQ9NrAboV3YjNGezcC/LFOHrEE3CQnqh
6VoQ7F/mRIqFFs3LiILIuD8xeBRyW82E8KWtWkEqY4N4Fd+L0eDjXnHalMczkUPeJ2/hGMmFhGU0
d4Wfe+MOyGsSiUNG4JUBXvj+yLbxzIln/2p68vx9WT9bLVlGoBz2SQVU5JhoniAxnb1YkBnU3s84
kKX2AnIwPfCG2hEuQfC9roHxeYMc5UZsnBkQ0aY6yk3j+d/aUtOrfprT3PcsfTbG+C3P0qj152NT
vur7uxIybW0fHt7882J/YI6LjrukPPFJgV8uV3XSc9awhbCuTSmo+1g6761cSzH5+GeNmJtaHthC
r9i7SMZNsGLXeKlQyg8XEDgH2a/j8rr91hV9nWIdx1MgcrT46u0PNJV7Mq3Ma91P+c5bEiLrV2T3
fxQI9r3ih+w7DhAHWoU4ErwE7zKQCiqKNkq8v48HXX4U+fteXysjYibryMT3RxP+k71zMOGY0ZO7
u/cmAwqNNZogxHt/OOkhgM5OfziCb2MOjzVJp7W2Xmnq64239ztDWYsy60+9gslId07mGkfUlydk
3fSeAq76WCE6fWovJwn49KUy8bCcSxiBzHJ2UeYfR9IKZq7brzd5ex9KtzzL0yA+GrqL5sJYP9JP
ZH+laat+zL8xwiVyjFhyZcBq3cLTA52BbLn8XJa1qn+nU4rd5qAxqlL2bFx7c7n2Q7pPu7JBcVfc
ZfTyy9LD7gFpAhU6D2oe+NTv6yV8a36qEC1YFX+ZXiMs7GlVPveiDMWqCrjkmrGBnk+ghsh3u6X9
xA6HIZ9btqn6lXHLNo7MyoAylJ+8YrPST9YUE3Kc5dL8Qmwb29nmVqv6NrdrMgwtjTSOrGFWepj/
4CEDOhwlYBBsIzPRQhPFHP1DjnQhR/+CJOA8IKptU3tCOjj7o2g11p+w+7j6YNFyo7g/25hYbt6x
EoOABl41CY2xDsDqI0feZ/zfztgH1oRFVC+6KDArG1XrN3oAQ2nJQNpNq+QEO6U23LaS8o6NJh9E
6lGqTGttUS26JfVlObhwtK12rEh4FmSjjs24nyncw7gVuJ+P3vn52CfAsIMXUO2v6AWxtlFzRDgu
WKkJ7ZOUEm+kyGJ5cq8wLfqShI8XWhGXuvX9ZktcAmEfie3Sbn38o2vXLdfLz8hg8pex2GZpabqj
1pa1HKzBsPmDWqxW/1awC84yW5mpF/4KSwfqluOVCYyhXZ0aw0AJHsEkpXR92mLdTb6akbN4wxXb
jcWUvjqSQ62cC0OD7bjC6Zeax4baQKgF6rShCoiV63bKtCme0K5YidcleVDxpWtTr3yjDMHU81Af
pS+j2S6VU6JkJrHg7H4BxosxsYzwbs3+mGZqbfssp5+KwOgyam17s7a1fmVrfftVFwQopCHx7zvi
MDexKN4cIO/K2yI9UcG4J2l1SOeGkCRCUbplkc64xjUivsY1liV2dLWb6a4wzmsfwWKaW20b5g84
HEDMcMOPIF/nw4pJx7/VriK9X9TOElvfytvTtB6fgMySkNJmZTJpfMOThyaTst+rRgKjqtJzOsKK
8VCk8eIZ/mWEaZhMkxie/Y7oCQrIrj0oemSreQYquCMikAdgeNEwk75pY+gVKSak7kxSjUmqN0m1
/DiMuqPoFmmONC4pKIbJpdkiO2trNajXl9Jkkl0MHN3thyCmkAd3V7uX+HFZ7fsykI3y0iRaXw/H
JlK7XBt6kU/8lCYkLn4ShW1UekwQ/XoiY/XFpUYe0BLbQb9+9fK6OvSQWsA4fiaMCWO8lCC9auoM
wh22XqriuHXYzpnlO+1f6rNo8nzCLTh08UZWlkFuFds4EiRlVujFlVBW1+2935WpeTSl06twghG6
Xt7klGeh4PhSvdsFPjuwBocvnbRj7ZFbi6PH9HwVWeUrFT7P34+Sjhl7nV6VNojy4YoiOnhmmVlL
JwZMWDar9oZKh3bU5QJvKZTGxcoiOknNzwsrvKI4iynFGbFcEJkMUamvAJxhjPHogk3AI8uxPb6K
oGxmGRBJ0KHYyMLKdMBPptVJJm1F0DXIrzDGrXmfa4Ywvo5laAg0JfnUYEbjJdGzJzltYWH3LOM3
wXaZtvYntlSyUM1cWDIblYyJKeRmbYCSULNRCWJ1masmhFCgax4ae1lJiLIM8ltNwZE6bbFeWHbq
5PmFjmYuSGSoguQeaYQqB3kK9vxsw2/RReOaZ3nplVZfLtqrftRtgSCztJLIuFkFaR3B6HdAVGUt
piOuwqPanYNw2mkJFXbIeXlCs/0M/dLOmIJ8rp3NYiT0DpzGJQAG4lawIDvRsqcY7t+cDPfP7ty7
Odm5N4mjzd00cHM3Hby5iXvkv4ln/glJq+KGFMVuTehUOuHj2CTgOz5h5eVE6iQF7mWWvtfRtHEN
5lwvNq6puOI35X55EztA/8nC5n5Ty6biRrw3t8SNzbXX129NzLEeSnS8vJUCGqVAeKVoZBLcDydq
nxOb1FBkOJbC2lroUumtad+eU9pA/3z2n2z/i8P+57L/LZTPleP4X8XS9/a/38Unyf7XioccxP+y
VOtst0vKdTswsqelZ89Oo6jn95deXdvYrG6t/ezNjdd+vFbbuLY8N0dpSBGmryURTXmAQky7db5Q
qeSLBdFuFPDbOdFu05fzeM7wWGN2TaRMNSLbFCk4xP5cbK1ff2NrM5L8Xh5OwlkGrPzvNPZiOcMZ
fi4ub129Rldgzj2I7suN8CWGvFe1LYob/b29eq+J+OKdwTLda45Cextvw2mcgWxosipW9mcKrJSD
pjz7Ir1iXUnzlsxwwdXUvMmW3VZNpm76kaUp6DWImPm3YDjy90d5GjgYM6CJvDuI+ZXByqGMNi2P
BVyfhGudN9OfiVvoQQ6rUZfElatbP1nbuiyyHdw61yQe+8+TGxs4eJwWl66+/vrGdSFFpw8Z0uzX
8ONL8oVHQ1n6+ZiuUp+SrPfPGk76SN4pkYMd6dTVgUFHK4oBVjr39jmnOQp29gzvI2l1Cs5esQlN
XXrRQMkk3A1EmJ3EjpF61LJq581me33Sf1okNJORqTcyZEIcJyJaIf7ZSDrQP9RHnSO2T2InAzrk
uIWDCKim2PU1sJA23yepnHnRU8uHgIEtlM2fO8gWEW1Oo+yJmLIGpoBBBOq54uVOzqKmVWtnlFYG
n5JSxhSbwme2gIv8bJoRpfKa/FqrCCqYC3RxY7aSfN7YbhuguxlZnsMneZC+Ll+wdg+rqMszFuWP
uN5WXI41hYSwaz63S6YeOJ9bb3/qDbCc6Bn84Vj+04Z234oIOF3+Ky8tLhc8+W+pvPh9/Jfv5DOL
/OdbEnE8TIMOjS41ceMiWxY8qHc7zRqs+UW90mU0lc6gSmYxaT9ECqJ9dwbi1F+L/Fs3UGt19mYu
/DeVz/jnKo6q0hks9BeiHAb9sMNxLHIoDqygf6NzS1wUBVy+9H1VlJaWnOIO07CM3OsQX5S7vP7m
xqX17UQ5jrp6BdXr6c0rXhfhQbUqyhJnSqSKIppEIlWCPwr9HX6WnS3VyrgoMya9XwoVjAXynyXZ
Rb8TusujGk1dfdz6Gp3WjeM2FUDawLgqlqAAL0D4KyNX46+L5usSSkSsdzYZoDszUUYo731JHqni
1yMPuzklbs681BHA2V/pJLRKIhNuDXRyVfYXZgVFYDnvkfVI6zCiUBGjVqt3I1W8dfas/zZ5YtlM
Eq8AYyCzFe+egvtU0dcEWKKygJFGli4aX8UElDAZUFcXTm3FmHDTl8IZcFSDVaDLZHKOcDWQJ6ka
nLRgPWhYMS1PuCbM5Vcl0VycKRkNWo3pwL/+gCq8P6Q62V7Hgic2oHYG3dhAFjOgVg4i6uRqrAH1
M8WrcvvfaQO3GRr2Ko+HRbY+VkGi/COhHGIZxWASCNwwceIuKMcc62hiilAlBApw8zMGHvpJ6+BE
6vBBRz2CKP6c0WnZgeJv5KFF289ycJTBsL/b2emMKxq21cV+pBu8bDwGybMjqB2xm3DTZfAnQn/l
42ZiTE3XvWVB8G3qFwzcqf1IlCr+M9zz+YLgJ2ub1AFBAOx4EvtAum/+XU5NIFI/U7EGTadf1RRI
th1UI1dTpRUKZlFNlVEH36umFoH91kGAb0o7hx1UulYd/48UlZKjN6xS7++jETcjhuHc4OJa0Whg
5q3cmez0rmZdvhnt71VT86PdemlpGb4zTphVjB/OjkjTAqjAAIr6Xtlc4JjSlXaDfbxVFn6fo/fW
YSSg+AjZWMSDqTRbI2DWGJ/Po21FZUp/LvZaIMo0BAbdNidEpWVLXdvaeHPt+jqdNbmA8e6wf1ek
Bv51vgmKd4Co7JHKSlHxeMqjVIdjdsMTmvoo1SV9jxEMqPb9XgOjwIve/t5Oa4jSm6hn9G4NP+ty
t5Zyxvx8/Ubx1hmYsbP1G6VbGfmtrL8t3vKuR3UV0g1rEAzIRvKSGbEIg6wFx0t9UFSgYFJ4KKPL
EpzrKGNitKEpC/yXX1qFTYuoF4oZiJ+ejBkoh3yh1xqPFvI3blRGAyi9cuvW2XzcigD3eSnf9GQk
OjmumB1EGxzcPA7uDuw48LsqZwGHGJ5i9HF8WnprvlzK0nB7zXV/OXKu+mixS9UFwr9XzQA4Atcx
j5VUq1EkXhHlkqgIqnSWnnXa81jOxapsNJ+VV6uyZ/zzovx1VibKuKH+zNRSWVVoVLmEgyYpJyrk
6F++SAQpHxZL5+3HnpCrh2F/Zz5/M18upfILQCYLIMyaMuC7O6zpIIeJG0CwcR/e0wJXNYZ9vHrV
qsd3FvVpIwibvbHcweGICfMXhRJuHRROP2Ps8DSMKPcAzpDAJ2zIdqkBHTX6g9YCbnfjPlp/joaN
FTRpYD0obl4PpDYwpuhjHIcvKLTvI0IQdg+kOcWS78fQNiRDjJQStQoUtRJLJXsbkeqUWJphTakC
ZMFsUHq9Md6vd9HSzJvaU/wGksAAj2+kCrcCiWJrggZM7o0CZh4qUVyHZpieEOOFAefEPMaRwJOc
U1aMqChlLFAoLJUSLJXNK+aQk+pALQedOleJP4BZmR9MLaEGdPjPfOesR7NY6ql5Tgm7CQ5JBg9N
42Hdi8/XbHVb4xYPGqU3xnlecE0+og11ecZEDP9S2WcL6tSjaJ8CVGkiT6INOeWwO42risBF+r7c
B7gbw9agy7w7VYD/SB8zMT5kECqSTAKhRU5BRpBbGx17CcnEpqpQfPKKHbDyyPX9U17sjqcw4pjH
1IfCbX2yFKB6pNoU5y9SxIOi6p1hzUsehXJIqc4RUPgCwMTIeqKAhgOOCuzK/J6C63hKrsPHdv8J
NoyE7nCId8vVy/eMhgqurG1f31y7npuzumcMXsN2kZ1BTwz63U7jHh73BFrVO5pjFPr4PR5atDWC
CSnjn76t9BTBEYF3qmZgSZLEGBSd3n7L5vWWohxeQ6vrjTthbbL1PntZZJECoRcx1bOLx6hlPGw0
T6Syns3MKXGfjTaVvM+8bUz8TB4Pa/07JPDrwxs9YGUWrOKaZICLLInDubfqDRA+w8GIrPtCspTC
F3Eh+U6n16yyusKaEbUpcnWu6VLC0vsicIpiF8DQ+UdaUG1sX2MLKv8qzDlrxixtoc1ESxcvYvx5
6hlFolcZ8EhsxkWekRWxrMQptN1jdoirvaFKxTxOqWzz02rSjJjpYlNALNo9c5P9vp3FnlJ/rKEJ
6txlZSlYdQ/RUKnqrBorqQVUqJKm5tlrjn6pKqIUdRS/YF+jzAwFKvrhkqJ4z1xje5wdtZLrsFI0
sCito6036OApO9vs3+2hF6jCmEjg63akGgsHKYiNsKCwqo6F8odRWgY7pQa7QlVBQBVPbJIgHjDS
svSxSXC9fP67tKJbyQuM0MIy1Kx7itpUYPnOdMR0y1UHTlOId/KU2iE1Q1Oi8IaKtyViZgyxzdBu
d+wmGzsyoo5IUqKOhJgN0FeoAakRCGt29Un9DJCiJuVQZXHaxAPPaFAbDFvtzjtGDrEyIou18sTq
Dq+laeOKB15cpVNHVRLYoQbyNAofVvYo//KYDBVMLLsxgzgFklGW8qiFo9sWu8h1zj+psXaFeVuk
3/JpP/1CuYnC3SyuKngEw/3iG+s3sI9KylqUxOMfAS2JebeP93eLvi4nVcSLHnXsxKMTnGXUQYfQ
4+ZJjoZzij6bRlgYPstg3mIGltg+bOdF7wTNpwESNU9RCryhUy95IG3mFWr7nzyBsfyBKcRML7TH
f/P7+ze+t6uQBUk7qtn0Y0ERk0cveivGK3JnjG5iOoYVepNNnRm7bOOnFode0SvOPth4i84SVUuz
LrH/pJumu+yn7CJfc88MsvQ2SFBo/v1ivN3LNTuTVxlfkMfPwCQSeKLPF6xbdIuRw4LsDzvje7X6
AZyr5Dkab85gcq9GwetVv732SdI6saKvGwYpbb3NdpRkL8YKOdU4ING3dGUVPGzeipX+DR2Fx/4K
CZ52DetGxB+2k/fGA6e7PezvCT63uooGom69iMmIX4+0b8JgGTqGyUdRHTqqsMrhIV2EfYK6Rou4
0DCRQy6gMC2RnvCQyGjnn5GGYePaynSzTwdrR0Ynjx8eK7GVRLaBFO3km5wueQcKySYzaSn06KP5
b384Ftn9k1pK8W/D70Mvom9qufRarSZdilk2KVK9lyppBbtbt9Ur14lWNUqJYQVPCrNDEyFj5coD
W6NyhhbGwQv4ilWy7b6sHLBK0hEMOZBbQEmV4LTGUb5Z+9g8HghQP72rPOlRq1qN+AUlosXYcraG
jCN/mu+eHGr/sk7w0nnQOshnMup1Kfje7lkUuNjXT9XVPBQ43K9K58Ts0D4GnX1p5FyxqsXupHaN
mvwsascivZcFkYZDx1o763rXwy70bneZRrkgnqM+UIcUP6RmBNfdmLZ9piFnuUrDkHHMozhmoqJ6
at3Oq/OeorvImsvIFQasteT7DcfNWqZXpebRJo/ZazuTcYcoStk/pajjHZ5U5W7vTqpfzkrQy9k2
6yVQAU4dDhdnJtBuqjONsqhTqumWSvVFG58Af5Sgt08e+FgJkvskibshEUKPgAXmoEbOPpiNoF1q
5TM5ESFtR5Lp4r+JchZx5RlleFCNLHkGn0CJ0VvzKV1+JgWnUz6QDsikbkn8NSQSagdQppCH6YT9
C6SNEeKm8fJP3l3H3k0AH4sGvSQtPkk8rd5oHxqj+xCUd2KW5RrRILBhztpAKa2+c0Xt+uPwLkwN
wKYOW3v9g2+oqd6gmpViaCAgnShOKJxzJOpVqG4X/zEg53u+XpJx+7POHJvbRSUSupoRMgmN6ZsU
5zXEy3/RNfEi5EM4Ll+bbsKkoMvmUbcwk06YekquI28QvuVp8exfySThAwkDad/QyhBJ0q2Jgh5/
IQOwvedZL+TkhaixCuRwoRy/DY0IP6YwrUfPf83I5ZaPGh4zsCFHHKWdoC4Jytq1oPicrgweMpjV
Lzi0uwVPK+TlgoMjS7cFMpCyA3zx/Hfa2g+vIDtjbek3GMLj/v5IxfG0RCl6bz9Q4VoM0pBGFKRD
QpE3PqtAf3tzS3OS+jcEl9auXd94c722ff2NH7p6qxnCATTqA3ROlHiw983vdnvlBXzmXr1+/VrW
jXGBh0jjxWZhkWqQ+pPAfZ8dpW1vO2uztXDNPN2oicU5yyj6CExTzs5hxGJaAIw6bmB74hDGSUfk
tLNSiw7cbHEuoyhxZEUrA07CmnI6r5KWvF6uMkITfF2sMkYTfF2qMv7fFF0B2y/PrhZYkBgh3Ifn
f0NALipSGi4/FYIEQe0wqE/8vG9cZZT0YLWEqIMCMXN4e4zpTvxl49rBYtagGYWJJVyhPEmo8z0w
U6nnmkxzZpDYT7JZrkEWaVJOLMJrTihsd73sHG+UQ4yxr3eW6gHOfL3sPCOjMPIxXrQiQ5oHHO/R
0oPWl4ztHAeWqi9JvDj5E+2VO17gQKxatm5FpSvH4vhp9fspV/9OLfJP+PasozWdcmclcCDleSUh
XbRTt550dOwOTze3bt4YQ1EIWopDRfJFtgnixc0hqjsmYpe28oY4X+ChduyubebxJ9leG3WMcgQj
ekfBBEaoM0j75fmyCC5IVh+FNKTGDkcprr3wuxP1P7YHo8p9RZcenNXZKyfFUVLiYDGYQ5p1Jobc
ihVlc2jei1+k6CTzl6ckjIl56nam4htbHgk5QAtEeTRGRjRutrpTta9OCxxOVwzN4Qs6mtnuhDYN
uSXMPo8njm0w15SBLVYEGbA9JGvXY1Iey8BkLPX5Y+34ghyR47QMqmBC4ekYZPGIdPYBk0RuBsWP
NdmSdR1MVKhPAfG79Wk9vTrkyJNNFInWO3WOCMN89xXNZblGxYacI8HXaRt1fZ5Ms6e0DKtlxQXf
xHgX87LqpLtJjY31Xy/AKPt/323tfHvwPyf6f5eWF338n6VC+Xv/7+/iM4P/txMByfbqPh3zBMeT
rhFCMcLEQ3kyZaCgzyx7Nr6U3R2PB5V8XmPEdeuw95A95flClkAtSdr9JUKweMjliHr5AIMVCQph
/5H4cavVa407jcycglelpS7vvNde21jbrm1ck3sImgAtinqzOWTtyc6wYMPcRkJnyEcyPSWG/1iF
5csldu6B7MgeNFirqrnn1UzOJ1wSQ4iHSnKBKRRPx/JxzM153otVZY6TGC+KQh4wMo2D+RcI4wEj
LrEp3bCMv1NG2L8kkJUjEAe++mNxUhAXW4N+Y3f1q8dz19/Y3FzHSKVr1yXEk7yXIlXKHMVr5ydG
MJDIkXon7tZH4xpRoLryk+dQzgjSamN/DIIpqr6ybQxDb9fq3q0Y6c8tRPrfFUMShFS1FW1US5YT
3Hr8rUmdnNyaKp637plKIcMHZyOqPyWJ4BED4Dz/peNGW6gUZfpn/wr0/eGzTykcFAv68dCDUjbw
XWrnFHadHnb1wIT3UasEO2a/TQiGE09C1vy4Ghm7R0aof0CPfP0G6T7w/AvfPmenUhUHHE/6wDR+
pz2AkGsIrTiQBq9PZZzxXyjApBi4tTay/5NitlqhouI91f6Vrj4kntCGoI6/dQL9BIa8rbFzawyK
9SJtJLFKaSmt106MukSUXVdr5kPo6lNqQjS1IESv00QHcPfEZiaFkrLD9QZmiUM73cG3HsR5cLCT
QrRZXMuOFxYMXuwOWWBoQsE+ncGwVIr6WfJtvHNzH2VOuF932nhKKBFYKUH4AsT2TA6w1LBidHp0
uRNH35prmm8TKi6e1rH8a1cZf5ibyxPhY3bxTCEycVFkMhqUvB0lTh69zN5uidIJlO700qYTFyj5
haJ+qs+Jqzs2GG5OJyBncglmvJkok1PaGmU3WF1w/bJ4Ysl/X5LeiqGAyaHmgbAh1ik6K0onUkEK
Es08x7qUvjZ2wi/IYEqeqVnVyigFGI3+kTo6P8q8IrKr/OoDuhiRNT96/nudRpTmGp3mEPgVNJ4E
NdjJzBOEmUVVgbhR73ZvGR2D0S7AV3hV1bj/xgDZOLHP1xdAkjF+1vBzsCA8B/aBdGAHSh0oF3b6
Xra+O27s0itcvAPH6t58Z5AJA9uIBtTF/tyQcL4BhZNFtvamxifocA1vS+ItMQ8Ps2LHVqiyqfZ4
/h2RFyOyycZfPSireCtDzzLK4VbMp0q6eJCjEHA+w8be6DRTZW94sto7ZI/mkotxzJTzAOb391KK
sOnoP977ex3NnST9LLrBwEuQGSqel9YCEdnnFNT0mGO9ax9J+Mn4+E9VCsTElmCBmOYYcv/Ls/+N
MePh6/MPnv8NVLm2PcfBHlxcEpLsFWC3t6AdzVYpbF0BG++wNRpV2VCTjGlvqzBFLrgm+SNvblWr
RXHfeLsbF9557bSbUfe35JPLvrGHCmwTP1JiVSh2nunQGShOppCto+sA6CZneOnsYfTKGUf1H5Fb
d3W/d6fXv9uL4ur8gBnPDbv8qtUcW+mdWDCq65PiDwxhNF+7hBA01UvCG1ZYtnTVzFEYOm27Eej/
6MNqc/2Nbgcdw+Pb0AlVJZfIIQIdYUeO+VBG2LjWGu51RojjDfJmr9NqRmcmZ5QRsh54kszRvTZy
5kM9LkTOhQpQh7EpGCoHjvTXoafxTvcFi5TYAdMKVXAF0FpsgNq6JYoMVGnu/bt0VcX7Hcg8HKzE
MHF5iYzny1Q3t1cfRMizHbNORK2NRvm38pSjlupW87a9vLJ7iheqjAozrrH8flXGoVQ/Jb4HnAm0
gja50LUNxLK/+tqb65e9gusdp2D4KQumcEBlFVV0Z9hptQPH29OKk+nNFBnq1sa1dZQpxbyFDgRn
zAXBF4zyaPY0g3eaUntwBMwQXj//W7zxlAbPbIVA3aSD+rArsqO2yO4JhIM2+PGWtSHqfEaVfB6r
zw07g1au1xrn4ehdz8OXu/3hHcjX7tOT3M9H/d4rCHyB90BVXluGO97Ua0zpbvrrIh3VR71RVBGv
3Lxx461bt87cvJV23jM6nLngKmY8vl6P83Q59iO8YzTC4y70mcqN3krVhSI4SJXF65ORz8pldfDN
1miUsl6kFNJX7YZlzt1vYJQxxNABntNad0ODvLaNAxAe5uBw7/a7TeBpMODRjbeiW2eitOlhhD1c
lHeLjaZIr2V/Vs++CzMgcgvzmZfzWZ24UcwuF9w7XTkfu856gJHGJ/pGzgx36GjBebiJ1dSuB9+F
8meCMCDUbb3CGHACsz949unzD1UEDS2roIJM8qQ7wMBzw/2vHoOs9NUf0eZ+bbtculBe/Orx3N1d
46Xwp3MHdT9c7zih9fIqsl7av3RJYJtz1mi3PZ4ZNl2My8MoDXeTIZ2+JWkYP9MkYvx8s1KxXKMz
S8bdBYEmKLbsaw0v783sRCF5A8VOxmAdNtqompmiKyQVrAleYRD2lkiP8qdzZ/L5tPxhIUPl87fT
8q5V+wPlkDhwiyDSfkx0rk5ZKEvrw9mjFYWLYJ3X4KxVyIln/yA3CLTxoTPX57BrHLGO76s/qiBc
2hDGYi1fPa5A7Tv7o3s7/XcwsEv86Oa43WAL6FLUXpjvMTSItonB5SlGY1jwQ9y9HFZmR3VG4zc6
GOoIlA9tzKK5bqcnx99oeIpGs2OCixUjFaFSTku7Q9p69Euoba5fr11ef7Oaur/1sxoptOzHlWwe
HTnzxJxbB4dz42G93e40ajv3xrJytdraPXO5jUTXBl5RibTRpoR2LRaIyuw6PKRraBjHOVGXocwi
r/4Yzm1n6JZTvr5bH/asBD9Z29r0k6CCw0qCuhWZ5PLVS9evbtXwSbVocmi+Z7/XTjMgScOg3+Er
GbOZhYFNdCcoBNH/z967N7d1XXmi/+NTHB1BBmHhzYckUKCjyJStalnSiLKTtCSzD4EDEhEIIABI
SSE55ciTdnKdG3fS6empnkkm3dNVM1V9qy6tSDFtPVzlT0B9hf4kd7328xyAlBMnc+8NnYg85+zn
2nuvvfbaa/1WCkaiurnFKf3hy59K3K1HHLlJDZnVkSPLQaGIynrolWS0q36QQ9PIHKEzeFc23k1A
ILoPW5F+eJBzm4rDkl5a2uXCxCJNmxPWR0kgIW9UamnDQpGQzZgcZbY0idC1iSPGKBvWcP1BVUwY
TN3rSQ5W1ogebZl1vMGwOsaDe0yTr+OVnjy9vlIXUo3LvDuFo24U/FsXe54oI3Y2AyENz2O51lU+
u2zEYUS6LrOKpH8rmm5k2e7drYjni1fVZwR48gneM6EnJ15O/Y5CKdJJ6QOy3kVzz2cuEIgzVKEX
ZO1J4FXyfIIl9eGL0A+QOrlLl67duLjMBv2l1yX2qLxUBi4TyWryphPXLua4JLbaM53QduV/FHKn
liy318q69mNX8YdoYscaholrxB7ifb4np1CMUwJES5FwXJwhMcJWG6hVAxs/m1LOcHi2B6vyJu9f
SHV6nU2CqFUJ4c3quD+OunQB3WeQWkuQD7MSzZECO2JmOTTYDJovVP8TRQL8WWAK70ZrsVOwxiEi
+MVHNnGfwHbfC30GFjooR1NKnsCFtX81C2UvKPyrxZ1wBqEQ95Rqnzh4skvg/oj29Y9kPxFLFbf7
fkRnKDk9yLPheuro5o0Wxhm/69E6EVd8nyTVA55Sbqha56znxagNNFGsMLX+vnhkLHaF++yjCu5b
ojDuBwwx9bOXP5++hxw3aLp9B+2bh3o0dLrzR/bL355T3Zkc6foHeDByW6ShHHwh4Cg/DW7yI3UV
hkozNOiwe5VLDOHRpSZXDpWsKKA8iChoFVnwwFer45OZu/EdmzYoPHnSGoBU/0k65MGxQoccIbBM
sKClwlwL2lSq0RnWn48Tg7JNjsgzOciQHQ/OPnq6MXtWJqYzg1EsBjmJKJfzlHDeHDTh+A7YHWTB
idtnBat1RwTD7QY3xPouOQsnxpSbylLc8U5OEZ/6aIu3YNni0U1JsN7tr0XdCZTJwZ46Xkggnh45
kp6Y/Tvq2admDmnipcxuJGE98EjNBnMM9z+B5AUqstjvdR8EzMnRpQ/+/TgJ+ocgIJOln5w4lu1T
8b9HygcT+6BGJH30fA5NHXtBTmiIFYigrGJs+RHbaz2jneKFAM0eJTFNJiwfXPxuOFMC3YPiHlu1
ID45XlMUu+Ne0tKPhCgX1ldnNlqu5SCcqdwuyf/qu/V6PZ/d+c7yt1evX7txc8/SkNln2nTmJ0L/
lwLa8pSM88SnT1k5kJdl8uj58uOCtmcNsqr60LDkE8fpzCXFbK7XdRnB0e0WUchuN8vEbuMTRU8W
rliEnEwHxwt1QrmGB6BpXJowhe8T0pSyBuBQ0WwVSJjBnokwiJ5vXl1Zfff6ys0byxfeWUk9AZhi
ZPRgI2FVoB04Q5+qJXImVpCikJjkBflYTuofkKISL+GgYUXXdgH5gd/iyeSXiciU8LpJW+zn7q4M
Sw56Rscjjvbh1uySzhkddSsh8PNBcyMarw/GILhsWldoifNFTviOzQKgmWKTTORWU8UqMUUXkl6M
H7TEKZZJbBfLqvbOenAatpjhODg97mzGjVn4jXJfo4qOK5uDbky9uhB8q1qi/1K3n2XeYOYcDZjZ
nl0qqIK0suYhWWGTtE1zwJrEKZ1nlTslNAXwxhpI0dw371KwH5imFd8OclGzGQ/G9QDNTzvNCK9l
yhjQG6/+ckFO3RZKkfTpB1vx8MEb5DBoEee18YNB3LiQm3BB6HYe241XjUV0gF6x11OCLNoW2ifB
McpIgc7NuYZqlraZDNV0EHYbyIFYr8RQbygWrIMTI+7Q5WtO8N+4h8IcQkslLZEpRdUyR7QzouQN
uVznrak5tC28UUselQWtAiFDii3jsbKiGTJk9yySj8yqTB4btvWj9x039mMYcDoUI1ctHZCCFAqi
GPQom6ZxcVOs4oEzHSYqd/rUpeDU2/VT7+RSsJ8mKmxcaCnyMuWUnR4dcK3qOSfyHK0FsU1fYLvD
GBlxk/Dz1KZ4JNXJslzFbTZ75tQ8aCncaTfULYv3RWLXG1wTnkpyUYAaipsXbtw8zmSC0mqqolqy
pprx83gloLMj+za8z5doOGnsSzXrYkmbKeySa0miiPGrFlFziiDz7clFCGL81FZgEVNakV5EshVI
fknrz4AB2yA63lDqwivFErGMJ6+grG8dxYIr51TZjbhglvrsL6Px1trqAHbgRhYBOWwZkycymSas
9tQa05qZUKnjkis66nb791ZtVSuZheBbEzMnhZuujjq9Zuz5F9Wm+he5nVR+Sw0b+c1yZ5qYtde/
17C9jbwxSeu9CnPmdoRdHtKZo6XYd8nVsViMbX4ydUWhZ4tiMFrDeVQO3TA1MK4di5tYAoY4iXF/
SElKy9vttPLlhUyuO2+TDAq1F2+iiRxZjSo2gxh1SvrD5GE0PlKUfaLu4UhSUUEDqI6DLr2yQqQZ
kD7E3RJEYdlrTAaLTSTnyOON48LHplRndiFHYTq1+1O9TwzsFQhkKLv9uX1m/7/0w/7fCJO8Nfim
XMCP8P+uVudrfvzv6sJf/L//JD/H8f+mw5bc0PIVN10ufGmHDWFl/8FkD1X8bjuPg/C4+u3LVxvZ
HfmrXiz3B+PyWqdXhhHZy3z7wsW/evc6QuexXzHP0ZF6j5x1pZHTjuN0N+RcFKnTB5kvAlcqje+P
A0Q62BohtmxzNGyXxv27cS8wG6Ll9RrI4Y40UNqms9stslxBzHo8Il3lqMzfSxTsid9gvD7r0cpJ
4EeqGzeW/8O7INa86fdENz61wUdVmiPb1l+yHvJLUuscsJrrMcd4UddDMk707zO+WkRTWNIxlILD
f1TWsKjdM+fuYYxKAQe/WqL8OWhen1vQVxzb1sJnT59ELz8pZYCsiPA3AjFm8EDDy6HzBgF7jfsa
hn+j0x4HNdFRnQiKV9CPD9KViRoa4F6+jPvO+827QL+gOHC+eFFV+8MAt8wH7AbzrdCxlh0Nmw2u
LkuJ4CMemKEwfrZu46UFkMNvFGQRm04vehqliJ0UIl5MzGJuP7iiFOvx8SZK+5t3x/GmdLyEVC59
l34ScR2tkk8EvEVT0Wh5DUURvU4gZB/VSm+4fSriwqb5sqhD9tnG2V1udDyt0V6DEh6QqhYiTEoc
OiukWd7Mrs2o12nDGVfPsGYrUDhEk+ZA1lu1KugP1k6JnIGxfElSSyEWlmaAbReVsL0mVu3HK1Z5
0gbQ3CkEOuCllBHqjDaJmNOuKkppAm1tRqO7QeXMGXfFGUadXFn2N/jS3ACeFpyB/dH95DYaPUDM
LC22nMQwYYdxhA2bNGlhFx8EOZwUQyQmlhbmguXvXr5pfeb0ueDtd68Hl6/eDG4u33iHmYrNffgw
EKpS3JHzqk1MLJ1rSf4qqy+hFYmAiV2feJuPavtPyLrCNs3zLPI+V1aiMu/2VIvwBlnVeoyJaIJa
U3udiSilIRvUs8aa4Yi0RPt4GDR/qEuIhs0NivVcvKjJQSW4tJNkq6RrZooU9fH4e6c2T7WKp94+
9c6plXwxu4OlnDz5emmvBHJCaf2HVALBhrpVOrMma1fhV0+QXWog6CrpM94og8lFZNylxetqcup8
BvVp/WG8utUbQE16UUkyDjRDE78GLDAarsewl1CHevE9Sgk7+m9s6wl12y6mngI6y1v0yw8xDWO3
YGleaJSXH9FsEpxRukh5TIYTvxc/68MvKPDmIzti5mdihkIW+j+hafgMVUKMxqGdIa2JMKaJoAdE
rwPxjXrtNc2jUnNvT8iOFxCJvVqM5KnoRuguVLPuzN26chtR4bQpI0amDtA/hKLNumGlSXiLW7ei
W507d5ywVNkKQSiwCEZ87gSGt4IFJnnyKmKVnWsUxz2MFHz6tP8159Ep2dHcaGsNTitQS6FaqOap
+qLU7H2iOFz0KXv1Ej1JO+1G5aaS1paUaGKmS0sGBVpDQCu5yA2QKlwFGs1NmbDRncSJqyyG9slo
1blSdg3B6CbwCcisv2Q4GV4lCGJUMEYp+wJ2LAIxOX/hNeiPOfy0sn6zkZyVi2NJt8uaovevuVNU
923J0Eq9SsatIWM/a6AnbiNckrUCRLvoFql5t1RsZj3TF/fSUdpnp1CLUynTvFU8keh7MkS+tiLz
GvpxGN8XBFj90B2dfQP1+0IsMV/IXkbAQbZPzocK2OGJ3Ix+yC53BQ1LbV30vvwFuj9gIapt/mXx
MzKgJOuV53SSYXsdBS30jLyXPhOsboU1ZM8J/7raj1AOjSA2K1fTnR4MiNyd8Jy5eePdlZvLb6LO
7J0LN77XMFcH6svK8sVrV9/U32rOR7loaXjXLt7nmsqqE7hhzLUrnrAkdb0z00G/0QLMjlbeD0/O
d6fwpdHgAM/wZ/Afg/L7t/Gkfrscj5u3y9jf26XW7fIKedXyP9rHc7V457SiRrYMZTg14A834ATW
ADxqhh8bjeWr712+ce3qrdCjXkgSJrUpkUR1/U5+ckUp2TT1j1F2DQrPGzvrvSR9EfVhZlQIokLH
Jyj6DfJmQxtNKcyfaMzlXWdtXZ61Ac2ZYO24+Zz4j+X32YOZKBrgu6Xa/PyEkhLIE6bRUI4xfXqd
Syu/f7Ic7CDAkAUs4hQ46I8aKoZjIWyEgvRxAt7n0w6Pdxv2lgSpiuj2v229hXcEBfAD9W6b9q4k
8XDLvHsHiZF+SJ35AUzV2zxZ4c8Ry2cz4almWJg9l/cHROXqxr318cbMdv58jSRd1Qj9HgbqB6l1
4s+2aXXNZCnWfLdRrmvmLjTRWclQo7wzqzePM1E6k9Zq/GnFzT7GtQrD1M/2DNKt4pmUXh7+NDdM
Zzr+EPhdgcTQwNsTG5hW6OnTU4t1imb1Ak81qOd2mP2bsNDcyE8cCfWzx5aTpo3CvvDvrPnzb8Ij
S1I0lt+QLzXpXurbbZUt8dVqIHdvu/ADOsbqCQzDv4289lb2b27fvlNO77NVzHZwAjmzxXlL9dvl
b50u4rqeuFyOOReTw9vuxN3WCNZiY3tSi7Acuf5VxWogzEkL8cSMk4yogBOBlsPMCeKt20QofF0p
0X/hkcRR3fSCh9mddT+ltU8dFLanHRKoE9RM5MrHapg2iFTtMdfik8i07W8B26cr56vyx9LC/Pzs
/HFqdgJjpNcFVQGdeSDgr2r6ivHKTbjNTCl7uKULH26dXnugn9YeHF0XCSMzbHm/y0LVLhs57IoY
RW8lOtyuHSpu9+1rKzevXnhneRWy53GJTCB1QySTKZXlJ6wwM1xSBo+bWaK2oFSaslTx54gV5+Uy
DIniJScW/glfDJTiQxFN7xTsF9MFq2ll1RKF1azSEp01598qWuklDiIJlaRSlGjEeOuA41yoiGoy
9WgzMYt7vnKDpUgO+8aJD3YpsPf+6f3qDTz80oJF3QFNLImUMeq3x7t4WQSTKthZi1qN6h6O4Q6V
MQMvMNfVGyca1Twd26Ud6r7I0apMqsxMO2Igr1CNuYNKVnQCCn6/bgTK0/XS1NJPXL3hlK1vuuwz
KLxEUm7FZszpRrCK0XeiFlt9DGkYO+serVMiPehgD2pnCo1BOtkfvGsezDYUZm1uYTdvgHH1uJm6
fazF0yCj+lhOtkGddbS0bXH8gE5KyOxbYmnt9V5rCuJ7iP/SmJgK9dVoi22uS5Ag2TdY+yux9zYH
3UZqewyBVW3HoLNBELCQruUGiDGG41Zn3AhH5W+pBN8qG+DrdYXEYKXNwTGEE5CerlzQzzCNyi3j
gCKgJ1g2DymUzH9AueqLGmL4pv60vupBh8/6b/U9axoV8kVW11ZkxvdcEvo8IzSgH1cuv4UGzG/K
PfcIL7pV3j2obDy2NO/Jgq1Jp6Icu3G31JTzw7Dh91WEVac/YK7wH2iHx39RD/nPjf5orELKp08v
VVuY1+Hm+93WKtn7ITQrzR2VKHXucJBbK/iMeM751zhHTjt17SdGQ6lhV9MmKuZZvoomYm8mlx/b
vBKSsZtX3VS2LSKUxUQgrRiFh+yXYjtyeGjS3mbogEXbN5JH+R/bTMfvaGAs3nAkbLhq73o2tcPG
UsIpUZBkvRJS8hvzCo1hhQzPTCFBI3YgIXVn0pz69rzOzwSct2EVuuiAmUNb/bmmGuxAnuNNZnQ3
5pWSMpG4W7x8pNke0r9wRTtZwqG0fYxIBKaAsrpZd4MIWAnsMALJIUlgvngtPvFKcRGSMDFHhEiY
OJNdau5mNTfyCLvr7sRp5Ewjuj8YXHKarQGe6YgLdrzEwMn106nS63slmCZRl25Ag15rs0nGkb0+
EoHyZ/lfuxlphgEWGaYOjLyd3vtkB9z00Af7xcRueH0wTTlGD1QhudGD0TjeDJh1bw3J4ygYRdtx
bsosSBeUNK84YW4xNEvxUqZmJzOVZFYjcUo28yLJWE4Gh/+KNlOHKqanqsO7QCWPQrqcl0gcL9Q1
Krnl8d3q4cHhl3wHkeafe8D+uZ/JDSyiFzyhi4mLVy6beyjig28vX3mzUbXlDJRwLl+9fFPkjHjc
JB19qVVeOVtVB5wi9BSEDjmxBeeWXiumj4odcclIIEeahhi0OtvYyYOvy0lxdevCxcANsZslEpMB
DV5+YpDZ6EIaMRoPnxG+wXO+QZKQd64VRIo1CZmRSOXfjBVJcxAIcKNrk2AdQdkOIMVqga0krNPV
xGOwfSiwi7ZOJbo8JLs5E0wlv4AovLBon8DcEI87vp4jl8Znk8xS7EGhFkgEMGksekCB8Gpf2NN3
6NSq8bc6+kyCVzceik76rm0VrGMfeBltwcP2I0tw3GmXof4NqAc4o9zzcb5fvPzmjRJGFP6CgA0P
3EgoKnrPy4+teula8lO6HWcOgWjnHkzXF4uYd58RlgwcD6Ek7btwO4/4UvNZQFesAv5LNkcFthZ5
4cQkNlzIV/Y1PAK3+vd6OFr2yWa4VUKEU29S6okZmok50Z0a2SG1WEXYdXtooRWJg7TTKJiRbrWT
tGfuJA2zznOg+mEzTNeCKuWAKADN08r1Tn5Y7BSztDIIuiCWuUW4M9+Zpp87I6kg9TUGl7jOPzcA
EzpYF9Cf7Si8IMUHdsBjZe7NXENFkPqA4XXZUgkZ90HpmLu+S1DoayKVtyaJ96aUNrmE1J1vs7M+
RGaLrkYUfjCwfP7cg6imfK8z2pixVcnwaas7boj6RW8cRdpIktuGxaU4JzGoSqqgx5F8vGlh5oNM
keS0OBE4egR7D5kQl8RflJo5yGb9Gc2JJwQn8IvD54sUBFkwFNhYUdmBC1dURuPM1JD5WA331yb+
OAZ6jiWbxan2C1MrdmpJ9jGpdbeEWtUGY63pRa1O7HoKTeURWZv8lHtqmWNYoW8cEcNV2+lpYO2b
Ipg4c84STFJnBAkI6TPCEhuc+UBjkTSTNBRI73Ka7wd2PP8Xr63/LX/Y/6vVG/3Z4n/WKnOVlPif
lb/4f/0pfib5fx3+iozfECxPOYDhmYDFgxeMabfP5n6MwG2Bx4Ak+98lgMQLEjWestD2zEOqRTYe
lGdrBKlFlu8oShD3YOi+v335cSmDyDbk0NuoVirn6BG9TxuzlUp1Xh6v3bzWqM3VMg4KTiNU+CDn
SvRfSN9FYOVbPFIZa/8u+n7tO1eXxeWshCgoIL/GrUxGQzEIHru61HFLZJUke185/J97/dW/2eGx
EgBRXz1VBy4noYr98tVToOyvE1iWaEEJJaA94zMMk+p5ZR0+46Ch+4hP9hmdrL9IoAPioHUGxTYh
pBtMHTrifaow0VmH8YUECNFo688PE5ETUEfcR8GRHJdLRDwOY3c3fjAyoQ/YZpvv/0AM9mGMbHvt
q5e8owLpaRszjIUeKhqhXQYqIRsz7MT3BuKi14MsmpeNttZmyrdhwmXLhSAMC5TQtUXCyDMhyEGb
8XjYadKf252oMcE2L6AYN8EEmyq8Z8922AAbg+lIEB6MejMtLVcNyaUNR+eAFtJWLY8SHBBKwKZ7
1hMJSwC2P5IhKGAIE1biookLaYShELbMZIKiVpwahnXBimSzpRP6I2p6T1BMBS+lbTepfhhDAusr
BHrAzFjCwEFxbja6KeR8IUrv3U5zbKSmvZxE+EE/cZx18f0BLOy45U48HEFa0ANyg3FmnWOuLu7p
klY3zLqtpVgtSrHlJkcjBppUHOBBNQv9OHBRKUPzFwraloGd8NyEWHGwNCVO6r7LEz/03D6UhbqE
TTVR8bxF6UJ+YX5ZmOjxz6EAxBEOtSGNyiKSud/IKo6rKdcZ9I4gm0L81tHYsaRQ2KWKFQ8cIktF
QepuP+3wcYtJC9Mp3hyMH6Q6PZoGZ2dYj4NhH625lnAXtMPSq5CxXIsgHKVVYwnsTJWZGfwNJzlV
l1aIw/j+38S7XwRK14Nbm9K0fMlKH94OP0CG7Wx4hYC0HaSFeUI65AMgOEExJENjoNbtE/ZjGI5X
GVm0pBrxX1/+HKcZJhBEVpgrn9izC+MtGhhPArb+iI79LxQ8sjM784FgPkt6bgO6pv2YVdyJvRtb
Moq7tAJ9TAlGH7enhK+vI1MI38VKFacDjuHG0Dt9eo8tnZgz9E5XEJCGzCRoTqBBRJ6WngQs5t4+
lE30hXrxI1KpfaCOlnyUYbUzwZk+JqkIdso1Cs4DqdEfmrY7kXrIzYCcGcRTwFq4GGfFdh3QA0y7
7BMvNkmBX+8nMFUPNMRkAsTPAA2z2pa6SJ7dJmgLPvLKj1r9wXi1G69HTWNPIEZUIhmVqKPmEsr+
1I66XTwOmjTu+FGwXsQSmco0bHwvOIoOuhjHSnFa5hCyjcBuozDrzaThmygT99vCcElpo8wJblmy
xUwKtmSgyZWdk1B4Cu5ofpHRjhIU8ievBPXTJXJwv1snPIs/ZQLnROuTTFTwUeTztqqvS0Z/R7Pa
be1sbulUKEHr6NSmjglVTB0sZ4xsIiRHyt64FN/2uQfdmFaTedf6/bEdd3MCOxIpFlOTJDSO1tc1
GztGxjCrDyeJ2YHSSCPJ3Cgykyss59NZocqBrSPDJGpcSnYmJv6ZJMRJYVmsN/uITnmst9EqXDvA
zCd4BycbG7tiyQGQo0ZxbAcKasPczImlZiGpJs49lipYNZXvZRISnDMzUyJTmwIm5M/l8kk6uEvf
uf48nrijJkRi3YW4RtImRHIxOjMoDQ8idV0mqpYacVk6qac14egWaOFm3N+ioHT6pIyGabSZNLtR
Z1PvIsP+vQQ017S93jGU1GVPsO9AQmAF6RYQDmtgwRFXb6LhhEqFLTCnu4Ss6O+SuuJkXttsymnC
IBqOO5EPyyzsSbqhqWHKI3sDLT2qI/WXroiBMpeJ3GYkR7mVUbEdFL7Kc77i+9LVzmCGRyhAUh0j
c7fX3xqO/jj8bgrPYwqksz2LLSTyYeOO5Hdk0uTn5I8aS/5+oM6RYlvFA+HbTNEdhALsVaEu6o6E
B8KZIYsJYeLL0SCoofJqrkwqLCsuDkpwLIAfCBpPAqpfFeqe5eibAKox0WVRWqc6B0v0VnKl0eH9
yF316HVtjJX8uc0l/PEmFTt0KvbxSqHjOKskWjR3t2F2p6ri6Xb1WVD6Q5mSHVIbTCN9v+JcE7bx
KQuAJ7IqjQfI2edebUVYBclJ6H/wtbrCjXAOJorNoOv0U7rooimvTHOeeZoFvizW8RjRHORLrQc+
kGMVB5ZhKcAOPXDw8pOMZc/wEVVDamFzycbmTxiOjCIxEffTeg96tU8n0qd0C7jvQLrT3R+Hln9E
BdKZWQ53RnnySEk3T0QtEm/2t9Uc/9r72lQ2/8dbCsebCoj7SCANyjZcBHhHmJGDCx56/ADxIDxp
mAY/sLsSefJKn9KgeNvp0A6at6ueoxnrH09oSgk679TkyEjU0a8tHaXGohccpYy24NbTh0MfuaEO
OMRBu72oXDU0PxIcZ82UXKFDC10piFV/fplVS4yJtcSMNTF/v56mkdSMcW+0NYyPp2ZMB8iaqtCj
QXuV7cXIhGQ9ydYjsr1a4+ne9bsuOq+uMjGnccFu5gE04zftbM5alEBF1LYUPwkxnd5rWwEvdS4p
IKXacD0X9ryv7bfsMAgkB9lB6f04P9Pp6q0TazGlzENIa5cG3SUzh+P1wz70ehYhCdWc2yFjUHFM
itmh2oRiieAhaDT8qZjWqM1YV+YJhu22zZSOc/YCkeEXJhTKgbpL5Kh03PvH0IDHHLgV0R+NNvXA
l5MT0q0WLCwIHlf+eGgOJpbJ2HRFpDlOverG7XDrtCPgUSdPT3x2rxAnHCZeIXwMGddYOEf+LdHH
qdo9ayLoteSccv4wRszr6xtjxMklHHFYNY8fKM8wazJPnCz/P7dMYvsfwuH6xiyAptv/VKtn5nz7
n/nKQvUv9j9/ip9j4T+rsLocLkxFfj1w8JxPumFJDxB26xEdKvmuk61E8LhIBy88hX0MDO+Ll//n
y5/IJTehX2LBhUAM4eUS7UfBjcvXlykM3Ix72PO21XwmGvXQ/aHduR9bdibAVORqvqrw5KPiD3NB
7kLxr3OI5NHIXli5KriNZNNN+SzgO/nMnDRaR5eEmcCK4ADsyo4n0w7x7YSwNkE+7+y7I84gqoYw
C8Wr2L1Y7c2bV0JHD7GDb28sX7qxvPI2yTv+To0cG8020AWsWISTYTxsk4iopNbQRTKWxjgRpCpB
FovgJly4fjkbhRhUClpawpBRDkj/BLth1q/1l4NcyEMS1oM3QsYtuV1K/13mX2HOqmnXKgk/l3Qy
Ze0RFLdIdm2X0NI1ecxsq6tLTqBdVwk1VN7hGCzyxpyN3IC8bQzD6wXdDWbUnMxDtjU4Ud9d9E2G
9U6PBeopzBIO7+aoOHmaLBvN7txuWCU7nndqq1O0StDglju/dHMmihpPabWLkOEsaT8oXFuVi643
dJHXDsXAxbn6MSxjPyguBdpq+Avf0M1ke/mzr54GM2R+Jq4vjhUiydyi+sEbJHJnKQQXOLicA19q
6Xfc3uQzuOutbkYDzSdsvzVy0rDg1ARoIDcqnyy9Xi7n5MECUCuX1/UdHk/Y7SD3fjaX0LrEvq2M
8KbYUkrDVH9/+kqZkTWQfyObU4prKSfIxl4k95QaOljFhRWBEVJF2PxTZcCuh6Pd29ndQPPROIWP
7npx21W8wJRi4l0TdZ3mM08buY0UNR2ddcS60AaOp+h/rAfXiypp9WgHzt731JsSPlIbeFDEwB9r
PaAV3dyeyjDTShlxnie3EJxA+hQ16m9hKB72V1PBehY1Irv5qvCUrfSak7LpwMDPwNIrovvza+ZY
nu2CzOYJiZes99QDP7/BkVDJoDDdfo37wI3Xid2W151qNjujEeJ0pzRWLD8lRWNCHmP9iba16Lbc
aFy48dZ7t6p3PHtLMu3EhYmGnbChr9MLe3HSB3/Hmxn3EboIQQjzhO8UjRSsVj7IVhrj/tZgwJ8T
WQVTDz7lg14ct+IWovl69pZoi6lf7E3qTg26E9Cg3MrW7qBhKelzFym7lW0mW8M9nWvLC9AwvaLM
aJhMZ6CWU4wPBsX2q7FdEmOvxVZJVDa94BKhk1wYKolkkCy4prQZl5hv9ixy5kk0mDRHcsruprqX
S83hbP/qs4r5lVaqwcw/f4yVIu8heVpZSMg20kjaFNiVB9Z0DtyySIdHsgdJnG2bXlnbH81ys9dn
2mNQGpU8a1udbmuVwoPZIS77w874gYnpB1k5Shie9kP9ZDS6DnrovUiibuGlxWiwKpbG6m6LhFOd
Rvt6k8hhnxvqEoQ9cYvJxpEglDwjZv2RxAT5OZ8PVPy6Rd0o7eINdRLgi7SLbzzojdOifAqj1BHl
jPKTw6pACt7PfI6fIMuEiWqVkzJP5asOT0clGaaG3eB92CirLNJ6AzWlSGFXE4KAujeevf5wM+qm
GlWIQHP/kqV586pLWYDKSBON/BtemxXFJpmshUBL+EcuGoLxnh0X/RXve/+4XWlZEM6v0DPpEN06
Ba0JXROZaE/PE1rBSlfF07HZ7zU7jhbTS+dPj5y3+owwdUB4L5Qrl5jXPS+goFtqPpHevoux2IoT
iNCwBL9RaecR437C5xExIM4lWYCIpb0gq5kBr2iumzGimGkbXaGx65io43APgmlzJW8Lmi8YQoFu
MkAMfYbOOYVEEc68yns6DDj2JAz1g2wvr0ZfziR7KC+n2P+qlmut/AsyB37MR6EC2xj/jqKbQ2XF
pDGevqQ3gTAQex+F4wxHmySjkh0z5NrK/xW2klusJ7FHRyE08iEJhnFMcDGtVfiTSOckThYIMrNK
LuZ/yb3A2bbCvHvQE27eHG9F3Vec+qS2oYyouZFdh6zO9xTR2m2XaqIrn7ZQnCp43o6dXXsCce0p
fkS8RNb/fh+EiV7ULQGD+wZ0jEfof2sL1Vlf/zs/9xf975/k52RwI+614mEQBYMIJm6/jRsmTqeo
0wMhFrhjKbjW6z7AwPHDPsq1IMBuRhRGNEbNIqUfbK11O82gDeeJUkZCq4iwtQl7eUMSrG534nvB
G8FZOCnW5lkmjcYbie9hmXkKeoCF5ai12emFSmU609wagjAlSKYWCLIcyPhzHpj/uXwgaRuixJHH
0w1ioBkN2h+PmtEgXt0Yb3ZnxsAd1ELlY+RreHi8ffu1aHOwGBYCSmB9Pi+fu+O0r0vydd37KgsW
XzhNEUIwkR/MbI7WVWOw7/BIPn64T7Ae8YXcDIo/DjEDTIXUcay3f5aeoazDBkwpNFH/4T+jEu7w
M7oDp11rYuDH/alNQlPHR1YbXqngRLMQODcY3euAOFMPEErXqRuF32DlO5dvXnwb3XP/6fC/Brdn
0BoM9sMvMF6h3Y5fOjZq+2kwXXhl4bpEiTmbscZUjcPqncbN4NMuyxJ5nr+Tm/nK7aJbZfQ4+5RN
El5+jOBAjpgylXhsSgAVTaPfv/lN+0UqhdhCIm20xGDiQJkkS/jJx9r7AIa/HjCNQqsez6iQrAK9
mDDUAUYCcVwPlOOkoIthtq/bLppe01tlOdcdKDX0HzSNjt86HMyjWpeYJIRgZSlNDz9FgZzC+ZAa
1G87hRJNTnTlVhc4MwonK7PrgKPxZO2582tzp2fsXcTFlad0CkxeCnFSq36R5B4+bY6qykG5sdmP
KiV0uPgo3o5R04INK8iO+cBm5PLqCGZuGhkPh/1hmMiO5D4WS7BofS8a9pIlfS2u7mQ+YvmbBvTv
JueM8stkfCo5t3DoJx24FpdR8NW/WV3p9Nr9lLL+Uaffh/Sl1796yjbCLzjIlwor9VPuya3SnaB8
ROtSSrQbSRbPT9lV8xPbnO1D6yxGl094KnwMNTocX2ag1Sa7z/tun93h00X8Onl8Rufez1R7EnPi
5Ye7FmqXAlF7+REd9tAI+wtvHDBdvjxxSkpLjHJhN+VIv+vAO84cPtl9+Yv84XPz+uVP1Munu8YU
DMvUvhR6qWIPWJE44+5tu5j85c+RhrvJAy6+PKbiMb9rnDMs1wzXdO3F4bPdPzx6564VaMHC1aIw
lEcT/fcUOM0VrnYdSLzD3x7+q4ZtpKo/xIM+0p4B9V7Q/nlgGooXZc946HZp5n4IchK5k78QFcH+
y79lELgnL3/K5vUfC3bkc4PTuXv0fbfMlB8RuT4gpwTcKzuDUTze/XpQW6kLxmUbwK+ZH9PmEWTl
nncMYj6qDwyRs9VAnTWKdNh47TV12MhyhMVqhQIs1nS6up+uRunO2jghqibSCoZB1sCe0cHh/Vvv
B7BX8r8CWIKnAdYPclsV+007Nejm20crCqMjbdK7EoLCqXfYpjzdaMnFFek/Tp/2T18KbROOWerA
pbOcDP4qjgdBH0+NeDhsdUaDbvQAjo50xOygJ/Jmf/igEMAu2Qvu0b1zgDedQWcUrA/79/AGkHvY
7ePpkas6xadJPldC1u4t/HwHvqdvt9KYmxvxKIaD1hD+ZT0QfL2LEdU3ou046PURgKSD23bUhbZG
673+aAyH2RaegbujUiohhXsfS252BX8d4cNI/3mZgtJwnpTxaATU0l2EFPR+3NmMaZRM5/EJZ7MJ
9UL3eUQ0e8KJVvr8IGh2o9GocTsUvU+RvCRvh0uh28k3SCTARfkx7XCf88r9QiJlvnxYogP64X8G
dvcBMfWnVgrZGUuw84fny4Ml197dmsYbnXVUAVgzi/86L+P+hnpR5xeitr0HeSjrkmgZ3uDHojye
DqqQw/KPgWb0u4m+45XObVLGExQOfKnAYzTsRMVutBZ34QUQwbY50xjQro8z0k9fC850pHWLQSdY
amBz4a9i0WEAPLk7zsTGn7vQEvhgzXF3DNvQk25H94TjOZ8aQQPOtzrb7vviJkxjbFqBirXvhNQV
tjel1FUv1oKflk6NzpfpD1RguGmd4qjZ6LhN/NWHRCJiQq+4cw21ldEk+41BdMQZNaPTEO+mJL/U
Tq+0D/DE+zWjXqF06dSl2z8aD/u9dY8iRFcgCfaLE2DPqH0pd/W6rDLQdun8aBD1EhSmpapKhARL
58vdztLtHhRrq5acNW0zcjU9y/3ukqXoEgZLkyNtIfei7cR0RhY7Sk5gDntKUg3ahh/+3izZw309
c13aYUdI8lWWXKda//7B359qMeDMqZb0FWnXv1eg2V6wVqjqBi1KWcv+pOjF9+KhWsenvWXgtCYK
NoZxG/pyanRqdFJ6Cw3HOUCABU/OlyNsCyoUC8EMl7zU0DwkpCnzRre/vhr3Wo2Q606L5UlLA9jL
UlDNpzZAF3KqZbfktyQq/gzPh05bsKyia+bOow3jt6SgPff+PGborP+POt8g/ONR+v/ZM5UFH/9x
tjr3F/3/n+LnGPbfGFqs2Oz20X7PdlcJLnajrVYcXOzDP+Xg4kY0fuv6TccoXAWoEcxEum+/cHnV
Dkqzh4lafYyVYwy20Zr0/Pncm7lMNOiU+oO4BzO02d/MRFvjDf+5Yr9oQivs505/VPLf4fP6YEx/
37t3r+Q8j5zHaM15BDF2DLv7plNaq1ea9J4fN+Phekzv+lEHJdBO06Rw3hAkL77DIBToNQsbDLcD
yBD1xhvD/kBlJuKXog53QT/JX7pv5lE30no3GvXtx83moDgY9u8/8CpTIO4jq6K1YaeF3aIXifaO
4Og2Si0LI6Ladb6ZoSkgVjbGZl+mTsIQt9e/17AM79VuqT3YYH6h3887F66nurD9NwQ9t86uPkj5
7xiejR3bvnTPw+zdbpkz1wO+HvesTclnQTkzsObT8+L6vdbXPkl4tUEHbiyvXLvyHq0QitLEdifY
8zAL/1omJuyTtsu2JfCrh8Ywu5WQrJCckpY82gBd6/5LFl87ni0nTGjkAWJPRx+3+x0yBBBkzFd1
OHDKprLYfN3egm1vhJrxRri8+t61yxeXV9+9cUUcEpLFJH0TTIOrvrG+7eaL1/gqpYMQqHHPvIr8
CWa5PGAU2Otfx+0hpZrpHhCudfkg4dpBcUNW5WDHRmVoi8l+smw3szM4VZ6tWS7JFmalbbWm25Xm
Y5BIwNTTho7uN2ss9SS1559t8OiRY1JbCNaT/BRnzKaSd90UtU06WXQl4BDINNMhGI5jID7xhmD4
uDiFSjB7h8AMPRu8Ew6hVJpUgzsFJQoLd8o6VD8JhAXLX4S4xyUMCSi2a63Q4yZoxDbuNjQrII8j
NM+O7qMBa8PiEd9dfefyysryCn2XDjSSPco5rRODAKH2zMx6PO52gHLoDXpelYI39pV8QDHe4cOd
RtVDq2Wk39YkpF2yg8bcKGswd2wRS4QvNmdc5CrQQrqSsLBWP9Tt7Nzp9IC++BUaLuRBTgqFF7Oz
8A7oqCylhSNL9fAVf2GGRJmOlTj+uA3aSdhx449lyy3eudx5utRRRMw7lMB0NimsEnPe7mDNOXSa
dSacvaDVx5R9xGWs7tS35nFi9jvz9ahZmgMqo8qB98HQH4tvoFuysvxgStWFSunMuVK1MleqlGtk
0FRaqJZqNXqu5cRdBv+73cvZrLOdygptt6oJjNIllrZAru3lUpq9Jx44udEuImDv7vq+c9Jzx3Y+
49PFtax3JYxEYnuQKemlC5evqIRKgHPrJhkQTZdJJrTQq1LEQcvoVFsgQiXK/BD+nGx7OErKWYmC
ybo2CRmgy01aASaRnTCPZTmMEZobbHEtYTRjiv26LYBUxq446fqCzC/d+QVX/NVLyPYSCOeEez6M
f7DVGaJXSJW8QkSl7/GTCa4qCdz1Vtx7kAq7zpJFYwYTTMdd55RJl5oTMyKdADNTjbbvIkwTPJR2
56vAs9cWCZ19Kji7gLseA5odUh4DmD0Jr07E0EjojQYhphPSOYwH99b3GdLx7U+ozNi6Bs0Qtyh6
gil1ohFKkdA6RDWZWnKPxBvr05HB4lmFhmiTnDc1SD2RPWX8Uglqj7Q0nYHkaYU0wq6KlmcnxJf5
aUHjnRVdzOQzKrzt0afKVNeYP4ybmEPt9HRiDn/hcgoYCN4he9bl4ruok778OMUcHg66/+ggoImV
wj4dbR9R2AfHO/ax3PZ6duce/qsE9TKOlqYAMUVioDZ96S82SXzGtf1kjvD6SCBN5awhyE043ept
x0WD8QdMxwdLSas/TMgLY0ozVOasEm++li+KKguntbufbzOH851MzBw8locJ/ZtAMQvGKcRbOrLj
JkjriUkeKCaz09TkvLbjd2n3k0Xjd4Bme7/HMAeoOFEzAwQc6ARMCB8LijDdX3C01UAHNjxAbw7R
2AhW+yMXg0ihF7N5m8F6p1CtPKenYDg5Vgmfo62U0eNMpk9yuk0lVJpLjGmomOzYjs1JYiUGctIs
VqduB09tEgOcxrL+ACce3zWHRED0rOD2Tq86gYZ1pPVQSgsmI4BarVAfREi1HTuaohBzPDyEioGm
IQ1Ks5Hm1+HuM24aQxhlyJIdNsOjPDym//D9Ty/urG+s9YffDAbQ9PufyuzsrH//M3+m8hf/jz/J
zzHuf8Q+TGxM0bpa+cl9aAyx2OwNAT6s6x89rcwCie4xvoCZcfDK0jfDk1yADwJKw3uqA6QTSGgG
Mq7pdjF8ULYc7Lhal3n4hb8XYLtbcku21BH4Uut4h0EZGGgT2jYuR8NBqmJCVYva16jYvlC8xKZe
Xu1zVu1uoW5bzLba7G9uRr0W6TwwhPp02cFEWUfqAK1aGyDWdONoFI9yadRypPDy+zOdwW5nUETS
xaPRrvoNBcmf+Xp5pzNoZGt7fs7NqLkL/9d54W87Ezym5cJI8r1oM97FP3bxL0yMv1NSW7gNryNt
KU7VgMNKKY0WPJM+DWonlRaUtAgvG1g/FRuGKfqyY5Zk68VSB8zRUXWjHkhnVy6AsHbdPrlra3A6
NEG9haBf6CVMIBqjQbczxs/9QlhKAanoYXvn8u6BRVeCx64eHOt75xtziz087WKe/q3eneB8UMFt
hP5eCmrz8xPK4AzVOxKoKykwJBPR2bOPyBVLjWBhTj+dh4+1M8cp4kzNLqK6YBcxWz1OCedMCfi4
cHZCpkSfzfCyGgMGkIwgeZzQpnPHVwy7Y7kKk2VmsxBEyeG07Ko28zhw1TNkC2j81Sy2MWE81JTY
LESFsD5pRiwcY0YsmBkhjYpuoVYYstcmZE+Q0BDhhOk8GrTuBNlaIyzaauQdhbyye3t4u3enXAjD
QnY2vxhkZxvwAXbYmexsoVo4W4F3WlOdrd7BViLJF6cpz4GtmsM+se7dYIPubmBCOpdGtF7/TCY1
/6/6Yfmv2R/G35wF0HT570x1vlb17X8W5mt/kf/+FD8nT5TXOr0yyXw3oh9ud7p3o+DfP/hVwFHe
MWocHXDZfpDi2X3hARYUAoP56CAQk9ehiIj76JOXAEZ4+SPbUauUUXHq5az4Iw5u91yOvE85CCnZ
fGIck5mhNLg4Ap41gAmcL6T5B2B3yv3BuKzS6z8o/jtUmxElAnnnsLuE5eHhK8YO6OT5t+RsN2PF
W3xix1/T9h1MFDI6YUg6CqVXhyoDCgOygJh4fPyrVmYr//7B38Ovs/CRAJAfk6LuAN07yC9CO5Cw
n8UBNYdwKtiaHJXrHTQiL49QC9FC9wAaI8uKS1d9xq66eg7eJo7V6ARmdEinqV4OmQek4oPA50Z7
Z9R2qo5axa4DnoLJeKJ1guYZKYQNwtqZ8ScNDDGnQhANTuJhgC5S3ek/DjAhTXMNMVgILl8vOK4p
qLyQcCs+lqkEC9RYphhK8cJKdbY2ezavu15zul7D6r31QQRQ6wN1FuS9WaTqP2BFRcqqEU+ufW2W
9ETH9yXnx5c/Kxg9kUkDjYHCebL/kw0CEpArEBrvz6gogTRdUNtRSMbs2FeePYSpiKa3nxZRlUbg
1E9kZtOyDojEjvuD73QqyyblLKkVOOx8xlCwPjFKwds3b16nVYir92EAgoU7/OK3+YLY10es9tZF
WdTnCI00+zGiGRT+E9QRpVJyBitdIW34w9Lhl6U8lsMeyBR/+VNGoVTL/fBZyWvTv1jMVCn0FZmd
07ZyBWZnTGQDv5Dg2TYVFoM3+2+raE9PWJ35UEGDS4Ro24rTjUrJjeNFx2sCc3t0Txu2xGDQ3MJD
vnDX0QY6pwzHeNM87g8sAriO0T8LytpzxnpJWl12T5Qo1z96+WNCDv4QVpvLqdi17TPZOn7ErgL5
RHOiThEvf+h3u60l5leycE0UujWgy2yf1Zh1s89RWzlggHHJswBfj9g4DyxQHlklRKJEU+imjrA5
hlu7w63Taw921x7YfEe5eVo8R0ZQ2T7a7oH7iQqA6xY5BGtgNphAx3e3YgCasWMEzwPmteIfaBtW
0h4iXvwvKCDRs8ODRM0Yi10uzYN+b1cNnx3ph4lStsEANJCt7uTnjB/6ZcIhPlEj7TPJLUSNxEc8
SZiiEzGyXRBb4MG4y1xYwb88PNqCoBjQTQXdY0xokdwq6hbhzoRIGk9I+nnhA3EjKu6PnFnITq00
OC9oh30SkEWqnh18/fdFcv3c23gAHUiQBP1BeAs6TISdVqRJMZ8N2EFZ3D3NRWey3/3+3a2BX7OK
6kRqfSu7fxlQcEakIK6wT/HPlx+9/BlUDSSaUXzY3dBefpxCBLy8afXXXSKYwWN4A7qG+JBp0xz2
e4licHsVtrurnQITqfDlOAYx5yqwLc2zlJcduxarIbX2LUhumqFvZwlthWRnBhrzQBaSXR2Nt9YS
K8BFCEtjKxM2U9mn5aruR3pV0LR5TrvSF/hvsh29eNzudBFtKJXFpgRHcYOLdAYcHBsknB8DZ/sC
FahlXWiplawRGd0w5u0rpUbt3q+4jlDUiuDMwpXx6aYo3fbBI43cZMe0K38U725nMjcu/PV7l6/8
1YXV95ZvrFy+drWR+5b89a1cRmyW5cqqERSL2/FwhHoqW3mt7JL0AU8ZKPllWyEEK5l2J5OJ7w/Q
ROz6hZtvN+gIBYfFOv0x0n9tjYb8ml/RP/hupP+CP4K3r72zzEUM+/1xJvPm5RsN51CW4VuHVAfv
dO98c2VMIAUUgIYNFWzUb4fkNAMxFrqET085WuaxFRn0duDr2+EqZuys6zsMvpVv9Ad318dbvYp6
V8OX5mFl+QYSdXX5uzdvXLDeX79x7eLyyor1RiYIv2GM00Y83pilZ9IqX2rk1oanc87cP6mDgH9K
k/8xLu66Os/s63DvSL7fiQz7xIQ5p63B1HC9UT1XK1UXzpaqJdb8rdx899ur169Bu85Wzp2lV99Z
ljfyjIRwuxmGqm02jIx/pCHGr3dMPtLoSOiMgzJhONm5QhqO1StqSsWaNAcc5I9vf/+WxCbVEhQy
8VzODKfOk0vZrSBDe0KH7ucGhYenJIEJGbWEQa13u0ZNu3Dl8oUVpKrTLm6aK5oT3ImFgD9hE+LT
ytlKkcAn+KyD/HRjPB7Uy0af0Y16rC1++9rKTbQaXIXhdVphiCNVqeCKsFRQMCKKfciIGdKbixeu
37z8HiIvvvvtRsXpTRV4jmwujhs8H2JsgRBbGmhok5QjoL13oEzs7R7IDErB4W8O//nwX+Df38L/
//Phrw9/U0/Yl3kE71zf6Pfi8jtR04ueywgdT1CC+IxAVmBSMmIUY8CTBgCBXlzpW2XUByTe+4wO
4judf//gF5c6CJH1D9Da/8vRnemZq1a9P3PdDSS535DcRKdBGb8viIJfChJG8kBONQrQ8cVr7169
eePy8kpjuKWrhD93AzorwO+1B2IHccJ4XzgcVIzWSqnfMnsZsl5ooL4jg0YPDVKEZCy4SvxWyRjU
S0pRySjDhwZqojJiMtEgLVXGuAw2xJJmVU4CGcuOqeEbKWe0yXHDNUnOGOPohm3xvRkNMglb64br
bGIXLlbojbMLc5WKKVT5SDRmTWnv3rjSyOEaGMFyNV6CZfEuLBr3llzmzeX3IMvKKlr+cu2teBs+
j4jI+NkQZ4EeZXgVAWcr9BanmX5VVa9q5t0svbtw5Yp5NadeWcm4DgTJNu/O6HdWwrP8cvmtCxe/
x2+BM8P7Gmo250P6ql5n/XYHWafN+rFmP+u26kfns2mjeXYT2G0LMyvLNxtqBq+KBsRmHQhAYxQ0
jkTpcacDikz0rKSBlmx+mM9gQ1Z4LOkMl7GQxxtZ+mqrPTMqfoT6ppSdmRvvyntafFsUq8jdXkAe
+D/UHqaNNT53NQ8+O1hUm4LS/zF0lzb05CDiihKi5X4m/PCAeA39lZEwSbJmRj2Pt3GwJz/aja9d
FfWH0a5q3Sp1N5+RqEi87pIbrAa1eip7j3Wu1m6ZGYlr1AjVqkSZuzTsDNChbFxuReOoHPV6/a1e
M24VVUwUek/r9A3kBIjB3wgzDneCtb2GTIaAivkVw87YjXQOqKm4hGnK4Jcf050JbhIsrMLQPiM1
htIKaQA9N95ixsJObhi8cMZFziCTlNmJDHLktNTCLWOT5A8Fl0xQJe0zJGm1HJPhzDvX3ly2OJnS
K1PZtER25Qyc0dj0nBI/rnIQxcxN2CxXYa5evmK+4aF4das37nQzF69dvXnhoiwKdIWDbKXx/XHm
yrW3+JCxHQ3L3f66JSj11zMZ1pY9wM0EPa8t93MKgbzjL5N6cbi1F5J1u9Gu5bUP5YTki4sYgFhd
q+MjBQre09UTSodfeVXqkeJzIPEQEh+KpDksRNeco7CcT1mowrGnz9S8tMx4iZOWYXob0Wv7GE38
V69p3/5esjE33j0tr6dXudnpHVHjLN602vXNV45V7Oq4P46OoviEwu2uzFaOUyFziVFqdcZmeCvv
uQ9paQHd+DsD9AUhiaEzILPdkXCo9fVhvA6LuAW7QdE8lX4IQq9VyDC6V1rvjDe21jxXfSgPVQZx
edgZFjuD8mY0gjNvWRoPhWKCObtkWFg5O+w1kuMPbPrag2+g6WsPjmy6O3Cs/ODBw0syglR8KKgA
cg+ScvVGWuSnhA34RLaeJ/UAIQ/uaS3vAQNZMq98TCrw37sXaeirXEKR+T1k0WGlRP+Vz4LoZP1Z
KS3M0QOad9fOmC8L50q1efm0gMZVcJjnp1qgjvbykVwS6WEuqM2p0udCicD1oewaSpsNMm1dq8v5
ovARQaCyEvGIC7oCX2PjfjHBYBT2Mzh6fUYqC3JnOXz21VNoCh5GZy70WsN+p1UILgI5N2NYOmMo
8V8Of8kB+QTY8RM+kR3w4ZX4HAE9fkH376Q0+BxLLmVEqL+BcmmJ/guqRIBqcLZE/9HvudJccK5E
/wXVuXOlarWm/h/UKmdLC2dKtVoN/28eK/j/4NxcqQo0reIv/TAP/wPyXr7+3lzjqLBu2VwGtq2L
f2XtmSVcNG1++/byFRAzdvTf9WJlL4PfV4cxmX9awezCrE6mwAx8tyfKCaLAejwWQ3N4gR6h52wj
UtEKxs3g3NJrRdYa6cYgkjoVEzXJ42t6AyjCg9UAK8QmhtfELCjw4h8z8AWNMamYt0IJgFFng0xN
ItspYILDxEMOB8iioLrgTgP5TYsrwr1esms0lBtHd4WVn6NmGHbebEg89yTp8Ef0tsMm0qVmxeKh
Wm4sX7/yPRxZoZpgWPjupdSE/r1ePAyd0JOOdwC+2POGjDV842E0CHL23MkFy9+9fNP6yJ52ueDt
d68Hl6/eDG4u33iHmePLo1CoXTFQmacgJi1f2vhmHeSN3MYEn9E1AA3Y4QsMWMLmPjC0KPYVo263
fw+Tk/ToJZc7oXxm1NyIN+PV4Vav1+mt2/hDBnyIiW4pOkqwv+BBu4i31QOM+UMARUpmpVI2G9kZ
9srWkq2DN5JfVBv8JskT1gWPlhQ3lVBIz9QPERuwOs/63sKnp6R1vLTCrjrXnHJAS3JfE+7Fh97n
uOrAcm2bfThRX/uOc/Q0RGdzG+tsAJwVb5MO3As/58YzaVWD124XVvJS03XgyMvqaGxVBectRBDS
pxBtMGD5H1BvP+VjUEH0uLi70jESr95Ulg8dY48XeBUl1b+5fOnCu1duNsJmt7/VanejYRxEdyPY
jIM27DXdB8H3R93O2ihYb4PcMYKhHcB5PuK90qq+rivbpdefMTo67j+7NnEy0i8f6ep6LmNasHvR
NAbtMS6+SZd5fIN6gGfjxDbHB2ba5ggAGc/Ls7PzGe7L7gX5tVKrnJurAPmrCwu1+Qx3cfcS/7qw
Mj9Xrc5muMe7VOun5KiH+nLaa0GGmWm2et8fFYAub8bdzvawEGz1BnfX87v0vmR6gRJagBBX3x+1
KCUeq4Wq7jsqgLCgmMq7h/8LOcrL/8R+XAcpzYCXb/X76914l3KU1ukhGnRGVK28NMhaQfT96L6X
KiODuXv4T7RqEGl7Zhijtvvi2xcKwcZF/p7fRTEWVjE/UpPdJ/xuV7ahPuIDEMV+zkS9qPsAUkI3
/04AGJUV377qFBVIfxZ1cirMfBhH65vwbT0eUqnXgS3L3PLx1ux15sJKuF9UgOqsszRc3ArhT856
53soVAUkFim+1KuEHIpPG6YBsjGvdR0xcealFeOX9xa6KxAV1JOCQZdNjSOSl6iHVKxeYmZXRsv4
u4wPZGhF+ECB4je7rmvH3UaYvUsoI43GXe3kM7uX88niBGV2KM/BBYnsx44hbOd0gwnzfm7cnYmA
I7XRezFgzVflBmRHKUyB/6D0GvjDhM32CjM75yiRM+E15eA4uRVYworjZWxAREyx9gsT4RBmoxXR
Sw/5yeD69ev95XoQtuJ2tNUdkzf0YDCoBKNmfxCTt3ZYouMOW7OihpQmHwKUv/wZG/YEhCuuoH+f
kCUJ771JAHnGQ1aua+yXTc5ZbACKx7tANUbjgSjUD4lsafkOCb6G5KDFKa+kr6Hnd7KOcMjYSw1d
bs96wsMICBAjmIqIQVVsd6IwzyVOBcWQJgqARnrqNEiMbcxIfZ/UEKjb9tFqU5uCUzDdCtCuRBbx
hteO74kEGnE62ay9nJpFVqg4jTuzfq+R1BFRY8LXkURwFquexMe9RX5av3fqVPD6ntYDYWbHRT0Z
Xk9MPGl62jfXfDvKfA843id0S2yBK1DwgbQggC6YYUoAhJJjFgLtBspi3ESEHZA/GQz71AjZ0Tqt
P+joydeDPTqa0QZSHj0YlQl/mLwbZRaXO23K60rFFJM2EdSU9ikgj8zpgqe1LljHNTbxoztUvn8w
fnjbAeRt0OAIUkLtKIiEELO4ITihW7MSvr7VWSeS03myN2Lrs3qwtjV6sNa/r98og8YDY+pLunw9
1Jev6/FE45/rN28UHWFQ+BhRAeoMTgPDAI58GkG2G7PwGy05G1Wedxc8t07eFZbhI+oV3H2iWjtz
u0SbdQLKzkChCAsSyuXsqG1qGaKrpAmzNlFlUU5gsngujYuKCVUXO+im2DFuih3LTbGj3RS94my3
P0mrHBGdp9oZ/bjUQEXX1JKO9mKclnnhnO19WJs/oq6j3B2n5U1xdJya/CzFedDpzzJR5Omci6BD
7C8FIdIEjW5kq+hZ22sQSuTrwOjWOuMRPp18vWxgE/AlB7+sgIBgz1XRbUgCWG+ztWSKSZiLoov9
u+n2RNqV4ylHsmJb+YeCvjpRIUm8+CEqKEAW+C/i1/IRndvQHyVzMtUi6Dh2RcGMZZ6ULwRxrzXo
d/AIeWGzF/+wE33nrfJ3OsP4ra1o2CokTalKGXvToEOtin7CV4TmFMwc5QWbexpMn7oX6tU68Bcm
dOs5yzjI+SyTJFbYyOU3axlE2f28lLk37MCeiaGxCZ1C75v0BDNH7X//k85tz0UhK3bTH3KUMTTr
+734LXgBiRw7Mn24f0SbI5t7PiezLTZ21bi+uM+VbIXm/WDei91O4itu6dTSUMF8kKhqv7KyjDdh
Lcxs3h3HmwOVqvRd+WE4ODs1adCU9At5Q0u9Jvq/k7Ae4h+gAjAF1MY32bWPPCnjTup3Ph1THKkD
P5qbu2QMXI2vVqwxmhK2WOBbdQ80bVg32h3FTouNjENKV4p6tG/kkX2xbIPFyDeR4nSgzSl4XxSD
ZhVkw7WPexSgji4ejkogd4xNJxj/UW7brRRmR4JzerGIWlNGirQOayeSo65Tf8vrM/5cuYiGJ42L
+vxEyY6kGem+ZTrYjYBDTz6YRxUz6SDR8JinFk7dMJPZ7KwPo9RFxscHtv61pVR6T5JqLrd768SF
4l9HxR/CVr165/Xd1+3n0uninbTLS6aLPrbZBA1TbhFumTobFvzVnaNU82yO90hFyMJXbCJCIQxT
XEiSsarRF1PsvtmNIEWH7/Eor1Pccu4bCqmYTr7pPbDT7jGZpW+wB4LEOozgZY3fOcx7D73Y+034
OstfZR/Ys1mj14aema6ILgSMZseaokVU52OZcvgGeRvPKUFxvNUbpOB9gGAHcl1ZsuRIIJ/JXr1U
CAYcsIrR/Oy3S7Bv77Dclp1HaIMAoQeUP34EwoUdph7EuTFOsOjeenBvPQE5baGZZMc+lgnFyhor
sDToemhtjynYJTaw6W7Q3IJut+owO434o7Uve9ME42WQjGcqt0u7JB7vVunPc7XbeDl6u5S3NCIW
qjxRnuEI9S0NP55o6JOQWuHOiSfB1JPzULJJicJUbTB7zZOkZiKWs8aSG8dvjP2TteXSPWetLkh/
xmn5c9sRgx2wyCiLOVTRHMCQpT+nNaltoL/w1yhq3R0otJS5rqe5AtJNIbLck/AbmKmTiJwxs3FE
ej1alaTQkyJG4eJRs0PGHAVNWE29uGsHuE+sfMUbe2o0qMEeACB98Gd9Ai2201sPipdV8mIT5IDi
d4LZQN1MpywbF7NyUgHqKtsrAHuoIjnoPaQVj8bSQ7EtVCGJyCYKb7tcK6m84eohCSMHdNvBtoDP
rfiddFh/6vgF1YOsbyQVJvm1KzmxTZe4Ndq6QGlX2qtmN440TjxaSdKzJX+ZAARe0QncQ5haUior
jmVeCTFC0QOfJk2wCzWv6IbTr2EwVjY7vc7m1qZF2E1UKWXlyUJ7wbq3uFbPlshOnuC9JznYqYlX
Ztmmu2rzeorhoSOOPybr1gPtYZYIF4wG82IE+hwvpxKKx1eJCqF+rOAPVzD6w4KO/rBlhXxwhj8R
8CHVKyCJhGX/HKXmuF3W0eYRmJaRayp3Tp9O0WHaP7KnVgpRoXyrdLt8p5zUp3rdn8Ht9nTlfKM2
P08BQODw7jzOuo9z7uM8PC41qubhfGO2JqrUiVXv5dIIu5S+stJQJe0fYJoz95pw2A/OpxaQxM5O
oQJueMjX1pH5y7JJD5Zg//BekdLmpclLfpqQmjiYHMvC2vC8FIE0tdk2t0gnCf5Q7JKglvrdMgGx
f5hTH7jajSC7lRaT9XBaFNhgJttDhBU3KvD+y5+HiXq9pji3Y86DDLPde5KsqqnjrDcdf5Q8B2d7
KOoW++QYhBbztOAd2Fz85/q4imPqdiwxX/0IMuY8mDLNlvztKLEEkotGp02uF31HZsoLs7iZJ8tl
qpG/AjFwUt2409WQCA19rf0tD+TrWUgFTiDdCp6XWKqdZEqtDiMiTbCqWRNQBQbhLdJaHeX3Ex5L
ZUjHqOiQWGH3hYlkt8NQ1RaEt0MR/xD23kN0S0bV4IgaX6MOC5UsxV9qiXQqKHzpGQEHzLGWwGB2
KEWZP0954lgHImRVLIG4MlbdtkiHLK/VFkUXpXhOv9tqTDBR50Nyf3jXaLeKLWUSZWbxkXquIYpr
WE54PEMy/JygLfaZ51h/awwC7upoDAL7ZNbMU/ozHcA8lQdPB7nIBUoqlvaXoQ3kahJ6fTVqOecA
ZbDV2ZDwCWtLPyV2+yQF9kDiZfOdcYAxdg2kOpvR2l4VRtfrOO6etLV94sNpT4pPLGiZF+xhg9ye
VSlfEgf/mH1hChTGDPmC74jLm8JzjdEg0c30Gc/GUpXjg3VapemLp1WYfMmNWynJPIpbBaH8gvD9
mrvwraEugUZG7CyFF2u1rtUaPEAO2MZUv5VqoWGpA62kD+zAiYk9UKWmLHq7W/QC+pLKKVUtiQxu
g6R7bZCCEAlaMeuNqLdumC2z5tFWd2xbn9IKLJoVaVZlynq0Os8lUf8rnrGkN2RpW3VyYQMJnRSs
Xmknh0LZuzoTxHw2o7jIES3USdG8bneguQmhJG0uuWa76meinEFIUj9ylruFN2FFqU+7lOcVvqgv
tfGa6oVwEoUnd/goYBaaaFNKyA1XmmQRdtLR28JDF6QMFF0LiYanoC8k+/yU9UWWPtCyPnZ2Anet
6kmVMc3nqZg6sa1t5GsziyQH/ycCG0EK/S5IjCR7YxCeAgpJ5Pn2IZ5skSnjdcRnclx+5iLvW7f+
DhqJuluzDRtKVr9TlmDKKjN+10k6CLtJ4UFuz3lOu9Nj6raYJjgjq8o7KCEgAZLRnbkvToukoqII
TIihgvuvfY+BBig0fBhkx9h35fVHMtKRj5bZDhJGZRVFiqgdIa2l2M/bTB4rJy6HfyR4maj6TLH2
tUZ4KDFaEuZg6YglbIeszL3SD4bHiyWS0oYUOx+taplQFXHgH6KalOmSzsqNHnznxl+vXr66chPd
sFduLl9fvXLtLUKemXQon8xIHYgPYaKXr2/PFa3bvjTgEBZpVL8SFXqOaHgnqUUfOtVaDO/lz3FE
LMAFRO/zZTkWjnQEC+DPxSKDoCHFoMmrIL79w+FvCe3ht4d/V8oFt1OP4dyWx+q0STaGT6jLAanU
PtPAHof7IBP+ivqpTQTQDFpbDhBLhoP6z/DulztlXZEeSFFUwLJcrExrlmJXqPwTD+8EFbhYotxT
BkAVm3obLuRJfWItgaj02qOVK4Hy7GOvPnLlu7u11r/bHxfHcLqxcFrZL2VU7kbo7ltWcrpOoZFf
UY+/gXJosRh0esAMYJ1MH6gcnpKcxjr32X+iGVzgU8xjsd1/krQE8Yw5XcXKJJUE/txKiOXAM/RJ
Z0KAH/f+SJ1GGJfrwAAxOgCSav5SlJKSRJ5CMUIOGxoe1o0dZbwf9eFDPIlMgKAnHLyHd0wv5OKk
EFLKyjYRQ0p2H4tACeavjeCPKjy9RNR4D0hjL46cCf12WuHsKpodTCg0qS9L7Egp3NfciQlvt27F
3Oqzo/JsLTDluc3wTNuZbskTH14n+9adbiP15m/ypc9aNShHjYlt2i2rKRHuyqalsZrn6EuiyUqN
1aTjM6ngTM5F574n0E2OapWMv+SH8pH7JC3UWAILe2MokYUVSYTgoDwQgTO5zZD+OhgYJILuk/7J
76yW2bwQl2IBVC2txTCN4qS8hjjdYskjHEIjtwqqoDbVLciY5JXt/OGndBzSwFCWvhWdqUlF4mLf
so+JZfLlgE6XVIt+yar5n9L1tR/qi0R3ttKFsn8qMGgaTPx5wg7tdxqNyoKj/UjU6F8wzi/5sRAA
B22fD2kj/YIhykzIO2OTTCGV0WcHozDvzJHklBIu5G78YGZQ2EwN6DnIa1FOwpZY8tzRoUJVjM7s
rBu+k/wL+B1xoxADeM5hAE8M3iARJ1PCTHTQmFeH2XyVUJkw4ce3qKfUpILMkjtKU6sTTwlFqntT
TelN1euNDkc6rTe1r9kbigrNQ8uOC3RFyAY2aG2uvoXowBCauHzwZ1qAUw6RmaQO8nMkXF7rppkl
tvBwFqjQ7qZw/Ye2czdkRW11NXSWOS96DlvGPIYv0/Q7vkOrJhkCMTuOtamKVcb0h78mPkQgb8qF
geVXWtQItsyG88tXry3DOViJoLaI8XHBwrxhO0KjQg0cTwqSnfWh/YnNlxFTeMaCnqZyXpAQ8iH9
+5Ak/Cca6ikvShPHsBg5ye9INHqsQOIFfP0LEt8J8plsZfbZVFhk6cSeUcrYbNcy6gtgyiL/13aG
aQ5FRGU8CeaTB1Y80WEZsjEnwxLDJ958bIlXjAc5Y8eVJl4PL13+ttTc6sMm0euPUQMwGofGfrBi
Q2tQLh8YRJVO9xM+8gY1SFkfolGk0Id0EJo8Qhtvx6qm3JCZ063QQtSKtK1WRHeY3r7dgO7hFrkZ
VoS+r9GM5Hjo4aSCrfFEZcrJAPcWXij7wV/FcS8ewxJWyP4aRCsRq7Xu6KBghhOy9edJ5HDR6smN
wXM6fbxIwNZTGIHMSQe+w96pLb9z2qPJTpnBrGRpKjzoJ0XlmU9b+MtPMpYMRL4vHkHYOs4x6SBO
ckNNM2TWEQzk/ag5plCLBZhFMNzR2ijujQtBTaXY6sEJEpFfKFUAzGy80RlpFVUpY0UPN0ML73Bs
JU4lLTp7WGeVmsudOJjLCvU9GOJlZ51dknCEtQgwijGI/c4sbf/wTLH3RCBANAeMCG5O0RgMdiBw
eahF4xJbIFEwoh1D2QX0dh0TvvXuhRtvWknRVBQT8/uryzcxceIK1lm3o2GzMQPNpEh37WF/MyjD
Doov6kFIz3C8DgNK0qDd7g38p047G7zMu5tjfH9Akc4bgyGnGOKWJD5UsjelbPe8g0Met3HdTi9u
ZN3dW4JOGT/a0+UC77WY2m0NJX0/EHmKvkuI8iBrv0xsyPgWW6S6k4dZttVrTYreDQ2HxK0BSgIg
ucDfZJ0DcgiSDKlIQgJIXcbD6lbpzqQ/2OoIZDLMzbSj/CxjtMYFpCxGPUyXKLxmrVvNOjOhWfhM
42zqHfetOnFi2bVSugW/fdkz9Ab9X8NJ7ULpo7PemxySnFouqch/ncJVoqBFPCAUjyZ16X2CBgZd
m/KZpDraBKM0iz8gE37fwBLPom9Y0Dk7lhL9wKgUgefBXGVQfTzU4EHnQxscRaFGvjh85mli9zJW
wN3/nRpGk14YYNRqBcyv9F5VCzUTTRcIE11w9dVJVwDSjT4ULdljN1Qw9CKdbiyWarrd28AL1bqj
dHEbQpJpjbxZmf/yHkKNs4mqavMU89QYFLZflRykQ9nLWGKybnSb/Os2R+uNLMxfFSG6wTUoQUYr
FKD4Nsp9+LsUDxH5h4QaNT00EBCROgvF4jUOB8mb1ZnEapVU5EFOLnREr6Ra4Dp6VNWMMM3Q6bg1
KrQ1l69HG5sAa1e+5r3WuJncRvkjLtHBSEj5seilUfFC/mnGM9+4PL0QEJYXJqKGmCgbSwqNVmMQ
0xX0c4Ft3h/R08ep4GWHzwrKJMJWhOdFcJJoPQJM8+nLjyUORkI9gdyxwD5sz1AWs77qqGx0J5A0
0sB273sni0BA6n5vVKxfWkAHHNSKnRuf6tsPalghCSD/0sTCci4I0fzf7jSj7DzREcKIvTwWtOwZ
xECr1JWmGETYh3Ln6MCGP6eIM3Rt+liX8kL5+aWodThS0QfKfE/5KagxQzxsuz8/J/s+1Z+E7TOF
ezpweoXYdGLvKGr6p189zZcyRsoiGOazGSNeIeTxJMi+rwfTF2bW8Q5IgF2Ya2hNs6k4yfckkLsl
EzIQBWzkQXYwkU1JbVZg8+NVpwKev2J1tLDp9PGC4fQ911ScstYosn5PhxzUgXzkwj1xGVs3pyiY
t48OBcbfv+R66tpZpbjHPgroYuNLcWYkd5jDJ3RiI63lC7HVQhXCzKULCMB/M08zijSMB84hiS6I
DVID4VW5RiMfWnA33DGBOoOK/IAIZoFZZ8BHviY1c9JZbm/B4HSxeRLY6uiTW6CiIGju42C4AYv6
H2kIjw+5y7+30C8ULB/3JSAEKzssUUkOie0unJsNWpZxK2v2e73xEPaOKX42FT13ezh3vQVmr1J7
IdJFiSm++CZedmR7yYjc+mJEVwdz+c8d0PMVf0qI0Vpm+eibigCLQV7n5yfFf52r1eZnvfiv87O1
hb/Ef/1T/NjxX5V0dfhcxAjPUV9JIvVAwo6ct3fKpfq5szKRGI5BGzUwh4PtueDaTJHEJgxzUekD
LGelt5Zvlr65CEQEU48GLQQuDk/1ohOPaC9z6b3rV60k+FgvuoZWo409Ahk3qcgiZiLm+F7mzasr
drVXV+pFBeRbha+X33IaBWW1OpArszXstmIHhJucmUh7swMcbqbTqCx2ztfmF/jyYuPWiDVUM+Gp
Su1+WOjk7zTMqya+4NPFzqiRhWMDq1Buny7jkb4wyi8G/UYYimaWD1Yzmyj6z4wK5VOok7hQvBQV
23esP8t5aFy/0Q8k1PeoUC3coDAnxSo2adwHbh7De/WZP56uFmr5PJy5Rg3/y6w0UsNAnRqFhQAq
INiSQTSMNkmDaLRxgmDAZ4nXGJ5NuX2G72erDStouPYmbgTFdq0Ij5rMeOSIR00q3MC2vVa+/Vq0
OVhElDZ+cx7edMfWiyV4sW6/COHFD7b69IrQRDfHq2sPFPiRaAvXXBAe0nesBedRfKwYDKxTreDb
0P21RaPOUYncdKVqG+0cf4GJy/g5PUdKpv9mZTL5TJoapPl7Nw2yuz3q2kYffUlnaFgCfMBz9n94
d/nG91ZXbt64fJVtxWhois1WkNNABKViTo9KM4D9IJ+JtyM0OJzJ4rIz8dAmgCDl3r8FJd25pXEO
Grd04UGpXl5FoIMseXjjYC4H4aj8/oyXJ9+YKb2ez5ZXVm9XG7nbtVwZbR1VMICVVe0KYeIAIPa5
7TnT+Pb3LJB45wvB3gvuq/dB4y4AE/7q32aBB4L0L/H7vnpagHfzzlMN5eHnASb86mmmtTU0F/mk
TJArh7FGNaG/i91xGjSPcigJfZ1HC4ZyZlymIBt54Acb9HyKnsuzC/xyk1/iY3mhkrcMK7Mt8tyr
uPcuIbymxmc3oPVkwc2pN9JTY6oguyndt9Jvpqd3UsLAibMMGzz/DC8s7PCMHzNw8l7mHhShQDN7
rMIhi3cK7IrOMN+i5Xn6VKt0ahNPAqferp96J5e4pOj1EQNuZRV+w1YxQ9lPnxoBFxt1egj1BxVG
68hZM8aSZ2VV/M4pjeU/4X8osrsAXmjfmeDyytVkZ7BDyRLyXDs0bGsYwMD1EKI+cBPlYRCBJqRi
RUOFcNG0E333V+mLAhKVVIkSTUosTy2ilVWFpUyrh0GR8bERJvC4lSdfqk0IjiGBKON55ogiUh2X
bWQchcbMpVgCSFpYltAsVrEfXlmViC8pjovAD+EYvYgGIIe/MRZEEsLd0sDuuwGQybweba8g368s
k0z7ZKUlLCeinDLl9gp/zCbBmA8oobCWRCO1z1g8qTHusWonJFwp1CroldWoIyFaLHx3NG5pkRWg
Cc7sKOWcsMr28dM9sNo1wZKSGFirPQZGl9VvVfjf/R4/lft9O9weAiWnUPKFieymAjIQvDKco6EV
wnOwwyryjIPMrob6XoTcE8f6v2jdn+XHRQf5FNh5Gee/o4h5FJ5O6c/Y4CFIAF7Z8bNJ5+WYK1l4
XvsSm4JM0D+XcMccTpz0iS8o7i9fFohRK8diVSbrn/hdOHDpwZzDGn1+jeqgVBL17yYWAyn2JPwz
O809ZIsQoct/V+rTnyYvLkjzqlRBWceH1XFmIHCT6Qvbj/SeYBN0qrEKQRpmd4hn1k+ndgC5V5YS
lPYmU23CHCLINqXM1PizfuAoywzGhV8W4v3WUmU6I3mQcFsI9JDs0/x/SPUqhZa9a8LU+QfRQNtH
RDdkmHjTFHjseDJbE+0Lom36hH/5YXLRpRJrLWoZWj23/S7VFLIdPezdp8HRBpT0gKT6pct90pbq
/rT9CKjySzeKu33P8KrTsaQkmMQoWs1SrPyoHa5gRYvUkcOQFT6kFnzK5RDnw1ltwkkIa/3nQ4mg
IhE8raKhFG/dkTcRz04de0Ntxqy0VFcxB3wfYod/tb3UJdDmY5uc05Zf6gwwazC7A7IPJJ3Jwu/8
nrMkd3hujGRvAUm5NlnE8hfpc3UTYa3U1OXn+qJ4nBXNfqwpYcUQT5lYn6cE4HipYtkjn/rq37I4
0b96SitJrLxSWz6B6/4BNeIp0mFSZu5BYV/QzHloJBUH4pFtcJ9rX2bDrRgT8AC1yH/wuB9LgGG5
i9YWyjE/tUDtL1y2nDxIpLE86T5P8NXpK10gRqgwqgSGDAVwjmOnw414se1C7ySsDs9wEIOneNSU
s25uVM6Wz68Nl8o5kMO7/XWQVlv6kC7Paef0vBLaJY3CE3z91gk0SHl99w398/puJa+Kamj5mM/s
qxj7oNPvNXJeiN+EevGrz7zYjZonyS3Hfi4jJ1vdJAZr/BoVsR/kjyh05UNcnAofBQ0oDnKZjNIo
XeR4Y8WbDwZxPRjH98fljfEm8IPmRjQcxePG1rhdPHt7eLt3Ec3Wiph+2O/Wg14fw8gMY/yE/89l
ONbH8rVLmfMnWv3mGEoMsKyl8/hv0I16641wuBXCMwzm0vnNeBzpakKqJ1zK8GsMjNQItzvxPVSP
hoGERWuE9zqt8UaDheUiPRQ6vc64E3WLo2bUjRtVKCM7kySkgl3LcQWo4i3GP9jqbEOb4vYwHm1Y
tcxWwiWYT3Zbmv1uf1jkuDtWym5nfWMM5+jhXWz7uDPuxks6Dj1JVNbgnC9zgsx5coEcoqVcB4oK
AyQW/L0Zrcfl0fb66fubIBFsQMMaYbkdbWOiErwPnayj8YMutDuOxzrt9/tbw17ULTVHI0xLKZYy
ddQI7xSLa+v1k+2F9mwcLxaLzWjYgkc4vhWLbfhQbVXXahV42Nwa108unFmoLbTgCc3C6ifjhbjS
OruYKRajZrN+cr4ytxDPL9LTCL4246gd8yMWxYV2RoP6yUrrTLQwy09rkLLanovx4/agB5VEc2db
Z/gJP7ahmBZW0r8L7Vk4W5ltLuIDfptvz8cRPIFMVD/ZnKstVFv8BB/bLWjBGjwi+6+fjM7O1ypn
5ZE+t6stKqndhrY3F2pnKvy0Rm2P27W9zLc241YnCsgiPR6OivZ413F88zs2Gau16mz1jCZj9ZwQ
D7tP5NCUjGrnWlGkKVlbq8WzC5qS8HWNqMWUrM3XZmfbhpLVM9X52UgRc67dml2b18SsVmcrtUgR
c+1cNNdua2ICgdpzNUXM+XYLSK2IWa3WoL2KmO322bWzNU3M2Tmo9JwmZnuhOb8wZ4hZi2tz1VlF
zChaq6w1NTFrs7WFWnNvL/P6zlr/fnHU+WGnt15f6w9b8bAIb/bW+q0HO5vRcL3Tq1cW0TZmfYjG
bPXtaDiDlM0vEuHluQ3PGOymXl0Y3C9XS/NBEa2L4uLowWgcbxa+jYvhnai5Qo+XIGUhXInX+3Hw
7uWwcKO/1h/3C6OoN0I3yU57L4P39VD/fWYd9YW5yuD+ompPEG2N+4uDqNXCVtfgU4D1BrO1wf29
TGncH+y0gPLd6EG93Y3vL0aw+HvFDtQ8qjdjxH9bXI8G9WpNlwl9Ho/7m/XqWSgBCwhgEetCKFok
Fxys7WA/kWKxnXoQ9dzkDnlgfjF9JN8stXMjHvZ3hObDqNXZGlFfTMegfQG9SdC/Wcsvcs56FRKN
+t1OK+BPbEkqxXbj9ri+4KVo5qXyUv8urJKmlNm/m8dlUtOPayCkUDKYb1Y6eHIS4mxUKXHuWUnx
0UlLc1MlhqloV99uu/XDRFUNDTaqejIGlQA6ZFGzho/Y6+JGjEy+Xi3VHOo3pcJgYGa0NRhnaDDW
h52WHkF8WMR/iohChJbbyGa2Nnuj+jAexNF4Bmdgsd0ZFzY7PZimM9WzME6FanuYz/PcsuZrdQ4G
oILzp9ONd5JjCYzpeKMpkwTL05MEJ3GAb6T8oHR3x51piZm4Jwm3OeE9phoIbFAE337+MRq5YDdy
IYUactG6UbOHltZkGmeR/mBBKPwUx0PgFu3+cLPe6/fixW48hmVdRLtrrLBYqlTjTVMJ4UZ4C9Sj
kkcLjzEsEIGH/XsuZ8GhJiaAnrOd3mBrvIPv69VFmBfCuyr8dW0LCurxZ2zyXobSF9R75J6dHszT
zpgyy2Seswf7HI41UuhVBqKKTee2cYOqlcqpY7H0PWlbIi1sem5i2gV1zd6XfIK2za3hCFIQIkA8
lNbV2/3m1kjowQ/F7c6os9aNC5H7vNPfGtMuPesRgGqTj8hBQGKt86YAgqO3vN1VWgQ2TnMTRmu0
tZnKKeYhdX87HqIxUPHeEAqIeg/uwZDBYJY6g+HOqwxLzV4fVT2wKcNChW8ca0s7ixMZvnPr8J89
zBugRoSnGJ7LcL7DJj0XbHWKm/1en7wVCiuX3oG/izfi9a1uNCy8E/e6/QIcI6An0aig002mwFpr
3WY9NW9RnYGBd2lw7tw5iwg4lueQ/lAOos/v2NMInvNJ4qAEleeaS0AdJwc8p+RAgSzPVQATcDLQ
BpTIoLahexsP7M7NGYaG2yuwrr0S8Nad4+z63T8Kf3U2gbmkJENbAjBXr9GJBiq2fJa6cTaFE3r8
dmswiId4JveZbqkyhzxXS+hGfJvF3TG/Q/yTpidHI4VTcp33VYdFGi4FAur5Mp+Nzpf5MIqCKRxJ
QTyEY1Orsx1Q4KdGCMsXDqwgtQVwJOvBC7ENwkiF92ZL/eF6uVapVPDQFgZ4Xv12/34jJGliDv4X
BnxgDWcX4IxGfee/o2EnKm50Wq24B5UMt+BMSayIXanaUXcUQ72tuD1awhNfHA3fwhGCJRl0WnBk
/eF2ESh8F9ZxGNyvQo1h8IB/3a81wio80S9oOsqRzLLoMz4zJ22EJxdm58+1K2HZS1b1ks1GtXaz
hsnKblvgBTeRgt9KV7HXqqv49xAIUp2H/nW6cGjdGnZnTlrNz2Ox6/KxR/ioo/Gwfzem6dmMBo2Q
JrTz+vvA4f33qnbo8yAab6Ca653ZWjB7LrgIv2rnguq5oHYW/63OB+9Ua3CYqFXgnyv4Zi64UpuX
N6pE6DgfuLCF6UXOzWOR8C8WOXtWF4lvoMj5arLI5tpas932i5yfDd6bPWcla3Oa8vrS+WZn2AS5
qglknK2FQfMB/IakMDDzJU1WnQEm4hJOYJjSWhFxvrwGIwxniaWsq0yC5PgWRhEz0L/O7CfxFvKg
zqa6lB3DaqlCw5eyrfPlQVoG3AJDbwUhzuqS/eZuuPTe9atSqfV+O1xCzU3qvRsbOiSUuQY8I13Z
m1fa0a8+C1A/ujexq6nN1PdAE/Ww6b1ATbFTk+pXmj5W1FJHtcW+VS6rS+XU6rVON+Vu2r+EtluZ
y+t2tnojRHAcw7K2WqqUhke2FYPbu9fqOAAK+B/oKdHnU5t/amQ3it1PrWZNoB/aF7D59vEU0hJT
O6dnUM4lm8EH1W5bv5fAVPu5fGhI1RlsL6yS6I8mEq86qoe/JHyzn4gjwOXr2wsTxzRpAHL43Bu/
4yw8VhCToeqHMg1ewIxynU349YQ1qm38+GoJkeeG9/kN3TDlobjUVGMn1SuuRSdcGPnu+OYH6c3d
ESueevHfP/jVnnk8zRb+hE/1qnzhnx0cXoUe7V4VTmgNWg+souUUt8etWH6NWIpR+ZS/Ke78Yp5E
8gMdP7txa+2BSlMkBTNy4I0aJXdfkxGJY6/hOZMAg6+hjpnwENu4+YtpIpo7Qv5fHUroc/Gy8hHB
QEDArFAEynQI0LHRh1aso4o6oj41QrGiDlXvEMFk6Tyd1ajJdo2ifOe/CRdpo98FcRVGAcoqDbdU
O6qlWmm2BNLGdtTdQmd0zoL6FNjrOmM42PwQXoOEIy/7Q5RZ5M1oAHQUR3WWvYIhXg4MYxQNSXwU
Ff1oa22zM/YoSdd3sMlSQhhL7DuQYKB6CAIx5PhtIv4urT/MbIfXdMx80rzyCnRLb/BC5J5RX0YT
/yIXNB0TXt8VlXDfzuAdjbHPY0rZpgd/uhChYr6grCGpJcrs9Qdk9zo9NGdODBw6g1GDsmsLSuA5
+HwSTXIJ4tjpJmVYNAAhlH8GbyHfCqfEKeUyLqC9JGxx/h2lZa17RKtTopla0Zm0eUJyDxnGo3Ap
5+F/QOOTIGlMUj0Hb4eofrgN0/DXKe7JzwWf78BGWgQBkjqM0mMpsCe8gDuygxTHjlBmNI8Vg8DJ
I35UjzCXssPyOQbNyBS4FkIgWQx6240K/Nuif9fo3y79u0X/RhbOETpCddiLDyiSgKbrIv47m1sr
bAZIR77SN5bfuXZzefXCm2/eIBPuNRjwthPtyoVjIFNaFcTpbqjMrntkdp2tNsrlQegHw8DYw9mZ
dYJz0xb6CG6z1qX37Gttf4k69CHqOG9F0qBP8rf13akSqIMmq9Hpaj4B94ALJOp4hm2uFDMB8xRG
AUtdw1KhOVFrPW7k6HShJulaax1I3JwstKBgQQcPWL73Nh4YI1DjN5vG+DwrBMdZ1xLpSlY4VbQt
/LF2iWSzR7NzG4nv5ccTrDZLLj6lZi5/PlK5dqCelO1aT5GBERM1ze/0SXrnaFPAsOc8MRg5gJ4b
JPCiINdpW8b37rcaf1zEkOHpVNkmqmxPpwqUFC659lCKEokSxZIDllIC2Un9VCuzZ3bhn7P5STPO
NdRJGhQL1qkl96VM0VLog0RZDXjdqzt1ij8yhknSOq57WsnVc6rkP+bEn1xfreL2xCWdAnyl0LUf
kIxDnsQeJge6nv9Pe3jRmGtSnRbpkobefhzNieZJE8mocbn0i66RSmh6a6EENuy1YW7S1O7S1O4e
Z8E/FRQDNmvft6AI/BVvDeokP/FCQN03B0nfkJaOsyaw8VELf1L/yGmm15rev85oAP3zvKe/icV7
5AKaZrY2AcP8TzLvf+3SZtrMh1prebVjw54/3Mo7m4406J8F9cEzViVUayc2y2SKGKcItIIX89zJ
3U1xuZhcNtvcHrm6HXtSmUAa/IKtHpO72NGmxsdc8inw2CBm4oTfOs6CTq44J3bkE1TWuAs7TRRP
g91OiwzsHdxL03G0UZhmkD7rNHE77AyGtx3lBr7awFc4fZZAPj5f5r+o66KrMGcK6AYkzsIvow+e
gOw8rFYqLI6eqrJvHbzRLywBVYVngVToBhMHVUtClbcgKVfn9AqI7gEtHTVnuJgcToX/WK2QqWc1
7+Ujz6fa7uzunP/FuFCl1OQElfZIP4iG41HDgq4Ms71tx7eHU4RZ+l0I4LO3X7lw3njdMS13KwFa
4eVfm55/LZgsh3oldaeX1CU8EXePe2FtWF5pW9NL2yKVR1o01mdJqMhnVlSWCYdg+2iLEeCiIBvd
I3PN7A5VerIQ7FknU1OWhS7qHtJZA0uWzcYOtiyKPFa5yA4rVs6WI+SIwxD1705Ws+P1LrVb4rs8
pPOONj5HtGaKM35Adz1rQ61FZ/25qjMjrVUKRtS3ic1oik5RvijtodIpeq9dxazEYxb3O3SC+ISU
ijkyzuYArw0T4VhCJF259pamx4mgeMV5ZWXEtxkFQbm11u00V/HStVElzBQy/2hYZr86wq6yi4Ws
odgFc4nmBiln9HWqg/HmYPxggsqELaw/4usCFZzN6jTNnlzqZDjf7vfH8VDVNhj2vw9fivzWuz37
f9p71+Y4jitBdD/jV6QaoIGmUP1uEGgQ8NASJTFMiRyCnrVXlBHV3dVAG/1yVTdACkSEJK5H9tqz
WntndyZ21zP2zN67HyY2gqJEiyIpKkK/gPwL80vueWRmZWZVdTco0Z65I9hid1flO0+ePO+jXqIl
Mmlzw+Fgz1DsyQdCqvdQzh6EEWrAPSmreV85y923fXSe3j2x1H8L5wf+oQEDSFSQWO8RB1Tlm5WD
/96FofjS5njebBe57de74zcmzfNF//SVdaoMKUelJB3PfkltFWHcKDPv+71e3HLRb/e7A4LOu09l
QmDcRFvDQdDpb6NKxKm5qI4FwTcUl7mf/wBY5j3Cso9UTcVqyVBocUQQJHppVAsoE8bdhdGSjQGc
UjI4IGN7xg5/6lAp/7/84/g/aBZDaVReSB+lUmmtVsuK/wNMQzUR/6dSrX8b/+eP8WfF//kvsXua
znP2heTRdIbdB/LxAxkEGkpyehspXHjICg8VnTCO4ffwTxrMB8mIaxf//Af4/s2L19+48ipyia9f
vK4iqCqiYoe0aw1RK9XFm6SeE28Nx+JCD2PXtNGTh742sK727ZGBZ0so1Na5slho/oOdiyw0z+yn
Kl4bhk0ydZrHj8jsq4OeXFbsm4x4K0YoHCmKX46KP+6gJH7ZFI9LJqBDLMDZt1+KQ7Tseu8Y8dzj
0ddoeV5DU6PEEJH2Z9zinS3AOSvsvZuXnMLpGyImgrIIyxQt2G5UXOooGokSFjtEknqWsfTT+sT1
TfcCQxeLLhAuQEUU997tjmjXZIlXu9FoGHXJxk74YyAq9/vwHLn7XsDK2jNRbsY+X0MXmzAIvatD
6OgWvQzlM3z/Q88ckHeFbJUiLBYNup2OOZ7LwWBvvN8QZyI9Qd7fHCebblGyac71nFtgV0P69e19
+2/hj+9/Cuj9oq7/6fd/pVItr51z7/9yufbt/f/H+LPu/99gLACPfGIxBvddEc6M+CdWSIaBuVa+
KBqU/a9IWGDdwcWjoFmYRJR+84URAotCEQFn2bvUStIqHdEtqYsMhCBFJmgCuMJmbYJcV8ejNkVF
kTEJdDiMOKDy/VWKxCOjtupoyx84kYSf3s3/qWIOFiSTjyrZAvrxxplhMQ/bDl+ovW40jp4zPuEr
O9de271+5fsX37L91aOwUxgPD4JBzrYWWMA3u0Dw3DLzxs6gi5Ke2KMe8Iqnd8U2UhyyyYVtBYSh
eL9UTDGlvkzEbmBLDi3fJ10xuniTvIsT457wHMloSk9S0obxcqn85Go5ZJjb4UE3SJJ2b1y/fnX3
lStXvn/pokHZbaZRdkYujLMKGHaxl60bK3FovHfO3sibJZeKN8oOQagkkDwmVmPPGD77BG/h2dlk
QyMc+A4NeUsMB0yiGaWiOM4TTfHKtUuvX3pLls8tSR/jYnGJ3r5xJU7rrvv9NkTmnyRE5iKF3+fY
1DJNkA4bxWGydWa8u4BXP5ECwg9RYpZv6ND4n9JpfMwh5LVRHmLdOzyD6Hmm4AycdyikeYXikMI8
2y2SGtuYH4o9Oczzt+FAnyMcaBiwu5G1dwq9VwG97wSBuDLeZ57m8pA5qob4LibDOBPZHAtl7jiu
NF7+DkcZrSwSZj3Jmeya6nEX7TA1GqDw8lbiWdSKYKiR+1opTakr0QrkPWmJp9K43W8INmEm8T2Z
DP2CgqHfIeFBepCoOxzr3EwoKdNFfqxMTjgWEmeJlEx31QixAviZGW7MCBVuTQYHA0yGyrwzP1uq
Wqo1NXdcq+9EB93RCI3gKt+RhemD1pDyTgJqaA932eJYLxQlISkDktnvdsay0VHvFhl+/lkuae8X
traWvqtxd9hCdC01VMZooNWcU6hiF6LtIttZIbOzUL85c3GwFdP8gbO592QmJt1d/HgXuOVhaGq2
yQw/QHp/7NSQT5NV0J9iOLhNH52OUQufJErrALG7kX9oDSt+Y1VKbh7vCJdaIPyqrYFZg2JYKsjw
j5zAnCOccjqBBxR27Z6Kl/QFATxB9Cc61Np9sXJhhwN1k9ML0q8/46J5fqwUZ1IfoBMhLAyGYd/B
hIuFs8WiQnEGRVFExMdYGogOwNMA18txZKIf+xGQI0iI3MgXL+wA8UGI49DvddvoN1KzrnJAjN2R
jRlNpTgmbHspzqWVaVxczCviV1WORr3uGKqvDldzBQySKrOBloFcwASnKhvo8O3uO4AuS0h60Pdt
UanXrebo0oVt8/SfQyjCkq5cBQombxRRkUST8kksaRkbxTSlpDWJj7p85ZXv7/77C5eub1VL/OPa
xauXfyQTaqEmZUul3WkhCnjlylvXL74FjMPFt16//gY7m8j2gpY4H9tsE/L8lFklDp77BaX1/YBT
Bxq5MdHlIantS1iivC9kMMA7Um4MsMsbrGNS8RFAE1IYtxyXRAK+hQL8dns3QFue23jcdpF/uS31
uG4COpjVxvY2MyXogHzQkdlI0o6dWRXL7o79A9n7BgkSE1YwOnXUNMTms2IV2mNcnGhl9mhsi+lx
6I/EMrUIALsXjJfFxR9eup5ShgF0Wbzxg6vi0lvXxfWL1960ii2KVy5fEjIMQiQ6bZjpUXe8j4An
Ir8Pd34wQJdnOLnjMXxGghyTeaQFZ7VjmHzj4uVXnQR5LupL3VqJpOWfvqn4OeAOHRUcOjIQMDrl
6lpWtSFeh7racGTWQmfEXQ4kbNXC57IKfaXcKW49jmE8tR5FmnTr8Vbnp9WT0ODcYPJ2Q5B3jdZ9
Cv3Mp4iNkO1TpP7kklMFRXN4Z2+b4v7dwstEfky7WJMmYvFczOsZusJJ5fChxw8FBaDA/uNxONdu
2gTZxo8naHhg6lnahn/xaPgal2sLPzxVcThQUTbtsp1OWmGM5Gwb6dk3vj1cqMbaCjlgXXbqpsha
tC3h5DZFkr+NweTjETpkhhyp2bxuhOlFvYkGGYl7Z82EYnUnN1I6A8pOjpC9bQ/3zJqTETrr5RM1
+bmqyb/MeiqUct6pp57LivpnNa0yk2XJysYW6gbwUQY5+Ec+SC69OeskyfLWQYqfJc+P3515fKDI
1NOTuJ3iEUFVfZj8rje0y6aaidqV9dZg7U7HMcw0J0K+w7OmEjsYn3oqVFVPBn953NDpJsXN6GmZ
7UydHkaBHIb23CTeoTeUkR1pFv6p4n5i8qmYE+GSRqusGbVb9cPWfvcwIFaOYYhLWUzdpsHROUut
mbuMJWVMdyy7WVw8WzxJlFG6ZYXemNN1NcypVFDqGcG/04oVeNa7KNP5Do3Z0YuS5tPtREp07fla
P+dhbeWCA6nDi2T3kzXtGFYopGfaYRhtxSdBnQAjywourZlepVx3vOAwFElzGOpW1IPnaEvKt1UL
UhuPI1SP7CuS1Nu6Y/45/XqkIgQ+7aDjT3rj27xutwEn4n+e3+vRJ7IDefcClIuYDVOkodcLgYSv
vQiwBrcZWOJFWC+lYCdyPMUGtEWCuzJZLiQ8AkYDqnjkeNISO/za8u1lzRTHDS9z4myAhWM6HWKp
yjKyk+X8NBiGRTMvPb0Nm2rt0eMMFx5a7fvIdQXAbbXhm1pmbEG+nHGpGcCsCAQZshb4C+13qjZb
dq3WM3ko2kBUjr/hY5EYLHfiDBeTAfNwzetXMaZ2i7047HI3Gk8Fc3L1QT+hPOYHJiVdkUG4gHVR
8yCfwsrQI1xwDNYVl1dvjMJGEzNIQ2tQnJDYzuvkLue0XE5mW/HpohUyWkKx0tSabF8eOA7wLD86
Lq9WT24U8sfVk/j3SlF9r5zkv7t0+8cXdtSDcukEfq/I5E/vqC9wA6lH+e9Ccy/bz9+Jfy4tWwKE
pt/W88GkyNbIMStqe8t6tMiuR+gp8ewOuleyU68p36N4/g9I+obyuxWdOvMLlCbnpYSPZM1seiul
dk68AcxRHMfXj/NFPPvARVrKgQ/VxcNcRvR7C1ih+IgLwz+Fpn+QvDtZ63LptZ0trXrBAFWkfSEa
TrmJdweBgoI86/0U6uTlo8Sesb6G72uqxSoasmPiQRDZNCwMgiNKnd4/jH/iYFPEN4SbqR+lWVRT
4wYT1RL3P1ugydoNGkHHrrIPyG5r85tYEGqpbEzb6Sm+gLBk9lWjJknWYB2eqbHrmcTWmUjKBVGf
YUTDkTDtJIwRZ6JVoTYsIBUEHhGO7kJ2aDJN1mswze2UhXPWOh7FbfV/o+0edUBbSQpkDHMBi0Df
FTVNyakASbsUmNJ1MIFM9hAz6eNszQd0QLKPJD6YQS1Sfnj+ymNQ+pDUxuL+qBqTNrKgJRtTMtIX
dSll30D4xkejWeMdcuUePTz1dSRZEop+Ri1oiQ+BpaVkZn+vj2UcGECYj599BCUePo2zjzccIyHX
g+q+iJMtJY4EjXIrJxTBNgK2PIAtU9pnItE6ZSe3vUjiIFZzy/rGrWhrrQ84OTHvB/XNhrowAGB+
YQEl8jjQbncSSyjQN5ZdDvVr47WGfa4QzohRtQ+tFIGRCU+Spr4RLiuq9hDv0q20BkXSN/qYcKdh
nfHjt8WN8Tsv3+aPpeKqyOVWBQfyFK3+Vi4nkowpvkaSGV4eA8l9c5xVBrVLi0WlzZZ4O6PCYqpm
Di3k78lUKJTCPrZ1ePqgIb76pws79XNrlQ2q/7eoMPrqEV/sBlZVKmxDNbia1ZuZk4nrpSxiF04S
2YCu4JRgzRaR7CedGmxuCXV9rT5eQQL+Lw1QuGQXyvHy2c/L8Ep4AgOy8MakbIg4SVk22NHWlrKC
kfvGO0uWQt9t3CjeKKpWWurljWLh7FL8dNr+TdcOrtxgmvFloBeLKZoe/GN1Ic9zuCqKbxduFN8p
ojnQAYqdUuuwRhFfw7qK81uiBp+WXlHqEqmNUmobWFRNA9YALw6oWseq1QrrJOuonyznZzYzPMhL
s5KXoiAYvI3NvoPDiQEbd/zEsPfgh9t4OlObzTo3LVp1P1LaV+h3AhtM0WxXaAfjYUyMMUxgAJmH
S7b6dej3or0ALXP6rWl9HyfWQ5wsM2IkGjPzrkKmWru0KjEssIp7w+FeTwsaZsguZQwtDLNxYadc
L69trBj69ttL+WU9kCTBvCyrIHZ5nXpdNQNeYoyNHw0n1yfNYFlSYskZOTfEaWhIIsQ7ihB3rhFF
9uaS1wmRLdnratMARAZt0TOp2+EnREptJhz/HaIvt0Slc1+D7iOhxnPSe7p7ywQmHmwKqWdpo1KU
3/HN67cyb14ze5RafjPZVIZkRLWq9KqTpjmcdHou1v7CVtiWEonETSuvX7QNJX66tWT6Ny2QxZI8
SvAdRv5ToF3T8lD/dF5hxb/RzNMpZlZS2Z4X/Tmy12ZGSnEi6j77JYUbEUonP1/ridy4BTffazLW
zSqlaTNi1q6KlLC7OMA0Gz4MNGsFM+ZkhF+ylAZN+SgRnuni+Dk5FTyOw6ngkb4dn+74XEqbPAmh
9EuCrkaV8JYsO/pBFPl7QXxjSNM+Lk/8LdVvePKInRitvK129KUtE8sQLd+nNLWfyWCEymzXSuEp
V3qpr2dkKifkzkmxlEoWLFORwn59yV7hMpevIC/xT2mhPmYRFrlIKAs0w22cc5l+QR7sd1zb/F/G
y2tgwfzc0yEjz/9I4W8ekeuGzjX4QNZVIWWe/UxGtLYCG6QHejRGH48PjTh4YL91oWRGbt7EuGWQ
HqWN51YTsWqTq67HIpXxXHGe4Lx2Lj7KSkgDcE0c9UBgUR+Q448R5egTdrqJgyrctfkRaLZhdxuP
ODYPUCv4Ie3CXbaEhMV89utnP4vzZMoYYXNlXKYEtr+2sk2q3L/aLQRnwkPnOBbwIjk4Nj9I3YyU
bt1eHplba1mn9mWCTiXy5QyRd8j0+It4GOrCpxHMiHuS2FDL1l7dufc1HBrnDPX93IeV1NsRlOB5
ec4836onttPhrjikVjIkeqK6sOOSP6FwfirWOc5w3uhX2sp3avdmlmQrxBdfEDqrOt9j1rWIWX+d
XOpm3wYmywqoYuMouM48t4dMRJtAsnHnti21cx8/Vem5KfqPim6ZVnnWBHTgOT5cblhCzkmeQK6r
idy6QkbNTWaoRSTzhQpmsqoct+I0n8p1KxVdJwxzpmzFUzPs/acKXbin9f2nDwvoe2BdFTLasz17
RJR04E81Yseq/DSgI8PzKJwdY4GZ91s8zU9ttzgZ/+FLitCGQX5QIPW5jUbk6XIIswR9Z54MaaLD
k0smA8gMyOW2oA52ShM0888Icf1cX3VqzKdeWmtylL357zjyOJGm0nXwAbTxSXw6Kf1zHETIWnuH
FGa8Dp3Qzf0eXVaEbg1kwmZFEo8luppBKhgmMtzE76wgH3dVKucvNYUFbzmuo4nQDA1/fEPGQR7V
/ZQWojJB/aBUXnvVJOIqJjqVmnru9h+g+Je8nlM7zULmv1D+vsYuJHqcDiTWfDSueMLhC+XmpwbL
TTuLTnhwgppU7ED6pzxpGlELoVQIfiCAv0XR0z7pDi2FWJbohqJhk7ClG41YhuH3BjBb8v4D8PpU
0rRWaD1kM5LFsuL3pXcznFWfBJ+zx2J2Ewdz9ffjiPeweUuwOArMPsbIXlZg4Ifw+Kt/ggEOMB6p
FC7JWq4yFCuqsvpgSzzBKMYVRakR9ZXWGxruow7ACVAKrQ6pVbQPkDjbOLtshsCg+H8R/9geROpy
BHT3kTloCZV2GOS4XXmMewPLvdsR0GUGhFf6w0GsQOwNZkOP0icmy7ogwLINKmficoU7OFs9+XR/
Kl1RHtjEwkfJMJXEhNu8Eiw99IFL7zAx6Tvs7G6UqiWzNptPuyb0FRFpJIQAdmnF0CTaJ1g3mtcb
dxYhAX+wlEeKTXd2gwGG02+TZCC2mI9kvo9N+DZ+HrEM1WxDzV8zvY2+P59SyKgH6DxpRLr8RG3M
1FweTygxu0zG8yvKDnLfpbKTAa0dGntBoZb09FI04CX4V9jszXy8jOTogBeVsR80d4JAwEQRDEHH
xd/ZVbyj7ayAS49ZevXa/y10/2uV8GQWZ6nX3QoQfI/OCNMmSTEHYjfYB30tGb7bU4UT9q3ElMss
RvqepLFk1F7Eo0//0Q01+PQ+4lVzqRJZzvhxOOkFydUbHqTBrWZfTFkepT5TS/Z7DriajAz9qYpT
bOGl1XiKMn5I8lKG5aPgI05kdRcKknMA/K0nkRLJPUVQmb7z9r7SVmenhpDh7t8jg7P70pzssRXN
+uljYmTSFypBPytswVdWTNU/kIyPEqfygbGCbiKLPItfT4OQl1JBJIHczPVNA5KnbhRQGLZeYbtC
Imy5lNvhpqEq7X2ZcciY/xNYxKzI7NqdFyt9Ki9pKVUx+rGQ2/Mgx4wlnRtFykjnisH5hdpvGCcy
Pk4yvSnh5edKQkehvrmTafuegUN1UkJXgqC3FIh1ptV5udRiK9xGqSCY2cd5fCojIO/sdvxuj5K0
wY5aB8+x0uCI7CSBQzSI+oE/cBQBEUsugUfEuQGNlDoBZ+yriR2NbTqd20dPU2VpNBJPJSIafJ40
3EvNkYBNfCQx+/vkaP5kLvYW5ogKv9QIOEZM551g7L1CsWYawg5ccybaFFf98f5WcVO8MR6Prgx6
tzbFjt8PdrrjYGtnHHZbY+XIYbSfEcSPAghhdNnTxw9aRr0lcdJPYI4PpRSV5Fpwrj0KlPkeSUXY
Bm3FNjBDsQsKTB7HF58OvIhkgVS/Dckdr9sabi3HqVDrAhOz9mqFuoD/MDXruQLmX102OIB8otY5
ca5XLoly6c0yfL18TpTPmXUQ5PJunXJFrB2uW3lY4VF5/bBQKpuVz5L/XrJyzal8Dkfqw7+YbR7/
K4mSakepIHUo6JdQhAHbJCj873n8V/T8wd5WLpxgnG1KSYwhn/Xe5WjzMDg0PeZIixj6Gp2Rc8ry
DI4XZcGV1vv0Y7U76I67fs+LWn4v2Co7bVCOX49jEBntUHAw0fbDAyxPkb6NqNP8ewEzEx8A593b
ysECAfvDOfK6fX8vwES0L9/sAw6TUZU7/iEWKmCmZKsqJWKO9gPMESjLqnDdrSjCspyqeaGBIdCO
FzB5eWOxs9apBsEm/qg0FoMg2Agqm5zwuoHJcDcx1XxjsdwuNyulTUpK3VhcO7dWWWtvcuprqLUW
lNrrmwuU4L2xWC/V1oL6Jv3abyzWqtX1lr8ps9CrRuFHBDVbgd/B3vcwVmq41/RXNjZW19dXK7XS
aqFcy2OjwwPof229VG1t4o8mVKt36gE2CWDcWGzVKmvlNv+Cl502tNqEnwivjUV/vV4prcuf9LpT
blNLnQ6MtbVWOVfiX00aT9CpYKfAfjYWS+1z/lp1k/OSw9typxbg4IHfhEXwa+vtc/wLX3ZgKm2s
Gu03AG5HN0UF/qM5VTZWK+dWq5XVQqmWX0WghjdV/MfDrN9uofIazTukrN+45sPBsHGKZPC5y91m
EJI/m8ByOSM9/IIJqA0CzxOdEnxE0UMjzyqDwJs/toCmXClXy+cU0JTblVJlTQNNeUOCCm42bbCG
G7+y0fZ9DTeVZiWormm4gbdNBRsAN82NZlX9JBA8V65XfQ06lXqlWu1YoFOullbLldJqpV7Xi4jA
U++0YasU8JTLFRihAp5OZ725XtHAU61BNxsaeDprrfpaLQaeSlCplasKeHy/WWq2NPBUqpW1SksD
Dye91sBThtFVfAU8zQ2/1ulo4AEA7tQq6cBTWsX/FaqZgCML4HwTG3dysnD2uDm8iSnmMQm8zFIP
T04WEF0ee0dB86CLYeJvch56z2//ZBKNOcH7ApoBHcsc9KXNfnfgcUpyfH24b6Wr7+zlN1EovEf5
xOXDJjxciJ96hNMamPYcMOmeTH++slHCKdUq+C9g93rpDMwPk9Kvciu4xflVCiUx8kM0DT5XOmP2
5oXBKPDHDQqAi982FzqAghvl+uhmsVyo14WHZgCBF92KxkF/9XuINt/0Wzv08zUouprbCfaGgfjB
pdzqtWFzOB6u5t4IeofBuNvyxVvBJMitXghh1KsRjMKLgrDbOVnAIPSwPDf5imis45g31XJRgtTN
kd/GiBgNmlx5DecJ304W/GNz8QCm85u0BzCbIMTz4XEa+UYVSyMPdYxT8jp+v9u7Javhuc5v0nPc
u0ZhfT3op+1CBVaLtx7XfBI1YCB6aAhua9gL3CnHnV5ws4EJ5E8WCuPh6LgN4NvzbzXw+aYPCGPg
AR3VjxqtAIMzbO75o0a5Ek8bwbIkKjRHjCs5jFvc5FXC+W9KMKLvnW4PWmq0w+EI4N9vD49WSjgg
EcP4emn1HBxswJGFyno+f0ItCxyvGh85UvOYxX75OF6T8gZ0QQuqQLdQ0Xu02QvG0LeHyBGXwgOy
JejLZkYK8is0p5IF7oDQzJUv0zZRtQJgUVnT6wWdcYPgQI2zO6CxTFtO3BvjqNEaqb0CHICLbW8m
PVpIjI7gCaPU8V3Ae2AOuVDH1ccHR9zVWqkkmyaggOuk2xbcIhtZJ0ALcX7emHhjf3gYhMcOYoAC
/WjPhiUCHJyauQr4xiPlarIrxPv5JMqZNtwFuU60DTWnCJ05ZyFr5rGoSBCU0AJYczwe9htlOis4
IQLAxDGWpWFFEHC4ZIFUP8fJkwm3jh4EjtIzm0Mq/SSunuiO3nP7aLGVbJ6urez2iaI/0fUT7fP7
hcJ+EA6PYa/lY1SS4nXfjH9DJzqeOVCjPkoGNhESOng771N0Vn0E9sJuexP/gVunD0/GAY5q0h9E
dFQEwD7gVLjXyh3UlvEvvg8qFSCJ8gw766PUE7SgMW7yoFRSdrOmS2XBPF6fhJbkfKN961JrYDE/
jK+zcrXeDvbk3dVq5kXpjPGjWte/8OxgWMUzapELwwNznQ/sZT5owmZRMdh4oxyCgVmQgEq1iHto
lKUtNQsziMh2YSdn7bNst9EMOsDrHktOp5HLxQDgN2ERJ+NgMySk4p3DU47HwdvAb3wLVNaMa4B/
2HsFVEAKuslvDhFVj281CqVzaix+Z0w4Z+ZQqtwNbbxXLsejIehSo+Efpx1N3V6ZVXNooyFFMvKC
QxhgpK5XLCAKwM0dJ8/Oux552jTKcoBr6/H46LsD2Ajr1vmiLO/OyUibgHneCSBNeOfbRlTWiOLE
r6qeHv745njq8PEi4ymUoM5Bt3UwF0mxrm4mvqoqzkV1rpS4ugslpH3oziNKEbPHN8h/BIUm9jxx
+O1h2sB5qBvxYm/MCwrxERbYNu/8qj6vyYd48oyn0+G3O0BasJQylNRd9QdAaVMLIwzHVilUItGa
NLstrxm82w1CYhoKldVyXnQHHRRtAED+2UFwqxP6/SASWOu4dOY4XkkSe6yUDYiv10/WAbMh/kqU
q8blSicKVvYrBllWqSbJsrpNRCJmTqHP6kSgUYujmDdxqR8oMkLvMK/F8rnkXp/YBURzAnhhcCwR
ArI/TgFKQmUTnOZlj2TbNAqxkphwTbHeKzEPsVYFiMsf85077yWpqfATA6lIartiUNvppKNRiUgA
iaBrBn6uYSl7PWlsPKRGueiV01eLziOdcXm6ERrG3V4QHc9BDjAzt1JZtWabj2lH+y6vML2FzSdp
IYXcpt701tJYPFJVEYNp5IDsVBTmQ27nHORGdHgKAMs2U8lM/fowGyLrdj/1JL1fLzkgWdVUm3cU
wlD9wa0jgI5AdTfjDFSTaDtlXr2gfezwQ9ySZKNjwEvedIjyZId8p+MuwZCRT+9JSCtjLXf/kZrh
vgtwypOvD5ybD/9X1TceE19YeTBMJeOn1lYUGcLgNwCZ/AaOvYbO9Sy6NhVWscNtwMZz8fYle0vX
TAlHiY9EFhPd2heFpkQnVYPAqibpK+pmFgEzB0soj0Y0aR7bzPls8mFtXvKBELsSDZToqiqzvAPe
HE8VEuAJhHKD4TjI4IYT/HmivVQhW4pAQAMHghQtgRxzWcoz5EDm42JxPfRte7LAl+VqoTkeaBmi
D6vlw9q1AhY1uL/nFIGg+LHbueUpesihChdM0YjFrysJW9piPIdUIyFqYJmiDH+bkJu4IqbEzZcu
j+Fsqw3JIWwuEPAxoRIPSxTK9WhVTouGpZ6o882/NeQK4EcitUssk6G9kuKZVAmhLs6KfS7P3w36
jr7hJf2jFVjMuFJn2JpE3mE36jZ7sq79yHd+dwejydh5hivkh4FT9Hg4GZPGoJomwZEvlbiUgJXH
VBiF3eRUTbFPAuqdByxgMtD6mhLieusauTPKibvMWmNUa2T1vB+30PYHe44EjeU81vvMjTQFSimy
InbN+0aIr7i1FNJ5oTAcSR2Ux86xMQHe6d4M2szReIwL+FrhJ0QJeAHMyLhrVDkSpcbEcnXdvDZm
XmO2ZC8FU9TSCIep17OEphQJkWKBKyUTp9do3dy1eZslZO/obZESgvAASgAvNoCt5hnXDXK+bjL9
Sv5tVBEAjcO9MIgizw9b8Rn2hkA5ARqv4jLgPwa7iFUFcCaRYKlWOnuIpY7HQwMthEOYCPB9a6V2
sJdHIl+mafYG/qF91ZGMl4hL/GeTwc3TIj2TuDD4FUXWpCFwuzfhu8RlFmC4N4mL8O19S2D8NHzu
DkWeU7eo1vJIaqzQGfbaxxI++QjALUtPt6NJH2MlrhZkUHX1wCnOxLZ9mzi0vtnZ2wCDAHC6DUO2
Te+F5NLkdiDOK9HkaAzHcleQPEi/Uw36ocxsmTt8Z/VP3ALulWIuxte9IKCvvXlwIGA8Af8RCjFp
jVoSd9TTcIeheZsCuntJBMqnhMMiIMDwgBiVxeRMyezR0I+mEI32YMvGXDYQGZZsnVNdr5IcmmT8
TICql0our6dlQ+t1q3a6Vihj8FZN+NrL4piSqiBTcJmiQy+toxIdhUt0A3hrzvtKPZ/oXGBu94S0
+5//138VuTTGgzHOVISXqvhSGMk4NXRVEJWk6aJVdqE8tghRA2hsUng23ZtCJ6cxFwlC2CRSZxGl
cg6J475gEIAO4SenyT+Os2i1Kfw284UKKzBebjSIo9wHLOKAIh0QDbrnEHTD4VGSP1tHJAVvBE+I
9Nq2gJveyrNsKNJHADoO75WiZZx3N6ZrPNnugURKxXJhTZiGAkf7AGweRwGCMRFMZsh74sc3iegi
bj5oHWDoObUjmVpVVXi75zeDdGlRw2MZ7zrhmdZ+dxTNPDSu6KEU16VTejxTpvYcC2rvysbGhoE5
qxJz6lE0p9toGLRDUkFOkYfmvJMYhxjKzBhhUDvHMHqlxUNHKjS5asa/m/PNGRt1t7eX1JlbYtJs
CloOrXA4GpjDQ98tc3hoEEVl92eKp1xBAQG21wzGR0EwiLVINiA5UjLevbG/Ny/NaMlvDXGSuaG0
SO4i9JrTgUlfS7UYqmBcons8p1Q02SOdxA6fi4ahvmOQTBPMYoxNhYtltWoKIjENwVAjvwlMBh47
JYd1m8rG5DxGKpykgUzgpgXRloox0l1D85j8MZtiadU/cueotBC1da0SiDLUKZLPrTp8rsEsT61X
S9bjozyVolTCYNNYQVla6GdIn9DyItAZJRxNGtmjxFacCV2Sbcg1y/oCB0hfiNdW95608CGDLqpM
21oultWbJpAEsVRfHskoNsgy1UUV7h8uy4aqP0rok+IyFdOwKq6pwIOuoVL6CpCAIH+sqwOc7vNd
YXHaSRPYMGhPWkEb4F3qDPFn/vjssUH6YNWXun00HfeB5o6ZaPsFMsOh5qQ0qnbMYWKhSgg8TqzX
tEXvJ/QWeLNDi4JBJKpfda1XiP6x0fYwvVG+NLqj8Pg0pGK6nVTa7UqNz8blsfzbQtcnWFlo60e8
OqkrwEg1EyNBL832XpIAcLH0nLc5tEX3lLvGyRnydUUVYIaJlU9WoOuXKwA5ZFUge5s0vRVdiEf7
t44dgYTJm5uUVGUeUkoWTlfEJRZynoV7LiF7proRB3eaNbWFniYz7NBequ1TbPCp205TBOGF0m6j
HaQjG3HYtnl5gXR7yOkyKx7DaUhtGiVxPlCx40ALqry6g65xNhXjUVFpAk1aoWpOds1mUW3QcuRY
CcCyxQU4htMdP6pxmhPOnUg5hjRYbpICehBE0UphY022miGZqswtmYLlaR+nrH1bKMFZmpAv1nMm
+OSkoiqC8ugLpCSWZuuNhlLntYMx+i968PQAJm1dmE4VVzzysshxEZYyZhf855//BoqSzKU6izxD
6uokecXX1/iKn9IE0luKJz2N6gMpIK/THSsKr4K0pqEFWU+eEuzlIEO1m2XofEoRTYqQJ0M+ZsEJ
D03KLhyTDWUEadpA4oBbeDsnJS+mjwC22XRYfIe8oDJphiOzrKWyTVEwLAXxfUD1S9M5+uah65y6
yrAhXRibGEFRbZSsVUlGacV23JRaKHoGm79SRw+V1fXSIdv6mC0K+mWyLfFl0fNHUdCIAozJOQ7U
C2VygH5RJCHxKo0cxgbI6QfVRo4CtOnYP+jCr17WGujyG/+uN6wwAOhAn0uOEr0hYx0ccM6tg1uW
yo2gEQYV225mW/s7Ta+6T2LGhqDUYFin6XFMnTlS9a5dT7/bbvcSW8pTg3+nml4gPGVadyRsQdjG
0OkGnaGwm/RFVGAkVzHjTMaMa3lN8fhmJ4rn9FqBcVw0HllLUshTW9BMtSH5GwxlPeneCht1nMqL
WPw3XUNxDcGivSk2NkxtGDVYlG0+kdJs22INeDF9nMUKrZU4jyGnJStrnWbnqJJFhT7h8g5OP7AJ
kEUgSjzELU88DJN1Uw5AwjFp2nHUdr4SNgxEbGD8khaelg3sqNwrWr3uyENH6gYBJOCsM7bIlzde
645OEvNSO+Go4E97QTkDm+sgAePcylCf2Rbk7jo3BuN9D2juXnulkk8QGHKkjGTzItcQuRQgndJm
dXqbVdlmyv1nUFy2zLGecuytPmvT+6y9iD7r0/usP2+fJ9kiOxP/nM4CxSSkAEpP0jqBm/h0vSTk
fycL54vsMn++yKEEEG63z6OkcXuBogvAKrZ6fhRt5QB5oYt9u3uonqCoLCf8sOt7fA6gUDgJctvn
o8M9cbPfG0AhzFbSKBaPjo4KR9XCMNwrVmDc6PSfExiW4HvDm1s5VHas1eD/OcFxCXK1Uk4wfuDv
yV4EsSG431u5jt+LsN920Im2z7Ndx+vSWUl021u58N1DovLhvOXEzTL0mBO3+ONmZStXhl/0AUNH
QRqzK/QafzN9uJVbXKvWNzoYrcEuVnaKVf1Kp1XBYkV7LPCAh0i5AORUcdZqqvg9hAUp13OYSra3
lZuEvZVFY/h5bHZPvsTbAPsOhwcBYauWP4LJIn6xHv8ECGT3ueo9Z8SmqFZEdUO8Ah+VDVHeEJV1
/LdcF28i2ysqJfgHY22Ua+JypS6fqBZh4uwRboW7sJqs1bFJ+BebrK7rJvEJNFkvJ5tsNZutTsdt
sl4Vf1HdMIp1uExxb/t8qxu2eoFowTJWKznRugWfUBQ2pl7Qy6orACDirnQPbdgmYS9G2Cgb0Szg
x/kR7n04HOxtP/0dRfLisEcP45CkHEGWQsrGEc6tUGzPfia+HwQD9LzGsFFvBeNW6MPljqeRmv7q
d1ThfYx0h0QvRVi5zzHik2G4HqgAMyoIsC7sBN46XxzpufpqpmHQEVJurMJqfFeeN8KMFNv+YyuM
mROK/o488RKiymsxPON365RXavD/XAr4buWAmUNpxyt4iFworZwaytPQkoagSkmUy/66WOcYLF6l
UBX1wjkLyqBM/XBt31uLwQTF6tvuasA7fHy+6DurqoOUsAVcTlAwFAy05mT3MIPmcFw7DgZFuaue
UFRG1ffv45JWv0XG1dsLGDUmDuvZt3MepuS2oMg1HLb1dhw0sxMEbSRVduVs0BOYymC0TvUuHMJs
/B4wMFbSbSfXQ2pb+CbRFC+TkzjFqQ2Vp1fToStVsCPzUJ+BTaA6+M2G2XUDZtdfNMymwaaBtcoS
a+EnYK2NROyh8mEdP1UIIgmdeK7PRHy++V+Zy9tawpz5BBeDMk/G6ZGWGWxuw0q28hSqyghHJA3/
1HqSpo5CNTG6wMTqOUxWPA4cUqHbmkIpyPWqGvcgfv9G9qBQOy3m2F6CwWbeCxhVdNt8gP6e8niq
R+0hlinKEytjf2GwMApxJTdov7INKzeGk1vBSwWDypnomUzc+8F4f9jGJcU1lq1bPmguop4Rp9S+
sR7gJknjNw7IFE2a/S50xRGfmM2WXbQBHsJuEwDnlhrDftAbAewkY6masegondUyMFS9CXaAVOSy
DBnsvvJDY5ZhF8t1unkM6/SCD2rhdEfVPIvVw403zxXKcHusx/eJ2CisU1AvBqOFpZW0BcJob7wE
T39jxI+VkUKtrXp2h7Isq9KzyubPF3lbce1QKkk0sLFp26dPGoSECseZV2Hv42xpOoSlFbPx6RMg
OKh7vKAQoPFTopDthYXzaD4st9uwKHZA+ndxuFRMWvOljIX+iKHXl3fsIkm+YV7/y4zUh3djXITZ
JED8T/8xGWLcLkrmDbltHfQYzopdQMYdgyL/PQ45Lq9imAPiDNYtqAmibEygfW+O9mIc+p1Ot8Wn
5ziOODkKh2NYikSkVyMYpYr0eIIQwVWPd3bl5HYHGIwxJ7y9scrHxg2o94lW7GOKyoz42LFOIwWH
qWw5DwQHkNb0LuyvrGRjTTROySWfOYgTNhDIVM9OX6HoHLPgIVTsajYUc9GvZATKpXkBflOnZzDM
I27ubk+vkUtEytQt5NIjaeblOHEzKDXIqPEyH75tlSxkpI7DSdrFkrocT/+aEgxwfgJKgaGD7VKg
1ozFkYOo7HY7DY/Haybouv/0ixNdk4e4IhNl63o5azU+o5DhRnRnDiXOeEMHOX7IeT0eOUl2VKjx
XAyxsptvavEBjvNqcedf27/nOVBIZ2h1ynJKWMFop5jMCgeMcYutMafFJDYnbFaOhp2xWZnSFySD
BGNoVHvudmR4OW1mA+addUb0YqftKYAVThDH2PCTst33xVefCS6/izm3OM/56Xfpv+gMD4QbVLIP
YqSnjDIKwsMgjHSvp1uk31HEbyaijKwDD6Z0KDNZEgJOLKdaC8QDXMJmzU87QOdyzoRbTZuZd8tL
Cfosl0w8Q3kdzOpWMGSnspOISk4WKgEVNQ4iXhIrJHLOpAHxwP8cQOZjFpiY0dnlSaAsERrFrshL
DzrAU4UZ7p1Lj5tVwPnrOKL0PYL+u5QBUSZy0q04MYztbCUydDjHBedUKEZccE3p4D0w5x5SEkaK
KS7TANhCotl7irmypm7q9Bxc9g5jY9O2WCUSmy9e9UPo5JeEmM1dtshJFUTZSCD1B5mW4q613XIX
kynITo9L/s6OKU4ZatJowexDbpJZLjhm02DHGVSYwwcoeM3IFpHK0jmH5dkv1aoYHINqd3ZSpXup
QauRaZWN8pUz73onc0zNuGEpRRWpXpJsUi4rw5VxRboR+HOnvx9/oyGdgp67EP7szhTw2DtqePh5
5A9wr/nyMeFE0lh7RzlFnJOcTtfIpYGDE32cxYOwqoBycUn03uiN4Y+F8/tVzV9NmjC1f4gJdZIa
M6qBB2RZgfM8X9yvPi/prnPiIf6/9sPMne70x7vNW3At8KmhdHM3+QkdHOfcy7j+d1TuAAsBpeTO
OzVWsMZ9/VTjHk8bN143dmaPFzL2bjQ69Zpjnede8xSk//XGPf+aY52vteZzjF1+jNQ4+pNxjoT+
z/4TYJTHQqZ44ywJSLjj9c3Zjj6I0zXckVmqVKoDlekneepUdrMHgrIbsdT/LuVxhXaFbOkJzUBm
bPpQ8nK/SuiaOP/MfTNJAbX4fpzWClMiwK8PqcoD0gnhpFlcgVjDEfKS5ILFKyS6kJKWBZRgWhvW
nCnhLZ8zhHfn/kSaIVvUXpai9jKJ2tcKtvKyvCbKa72aqBmqQhbrJtLc2nm/75Jcd+E8SbFMSBId
1BD3hsODycjDlOySx3/MydKYeXay6JwvUjOuVHgviMWl4fAIRSJof0SbZHYgpbn83fAQRdn1cFAI
J6rbcqFSqKLAXEpkl7gKmhHCunbHfq/7bsCJsfjhMESWRz6JRkGvR8AR6+OlcNmQ6dorJxVoUlip
hIS2DosHYaqxFkW7u7cqFBE5iHi2DVIrNYc39RNO7MYp335Jp/6+zF0uk39cuqrzkD4A9HD1+jXP
TDK2IJPkMW0hR6JS3v+Uct6XvI13Xr5RSP9cWpZEdHcUbVH1TdGNuqOtskF6H+PzRe+ESHhnulRR
1mFSWibyhOZWMOHZ6znxcrQ/DMfi5XEXdrkKn5gIdausm7og/mwJWQ0jKZ2ewzxT0IUPoXC5cu5G
AR9F2Kc3yevBySR+toqRcy8aisU0rRy7DOS07oq1VpkqKStBnSSUjNZCpFaW1c5JigsWzAYhXTen
Ef2NHHoX3QAITUtvivz85yzxjFNOnm9u0yIDBG8jHuX0QXqbGFaZxWNQlKc8BrG7nCHRTGz47Gff
1bWNGcAqJ6dAZQa9LesBHCLRw8VniQTmDtwU7aFVhsptLV2+tHN9p7jUI3++RIEoaAsvEMtRcbFw
tlhclj/efpv9UBvvvFMs7pGGMZcKXT/t3nxNgyFQtThSmMmgJ5Z6VlJAgTlW9QMjHeQi3p9f0Bnm
lI/JTI1WUkc7beNXj8TK1Ss711fNI69tKEikiTT+s7+itDSfC853aSf/uR8ncAQ4bY4HK3ng5jQY
Z6vp0JdEo2TWrvHF6GrXJLKF8rt0SKZW4vySsgopsbPLcmtzFuZNMsvauBsdPwQ+x1Nq42uEgDJq
kSs5vdvySRVFlHoB4ZJCbDY43CrBv236t0n/Tujf3lYpBgIA4u4IoRgPbwJ+eweAAJdew7xQEtXj
Iccuj69dfPPK9Yu7F1599VoDsWpWMk6xR1spcXvvABEMQTxcOlHxx0vlrWJxZI2fIDU4hJ738BPK
k1m2VwYsOG726DkZIFpv/C698LvWU8nj0iv53XhvddnnUn1/3NqXUkYoaiS/hOb6h0YZOPBOARth
8L3jdx0tk812ywsINmhpZWXQfLmcx1H77b1ga9km+9p7sActwJsZ7PnTJ5JoWraGoS/AP02/hFWZ
41ZdTqjLyTxdJhOCIQFBWON90tJ8MX3O1PGWUoRIdcvt2ynvpC5GjfGQxng4fYxQLbedKmBOGY48
ANSrxtxw1TdDRb0MetRpb56F4V1Q6U3vcmLs+4adlDsCIBcGbWq/Pb194P2g/XQ1xbKbRPh0QH60
f4vyTJL1Ht8GJI9NTY+dnT/SEHwCTxfrLZ7eY4ESXlnuHSWMFOm/zEiuamfQnXFweC6WGpxA8+6z
v+S8k0Y6QUUQG8Ld92ctQOpYkoeJh5FGST2RYnTOgCpvces8uV0AiEiyErBsg/vpDhLkSrlUPdcw
TtRteLDeMI9RXg7LTBrOx8OzUksrQ84ZK2GaqlmDOMtdc0Y47nJawnXUvcgM1lMzRSIVg8v5mIQz
H0oLwv+cNY6SHID843FkJSKmbPZWLvb0RMR3G6kJqtP6P+tuxtnUzfgGRpRMg50ynvKGOR7Zu6NH
g6bMDIVztVsppbRLO/ahFOxZ5/2rf7Jb/epRdrvJ/ZvWrrsvGS2ftYerIcMVR2anKZ2yFpU0mJsG
0veSclAyKPiYtv0vn97PmEMztDpKHmxmt+6S8uE+LxbpvdPby7tP5JooBRpD4+NMrGqr7hJ9IL+a
uKIokEGSdQuI6O23keaVZXJL9GleiTdy+AgvReRY76VuP+ZIl7d7oNhneWHmNm2ey+n8cK7OAYZU
5y5Mn7JrZa7cttUifaUPmTWS/mQMI2EVhpnenvKQsy3KE/j1M4fRViNyxuKQDXMugwF7FkN/37ak
IwVdeq9AwIeT/Cl61tMmAsu26FC9IFU5Xztu8us06s0etB8xaxMNgG6Te+ZHp9qzCztQQ2ArLJR0
YMXurt3GBleYEUfYV1zfpavIJop//svfJG+nvK6AfFGygoPY8u6+2LOSY8APeyA0kRxpytFAiuc1
z4AyK04fGDHTuSX8MMRfN3LdUXjDslDGR/v4CKFiewmt0PgbEdrSGtksDqgPii/BR8pLjr6C73lf
ZQnL2PEGCjPa2KW2IPxrV2xjU8Gx2aDVGa4ydoWf2q5dKir4d7wmFk4Z+eHYQK14uAaAS7zgp6SR
hyPBJXJL9Lkq4LW73nbt9vTa7eQ22/V70+v3CE/ZzNMT89ayW2tOay2bH2aLF6httzaZ2tpsVlc2
O4mbzRKtmgJTthKiXhZXxUksP8W/eQSfkifo4tqmsANnWVRyFg4ZXO9SUKy1ehgtyla9JISymdcG
MHf/m1g92BgCGjINS6fXaT8/k00CLfHzp/dJ5bacSobIIT/XcK0rx+KeFaWQyT5nD4gXT4gXMKBs
IUX2cDSZljYcwZraBBsfS96lxgi3xrFUx80zFD/pW6S1Dg6Yp6Cs3BRINbZ5cxPnZN1nSn6Kn3x/
3EMkADP5VDoTurxXclxuf7yLVmd8F07vLEnyZy6Bg4wNSldSgXhP8Xv5Tu4gVVx23Iws3bsgD2X4
boeXzSV1sMQaEYll6Ppm+Dk8vbtKSvyHBBFP6NUnnJz+AyXMIamP8jt49iulMjc8GVJU5qws7/sD
fy/4V60t18rwmji3Xy69WV6Hzwr8Kp/br5E72rl9ynBvqtXXWK1+jrTqFfdtSSrdjdeWcv0fHRsO
8poifbqpNuQgILlUZymtvkjVtShnkYQqmmw+STb1QNmeYteOflpbudguHjK4OxCojhJ0BZltjgQS
tG/HP9jtUiF79r1Qh8zyv/g7lzV/oDTb0xwDlCOGtBiVhmYJkTKfO6jy2pVrb6Y6nvHqOW7BPfYE
g+Y89CL0yLkVN2NujZexEJF/SHXZXIJMJFTDfI7cbp7+D7yApbjA9BZhO/ovpRDnM6Z9mORMl57F
xhU8Fqs7NXIpLYFCwxEddGUhEYvv1f7a5mQJ4QYSPVM9T5Zd5wbT8yvN+QHN/nhUGcOj7d6Ov9O4
poGPMcYpXhpfb6BFXq+kodVvYmGoHI6zwdrjRN7jpsfjYyW6JcnNL4h2c6Q2TxK+behW9iCWw/8C
7Ualederb+0YdjhYVxprTbtSLMPxZx+pW+gB3K0fQS8Pn90hrfN7LNrUjvkLKdYytlum9FiRtIxi
pHC98OIyfP4knlJnmiToWmXtGrYlrRCJnj8TwVR/o+/E5DljU7Mv+FBJKlcetEzfIGnchjOQa/ZY
MF9KUQgrXrcjuVNaErYE0WeMjMJNW7X5MTBLRrpBRKimfTv+PS8O1k775IWoJZqKwFRaILIn1C5w
p0SmelTPgU3tGTrIVL+UJnxuP9opiDbyoeR51IwNYkhj05lGlSlY1RgFTyF+kEBd4SSn7ep1sYYX
Tk4QD4UTExFp3Luc3376D4b8ntw5KIjGs48ykWQ4ebl5a3pnUCCzP6ML8bIgV5NHLEdDdVdmr9O7
nNKfNb/s3jLx69/JU2l4FNwzrPTvu8aHTPw+wa1N0QNo21UoKH0QJDyQTeojliDGWgrJQn9I+h66
Fdid8DONJ55sKgRiOAXd5xKfkHjyMwTQhDOO6d/4OZVw0LB0Upa41oxNQGHtUq0VXfz7e9MjiJHd
A9sFw7FoNCl+Wn9irz5nC96GLbFdVdIeKNAQSU87ZZ+sidDZaFB796C34jiItGOx9kskDLklCCvG
WvLj3oBsZ7aE3+sNj7IdhU3lrEa26OV42+/uDgf0b6dzG52L4Bd9yJ8ccoT8PeANf8IrNVD9BZ/a
6Fli54SX8t/YzuoEtfekolkCyZdpHp9pDsvsL+E4iDrEHKJ+aiHFYNxhWmUqEAw5SF4xT/DeRvB9
zLqju3SFIyViKpJSXO3jExNbtMEE70GVn7Fsg7Tt7POFj0xrNjI3YI8rvL4+jQ3PTZv1+8rDBCmB
NK9WQSsqiR3oD+kw+MGeN3dWBWEN6QP8haPfJk855/xhNiIMbatis2B8vFEiCgAe9QdI4CX3cAYL
KLtJc+KV1lQxrgWsmZddjzCtXNCesyKy75r+JfPnfMZFjU1IMy4d1uf/zPJQMHwcTBcnhYSybFJi
3waXhX2+9XL8luddLafaKdcKa8cBkDIdpWev0j2HtYjDGHzT6+Q4h8+7Tk61U64T1tbr9GtX/m+G
qpLOMoa9krSkNdV/TBsYdED2IiW9fjDr7p8yKtgLibC0INf2/yoHVpviuMt0MvlNEsgRnn6YtrCP
rYV9+nhV861aDsnoO0NaTVyHJdoEXJ7h2I8WTgb19Ac6M6oR2+zpiYxEpuO5mIwNMj4zqH7kGIUk
y4ggQrOE7BP71SOLi/yAWA+0wU45vOqkripm5A6LqN9nu3xkysw50hwEMv1Q/z/ie6KuHhKl9qXk
+fmSekh334fP7hQcQuuUzBuSMM/BtxHlo1g2hwIhrslsN9WhlkdreRq19g+kpxHVJkNByz/IeCwH
STLR5vAmHKmj7ri1L0cbO+TqEZfTIkJRgzIg1GxX3mV2KCOOhg/V+WYGzrLZEzXnpkZif51hWJdt
ARTjMbndilW1KTi9TEbEpAcijnXAYiK+cpNUUrpnuWFqyYKhe4ZHoDrsKKdEJoyOtIRugN47CeRw
XzsBGjwhro/Bvq1qeVmsvnVONfTzP9OsdklcpQSnHPqJ6K5HEot8HF+iT6S8TRndXHrlTSzvCsJe
BP/lYGFYJgkh6o6yuaZTHmq/+xxHGpieaQc6btNiWdJtf2ccb2hLRYAwj7fxOHG85ZCNeCDTzjW0
ZJ3q1BhVU87035PhcxwqDPZM3YsXLsXRXB5IL6kp5pfJQ2/ZITC/4wov4DBmLuzcWECtwfbT/yY5
mxSdA11tn/EZXk3RI9GZcq59ip+FvvzWLfwx3m18WjMsOejM/t4Qqzw1wu/AqdVMonQ+ZjE6yRyg
4l/THfmJiuOl70+KU/sByWTpFr50lX/+wXAkVgMjLtImQZ4kROM22cL+0il4migFuq+lJOUJq+Nw
Gjhc2muJf0zdDkzicw5ikcQBlq3FC8U2CeM+iXhmH5icbRRnGOGRGkJ6rzvArAQbn7qyIivYjjKf
y39N9NcePI8oGsU70xCg0erMGDhTsR82lIb+zOcZ+M+KnTMNAWJbFga0as6DAn8rHS7u8ukkQEoG
s8lEfelxIprzIC499rRYZ2wiQ5pkokwsiW8KmUC+Idbu6MNJAiVCKVJnZkXpUmCrHE+eSFDG9lLJ
NkO4xGiB1HhOMCOb+3nhxxxmlUVTGGLWpNBD261Je5cpDqMoaT2NxygesV1yCJ3bY1T2sbyQ5jlN
59OSW+pMjrBKf5vk4dLlqY7JKJ886ZPNHpsoAwnGkeMzfLTfBe780ms7W8u3l0VInpChOBAtMRCB
dgDVaswESrAXwT3v3Kfp4Xomis8oObUq6gJ/pNIGrI48oIDJuN+tKec/JaryIHZhT7wL4ojL2pTV
tJDKCiRBG+oNjwZ651JTUUujqTXayd+jloVIj5QtXYmt5VaJmlq17hsidogEurCTxwufTKWgTtKG
ThIU6hg9JAabFxJBQW+kyqDLpFY8H6UipFQdOWnvXEuLM5EeocKKdKHs5iSx8V5DcEKWQnDT7496
QaE17MczK1eqtTq7OqvRqagEaC2Tk37zKHDzaMQFPmU2QKvtTLESZOx0Q23aDeu8lUY3b7iI6wZi
rhtpyCpV16SoCVPbZEtViLiQlAPOQMUtnEltWEISiQIxTHg+Ff0uZOugLH3SHHJWQt2piNBUFRka
TitjwQfMJiR8160YeFMCWJ/axkzPNs3MLCkwQJoVz0sVRWIPmFs3qMl4uNIEQoYqOr0lxGSEwTjZ
DA1wIgbdNr9LvVx72BpTRoDWwWS0iwgpVQdnW6nBBa2kAw+kyTmZz6Vq2GLzPQNEzIH4hzAh3A97
O6aEXph2DSozrewIB21/sBeEU2zV5MBwQxVxptRmZAmOG5uMjuDYsNj2LFMtc5i2OhOR3AclWeQo
eTfWCjqRptLC/ErSKN2Q5rQgzaCTS2TASKj4JapwHZJOoVtJ5ysIKGllkiEK73799hnaGclSzHFp
6sJrzQTtFxTNlXbkSzYfzFCGGGczthTWoC7V7jyjJGyn2RNTyoCsqVMSgTCgKws/4z6NW+vVS9eK
3GMB0xikXVcMGe4wDTSgx9rZAhrGD/0+am0Qw/w0x0EnvFZbLF/w/oPvvVvyNgq73nLsHKaiSs8x
0d+Zi87ul2rRP5LzdQwHBalZfka4534sHTXyqPzKih8vJI2SNBshMTFQN/9PfNFii3rTWVeBWhs0
lL/vsG4ofaALNx6CwUpxEh6dJ6Y5Hug8MbzM3+1sneHY82wpI6Xgem4UiN7aXnWgp9ih69j3/3IM
0WUSLMzSlBO3iLRLy/FQ5YRYFUtFty4q5f11Nj4/TARn4+kZ09by1tPFf2WTcwfMTBHXE9uyk32s
AAUi3Zwh/38g5V2xd4Il74qR+6dC+XqjvpDhUgsJpejQydEAHQHQ/g1rdaGJLxXgxq6pGUqJFGUm
cvJvvHI1yfInNXy/gZq/TktM9ZBNPO0Y2nfZQ9gScbia+RSrbiV5tMQUKDw1sjZ47FNk9sXDy3Bp
+YpSNsCcMuS6bNAJHf6aZLp/5cT/mldYu6o1q6bVnXrEpN5zqVtJ6iGR9UvCixSOZ6gHnmZg2Pm7
LlMMzn/7NCPUsDIekrCundmkTpo9pCQhYYb7tPMWE6ecNbDYXlww8lnOb6c0JrM55jC2EuXtpbx8
bCsUBntxihpLcmmf/IXz1Nb2+THnORyH+FXhCEzc5yFJkJob5AlwgfuJ4l0gFPCcp77EHEitW7lt
N8NxamECWhKdpLzUZLKb/5hLF3EiRTUpyt4IACGjJ3amwQNJU9JlLu3uSLRHQ9Gpik5NdOpW9C3J
T8B75ifYkglZCPwP2WH6RIaYXM5WzuYFgkN3MAkSHmRAeHXbqCmuYZPo6Ine6rK07QwK11wVaREg
HZCZiMMl8WO4+YaDNr1IcRVtw5C2oKQbIohtIDs1bKFkNFnTPMeJEY6gU49PUxvbq0sKnn7UrAAP
/By7lQPe5FJVq1T7ILi15cqCeB0oflfBWxbLu7tIQbWDrIJIuGHr8JksooVOsW+0FrzwGYhaQ2SX
MIKo4CxykXsomJJWYIlZ1LJUCNNYMBytyX4xwSwr4Pe4ea5AnYu+f7MXDPaQMFgvmS3YFoK/fco5
kCTXmX7Tcb9wcGhtYPFzFLcoZ/7CdYy/pCxbO7lMiAzYjwEJcPoC3eCRTCmskIMyjU+buixjT9FB
JspmCCe1nDGP5PBtM/R20PEnvTEKQ9mlShsikSMohsiQJuVuRTZgxHrm/Zp0ME6vjjgP6/6NE3IC
pciu2jezBUQ2PAKitO1oyKdohoR3cianJWTidpXFPW38srhh4RopMSasCWwfr3qGjX/OLe3amk4r
jH69c5fEBTxFaVynrOLznRO66qbBPRawgJ6MkGM4d3ZP4lbaPMeRqUGymPRN15cFVMSqU5Is2c3M
2OMEDuEVpEmZN1fWgptSIquqcbtN263sDE7LAEWUK1kWnp0fas4d1fRJimzPawVkkSplLvZ+T0s4
qJET0i1SlTxN8p3agSPWm7+/Niwribn+UQauc6NUs+Qb0TuSX9ZVgp+0cCQrOZ9GgKGvO4pwmVqD
TyZMjbSdU6S50zONxPQ0CWnzRgCW37JzTfrF+GR+nzW1qjrluHNHuYFe0no7nTGBCQRA2w5QMNAc
hpEOAKufWKFeN0Xs9axL2NSv5IgMPzk5LVU+59gvaZO/jFU0fN3clhRJo1t2UJLyfFVKAs6kZpsG
aTy0bKlCz0Qs3jVmmaVNHQBlP+j7LTHA4YhBFLYs4j6DSuC4v9ItVKyciWJP3tRg3YOYME3Tg059
e0xDA6wksyBrx6qTaU3CnEwNqhEOSGlRNeZWKkjiXPmHSzxK6JxChdrKxd9JB54POQrMF1JigrKB
hznDQoM/HRs1cgWSkh6kmMy+caXoNxoVIFC14ArpQff+eByEcCIxSHvhneNzq+X6iTVITCBvDbK8
USmU19YL5UK9lBxTglGVoGxRo2lE3DdBwn0tAk550jwvGcrU3zdG+9nLioWslWQCKJ2ISSFhNEUw
m5KZ//6fQe/MlTsye+Kz7W3muSKSzuzpCpWFaUJvmcX1X47I+/ljr2yItf1yGT7KFfm5Dp+WTLxW
qEOhQqlM36Cc/rq+b+UJl0FWslMccqSVdBLEICk4BIebCc906XCj9WeogimSnPZcivMknG9uywwl
pr0b/XvpKr6VCUsSbx2LFShZL6wVSoVSsbyWLAzDI+E55duJzd8fyPBmj2FO0MKFnXK1Ul1PVIdX
ixTOTGppdSYgEu1/7viUTHMSLTG5cQp7GiHJE71kz37J+Q0cfyGxwsKJo6Ojgl5RepJfFdJ5/H21
l4nG7onRZHCLnIlkOzcHnlcoFFQbhYWnZt5Ebeh3l/y3VSimFL/yODAXGZtoa7KY0Fcpj1SADtqQ
DLvmvzcMVUhMb22rTNcUb6tjNB07PX3JkKt0EY/FtUtXL6K50DyxP1ylDDsaTTFwlknfY0OO+Fxo
/JVtNEgsOYV2e6F2g9SDPbb9nGOUNvb3VHYjT46IEi3PuJj53rDQcwfuSL7Wya7KOUKWvRh3lW4r
Vp/bVmzbtusy+k5TkhtGYWnX3XNECZhinW3uMxMPL3KfqYdT7LMcUXKfXdotY5eh/hxbTEKQb3aL
Vcez9lfFzlIaLKzX70YRXoVJsw0dm9SIe0rC1C/Ih99y3ooxO1rKONo1iSwTOcV0lFS08UDbtail
hQzm0DbjMbE5yMiyQlPJP63cOXzBAFp9LPlP9N2cD5K/ekSm4E+EkzeQbIQdi8JP9YoguZ2MJGDZ
eSejkKdI9R0UqpSS38TJXHDshdrt3b3hcA9t0rTPQApBq+6g16msmvOPhpPrk2Yws8ukXYsMZsW2
/3GqAvL8IQU0r1xMbT2S0S6BaKmX1zZgd/6PeR7tiC7kA2D7BGmnLO0XRLpvcrBCEwBUFkNjSIX8
FV7yMtwnklsfmVEnYmU17T05ecg+n2VEaTNH8tTOsDxKGFmdIlDkfSIXcMa/YGsiPgkcuMfJ0ggM
KI78ETsYGy6M2rOKA2iwrxSFTJJhrApN/8CMYDVnmMifDCfhABn7hB5bvon12AZuVu9QKEtWU2Zb
2ublv8OU36Oj/YhJe+IUUTd8+crrcbz1yHnwkvAuu2VC64GUrKSaMvWGe8X28GjQG+LQXFumP5hD
8reXtUUrRv+EqrsRzKEVbGnMvJAy4sQAjYr4dME/OsCkdcCSRXhbKXM1LBYM2mSxls/FWnK5bgWo
hhKmuLU4vbBhPaFWOeiPxrcycsaxs8uH7N+ZmDlbUJhhT2NQoV1mCwckPCda2dk9lOKYcSAf+eNh
v9tSPCzXRDAYjoLQx9Y81YIcefIFEwRoygsMsAqoewDvR90B2nAoprheiZli/G4xxWs1+H8aXw20
QmtCsgedF3LBjMVQlbEYqhyLoVJXnPVih9JKSs56sV2tVKoll6muU8ZOJhmEbA0bW88JfOT5A9i4
EPOXtds9Gsxg7HX8freH2T9gsL1VEfmDyIuCEEUm9D4isgH5fvp5JOe8USrpsSFeLW/k0E7xfzz9
LZMMiJB0EIlaoSbon9pGYY3+mTmXmpyLWhx1cw33MGiI54etXNqKVUuFero04tAPVzzPb6HM1JFF
YJXp0oi2H+37YeijaV5FlOslGpsVCMPi+owrjRGlZbf87M4/v/f/SjLPsJGlD/S2G8HqrXQmA0aQ
mJltgQ1EQsFgytaykz5Qf4W9YHyxF+DX79261F5ZdkF6Ob+pEkCuvMSP8iIMxnBkN3WzI0ACQCu9
hjT3lkAssyklx7IXuO0vHsKXy0AnBnAOVpZZhLW8KuKBBlhCjVY13eE26V0BKEkY76ZpzcK1ClIN
fDWkn5gA7jZVLTALUBgPLw+PgvAVPwpgQV7a2hLLyBQs23NRbRrzMcdDMnDqbsT9vMq9ruTt4NZu
k3HaO3uhcIBxKRpuFIwvjMdhFyiYYGWZMABmYoV1WkYMsGz0xJtRYASBrSFC4NcnsthRdwA3R8rq
j/y9INofHk1ff9pzOeEgjLB2e44FM34UwqA/PAxSp2RMJQt+0qaJyxDP8iSPiw+HQcI98H3DcRAa
B/4ncBF4/NS589VLABEfRWZwVgd729f8dw+7vQMf2uQHHG+dctIf4ioMBw3PpngSHp5P77qR5gb+
oa3c+z3l0X0Ux99DcTCGwb+b29ZmmPvj8ShqFIt73fH+pImOVcWDSXN4MBx7Y7hFi6Eca2779e74
jUmT7JlPW7kYBr0AzkWUY0vxR6gsQ38ZtI2GcSNW4VABv4+DvkgaDYXXRkPySyHal4QbxcdN2oVP
rYyaXW34wz2T5Bp3EL/1/S6uq1T57o/7PSZ2/t23f/8y/grFo6MjJFsBDl5UH6VSaa1WE/h5bq1O
n6UK/8a/aq2yBvdstVRbq5yr1KqiVK7V10r/TpRe1IDMvwk6N8FQbgWHgEOAqjxMLwfFOp0p7fBc
hP78V/K3+FKx2R0Uo/2FRaHZlQemPeEHhOvuUGAGir9l0PLKFt1yL0G0qtz+lTiksBDcHGHq7KsX
rr+xRcgEum3Ql0h/m0QhP+ZH9A8+i/Q3+IKMErrebC0dX/sPu9cv7lzfBa6n4VELQIUQD6YRFPw4
WSDrkWsX//wHWPjNi9ffuPKqDPP5+sXrKiqokhzt0B3WELVSXbxJBIl4azgWF9BbNGjfCG8M6GsD
6+Iv/A9FUje7Y1HCtLnkSYhec6PhgCiYY8tsQbV/JsKar7Bgz7t+axQ0iHQvjnqANDdFC6hQoDC2
JuOOt05F/dZ+4GEF4JAaYjAEqm8YBmoMyhxCpiRmIwAa1AKuABmEqCTBP9i5yEmC2XbGGrBYrpWq
Aq73Jtumi2UVa+p9FzxYnEASFWW7cc9OGbGsOFi5aS4XazxOHUiN1v41JNBxIAZPb4sOrSsdYA46
RoC2yrN+ToWaUopgDkzBGpAH7PXxgR2Ji9/ds4OXunF5pQPKJ9Qoh8J6wPooIwQG1sVhxTFMn33I
qYRwLVf5F8kBhYKLy2TXwHF1VIo3nA36tJACm2Uxn5Icx4z0qqISxzKdwkI08EdASY63llb6B2Ng
4REkrr959dVLAA3FcX90og+Oh1fCD+kvl0/bmzoguUsDtMbwe2InCIHcEhexDO5TqlSAVHafsDQ4
TohlSgaWFwADj8QyUJYENGq8uWVx8YeXrsu3BNTlZfHGD66KS29dF9cvXntzgYXcGpy2zdrfzPCn
CzUI0COr168D0tK7Fppt3hoHaPN11BIeC711D9/MvqTlpWWXeQ4Z4CB8GJLCZKfBXbLoq10YZ9RF
HqYh/PEYUBrynJvkTMnCZhN152bgvR965hi8K2SdEWGZaNDtdMye+SAB2m1rpA1rSaubk9CjF/bf
EHnK9J+SAbai6AX0MYP+q1XrNYf+q69Vv6X//ih/BVOYvqp/kczhWMVU6fSCm5t+r7s38LpwbUSN
Fsptwk18Tm5qDfxncw++rI9uivLa6ObJgtXy8U9gnbudW55UZDaA4W4FXjMYHwXBQIZr8ZrD8XjY
Jw2GU1/sV46VucimllU2nJ5Qs3mM/3ikEmmgVHBTVxv5bRRcwLfmMGwHYaMMY42GvW5bsMAQBYJ5
+dIL/XYXyDQcyyY6KO+RlLDBJVGDkYeWb3osF25UK2HQNx/0u4OVtcrh/iq9yW8OAQ93kGxEJS39
ilqAznqwBPv+YXcYNqTvoDOdBkmRvcNu1G32AmeDhG+/Ph5OxjiJRtWZGYpCN+VLb9jpAG5uVBJL
JwoBRi3Q274Xdtub+I+HtELPH6ODY2/SBwxbLsGsBEwSprxSWi13wjxtP8Z7x8BJerExqovgReRF
V6vvcagUj2JLGAOGMzgA4EBrsvThvSxHKZuh0DFpGwm1qSCJjGxQduCWIVtDJg7IgvamHwXYJM0Q
tWvrtHRx62Lc7QfHLTR+kwDSn4zzBKcEQMVyoV4Xk67XH8LNhJC/qr9tHu1DLx59B4DFARltRxHs
s9VyZy9vHgBcawVbPCV/cOtoPwjthkch+5PqpnvBYdA7NhrCLaINkQCMQ940O2aJY3JPkLY4lq9l
0aYPpyNxaOBpM5+2+94c3Rz54cDpBR+ldIOPn7+f4YHTy/AgpY/hwfP0wEjVCXnkbKZbXKBkUtWR
XQUwDkIjLsQlKsdwL6tmYXI4yWrjayXj+JZEHX6Z/SAqMfohPWCMmlPPgDm7P+sH7a6/gpiSVDKN
OvaXP05FROm4x8I6JycLCwVbcpx9bemDnHJxwU0iKjh1Y38qFiajXBabs9DO1CWo0gabsuw5Biuv
VTWwkHYJ999pSrAMfBq2gM08ceogeFGJQxR5w+dg0g/Cbqsx9puTnh/i7+jEXWMx8A+n4lQcNN3O
bkX/2IWmTVJYwuEKQvN+stdK1iYR8zH1BevTxYuodGbTQWPp+PDk3xBVP/8f0/8dIEHg/itEh3sv
oI8Z9H+5Wq0n6P/S2rf0/x/jj2wfbvZ7g4iVUI0iAkThqFoYhnvFCkwFNd/pNg9Sp45flXkEfmf7
jW5/z3aRu6b1XwtCnG8HnWibZJTn8dD74etIcAPaJyOO8N1Drwn1b5Yp5sUt/rhZoVi1t+hjWyod
z0eAigXjDCqFv/ke3sotrlXrGx3S4KeVLjulq36l06qo0ueL9sho3EU1cI7ik7UEN9kTiY0TJmFv
ZZGnlOfGz++l2C3M6x7hmDSsyaWIbTCqFVHdEK/AR2VDlDdEZR3/LdfFm+VKoQ63HPxzGZ/UxOVK
XT4xrDRqnXa1WdfLkN5urY7t1urUbnVdt4tPoN16Odluq9lsdTqp7dar4i+qG0bZjip4vrhHH2mW
MxtkB1Iv2KYzsbnGn/pw/Sv4KxS7g+64uFOqKrnbN9/HDPxfWiu7+r/6Wrn2Lf7/Y/yZ+j8FAQ03
d+wD8uv4Sw6US+bHnBz1D6jvaQHRGYdwwscPMGoUGUF9ogI3smvPA5kAFRUqf3H1rfyCDKpTRm/P
BWlAEo5vy4iTeRHcDFoi025BREFI3sZUWmWtR4yeN2yA5m0C7gXdAltOzdkCm2nJumdlvNDcBDn3
hlgqyTlhB2pit6UFotQalrEyxQf64++/Ov/rZa35OQqa32wfs+S/9ap7/tdqpcq35/+P8Wfp/90w
gZ+LZ38F5/gz8gb8krzF3hM9JHPGo7Z2aXBDS5JmlLwhfk6a0YWrl159bUur58PJoGjCWmHUbS+8
cuUtWUSfMdUP2RgtXL7w1m5cKK0doDMHXBbeDIBj15p3acGNw5BaOTaLE2VWzAPFqbxkqAzHjJK4
Cd5SwK/l5dtn336p5G28c/Z26XY5r9uwgnu9raOOFoFzbRWxerE17Pcth5s8mh7odUyOqDMMKfbE
YbCLE8Luc0s4e1Ttq5XIWREMMGrWDQC8ZfgYLKOe0BxAv01hqcVtsRcGI+H99OZr0JLRRQ618nIM
JTuQgB7ZSQa6jkNs+b2uH+1i0IVbWyX9NBt1UnkPrg/o3Kxb1nUnAyDUxeUrr3x/989/cOni9d3v
/WDnR2lv37h4+dU4CBli7I3t73j6CUwiNMfU7QgJJSlR095212bLXPY4W6wxZCMiPtk2dIwaBerc
wxwJGGOb1cJsmGH2mluSzIt+X7be8xTiZxhpzS7Qn9pvslUjIJs2xNHHjtviGaPTgz3gxTh2JK0C
xnz9BccRuK/v+2cfARZ4Hw0bdNBHbQah/VTJSPEzFTRSxRk2bEjYEcfJBvJYwCw99gXisMsFPbaU
rTFi3NGiGOmAnTWR50Ms/3jxwuVLF3Z2v3fx9UtvLZtLkShy8a1X4wLJJqOgLZaLVnvF1aJRudiO
q29boJZsLGujptVZtPLdksULW418SW55aLcjN1HuXkqYbdqzZypj74e0S7gF9k4p/2Tawzie+52C
efDcXZDehOPhpLU/B/ja4QbJPeXp35uDcKx7pWOzAz/P7vDwtacVuZVPCRBhRpM1odwIkVNYFtvf
qeixmfTofIiH8qDKKycdCVBg8S0bcXDIG92qcSmYJ4Jq5oTXG4t6KuRrcO0FAN+wzNzX0soKfREv
i3I+b5XWVwT+GZuiEBFfuCZsZu6uXCtN+MfIEA6c/GHR+Eyhu6spaW8Npx+wD76KOM9v4wi07AOP
hlKaFEfoei5aHrf+XwA9/+3ft3/f/n37N+/f/wf5gSRTABgGAA==
__RAZVILKA_PAYLOAD__
}

case "$ACTION" in
    install) do_install ;;
    uninstall) do_uninstall ;;
    status) [ -x "$DIR/razvilka.sh" ] && "$DIR/razvilka.sh" status || echo "не установлено" ;;
    *) die "действие: install | uninstall | status" ;;
esac
exit 0
