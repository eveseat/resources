#!/usr/bin/env bash
#
# Checks a Fuzzwork build before it is published as sde_version in sde.json.
#
# Usage: tools/check_sde.sh <new build>
#
# The new build and the published one are imported into a temporary MariaDB, the same way eveapi
# does it. The new one has to be complete, and may not lose a table, a column or many rows
# compared to the published one. Needs docker, curl and jq.

set -euo pipefail

NEW=$1
MIN_PERCENT=95
CONTAINER=sde-check-$$
WORK=$(mktemp -d)
FAILED=0

cd "$(dirname "$0")/.."
CURRENT=$(jq -er .sde_version sde.json)
trap 'docker rm -fv "$CONTAINER" > /dev/null 2>&1 || true; rm -rf "$WORK"' EXIT

fail() {
    echo "FAILED: $*"
    FAILED=1
}

query() {
    docker exec "$CONTAINER" mariadb -uroot -psde -N -e "$1"
}

import() {
    local build=$1 database=$2
    local file="$WORK/$build.sql.gz"

    echo "Downloading $build"
    curl -fsSL --retry 3 --speed-limit 1024 --speed-time 60 -o "$file" \
        "https://www.fuzzwork.co.uk/dump/$build/sdeyaml_mysql_$build.sql.gz"

    gzip -t "$file"

    # mysqldump ends with this line, a dump that was cut off does not have it
    if ! gzip -dc "$file" | tail -n 1 | grep -q '^-- Dump completed'; then
        echo "FAILED: the dump of $build is not complete"
        exit 1
    fi

    echo "Importing $build"
    query "CREATE DATABASE $database"
    gzip -dc "$file" |
        LC_ALL=C sed -e '1{/enable the sandbox mode/d}' -e '/^) ENGINE=/s/utf8mb4_general_ci/utf8mb4_unicode_ci/' |
        docker exec -i "$CONTAINER" mariadb -uroot -psde "$database"
    rm "$file"
}

# compare <label> <table, with an optional condition>
compare() {
    local new current
    new=$(query "SELECT COUNT(*) FROM sde_new.$2")
    current=$(query "SELECT COUNT(*) FROM sde_current.$2")

    printf '%-36s %10s %10s\n' "$1" "$current" "$new"

    if [ $((new * 100)) -lt $((current * MIN_PERCENT)) ]; then
        fail "$1 went from $current to $new rows"
    fi
}

docker run -d --name "$CONTAINER" -e MARIADB_ROOT_PASSWORD=sde mariadb:10.11 > /dev/null
for _ in $(seq 60); do
    # over TCP, as the server only listens there once its setup is done
    docker exec "$CONTAINER" mariadb -h127.0.0.1 -uroot -psde -e 'SELECT 1' > /dev/null 2>&1 && break
    sleep 1
done

import "$NEW" sde_new
import "$CURRENT" sde_current

echo
printf '%-36s %10s %10s\n' "rows" "published" "new"

for table in $(jq -r '.tables[]' sde.json); do
    if [ "$(query "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'sde_new' AND table_name = '$table'")" != 1 ]; then
        fail "$table is missing"
        continue
    fi

    compare "$table" "$table"

    columns=$(query "SELECT c.column_name FROM information_schema.columns c
        LEFT JOIN information_schema.columns n
            ON n.table_schema = 'sde_new' AND n.table_name = c.table_name AND n.column_name = c.column_name
        WHERE c.table_schema = 'sde_current' AND c.table_name = '$table' AND n.column_name IS NULL")
    if [ -n "$columns" ]; then
        fail "$table lost the columns: ${columns//$'\n'/, }"
    fi
done

# SeAT fills its own map tables from these groups
for group in 3:regions 4:constellations 5:systems 6:suns 7:planets 8:moons; do
    compare "${group#*:}" "mapDenormalize WHERE groupID = ${group%%:*}"
done

# a few rows which never change, to catch shifted or empty columns
expect() {
    if [ "$(query "$2")" != "$1" ]; then
        fail "expected '$1' from: $2"
    fi
}
expect Tritanium "SELECT typeName FROM sde_new.invTypes WHERE typeID = 34"
expect Jita "SELECT itemName FROM sde_new.mapDenormalize WHERE itemID = 30000142"
expect 30000142 "SELECT solarSystemID FROM sde_new.staStations WHERE stationID = 60003760"

echo
if [ "$FAILED" = 1 ]; then
    echo "$NEW can not be published."
    exit 1
fi
echo "$NEW passed every check."
