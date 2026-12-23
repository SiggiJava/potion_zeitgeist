#!/usr/bin/env bash
# Builds PostgreSQL from source for the Mac app and installs it into PREFIX,
# for the architecture of the Mac this runs on (Apple silicon or Intel).
# Called by macos/build-runtime.sh; CI caches PREFIX per version.
#
# Only what the app needs: no ICU, readline or OpenSSL (the app talks to the
# database through a Unix socket), zlib from macOS for compressed backups.
# Built for macOS 15.0 and newer, like the Erlang runtime of the app.
#
# Usage: macos/build-postgres.sh PREFIX
set -euo pipefail

# Stay on major version 16: the database files of existing installations
# only work with it (a new major version needs an upgrade of the data).
PG_VERSION=16.16
# SHA-256 of the source tarball (also in Homebrew's postgresql@16 formula).
PG_SHA256=9d5cd8633043b75740d5d59749c6b7365e6aeb53c47098b1a5e80bb18f87881a

PREFIX="${1:?usage: $0 PREFIX}"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-15.0}"

# PostgreSQL installs into PREFIX/share/postgresql and PREFIX/lib/postgresql
# only when PREFIX does not already name it; the app expects that layout.
case "$PREFIX" in
  *postgres* | *pgsql*)
    echo "PREFIX must not contain 'postgres' or 'pgsql': $PREFIX" >&2
    exit 1
    ;;
esac

if [ -x "$PREFIX/bin/postgres" ]; then
  installed="$("$PREFIX/bin/postgres" --version)"
  if [ "$installed" = "postgres (PostgreSQL) $PG_VERSION" ]; then
    echo "PostgreSQL $PG_VERSION is already built in $PREFIX."
    exit 0
  fi
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"

tarball="postgresql-$PG_VERSION.tar.bz2"
curl -fsSL --retry 3 -o "$tarball" "https://ftp.postgresql.org/pub/source/v$PG_VERSION/$tarball"
actual="$(shasum -a 256 "$tarball" | cut -d ' ' -f 1)"
if [ "$actual" != "$PG_SHA256" ]; then
  echo "Wrong SHA-256 for $tarball: $actual" >&2
  exit 1
fi
tar -xjf "$tarball"
cd "postgresql-$PG_VERSION"

./configure --prefix="$PREFIX" --without-icu --without-readline --with-zlib
make -s -j"$(sysctl -n hw.ncpu)"
make -s install

# The layout the app expects (loadable modules end in .dylib on macOS since
# PostgreSQL 16, in .so before).
for file in share/postgresql/postgres.bki share/postgresql/timezone/Europe/Berlin; do
  if [ ! -f "$PREFIX/$file" ]; then
    echo "missing after the installation: $PREFIX/$file" >&2
    ls -R "$PREFIX" | head -n 50 >&2
    exit 1
  fi
done
if ! ls "$PREFIX"/lib/postgresql/plpgsql.* >/dev/null 2>&1; then
  echo "PL/pgSQL is missing in $PREFIX/lib/postgresql" >&2
  ls "$PREFIX/lib" "$PREFIX/lib/postgresql" >&2 || true
  exit 1
fi
"$PREFIX/bin/postgres" --version
