#!/bin/sh
# Отдельный установщик для OpenWrt. Не трогает UCI, LuCI, dnsmasq и Entware.
set -e
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
umask 077
VERSION='@VERSION@'
DIR=/etc/razvilka
RUNTIME=/tmp/razvilka
CLI=/usr/bin/razvilka
INIT=/etc/init.d/razvilka
WEB=/etc/init.d/razvilka-web
HOOK=/etc/hotplug.d/iface/90-razvilka
TABLES='1009 1019 1020 1022 1030 1031 1032 1033 1034 1035 1036 1037 1038'

die() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }
usage() {
    cat <<EOF
Razvilka $VERSION для OpenWrt 25.12 (экспериментальная версия)
  sh razvilka-openwrt.sh install [--yes] [--offline]
      [--vpn-if wg0] [--vpn-server IP] [--vpn2-if IF] [--vpn2-server IP]
      [--isp-if IF] [--lan-if IF] [--lan-ip IP] [--failmode direct|soft|kill]
      [--web-port 98] [--web-pass ПАРОЛЬ] [--country-file ФАЙЛ]
  sh razvilka-openwrt.sh uninstall [--purge] [--yes]

Укажите имена устройств Linux. WAN и LAN определяются по данным netifd.
--offline пропускает загрузку пакетов. Для установки без скачивания списка
РФ нужен также --country-file с доверенным списком IPv4 CIDR.
При обновлении параметры сохраняются. --purge удаляет настройки и списки.
EOF
}

action=install; yes=0; purge=0; offline=0; pass=; country=; mode=
vpn=; vpn2=; server=; server2=; wan=; lan=; addr=; port=
case "${1:-}" in
    install|uninstall) action=$1; shift ;;
    --version) echo "Razvilka $VERSION (OpenWrt)"; exit 0 ;;
esac
while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        -y|--yes) yes=1 ;;
        --purge) purge=1 ;;
        --offline) offline=1 ;;
        *)
            [ "$action" = install ] && [ -n "${2:-}" ] || die "проверьте параметр $1 (--help)"
            case "$1" in
                --vpn-if) vpn=$2 ;;
                --vpn2-if) vpn2=$2 ;;
                --vpn-server) server=$2 ;;
                --vpn2-server) server2=$2 ;;
                --isp-if) wan=$2 ;;
                --lan-if) lan=$2 ;;
                --lan-ip) addr=$2 ;;
                --web-port) port=$2 ;;
                --web-pass) pass=$2 ;;
                --country-file) country=$2 ;;
                --failmode) mode=$2 ;;
                *) die "неизвестный параметр $1" ;;
            esac
            shift ;;
    esac
    shift
done
[ "$action" = uninstall ] || [ "$purge" = 0 ] || die '--purge только для uninstall'
case "$mode" in ''|direct|soft|kill) ;; *) die 'нужен --failmode direct|soft|kill' ;; esac

check_platform() {
    [ "$(id -u)" = 0 ] || die 'запустите от root'
    if ! grep -q "^DISTRIB_ID='OpenWrt'" /etc/openwrt_release 2>/dev/null ||
        ! grep -q "^DISTRIB_RELEASE='25[.]12[.']" /etc/openwrt_release ||
        ! command -v apk >/dev/null || ! command -v ubus >/dev/null; then
        die 'этот установщик предназначен только для OpenWrt 25.12 с apk'
    fi
    if ! mkdir "$RUNTIME" 2>/dev/null; then
        if [ -L "$RUNTIME" ] || [ -z "$(find "$RUNTIME" -maxdepth 0 -type d -user root)" ]; then
            die "небезопасный каталог $RUNTIME"
        fi
        chmod 700 "$RUNTIME"
    fi
    exec 7>>"$RUNTIME/.setup-lock"
    flock -n 7 || die 'установщик уже запущен'
    [ ! -L "$DIR" ] || die "$DIR — символическая ссылка"
    if [ -e "$DIR" ]; then
        [ -f "$DIR/.openwrt" ] || die "$DIR уже занят другой программой"
        if [ -x "$DIR/razvilka.sh" ]; then installed=1; fi
    fi
    if [ -e "$CLI" ] || [ -L "$CLI" ]; then
        [ "$installed" = 1 ] && [ "$(readlink "$CLI")" = "$DIR/razvilka.sh" ] || die "занят $CLI"
    fi
    for target in "$INIT" "$WEB" "$HOOK"; do
        if [ -L "$target" ] || { [ -e "$target" ] && [ "$installed" = 0 ]; }; then die "занят $target"; fi
    done
}

