#!/usr/bin/env bash
# bash test/lanes.test.sh — how many checks `remote-check-run.sh` lets run at once, in a throwaway HOME.
set -uo pipefail
export HASZNOSERVER_SSH=test@server
# Run through remote-check.sh, this file inherits its branch, and the checks below would end each other as outdated.
unset REMOTE_CHECK_BRANCH REMOTE_CHECK_COMMITTED REMOTE_CHECK_FRESH REMOTE_CHECK_NOWAIT REMOTE_CHECK_PRIORITY
script=$(cd "$(dirname "$0")/../lib" && pwd)/remote-check-run.sh
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT
fail=0
ok() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got [$2], expected [$3]"; fail=1; fi; }
home() { # <free MB> → a new HOME with three installed copies; systemd-run only runs its command
  HOME=$(mktemp -d "$tmp/home.XXXX"); export HOME; mkdir -p "$HOME/gate/bin" "$HOME/gate/heads"
  printf '#!/usr/bin/env bash\nwhile [ "$1" != choom ]; do shift; done\nexec "$@"\n' > "$HOME/gate/bin/systemd-run"
  printf '#!/usr/bin/env bash\nprintf "Avail\\n%%sG\\n" "${DISK:-50}"\n' > "$HOME/gate/bin/df"
  chmod +x "$HOME/gate/bin/"*
  echo "MemAvailable: $(($1 * 1024)) kB" > "$HOME/meminfo"; echo 'oom_kill 0' > "$HOME/events"
  export GATE_MEMINFO=$HOME/meminfo GATE_EVENTS=$HOME/events GATE_POLL=0.1 GATE_SETTLE=0 GATE_SCOPES=$HOME/none
  for d in lane-a lane-b lane-c; do
    mkdir "$HOME/gate/heads/$d"; ( cd "$HOME/gate/heads/$d" && git init -q && touch .installed .ready && git add -A && git -c user.name=t -c user.email=t@t commit -qm t )
  done
}
run() { "$script" 0 "gate/heads/$1" "$(printf %s "$2" | base64 -w0)" > "$HOME/$3.out" 2>&1; }
busy='echo $(($(ls $HOME/*.on 2>/dev/null | wc -l) + 1)) >> $HOME/seen; touch $HOME/$$.on; sleep 1; rm $HOME/$$.on'
most() { sort -rn "$HOME/seen" | head -1; }

