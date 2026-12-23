#!/usr/bin/env bash
# Prepares the server, as the user the checks will run as. `hasznoserver setup user@host` sends it over ssh; it can also
# be run there by hand. Everything goes into ~/gate, nothing needs root. Safe to run again.
set -uo pipefail
PG=16.16.0-beta.19 # npm: @embedded-postgres/linux-*
bad=0
ok() { echo "ok    $1"; }
no() { echo "FAIL  $1"; bad=1; }
note() { echo "note  $1"; }

[ "$(uname -s)" = Linux ] || { no 'the server has to run Linux'; exit 1; }
[ "$(id -u)" != 0 ] || { no 'do not use root: make a separate user for the checks'; exit 1; }
sudo -n true 2>/dev/null && note 'this user has sudo without a password; a user without it is safer, see README'
for c in git flock systemd-run systemctl choom pgrep base64 sha256sum tar; do command -v $c > /dev/null || no "missing command: $c"; done

# A non-interactive ssh does not read ~/.bashrc, where nvm, fnm and others put node: look with a login shell too.
find_command() { command -v "$1" 2>/dev/null || bash -ic "command -v $1" 2>/dev/null < /dev/null | grep -m1 '^/'; }
umask 077
mkdir -p ~/gate/bin ~/gate/heads ~/gate/tools
export PATH=$HOME/gate/bin:$PATH
for c in node npm npx; do
  [ ! -x ~/gate/bin/$c ] || continue
  at=$(find_command $c); if [ -n "$at" ]; then ln -sfn "$(readlink -f "$at")" ~/gate/bin/$c; else no "missing: $c (install Node 20 or newer first)"; fi
done
[ "$bad" = 0 ] || exit 1
case $(readlink -f ~/gate/bin/node) in */snap*) no 'node from snap leaves the memory limit of a check: install it another way (nodesource, nvm)'; exit 1 ;; esac
[ "$(node -p 'parseInt(process.versions.node)')" -ge 20 ] || { no "node $(node -v) is too old, 20 or newer is needed; then remove ~/gate/bin/node and run this again"; exit 1; }
ok "node $(node -v)"
if ! command -v pnpm > /dev/null; then
  npm install --silent --no-audit --no-fund --prefix ~/gate/tools pnpm@10 > /dev/null && ln -sfn ../tools/node_modules/.bin/pnpm ~/gate/bin/pnpm
fi
command -v pnpm > /dev/null && ok "pnpm $(cd ~/gate && pnpm -v)" || no 'pnpm could not be installed'

case $(uname -m) in x86_64) arch=x64 ;; aarch64) arch=arm64 ;; *) arch= ;; esac
native=~/gate/pgsql/package/native
if [ ! -x $native/bin/postgres ] && [ -n "$arch" ]; then
  tmp=$(mktemp -d ~/gate/tools/pg.XXXXXX) || exit 1
  ( cd "$tmp" && npm pack --silent "@embedded-postgres/linux-$arch@$PG" > /dev/null && tar -xzf ./*.tgz \
    && cd package && node scripts/hydrate-symlinks.js > /dev/null ) && mkdir -p ~/gate/pgsql && mv "$tmp/package" ~/gate/pgsql/package
  rm -rf "$tmp"
fi
if LD_LIBRARY_PATH=$native/lib $native/bin/postgres --version > /dev/null 2>&1; then ok 'Postgres 16 for --db'; else note 'Postgres for --db does not start; checks without --db work'; fi

export XDG_RUNTIME_DIR=/run/user/$(id -u) DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$(id -u)/bus
if why=$(systemd-run --user --scope -q -p MemoryMax=1G true 2>&1); then ok 'memory limit for a check (systemd user session)'; else no "systemd-run --user does not work: $why"; fi
[ "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null)" = yes ] || note "for timers and services of this user that run without a login: sudo loginctl enable-linger $(id -un)"
mem=$(awk '/^MemTotal:/ { print int($2 / 1048576) }' /proc/meminfo); disk=$(df --output=avail -BG ~/gate | tail -1 | tr -dc 0-9)
[ "$mem" -ge 7 ] && ok "$mem GB memory" || note "$mem GB memory: a check may use up to 6 GB"
[ "$disk" -ge 25 ] && ok "$disk GB free disk" || note "$disk GB free disk: old copies are removed below 20 GB"
[ "$bad" = 0 ] && echo 'The server is ready.'
exit $bad
