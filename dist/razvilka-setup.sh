#!/bin/sh
# Razvilka — установщик для роутеров Keenetic и Netcraze с Entware.
# Весь иностранный трафик через VPN, российский напрямую, kill switch с заглушкой, веб-морда.
#
#   sh razvilka-setup.sh install   [параметры]   поставить / обновить (повторный запуск безопасен)
#   sh razvilka-setup.sh uninstall [--purge]     удалить (--purge — и списки/настройки)
#   sh razvilka-setup.sh status
#
# Одной строкой с GitHub:
#   curl -fsSL https://raw.githubusercontent.com/kubokot-tech/razvilka/main/dist/razvilka-setup.sh | sh -s -- install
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
VERSION="2026.11.28-2124"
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

lock_setup() {
    mkdir -p "$DIR" || die 'не удалось создать каталог Razvilka'
    exec 8>>"$DIR/.lockf" || die 'не удалось открыть файл блокировки'
    flock -n 8 || die 'другая операция ещё выполняется, повторите позже'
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
        RESTORE_UNINSTALL_PREFS=0
        c_ok "удалено полностью"
    else
        find "$DIR" -mindepth 1 -maxdepth 1 ! -name lists ! -name backups ! -name .lockf ! -name contact.txt ! -name web.users ! -name csrf.token ! -name devices.conf ! -name failmode ! -name kill-allow.presets ! -name razvilka.conf -exec rm -rf {} + || die 'не удалось удалить файлы программы'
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