home 9000; for d in lane-a lane-b lane-c; do run $d "$busy" $d & done; wait
ok 'enough memory: two at once, never three' "$(most) $(wc -l < "$HOME/seen")" '2 3'
home 5000; for d in lane-a lane-b; do run $d "$busy" $d & done; wait
ok 'little memory: one at a time' "$(most) $(wc -l < "$HOME/seen")" '1 2'
home 9000; export DISK=2; for d in lane-a lane-b; do run $d "$busy" $d & done; wait; unset DISK
ok 'little disk: one at a time' "$(most) $(wc -l < "$HOME/seen")" '1 2'
home 9000; for i in 1 2; do run lane-a "$busy # $i" $i & done; wait # not the same command: a pass would be reused
ok 'the same head: one after the other' "$(most) $(wc -l < "$HOME/seen")" '1 2'
# The holder keeps lane 1 until the check is over; after 30 s it gives up, so a check that waits for it fails the test.
home 9000; ( flock 9; : > "$HOME/held"; for _ in {1..300}; do [ -e "$HOME/release" ] && break; sleep 0.1; done ) 9> "$HOME/gate/lock" &
until [ -e "$HOME/held" ]; do sleep 0.05; done
run lane-a true a; kill -0 $! 2>/dev/null; still=$?; : > "$HOME/release"; wait
ok 'an older version in lane 1 leaves lane 2 free' "$still" 0
home 5000; ( flock 9; sleep 2 ) 9> "$HOME/gate/lock-2" & sleep 0.3; run lane-a 'kill -0 '$!' 2>/dev/null; echo $? > $HOME/ended' a; wait
ok 'lane 1 beside a busy lane 2 needs memory too' "$(cat "$HOME/ended")" 1
home 9000; run lane-a 'sleep 5 > /dev/null 2>&1 & echo $! > $HOME/left' a
ok 'a process left behind frees the lane' "$(kill -0 "$(cat "$HOME/left")" && flock -n "$HOME/gate/lock" echo free)" free
ok 'no heartbeat is left behind' "$(for p in $(pgrep -x sleep); do grep -qz "^HOME=$HOME$" "/proc/$p/environ" 2>/dev/null && tr '\0' ' ' < "/proc/$p/cmdline"; done | grep -c "sleep 600")" 0
home 9000; mkdir -p "$HOME/gate/tmp/1.killed/closed/x"; chmod 000 "$HOME/gate/tmp/1.killed/closed"; run lane-a 'f=$(mktemp) && echo "$f" > $HOME/made; ls $HOME/gate/tmp | wc -l > $HOME/dirs' a
ok 'temporary files: in a folder of its own on the disk' "$(cut -c1-$((${#HOME} + 12)) "$HOME/made") $(cat "$HOME/dirs")" "$HOME/gate/tmp/1. 1"
ok 'temporary files: gone afterwards, also of a killed check' "$(ls "$HOME/gate/tmp" | wc -l)" 0
echo x > "$HOME/stored"; chmod 444 "$HOME/stored"; run lane-a 'mkdir $TMPDIR/d && ln $HOME/stored $TMPDIR/d/x && chmod 500 $TMPDIR/d' b
ok 'temporary files: a link to another file leaves that one as it was' "$(stat -c %a "$HOME/stored") $(ls "$HOME/gate/tmp" | wc -l)" '444 0'
echo 'file 9999999999' > "$HOME/stat"
GATE_STAT=$HOME/stat run lane-a 'sleep 0.3' a
ok 'file cache alone needs no warning' "$(grep -c 'near the memory limit' "$HOME/a.out")" 0
printf 'anon 5100273664\nshmem 536870912\n' > "$HOME/stat"
GATE_STAT=$HOME/stat run lane-a 'sleep 0.4; exit 3' a
ok 'near the cap: one warning and the command result' "$(grep -c 'near the memory limit' "$HOME/a.out") $(grep -c '^__remote_check_exit=3' "$HOME/a.out")" '1 1'
echo 'anon 1' > "$HOME/stat"; for i in 1 2 3 4 5 6 7 8; do GATE_STAT=$HOME/stat run lane-a 'exit 0' a; sleep 0.0$i; done
ok 'a short command leaves no memory watcher behind' "$(for p in $(pgrep -x sleep); do grep -qz "^HOME=$HOME$" "/proc/$p/environ" 2>/dev/null && tr '\0' ' ' < "/proc/$p/cmdline"; done | grep -c 'sleep 2')" 0
home 9000; run lane-a 'exit 3' a
ok "the check's own exit code" "$(grep -o 'remote_check_exit=.*' "$HOME/a.out")" 'remote_check_exit=3'
home 9000; echo 'oom_kill 1' > "$HOME/events"; run lane-a 'exit 137' a; rc=$?
ok 'out of memory is no result' "$rc $(grep -c 'remote_check_exit' "$HOME/a.out")" '96 0'
# REMOTE_CHECK_NOWAIT=1: 75 at once instead of a place in line, and `--free` says the same beforehand.
now() { REMOTE_CHECK_NOWAIT=1 timeout 5 "$script" 0 gate/heads/lane-a "$(printf 'exit 4' | base64 -w0)" > "$HOME/n.out" 2>&1; echo "$(grep -o 'exit=.*' "$HOME/n.out") $(PATH=$HOME/gate/bin:$PATH "$script" --free; echo $?)"; }
held() { local fds=() f fd; for f in "$@"; do exec {fd}> "$HOME/gate/$f"; flock "$fd"; fds+=("$fd"); done; now; for fd in "${fds[@]}"; do exec {fd}>&-; done; }
home 9000; ok 'no wait: runs when all is free' "$(now)" 'exit=4 0'
ok 'no wait: runs beside one check' "$(held lock) $(held lock-2)" 'exit=4 0 exit=4 0'
ok 'no wait: both places taken' "$(held lock lock-2)" 'exit=75 75'
ok 'no wait: others are in line' "$(held turn)" 'exit=75 75'
# REMOTE_CHECK_PRIORITY=1 (a release): before the ones that have waited longer.
home 5000; ( flock 9; sleep 1.5 ) 9> "$HOME/gate/lock" & sleep 0.2
run lane-a 'echo first >> $HOME/order' a & run lane-b 'echo second >> $HOME/order' b & sleep 0.4
REMOTE_CHECK_PRIORITY=1 run lane-c 'echo release >> $HOME/order; sleep 0.5' c & wait
ok 'a release goes before the checks in line' "$(head -1 "$HOME/order") $(wc -l < "$HOME/order")" 'release 3'
home 9000; ok 'no wait: a release is in line' "$(held priority)" 'exit=75 75'
home 5000; ok 'no wait: little memory, but alone' "$(now)" 'exit=4 0'
ok 'no wait: little memory beside one check' "$(held lock) $(held lock-2)" 'exit=75 75 exit=75 75'
home 9000; exec 6< "$HOME/gate/heads/lane-a"; flock 6; REMOTE_CHECK_NOWAIT=1 run lane-a 'exit 4' a; exec 6<&-
ok 'no wait: the same head is being checked' "$(grep -o 'exit=.*' "$HOME/a.out")" 'exit=75'
# A check that hangs, or whose client no longer reads, is ended and frees its place. Its processor time comes from a file
# here; `systemctl kill` ends the command, whose pid is in $HOME/pid, and `systemctl show` names a group while $HOME/scope is there;
# after that the file counts on, like the whole machine's.
stuck() {
  home 5000; printf 'usage_usec 5000000\n' > "$HOME/cpu"; touch "$HOME/scope"
  export GATE_CPU=$HOME/cpu GATE_WATCH=0.2 GATE_TERM=0.2 GATE_STALL=6
  printf '#!/usr/bin/env bash\ncase $2 in\n  show) if [ -e "$HOME/scope" ]; then echo /check; else echo "usage_usec $(date +%%s)000000" > "$HOME/cpu"; fi ;;\n  kill) kill -s "$4" "$(cat "$HOME/pid")" 2>/dev/null ;;\nesac\n' > "$HOME/gate/bin/systemctl"
  chmod +x "$HOME/gate/bin/systemctl"
}
stuck; SECONDS=0; run lane-a 'echo $$ > $HOME/pid; exec sleep 60' a; rc=$?
ok 'no progress: stopped without a result' "$rc $((SECONDS < 40)) $(grep -c 'no progress' "$HOME/a.out")" '96 1 1'
# <command>: its client reads nothing, and the pipe to it is full to the last byte. Prints what the next check says.
unread() {
  mkfifo "$HOME/pipe"; exec 6<> "$HOME/pipe"; timeout 5 head -c 65536 /dev/zero >&6
  timeout 60 "$script" 0 gate/heads/lane-a "$(printf %s "$1" | base64 -w0)" > "$HOME/pipe" 2>&1 6>&- & local first=$!
  for _ in {1..200}; do [ -s "$HOME/pid" ] && break; sleep 0.1; done
  timeout 40 "$script" 0 gate/heads/lane-b "$(printf 'echo next' | base64 -w0)" > "$HOME/b.out" 2>&1 6>&-
  exec 6>&-; wait "$first"; grep '^next$' "$HOME/b.out"
}
stuck; ok 'a client that stops reading does not hold up the next' "$(unread 'echo $$ > $HOME/pid; exec yes')" next
stuck; ok 'nor when the command itself is over' "$(unread 'echo $$ > $HOME/pid; rm $HOME/scope; echo last')" next
stuck; export GATE_STALL=60 GATE_MAX=6; run lane-a 'echo $$ > $HOME/pid; exec sleep 60' a; rc=$?; unset GATE_MAX
ok 'too long in all: stopped' "$rc $(grep -c 'more than 90' "$HOME/a.out")" '96 1'
stuck; run lane-a 'for i in {1..20}; do echo "usage_usec $((5000000 + i * 3000000))" > $HOME/cpu; sleep 0.5; done; exit 3' a
ok 'a working check goes on' "$(grep -o 'remote_check_exit=.*' "$HOME/a.out")" 'remote_check_exit=3'
unset GATE_CPU GATE_WATCH GATE_TERM GATE_STALL
# A quick check (node --test, *.test.sh, no database) has a lane of its own beside the builds.
quickly() { # <db> <command> → what a caller that does not wait gets while both build lanes are taken
  exec 5> "$HOME/gate/lock" 6> "$HOME/gate/lock-2"; flock 5; flock 6
  REMOTE_CHECK_NOWAIT=1 timeout 20 "$script" "$1" gate/heads/lane-a "$(printf %s "$2" | base64 -w0)" > "$HOME/q.out" 2>&1
  echo "$(grep -o 'exit=.*' "$HOME/q.out") $(PATH=$HOME/gate/bin:$PATH "$script" --free x "$1" gate/heads/lane-a "$(printf %s "$2" | base64 -w0)"; echo $?)"
  exec 5>&- 6>&-
}
light() { home "$1"; ( cd "$HOME/gate/heads/lane-a" && echo 'exit 0' > a.test.sh && echo '' > a.test.mjs && git add -A && git -c user.name=t -c user.email=t@t commit -qm q ); }
light 4000; ok 'quick: beside two builds' "$(quickly 0 'bash a.test.sh')" 'exit=0 0'
light 4000; ok 'quick: several, joined' "$(quickly 0 'node --no-warnings --test a.test.mjs && bash a.test.sh')" 'exit=0 0'
for c in 'bash ./test.sh' 'cd workers/a && node --test' 'cd workers/a && node --no-warnings --test b.test.mjs'; do
  light 4000; ( cd "$HOME/gate/heads/lane-a" && mkdir -p workers/a && echo 'exit 0' > test.sh && echo '' > workers/a/b.test.mjs && git add -A && git -c user.name=t -c user.email=t@t commit -qm q2 )
  ok "quick: $c" "$(quickly 0 "$c")" 'exit=0 0'
