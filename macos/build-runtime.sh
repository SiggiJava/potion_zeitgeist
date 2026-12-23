#!/usr/bin/env bash
# Builds the runtime of the Mac app for the architecture of this Mac (Apple
# silicon or Intel): the Elixir release of the app with its Erlang runtime,
# and PostgreSQL with the tools the app uses. macos/build-app.sh then joins
# the runtimes of both architectures and puts them into the app.
#
# Needs macOS with the Xcode command line tools and internet access.
# Erlang/OTP (prebuilt, erlef/otp_builds) and Elixir are downloaded in the
# versions of the Dockerfile, so the Mac app runs what CI and Docker test.
#
# Usage: macos/build-runtime.sh   -> dist/runtime-<arm64|x86_64>.tar.gz
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ARCH="$(uname -m)"
case "$ARCH" in
  arm64) OTP_TARGET=aarch64-apple-darwin ;;
  x86_64) OTP_TARGET=x86_64-apple-darwin ;;
  *)
    echo "unsupported architecture: $ARCH" >&2
    exit 1
    ;;
esac

BUILD="$ROOT/_build/macos-$ARCH"
DIST="$ROOT/dist"
TOOL="$ROOT/macos/runtime_tool.py"
# Everything runs on macOS 15.0 and newer (the prebuilt Erlang needs it).
export MACOSX_DEPLOYMENT_TARGET=15.0

ELIXIR_VERSION="$(sed -n 's/^ARG ELIXIR_VERSION=//p' "$ROOT/Dockerfile")"
OTP_VERSION="$(sed -n 's/^ARG OTP_VERSION=//p' "$ROOT/Dockerfile")"
OTP_MAJOR="${OTP_VERSION%%.*}"

step() {
  echo
  echo "==> $*"
}

mkdir -p "$BUILD" "$DIST"

step "Erlang/OTP $OTP_VERSION for $OTP_TARGET"
OTP="$BUILD/otp-$OTP_VERSION"
if [ ! -x "$OTP/bin/erl" ]; then
  rm -rf "$OTP"
  mkdir -p "$OTP"
  curl -fsSL --retry 3 \
    "https://github.com/erlef/otp_builds/releases/download/OTP-$OTP_VERSION/otp-$OTP_TARGET.tar.gz" |
    tar -xz -C "$OTP"
fi
installed_otp="$(cat "$OTP/releases/$OTP_MAJOR/OTP_VERSION")"
[ "$installed_otp" = "$OTP_VERSION" ] || {
  echo "unexpected OTP version $installed_otp" >&2
  exit 1
}

step "Elixir $ELIXIR_VERSION"
ELIXIR="$BUILD/elixir-$ELIXIR_VERSION-otp-$OTP_MAJOR"
if [ ! -x "$ELIXIR/bin/elixir" ]; then
  rm -rf "$ELIXIR"
  mkdir -p "$ELIXIR"
  base="https://github.com/elixir-lang/elixir/releases/download/v$ELIXIR_VERSION"
  zip="$BUILD/elixir-otp-$OTP_MAJOR.zip"
  curl -fsSL --retry 3 -o "$zip" "$base/elixir-otp-$OTP_MAJOR.zip"
  expected="$(curl -fsSL --retry 3 "$base/elixir-otp-$OTP_MAJOR.zip.sha256sum" | cut -d ' ' -f 1)"
  actual="$(shasum -a 256 "$zip" | cut -d ' ' -f 1)"
  if [ "$expected" != "$actual" ]; then
    echo "wrong SHA-256 for elixir-otp-$OTP_MAJOR.zip: $actual (expected $expected)" >&2
    exit 1
  fi
  unzip -q "$zip" -d "$ELIXIR"
  rm "$zip"
fi
export PATH="$ELIXIR/bin:$OTP/bin:$PATH"
elixir --version

step "Release of the app"
cd "$ROOT"
export MIX_ENV=prod
mix local.hex --force --if-missing
mix local.rebar --force --if-missing
mix deps.get --only prod
mix compile
mix assets.setup
mix assets.deploy
mix release --overwrite --path "$BUILD/release"

step "PostgreSQL"
# No "postgres" or "pgsql" in this path (see build-postgres.sh).
PG_PREFIX="$BUILD/pg"
"$ROOT/macos/build-postgres.sh" "$PG_PREFIX"

step "Runtime folder"
RUNTIME="$BUILD/runtime"
rm -rf "$RUNTIME"
mkdir -p "$RUNTIME/pgsql/bin" "$RUNTIME/pgsql/lib" "$RUNTIME/pgsql/share"
ditto "$BUILD/release" "$RUNTIME/release"
# Debug symbols of the bcrypt NIF (cc -g), not needed to run it.
find "$RUNTIME/release" -name '*.dSYM' -type d -prune -exec rm -rf {} +
# The server, the tools to create, back up and restore a database, and psql.
for tool in postgres initdb pg_dump pg_restore psql pg_controldata; do
  cp "$PG_PREFIX/bin/$tool" "$RUNTIME/pgsql/bin/"
done
# cp follows the symlink, so lib/ holds the library itself under this name.
cp "$PG_PREFIX/lib/libpq.5.dylib" "$RUNTIME/pgsql/lib/libpq.5.dylib"
ditto "$PG_PREFIX/lib/postgresql" "$RUNTIME/pgsql/lib/postgresql"
ditto "$PG_PREFIX/share/postgresql" "$RUNTIME/pgsql/share/postgresql"
python3 "$TOOL" relocate-pgsql "$RUNTIME/pgsql" "$PG_PREFIX"
python3 "$TOOL" sign "$RUNTIME"
python3 "$TOOL" check "$RUNTIME" --archs "$ARCH" --minos "$MACOSX_DEPLOYMENT_TARGET"

step "Quick check of the runtime"
"$RUNTIME/pgsql/bin/postgres" --version
"$RUNTIME/pgsql/bin/initdb" --version
"$RUNTIME/pgsql/bin/pg_dump" --version
# Loads the app's configuration (with throwaway values), the crypto library
# (OpenSSL is built into the prebuilt Erlang) and the bcrypt NIF.
DATABASE_URL=ecto://check@localhost/check \
  SECRET_KEY_BASE="$(head -c 64 /dev/urandom | base64)" \
  VAULT_KEY="$(head -c 32 /dev/urandom | base64)" \
  RELEASE_DISTRIBUTION=none RELEASE_TMP="$BUILD/release-tmp" \
  "$RUNTIME/release/bin/potion_zeitgeist" eval '
    [{_, _, openssl}] = :crypto.info_lib()
    true = Bcrypt.verify_pass("check", Bcrypt.hash_pwd_salt("check"))
    IO.puts("Erlang/OTP #{System.otp_release()}, Elixir #{System.version()}, #{openssl}, bcrypt ok")
  '

tar -C "$RUNTIME" -czf "$DIST/runtime-$ARCH.tar.gz" .
du -sh "$RUNTIME" "$DIST/runtime-$ARCH.tar.gz"
