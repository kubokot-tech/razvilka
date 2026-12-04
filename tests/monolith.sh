#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
cat src/lib/core.sh src/lib/lock.sh src/lib/ipv6.sh src/lib/ai.sh src/lib/dns.sh src/lib/vpn.sh src/lib/devices.sh src/lib/lists.sh src/lib/kill.sh src/lib/web.sh src/lib/neighbors.sh src/lib/backup.sh src/lib/main.sh | sed "s/@VERSION@/$(cat VERSION)/g" | cmp - src/razvilka.sh
[ "$(sh src/razvilka.sh --version)" = "Razvilka $(cat VERSION)" ]
echo 'Monolith is synchronized with lib modules'
