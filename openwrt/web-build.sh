#!/bin/sh
# Панель общая для обеих платформ. Меняем только копию в каталоге сборки.
set -eu
www=${1:?укажите каталог сборки}/www
for cgi in "$www"/*.sh; do
    sed -e 's|^export PATH=[^ ]*|export PATH=/usr/sbin:/usr/bin:/sbin:/bin|' \
        -e 's|HOME=/opt/root|HOME=/root|' \
        -e 's|/opt/var/log/razvilka.log|/tmp/razvilka/razvilka.log|g' \
        -e 's|/opt/razvilka|/etc/razvilka|g' \
        -e 's|на роутерах Keenetic и Netcraze|на роутерах с OpenWrt|' \
        -e 's|на странице сбоя|на странице статуса|' \
        "$cgi" > "$cgi.new"
    sh -n "$cgi.new"
    chmod 755 "$cgi.new"
    mv "$cgi.new" "$cgi"
done
grep -q 'на роутерах с OpenWrt' "$www/index.sh"