check_firewall() {
    for name in pbr mwan3; do
        if [ -x "/etc/init.d/$name" ] && { "/etc/init.d/$name" enabled || "/etc/init.d/$name" running; }; then
            die "сначала отключите $name, иначе программы будут менять одни и те же маршруты"
        fi
    done
    for opt in flow_offloading flow_offloading_hw; do
        case "$(uci -q get "firewall.@defaults[0].$opt" || :)" in
            1|on|yes|true) die 'отключите ускорение потоков (Flow offloading) в настройках межсетевого экрана' ;;
        esac
    done
    nft list tables > "$work/nft" || die 'требуется OpenWrt с firewall4 и nftables'
    if grep -qx 'table inet razvilka_boot' "$work/nft"; then
        die 'занята таблица razvilka_boot, дождитесь окончания запуска или проверьте настройки nftables'
    fi
    if grep -qx 'table inet razvilka' "$work/nft"; then
        if [ "$installed" = 0 ] || ! nft -s list table inet razvilka | grep -q 'comment "razvilka-ipv6-v1"'; then
            die 'таблица nft inet razvilka уже занята'
        fi
    fi
}

packages() {
    if [ "$offline" = 0 ]; then
        pkgs='ip-full curl ca-bundle bind-dig flock tar wireguard-tools lighttpd lighttpd-mod-cgi lighttpd-mod-auth lighttpd-mod-authn_file lighttpd-mod-rewrite lighttpd-mod-setenv'
        command -v base64 >/dev/null || pkgs="$pkgs coreutils-base64"
        set --
        for pkg in $pkgs; do
            apk info -e "$pkg" >/dev/null 2>&1 || set -- "$@" "$pkg"
        done
        if [ "$#" -gt 0 ]; then
            echo "Устанавливаю пакеты: $*"
            apk update || die 'не удалось обновить индекс apk'
            stock=0
            [ -e /etc/init.d/lighttpd ] || stock=1
            added=1
            (umask 022; apk add "$@") || added=0
            # Панель запускается собственным procd-сервисом на адресе LAN.
            if [ "$stock" = 1 ] && [ -x /etc/init.d/lighttpd ]; then
                /etc/init.d/lighttpd stop >/dev/null 2>&1 || :
                /etc/init.d/lighttpd disable || :
            fi
            [ "$added" = 1 ] || die 'не удалось установить пакеты apk'
        fi
    fi
    for cmd in ip curl dig flock tar wg nft base64 jsonfilter lighttpd; do
        command -v "$cmd" >/dev/null || die "нет команды $cmd, проверьте пакеты"
    done
    ip -V 2>&1 | grep -q iproute2 || die 'требуется пакет ip-full'
    flock -w 0 7 2>/dev/null || die 'требуется пакет flock с поддержкой -w'
}

check_routes() {
    # -N показывает и именованные таблицы по номеру. При обновлении
    # разрешены только известные сочетания приоритета, таблицы и селектора.
    ip -N -4 rule show > "$work/rules" || die 'не удалось проверить ip rule'
    awk -v reserved=" $TABLES " -v installed="$installed" '
        function known(prio, table) {
            if (prio=="30014:" || prio=="30015:")
                return NF==9 && $5==(prio=="30014:" ? "9.9.9.9" : "1.1.1.1") && $7=="lo" && table==1009
            if (prio=="30016:") return NF==5 && $3~/^[0-9.]+$/ && table>=1030 && table<=1038
            if (prio=="30018:") return NF==7 && $4=="to" && table==254 &&
                index(" 10.0.0.0/8 100.64.0.0/10 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 224.0.0.0/4 "," " $5 " ")
            if (prio=="30019:") return NF==7 && $4=="iif" && $5=="lo" && table==254
            return NF==5 && $3=="all" && ((prio=="30017:" && table==1019) ||
                (prio=="30020:" && table==1020) || (prio=="30022:" && table==1022))
        }
        {
            table=""
            for (i=1;i<NF;i++) if ($i=="lookup") table=$(i+1)
            if (installed && known($1,table)) next
            if ($1 ~ /^300(1[4-9]|20|22):$/ || (table!="" && index(reserved," " table " "))) {print; exit}
        }
    ' "$work/rules" > "$work/conflict"
    [ ! -s "$work/conflict" ] || die "уже занято правило: $(cat "$work/conflict")"
    ip -N -4 route show table all > "$work/routes" || die 'не удалось проверить маршруты'
    for table in $TABLES; do
        if [ "$installed" = 1 ]; then
            grep -Eq "lookup[[:space:]]+${table}[[:space:]]*$" "$work/rules" && continue
            # В режиме direct при недоступном туннеле правило снято,
            # но сохранённая таблица остаётся до переподключения.
            if [ "$table" = 1022 ] && [ -s "$RUNTIME/state" ]; then continue; fi
        fi
        if grep -Eq " table $table( |$)" "$work/routes"; then die "таблица $table уже занята"; fi
    done
}

