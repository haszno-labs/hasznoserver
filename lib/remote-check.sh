#!/usr/bin/env bash
# Run one heavy check (typecheck, build, tests) of the COMMITTED head on the server instead of this machine.
#
#   hasznoserver check "pnpm run build"
#   hasznoserver check --db "pnpm exec vitest run test/auth.test.ts"
#
# --db      a throwaway Postgres 16 for the command (data in RAM, loopback only); sets DATABASE_URL and
#           TEST_DATABASE_ADMIN_URL.
# --ready   the last full check before a merge goes an hour ahead in line. Only for a command that holds
#           HASZNOSERVER_GATE (default "pnpm gate"), on a head that holds origin/main.
#
# The exit code is the check's own. 96 = no result (server off, connection lost, newer commit asked for): not a failed
# check. Stopping this command stops the check on the server too.
# Two general slots, up to four more for targeted tests and single-package type checks as memory permits.
# Script tests (node --test with files, bash …test.sh) have a separate quick slot.
# REMOTE_CHECK_FRESH=1 runs a check again although the same commit and command passed within a day.
set -uo pipefail
here=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
ready=; [ "${REMOTE_CHECK_READY:-}" = 1 ] && ready=1
args=(); for arg; do if [ "$arg" = --ready ]; then ready=1; else args+=("$arg"); fi; done; set -- "${args[@]}"

db=0; [ "${1:-}" = --db ] && { db=1; shift; }
[ $# -eq 1 ] || { sed -n '2,16p' "$0"; exit 2; }
cmd=$1
conf=${XDG_CONFIG_HOME:-$HOME/.config}/hasznoserver/host
host=${HASZNOSERVER_SSH:-$(cat "$conf" 2>/dev/null)}
[ -n "$host" ] || { echo "remote-check: no server yet, run: hasznoserver setup user@host. With the Haszno desktop app, blue test \"<command>\" runs on this computer" >&2; exit 2; }
root=$(git rev-parse --show-toplevel) || exit 2
[ -z "$(git -C "$root" status --porcelain --untracked-files=no)" ] || { echo "remote-check: commit first, only the committed head is checked" >&2; exit 2; }
head=$(git -C "$root" rev-parse --short=12 HEAD)
gate=${HASZNOSERVER_GATE:-pnpm gate}
after='($|[^[:alnum:]_:-])'
if [ -n "$ready" ]; then
  why=
  if [[ ! $cmd =~ "$gate"$after ]]; then why="the command has no \"$gate\""
  else
    GIT_TERMINAL_PROMPT=0 timeout 30 git -C "$root" fetch --quiet origin main > /dev/null 2>&1 # offline: the local ref
    git -C "$root" merge-base --is-ancestor origin/main HEAD 2>/dev/null || why='the head does not contain the current origin/main'
  fi
  [ -z "$why" ] || { ready=; echo "remote-check: --ready ignored, $why: normal place in line" >&2; }
elif [[ $cmd =~ "$gate"$after ]]; then
  echo "remote-check: while developing check only the touched tests; use --ready for the full gate of a head that is going to be merged" >&2
fi
ssh_=(ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=20 -o LogLevel=ERROR "$host")
dir=gate/heads/$head
encoded=$(printf %s "$cmd" | base64 -w0)
# Named by content: sessions on different versions of this script never replace each other's server side.
sum=$(sha256sum < "$here/remote-check-run.sh" | cut -d' ' -f1)
run=gate/bin/remote-check-run-${sum:0:12}

nowait= fresh= key_args=" $sum $db $dir $encoded"
[ "${REMOTE_CHECK_FRESH:-}" = 1 ] && { fresh='REMOTE_CHECK_FRESH=1 ' key_args=; }
priority=; [ "${REMOTE_CHECK_PRIORITY:-}" = 1 ] && priority='REMOTE_CHECK_PRIORITY=1 ' # only for a release
[ -z "$ready" ] || ready='REMOTE_CHECK_READY=1 '
branch=$(git -C "$root" symbolic-ref -q --short HEAD) # none on a detached head
# The time goes unquoted into the remote command: digits only, and no signature text (log.showSignature) with it.
committed=$(git -C "$root" log -1 --no-show-signature --format=%ct HEAD)
[[ $committed =~ ^[0-9]+$ ]] || branch=
# With the project's address: several projects may share a server, and their branches have the same names.
project=$(git -C "$root" remote get-url origin 2>/dev/null || git -C "$root" rev-parse --path-format=absolute --git-common-dir)
[ -z "$branch" ] || branch="REMOTE_CHECK_BRANCH=$(printf '%s %s' "$project" "$branch" | sha256sum | cut -c1-64) REMOTE_CHECK_COMMITTED=$committed "
session=${REMOTE_CHECK_SESSION:-${CLAUDE_CODE_SESSION_ID:-}}
if [[ $session =~ ^[A-Za-z0-9_-]+$ ]]; then session="REMOTE_CHECK_SESSION=$session "; else session=; fi
if [ "${REMOTE_CHECK_NOWAIT:-}" = 1 ]; then
  nowait='REMOTE_CHECK_NOWAIT=1 '
  # With what is asked for: a saved result is given also when both places are taken.
  "${ssh_[@]}" "bash -s -- --free$key_args" < "$here/remote-check-run.sh"
  case $? in 0) ;; 75) exit 75 ;; *) echo "remote-check: $host is not reachable" >&2; exit 96 ;; esac
