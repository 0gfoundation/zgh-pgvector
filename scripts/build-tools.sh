#!/usr/bin/env bash
# Build the programs pg_upgrade needs beside zonky's initdb, pg_ctl and postgres
# (pg_upgrade checks them in the new cluster's bin dir; see
# src/bin/pg_upgrade/exec.c, check_bin_dir) from the Postgres source of the same version.
# They find zonky's lib/libpq.5 through an rpath of $ORIGIN/../lib
# (@loader_path/../lib on macOS), the way zonky's own binaries do.
# Usage: build-tools.sh <pg_version> <stage_dir>   (macOS or Linux; Linux needs build-essential, bison, flex, perl, patchelf)
set -euo pipefail
ver=$1 stage=$2
programs=(pg_upgrade pg_controldata pg_resetwal pg_dump pg_dumpall pg_restore psql vacuumdb)

work=$(mktemp -d)
base=https://ftp.postgresql.org/pub/source/v$ver
tgz=postgresql-$ver.tar.bz2
curl -fsSL --retry 5 -o "$work/$tgz" "$base/$tgz"
curl -fsSL --retry 5 -o "$work/$tgz.sha256" "$base/$tgz.sha256"
# The published sum is the source's identity: no bytes are built that it does not name.
want=$(awk '{print $1}' "$work/$tgz.sha256")
have=$(if command -v shasum >/dev/null; then shasum -a 256 "$work/$tgz"; else sha256sum "$work/$tgz"; fi | awk '{print $1}')
[ "$want" = "$have" ] || { echo "source sha256 $have, expected $want" >&2; exit 1; }
tar -xjf "$work/$tgz" -C "$work"
src=$work/postgresql-$ver

case "$(uname -s)" in
  Darwin)
    export MACOSX_DEPLOYMENT_TARGET=11.0
    rpath='-Wl,-rpath,@loader_path/../lib'
    jobs=$(sysctl -n hw.ncpu) ;;
  *)
    rpath=''   # set with patchelf after the build: a $ORIGIN survives no make or shell layer
    jobs=$(nproc) ;;
esac

# Client tools only: no readline, ICU, zlib or TLS, so they link nothing outside the system and zonky's libpq.
cd "$src"
./configure --prefix=/usr/local/pgtools --disable-rpath --without-readline --without-icu \
  --without-zlib --without-openssl --without-gssapi --without-libxml --without-libxslt >/dev/null
make -s -j"$jobs" -C src/backend generated-headers
for d in src/port src/common src/fe_utils src/interfaces/libpq; do make -s -j"$jobs" -C "$d"; done
rm -rf "$stage" && mkdir -p "$stage/bin"
for p in "${programs[@]}"; do
  dir=src/bin/$p
  [ "$p" = pg_dumpall ] || [ "$p" = pg_restore ] && dir=src/bin/pg_dump
  [ "$p" = vacuumdb ] && dir=src/bin/scripts
  make -s -j"$jobs" -C "$dir" ${rpath:+LDFLAGS_EX="$rpath"} "$p"
  cp "$dir/$p" "$stage/bin/$p"
done

case "$(uname -s)" in
  Darwin)
    for p in "${programs[@]}"; do
      # libpq built here is named by its absolute install path; zonky's is @rpath/libpq.5.dylib.
      old=$(otool -L "$stage/bin/$p" | awk '/libpq\.5\.dylib/ {print $1}')
      [ -z "$old" ] || install_name_tool -change "$old" @rpath/libpq.5.dylib "$stage/bin/$p"
    done
    echo "--- otool -L"
    for p in "${programs[@]}"; do otool -L "$stage/bin/$p"; done
    bad=$(for p in "${programs[@]}"; do otool -L "$stage/bin/$p" | tail -n +2 | awk '{print $1}'; done \
      | grep -vE '^(/usr/lib/|/System/|@rpath/libpq\.5\.dylib)' || true) ;;
  *)
    for p in "${programs[@]}"; do patchelf --set-rpath '$ORIGIN/../lib' "$stage/bin/$p"; done
    # The rpath is the one thing that finds zonky's libpq on a host with none of its own.
    for p in "${programs[@]}"; do
      got=$(readelf -d "$stage/bin/$p" | awk '/RUNPATH|RPATH/ {gsub(/[\[\]]/,"",$NF); print $NF}')
      [ "$got" = '$ORIGIN/../lib' ] || { echo "$p: rpath is '$got', not \$ORIGIN/../lib" >&2; exit 1; }
    done
    echo "--- ldd"
    for p in "${programs[@]}"; do ldd "$stage/bin/$p" || true; done
    bad=$(for p in "${programs[@]}"; do readelf -d "$stage/bin/$p" | awk '/NEEDED/ {gsub(/[\[\]]/,"",$5); print $5}'; done \
      | grep -vE '^(libpq\.so\.5|libc\.so\.6|libm\.so\.6|libdl\.so\.2|libpthread\.so\.0|librt\.so\.1|ld-linux.*)$' || true) ;;
esac
if [ -n "$bad" ]; then echo "unexpected libraries: $bad" >&2; exit 1; fi
cp "$src/COPYRIGHT" "$stage/LICENSE"
find "$stage" -type f | sort