valid_ip() {
    case "$1" in ''|*[!0-9.]*|0.0.0.0) return 1 ;; esac
    printf '%s\n' "$1" | awk -F '[.]' 'NF!=4 {exit 1} {for(i=1;i<=4;i++) if($i=="" || $i>255 || $i~/^0[0-9]/) exit 1}'
}
network() {
    ubus call "network.interface.$1" status 2>/dev/null | jsonfilter -e "$2" 2>/dev/null || :
}
check_device() {
    case "$1" in ''|*[!A-Za-z0-9_.-]*|[-.]*|lo) die "проверьте $2, требуется имя сетевого устройства" ;; esac
    ip link show dev "$1" >/dev/null 2>&1 || die "устройство $1 не найдено, проверьте $2"
}
check_vpn() {
    check_device "$1" "$2"
    # У интерфейса должны быть ключи WireGuard, но уводить весь main
    # в туннель нельзя: пропадёт независимый выход через провайдера.
    wg show "$1" allowed-ips > "$work/allowed" 2>/dev/null ||
        die "$2 требует настроенный интерфейс WireGuard, проверьте $1"
    if ! grep -Eq '[[:space:]]0[.]0[.]0[.]0/0([[:space:]]|$)' "$work/allowed"; then
        die "укажите 0.0.0.0/0 в Allowed IPs пира $1 и отключите Route Allowed IPs"
    fi
    ip -4 route show table main dev "$1" > "$work/wg-routes" || die "не удалось проверить маршруты $1"
    if grep -Eq '^(default|0[.]0[.]0[.]0/1|128[.]0[.]0[.]0/1)( |$)' "$work/wg-routes"; then
        die "$1 уже перехватывает трафик в main. Отключите Route Allowed IPs и уберите маршрут по умолчанию через $1"
    fi
}

configure() {
    VPN_IF=wg0; VPN2_IF=; VPN_SERVERS_EXTRA=; VPN2_SERVERS_EXTRA=
    ISP_IF=; LAN_IF=; LAN_IP=; WEB_PORT=98; DIRECT_COUNTRIES=ru
    # Это те же настройки root, которые читает сама Развилка.
    if [ -f "$DIR/razvilka.conf" ]; then
        WAN_AUTO=0; LAN_AUTO=0; LAN_IP_AUTO=0
        # shellcheck disable=SC1091
        . "$DIR/razvilka.conf"
    else
        WAN_AUTO=1; LAN_AUTO=1; LAN_IP_AUTO=1
    fi
    if [ -n "$wan" ]; then ISP_IF=$wan; WAN_AUTO=0
    elif [ "$WAN_AUTO" = 1 ]; then ISP_IF=$(network wan '@.l3_device'); fi
    if [ -n "$lan" ]; then LAN_IF=$lan; LAN_AUTO=0
    elif [ "$LAN_AUTO" = 1 ]; then LAN_IF=$(network lan '@.l3_device'); fi
    if [ -n "$addr" ]; then LAN_IP=$addr; LAN_IP_AUTO=0
    elif [ "$LAN_IP_AUTO" = 1 ]; then LAN_IP=$(network lan '@["ipv4-address"][0].address'); fi
    # При явной смене ролей адреса серверов остаются у своего интерфейса.
    vpn=${vpn:-$VPN_IF}; vpn2=${vpn2:-$VPN2_IF}
    old_servers=$VPN_SERVERS_EXTRA
    if [ "$vpn" != "$VPN_IF" ]; then
        VPN_SERVERS_EXTRA=
        if [ "$vpn" = "$VPN2_IF" ]; then VPN_SERVERS_EXTRA=$VPN2_SERVERS_EXTRA; fi
    fi
    if [ "$vpn2" != "$VPN2_IF" ]; then
        VPN2_SERVERS_EXTRA=
        if [ "$vpn2" = "$VPN_IF" ]; then VPN2_SERVERS_EXTRA=$old_servers; fi
    fi
    VPN_IF=$vpn; VPN2_IF=$vpn2
    check_device "$ISP_IF" --isp-if
    check_device "$LAN_IF" --lan-if
    check_vpn "$VPN_IF" --vpn-if
    [ -z "$VPN2_IF" ] || check_vpn "$VPN2_IF" --vpn2-if
    [ "$ISP_IF" != "$LAN_IF" ] && [ "$VPN_IF" != "$VPN2_IF" ] || die 'интерфейсы должны быть разными'
    for dev in "$VPN_IF" "$VPN2_IF"; do
        [ "$dev" != "$ISP_IF" ] && [ "$dev" != "$LAN_IF" ] || die 'VPN должен отличаться от WAN и LAN'
    done
    if ! valid_ip "$LAN_IP" || ! ip -4 addr show dev "$LAN_IF" | grep -Fq "inet $LAN_IP/"; then
        die "проверьте --lan-ip, адрес $LAN_IP отсутствует на $LAN_IF"
    fi
    ip -4 route show table main default dev "$ISP_IF" | grep -q '^default' ||
        die "нет маршрута по умолчанию через $ISP_IF, проверьте --isp-if"
    for endpoint in "$server" "$server2"; do
        [ -z "$endpoint" ] || valid_ip "$endpoint" || die "некорректный IPv4 сервера VPN: $endpoint"
    done
    [ -z "$server2" ] || [ -n "$VPN2_IF" ] || die 'для --vpn2-server нужен --vpn2-if'
    WEB_PORT=${port:-$WEB_PORT}
    case "$WEB_PORT" in ''|0*|*[!0-9]*) die 'неверный --web-port' ;; esac
    [ "$WEB_PORT" -le 65535 ] || die 'неверный --web-port'
    case "$pass" in *[[:cntrl:]]*|*:*) die 'недопустимый символ в пароле' ;; esac
    cat > "$work/razvilka.conf" <<EOF
