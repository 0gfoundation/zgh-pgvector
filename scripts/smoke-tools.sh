#!/usr/bin/env bash
# Unpack zonky's bundle, the pgvector tarball and the tools tarball into one
# tree, then pg_upgrade a Postgres <old_bin> cluster into it and read the data back.
# Usage: smoke-tools.sh <zonky_target> <zonky_version> <pgvector.tar.gz> <tools.tar.gz> <old_bin_dir>
# <old_bin_dir> holds an older Postgres's initdb, pg_ctl and postgres. pgvector
# is unpacked only to prove the tarballs overlay cleanly.
set -euo pipefail
target=$1 zver=$2
abs() { echo "$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"; }
vtar=$(abs "$3") ttar=$(abs "$4") old=$5

work=$(mktemp -d /tmp/pgt.XXXXXX)
cd "$work"
base=https://repo1.maven.org/maven2/io/zonky/test/postgres/embedded-postgres-binaries-$target/$zver
jar=embedded-postgres-binaries-$target-$zver.jar
curl -fsSL --retry 5 -o zonky.jar "$base/$jar"
curl -fsSL --retry 5 -o zonky.jar.sha256 "$base/$jar.sha256"
sha256() { if command -v shasum >/dev/null; then shasum -a 256 "$@"; else sha256sum "$@"; fi; }
echo "$(tr -d ' \n' < zonky.jar.sha256)  zonky.jar" | sha256 -c
mkdir jar pg
unzip -q zonky.jar -d jar
tar -xJf jar/*.txz -C pg
tar -xzf "$vtar" -C pg
tar -xzf "$ttar" -C pg
new=$PWD/pg/bin

# The new tree must run on its own libpq: on Linux the host may have a system one
# (a Postgres 17 install brings it), so check where each program resolves it.
case "$(uname -s)" in
  Linux)
    for p in pg_upgrade pg_dump pg_dumpall pg_restore psql vacuumdb; do
      lib=$(ldd "$new/$p" | awk '/libpq\.so\.5/ {print $3}')
      lib=$(realpath "$lib" 2>/dev/null || echo "$lib")
      case "$lib" in "$(realpath "$work")/pg/lib/"*) ;; *) echo "$p loads libpq from '$lib', not $work/pg/lib" >&2; exit 1 ;; esac
    done ;;
esac
for p in pg_upgrade pg_controldata pg_resetwal pg_dump pg_dumpall pg_restore psql vacuumdb; do
  "$new/$p" --version
done

mkdir s
trap '"$new/pg_ctl" -D "$work/new" -m fast stop >/dev/null 2>&1 || true; "$old/pg_ctl" -D "$work/old" -m fast stop >/dev/null 2>&1 || true' EXIT
"$old/initdb" -D old -U zgh -A trust -E UTF8 --locale=C >/dev/null
"$old/pg_ctl" -D old -l old.log -w -o "-c listen_addresses='' -k $work/s" start >/dev/null || { cat old.log; exit 1; }
"$new/psql" -h "$work/s" -U zgh -d postgres -XAtq -v ON_ERROR_STOP=1 <<'SQL'
CREATE TABLE items (id int PRIMARY KEY, label text);
INSERT INTO items VALUES (1, 'a'), (2, 'b');
SQL
"$old/pg_ctl" -D old -m fast stop >/dev/null

"$new/initdb" -D new -U zgh -A trust -E UTF8 --locale=C --no-data-checksums >/dev/null
mkdir run && cd run
"$new/pg_upgrade" -b "$old" -B "$new" -d ../old -D ../new -U zgh -s "$work/s" --check
"$new/pg_upgrade" -b "$old" -B "$new" -d ../old -D ../new -U zgh -s "$work/s" \
  || { tail -n 30 ../new/pg_upgrade_output.d/*/log/*.log; exit 1; }
cd ..

"$new/pg_ctl" -D new -l new.log -w -o "-c listen_addresses='' -k $work/s" start >/dev/null || { cat new.log; exit 1; }
v=$("$new/psql" -h "$work/s" -U zgh -d postgres -XAtq -c 'SHOW server_version_num')
n=$("$new/psql" -h "$work/s" -U zgh -d postgres -XAtq -c "SELECT count(*) FROM items")
echo "server_version_num: $v, rows: $n"
[ "$v" -ge 180000 ] && [ "$n" = 2 ] || { echo "upgrade lost data or ran the wrong major" >&2; exit 1; }
echo "smoke ok: $target"