done
light 2000; ok 'quick: needs 3 GB' "$(quickly 0 'bash a.test.sh')" 'exit=75 75'
light 4000; exec 7> "$HOME/gate/lock-quick"; flock 7; ok 'quick: one at a time' "$(quickly 0 'bash a.test.sh' 7>&-)" 'exit=75 75'; exec 7>&-
for c in 'bash a.test.sh; pnpm build' 'bash a.test.sh && pnpm -r typecheck' 'node --test $(pnpm build)' 'node --test --run build' 'node --test --watch a.test.mjs' 'bash a.sh' 'node a.test.mjs' 'bash mytest.sh' 'node --test' 'cd web && node --test' 'cd workers/../api && node --test' 'cd workers/a && node --test && pnpm build' 'node scripts/build-docs.mjs' $'bash a.test.sh\npnpm build'; do
  light 9000; ok "not quick: ${c//$'\n'/ ⏎ }" "$(quickly 0 "$c")" 'exit=75 75'
done
light 9000; ok 'not quick: with a database' "$(quickly 1 'bash a.test.sh')" 'exit=75 75'
# Not held up by a build of the same head either: it gets its own copy, written from the shared repository.
light 4000; git clone -q --bare "$HOME/gate/heads/lane-a" "$HOME/gate/repo.git"; mkdir "$HOME/gate/heads/lane-d"
git -C "$HOME/gate/repo.git" rev-parse HEAD > "$HOME/gate/heads/lane-d/.ready"; printf '#!/bin/sh\n' > "$HOME/gate/bin/pnpm"; chmod +x "$HOME/gate/bin/pnpm"
exec 6< "$HOME/gate/heads/lane-d"; flock 6; timeout 20 "$script" 0 gate/heads/lane-d "$(printf 'bash a.test.sh' | base64 -w0)" > "$HOME/d.out" 2>&1; exec 6<&-
ok 'quick: beside a waiting build of the same head' "$(grep -o 'exit=.*' "$HOME/d.out")" 'exit=0'
exec 6< "$HOME/gate/heads/lane-d"; flock 6; REMOTE_CHECK_PRIORITY=1 timeout 20 "$script" 0 gate/heads/lane-d "$(printf 'bash a.test.sh; true' | base64 -w0)" > "$HOME/r.out" 2>&1; exec 6<&-
ok 'a release: beside a waiting build of the same head' "$(grep -o 'exit=.*' "$HOME/r.out")" 'exit=0'
exit $fail