VPN_IF="$VPN_IF"
VPN2_IF="$VPN2_IF"
VPN_SERVERS_EXTRA="${server:-$VPN_SERVERS_EXTRA}"
VPN2_SERVERS_EXTRA="${server2:-$VPN2_SERVERS_EXTRA}"
ISP_IF="$ISP_IF"
LAN_IF="$LAN_IF"
LAN_IP="$LAN_IP"
WAN_AUTO="$WAN_AUTO"
LAN_AUTO="$LAN_AUTO"
LAN_IP_AUTO="$LAN_IP_AUTO"
WEB_PORT="$WEB_PORT"
DIRECT_COUNTRIES="$DIRECT_COUNTRIES"
EOF
    if [ -n "$country" ]; then
        [ "$DIRECT_COUNTRIES" = ru ] || die '--country-file применим только к профилю ru'
        [ -f "$country" ] || die "нет файла $country"
        sort -u < "$country" > "$work/ru.cidr"
        awk -F '[./]' '
            NF!=5 || $5 !~ /^[1-9][0-9]?$/ || $5>32 {bad=1; exit}
            {for(i=1;i<=4;i++) if($i !~ /^[0-9]+$/ || $i>255 || $i~/^0[0-9]/) {bad=1; exit}}
            END {exit (bad || NR<=3000)}
        ' "$work/ru.cidr" || die 'нужен список РФ из более чем 3000 уникальных IPv4 CIDR'
    fi
    echo "Провайдер $ISP_IF, VPN $VPN_IF, локальная сеть $LAN_IF ($LAN_IP)"
}

run_cli() {
    LOCK_HELD=1 RZ_INSTALL_STEP_LOG="$work/step.log" "$DIR/razvilka.sh" "$@"
}
random_text() {
    tr -dc A-Za-z0-9 </dev/urandom | head -c "$1"
}