fi

upload_run() {
  "${ssh_[@]}" "mkdir -p gate/heads gate/bin && cat > $run.$$ && chmod +x $run.$$ && mv $run.$$ $run" < "$here/remote-check-run.sh"
}
# On a completely full disk even this small upload fails: clean up from stdin, which writes nothing, then retry once.
upload_run || { "${ssh_[@]}" "bash -s -- --clean" < "$here/remote-check-run.sh" && upload_run; } \
  || { echo "remote-check: $host is not reachable, or its disk is full" >&2; exit 96; }
if ! "${ssh_[@]}" "test -f $dir/.ready && touch $dir && touch -c gate/repo.git/refs/checks/$head && test -f gate/repo.git/refs/checks/$head"; then # the ref keeps the commit from the weekly cleanup
  # Before the sending: on a full disk it would fail, and the cleanup inside the check would never be reached.
  "${ssh_[@]}" "$run --clean" < /dev/null
  # All heads share one repository there, so only what it does not have yet is sent, and a waiting check is an almost
  # empty folder: its files are written when its turn comes. send-pack: this is no push to the project's remote,
  # so its hooks do not belong here.
  full=$(git -C "$root" rev-parse "$head^{commit}") || exit 96 # not HEAD: a commit may have been made since the start
  send_head() {
    GIT_SSH_COMMAND="${ssh_[*]:0:${#ssh_[@]}-1}" git -C "$root" send-pack --quiet --force "$host:gate/repo.git" "$full:refs/checks/$head" > /dev/null
  }
  # A concurrent upload can create the ref first. Retry against the updated repository.
  "${ssh_[@]}" "$run --repo" < /dev/null \
    && { send_head || { sleep 2; send_head; }; } \
    && "${ssh_[@]}" "mkdir -p $dir && echo $full > $dir/.ready.$$ && mv $dir/.ready.$$ $dir/.ready" \
    || { echo "remote-check: copying the head failed" >&2; exit 96; }
fi
# A check may compare with origin/main, which the server does not have: tell it where the branch started.
base=$(git -C "$root" merge-base origin/main "$head" 2>/dev/null)
[ -z "$base" ] || "${ssh_[@]}" "echo $base > $dir/.base" < /dev/null
echo "[remote-check] $head: $cmd"
# -tt: closing the connection hangs up the whole remote process group, also while it waits for its turn. So ssh runs in
# the background and is stopped with this script.
tmp=$(mktemp -d); ssh_pid=
trap '[ -n "$ssh_pid" ] && kill "$ssh_pid" 2>/dev/null; rm -rf "$tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
mkfifo "$tmp/out"
# The last result line counts. One with more output after it was printed by the command, so it is passed on.
awk -v rc="$tmp/rc" '{ gsub(/\r/, "") }
  held != "" { print held; held = ""; fflush() }
  /^__remote_check_exit=[0-9]+$/ { held = last = $0; next }
  { print; fflush() }
  END { if (last != "") { sub(/.*=/, "", last); print last > rc } }' < "$tmp/out" &
filter=$!
"${ssh_[@]}" -tt "$nowait$fresh$priority$ready$branch$session$run $db $dir $encoded" < /dev/null > "$tmp/out" &
ssh_pid=$!
wait "$ssh_pid"; ssh_status=$?; ssh_pid=
wait "$filter"
# The server side ends with 0 after a result (75: no place). Anything else, such as a lost connection, is no result,
# also when the output so far held such a line.
case $ssh_status in 0|75) ;; *) rm -f "$tmp/rc" ;; esac
rc=$(cat "$tmp/rc" 2>/dev/null) || { echo "[remote-check] no result from the server" >&2; rc=96; }
echo "[remote-check] $head exit=$rc"
exit "$rc"
