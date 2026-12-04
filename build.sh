#!/bin/sh
# Собирает монолит и самодостаточный установщик dist/razvilka-setup.sh.
set -eu
cd "$(dirname "$0")"
# Stable version, optional SemVer prerelease and build identifiers.
LC_ALL=C awk '
    NR != 1 || $0 !~ /^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?(\+[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$/ { invalid=1 }
    {
        pre=$0; sub(/\+.*/, "", pre)
        if (sub(/^[0-9.]+-/, "", pre)) {
            n=split(pre, ids, /\./)
            for (i=1; i<=n; i++) if (ids[i] ~ /^0[0-9]+$/) invalid=1
        }
    }
    END { exit (invalid || NR != 1) }
' VERSION || { echo 'VERSION должна содержать одну версию SemVer без префикса v' >&2; exit 1; }
VERSION=$(cat VERSION)
mkdir -p dist
tmp=$(mktemp -d dist/.build.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' HUP INT TERM
cat src/lib/core.sh src/lib/lock.sh src/lib/ipv6.sh src/lib/ai.sh src/lib/dns.sh src/lib/vpn.sh src/lib/devices.sh src/lib/lists.sh src/lib/kill.sh src/lib/web.sh src/lib/neighbors.sh src/lib/backup.sh src/lib/main.sh > "$tmp/modules.sh"
sed "s/@VERSION@/$VERSION/g" "$tmp/modules.sh" > "$tmp/razvilka.sh"
for f in setup.sh install.sh src/lib/*.sh "$tmp/razvilka.sh" src/www/*.sh src/init/* src/cron-*; do sh -n "$f"; done
cp -R src "$tmp/src"
cp "$tmp/razvilka.sh" "$tmp/src/razvilka.sh"
COPYFILE_DISABLE=1 tar czf "$tmp/payload.tar.gz" --no-xattrs -C "$tmp/src" .
base64 < "$tmp/payload.tar.gz" > "$tmp/base64"
fold -w 76 < "$tmp/base64" > "$tmp/wrapped"
awk -v ver="$VERSION" -v data="$tmp/wrapped" '
    /^@LOCK_HELPERS@$/ { while ((getline line < "src/lib/lock.sh") > 0) print line; next }
    /^@PAYLOAD@$/ { print "payload() { cat <<\047__RAZVILKA_PAYLOAD__\047"; while ((getline line < data) > 0) print line; print "__RAZVILKA_PAYLOAD__"; print "}"; next }
    { gsub(/@VERSION@/, ver); print }' setup.sh > "$tmp/installer"
sh -n "$tmp/installer"
chmod 755 "$tmp/installer"
mv -f "$tmp/razvilka.sh" src/razvilka.sh
mv -f "$tmp/installer" dist/razvilka-setup.sh
echo "dist/razvilka-setup.sh  версия $VERSION  $(wc -c < dist/razvilka-setup.sh) байт"
