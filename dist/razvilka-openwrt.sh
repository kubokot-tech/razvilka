#!/bin/sh
# Отдельный установщик для OpenWrt. Не трогает UCI, LuCI, dnsmasq и Entware.
set -e
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
umask 077
VERSION='1.1.2-openwrt.1'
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
payload() { cat <<'__PAYLOAD__'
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
/wcqhbwKAOgDAA==
__PAYLOAD__
}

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