# Снимок хранится в RAM до запуска обеих служб. Файлы блокировок
# лежат отдельно, их не заменяем при откате и полном удалении.
snapshot() {
    cp -a "$DIR" "$work/saved"
    if [ "$installed" = 1 ]; then
        for file in "$INIT" "$WEB" "$HOOK"; do cp -p "$file" "$work/"; done
        "$INIT" enabled && touch "$work/service-enabled"
        "$WEB" enabled && touch "$work/web-enabled"
        "$INIT" running && touch "$work/service-running"
        "$WEB" running && touch "$work/web-running"
    fi
    rollback=1
    if [ "$installed" = 1 ]; then
        "$WEB" stop
        # При обновлении меняем процессы, сохраняя активные защитные правила.
        RZ_UPGRADE=1 LOCK_HELD=1 "$INIT" stop
        if [ "$action" = uninstall ]; then
            run_cli openwrt-cleanup || die 'не удалось снять прежние правила'
        fi
    fi
}
remove_files() {
    rm -f "$CLI" "$INIT" "$WEB" "$HOOK"
    rm -rf "${DIR:?}"/* "$DIR"/.[!.]*
}
recover() {
    echo 'Установка прервана, возвращаю прежние файлы и состояние.' >&2
    if [ "$deployed" = 1 ]; then
        "$WEB" stop
        RZ_UPGRADE=1 LOCK_HELD=1 "$INIT" stop
        if [ "$installed" = 0 ]; then
            run_cli openwrt-cleanup || echo 'Проверьте правила маршрутизации после отката.' >&2
        fi
        "$WEB" disable
        "$INIT" disable
    fi
    remove_files || return 1
    cp -a "$work/saved/." "$DIR/" || return 1
    if [ "$installed" = 1 ]; then
        cp -p "$work/razvilka" "$INIT" && cp -p "$work/razvilka-web" "$WEB" &&
            cp -p "$work/90-razvilka" "$HOOK" && ln -s "$DIR/razvilka.sh" "$CLI" || return 1
        [ ! -f "$work/service-enabled" ] || "$INIT" enable || return 1
        [ ! -f "$work/web-enabled" ] || "$WEB" enable || return 1
        if [ -f "$work/service-running" ]; then
            run_cli service-start && touch "$RUNTIME/active" && "$INIT" start || return 1
        else
            run_cli service-stop || return 1
        fi
        [ ! -f "$work/web-running" ] || "$WEB" start || return 1
    fi
    return 0
}
finish() {
    rc=$?
    trap - EXIT
    trap '' HUP INT TERM
    set +e
    if [ "$rollback" = 1 ] && ! recover; then
        echo "Ошибка отката, сохранены файлы $work" >&2
        exit 1
    fi
    if [ "$locked" = 1 ]; then
        : > "$RUNTIME/.lockf"
        if [ ! -e "$DIR/.openwrt" ]; then rmdir "$DIR"; fi
    fi
    rm -rf "$work"
    exit "$rc"
}

install_openwrt() {
    mkdir "$work/src"
    payload | base64 -d | tar xzf - -C "$work/src" || die 'не удалось распаковать пакет'
    for file in razvilka.sh lock.sh journal.awk lighttpd.conf.in init/razvilka init/razvilka-web hotplug/90-razvilka; do
        [ -s "$work/src/$file" ] || die "в пакете нет $file"
    done
    snapshot
    touch "$DIR/.openwrt"
    chmod 700 "$DIR"
    mkdir -p "$DIR/lists" /etc/hotplug.d/iface
    rm -rf "$DIR/www"
    cp -a "$work/src/www" "$DIR/"
    for file in razvilka.sh lock.sh journal.awk lighttpd.conf.in; do cp "$work/src/$file" "$DIR/"; done
    cp "$work/src/init/razvilka" "$INIT"
    cp "$work/src/init/razvilka-web" "$WEB"
    cp "$work/src/hotplug/90-razvilka" "$HOOK"
    chmod 755 "$DIR/razvilka.sh" "$INIT" "$WEB" "$HOOK"
    ln -sf "$DIR/razvilka.sh" "$CLI"
    cp "$work/razvilka.conf" "$DIR/razvilka.conf"
    for file in direct.list vpn.list; do
        [ -f "$DIR/lists/$file" ] || touch "$DIR/lists/$file"
    done
    [ -s "$DIR/failmode" ] || echo direct > "$DIR/failmode"
    [ -z "$mode" ] || echo "$mode" > "$DIR/failmode"
    if [ ! -s "$work/saved/razvilka.conf" ]; then touch "$DIR/ipv6_block" "$DIR/enabled"; fi
    if [ -z "$pass" ] && [ ! -s "$DIR/web.users" ]; then
        pass=$(random_text 20)
        [ "${#pass}" = 20 ] || die 'не удалось сгенерировать пароль'
        generated=1
    fi
    if [ -n "$pass" ]; then printf 'admin:%s\n' "$pass" > "$DIR/web.users"; fi
    [ -s "$DIR/csrf.token" ] || random_text 32 > "$DIR/csrf.token"
    [ "$(wc -c < "$DIR/csrf.token")" -ge 32 ] || die 'не удалось создать токен панели'
    chmod 600 "$DIR/web.users" "$DIR/csrf.token"
    sed -e "s/@LAN_IP@/$LAN_IP/g" -e "s/@WEB_PORT@/$WEB_PORT/g" "$DIR/lighttpd.conf.in" > "$DIR/lighttpd.conf"
    lighttpd -tt -f "$DIR/lighttpd.conf" || die 'ошибка в конфигурации веб-панели'
    deployed=1
    if [ -n "$country" ]; then cp "$work/ru.cidr" "$DIR/ru.cidr"
    else
        echo 'Загружаю список сетей…'
        touch "$DIR/.service-stopped"
        run_cli update || die 'не удалось обновить список сетей'
    fi
    run_cli service-start || die 'не удалось запустить маршрутизацию, проверьте VPN и --vpn-server'
    touch "$RUNTIME/active"
    "$INIT" enable
    "$WEB" enable
    "$INIT" start
    "$WEB" start
    url="http://$LAN_IP:$WEB_PORT/admin"
    tries=0
    until [ "$(curl -s -D "$work/headers" -o /dev/null -m 2 -w '%{http_code}' "$url" || :)" = 401 ] &&
        grep -iq '^WWW-Authenticate: Basic realm="razvilka"' "$work/headers" && "$WEB" running; do
        tries=$((tries+1))
        [ "$tries" -lt 6 ] || die "панель недоступна на $url, проверьте порт и logread"
        sleep 1
    done
    "$INIT" running || die 'не удалось запустить фоновую проверку VPN, проверьте logread'
    rollback=0
    echo "Готово. Панель $url, логин admin"
    if [ "$generated" = 1 ]; then printf 'Сохраните пароль: %s\n' "$pass"; fi
    if [ ! -f "$DIR/enabled" ]; then echo 'Основная маршрутизация по-прежнему выключена.'
    elif [ -f "$RUNTIME/kill_active" ]; then echo "VPN $VPN_IF пока недоступен. Сработал kill switch."
    elif ! ip -N -4 rule show | grep -q '^30022:'; then
        echo "VPN $VPN_IF пока недоступен. До восстановления туннеля действует режим direct."
    fi
}

uninstall_openwrt() {
    snapshot
    if [ "$installed" = 1 ]; then
        "$WEB" disable
        "$INIT" disable
    fi
    remove_files
    if [ "$purge" = 0 ]; then
        for file in .openwrt razvilka.conf failmode enabled ai_protect ipv6_block dns_direct web.users csrf.token contact.txt devices.conf kill-allow.presets lists backups; do
            [ ! -e "$work/saved/$file" ] || cp -a "$work/saved/$file" "$DIR/"
        done
        echo "Настройки сохранены в $DIR"
    else
        for file in "$RUNTIME"/* "$RUNTIME"/.[!.]*; do
            case "$file" in "$RUNTIME/.lockf"|"$RUNTIME/.setup-lock"|"$RUNTIME/.lock-skips.lock") continue ;; esac
            rm -rf "$file"
        done
    fi
    rollback=0
    echo 'Развилка удалена. Пакеты apk оставлены.'
}

installed=0; rollback=0; deployed=0; locked=0; generated=0
check_platform
echo "Razvilka $VERSION для OpenWrt 25.12 — $action"
if [ "$action" = uninstall ] && [ ! -f "$DIR/.openwrt" ]; then echo 'Развилка не установлена.'; exit 0; fi
if [ "$yes" = 0 ]; then
    printf 'Продолжить? [y/N] '
    read -r answer </dev/tty || die 'для запуска без подтверждения укажите --yes'
    case "$answer" in y|Y|yes|да) ;; *) exit 1 ;; esac
fi
work=$(mktemp -d /tmp/razvilka-setup.XXXXXXXX)
trap finish EXIT
trap 'exit 1' HUP INT TERM
@PAYLOAD@

if [ "$action" = install ]; then
    check_firewall
    packages
fi
exec 8>>"$RUNTIME/.lockf"
flock -w 30 8 || die 'Развилка занята, повторите после завершения текущей задачи'
mkdir -p "$DIR"
locked=1
printf '%s %s\n' "$$" "$action" > "$RUNTIME/.lockf"
if [ "$action" = install ]; then
    check_routes
    configure
    install_openwrt
else
    uninstall_openwrt
fi
