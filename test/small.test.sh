#!/usr/bin/env bash
# bash test/small.test.sh — how many checks `remote-check-run.sh` lets run at once, in a throwaway HOME.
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
  HOME=$(mktemp -d "$tmp/home.XXXX"); export HOME; mkdir -p "$HOME/gate/bin" "$HOME/gate/heads" "$HOME/scopes"
  printf '#!/usr/bin/env bash\necho "$*" >> "$HOME/units"\nwhile [ "$1" != choom ]; do shift; done\nexec "$@"\n' > "$HOME/gate/bin/systemd-run"
  printf '#!/usr/bin/env bash\nprintf "Avail\\n%%sG\\n" "${DISK:-50}"\n' > "$HOME/gate/bin/df"
  chmod +x "$HOME/gate/bin/"*
  echo "MemAvailable: $(($1 * 1024)) kB" > "$HOME/meminfo"; echo 'oom_kill 0' > "$HOME/events"
  export GATE_MEMINFO=$HOME/meminfo GATE_EVENTS=$HOME/events GATE_POLL=0.1 GATE_SETTLE=0 GATE_SCOPES=$HOME/scopes
  for d in lane-a lane-b lane-c; do
    mkdir "$HOME/gate/heads/$d"; ( cd "$HOME/gate/heads/$d" && git init -q && touch .installed .ready && git add -A && git -c user.name=t -c user.email=t@t commit -qm t )
  done
}
run() { "$script" 0 "gate/heads/$1" "$(printf %s "$2" | base64 -w0)" > "$HOME/$3.out" 2>&1; }
busy='echo $(($(ls $HOME/*.on 2>/dev/null | wc -l) + 1)) >> $HOME/seen; touch $HOME/$$.on; sleep 2; rm $HOME/$$.on'
most() { sort -rn "$HOME/seen" | head -1; }

now() { REMOTE_CHECK_NOWAIT=1 timeout 5 "$script" 0 gate/heads/lane-a "$(printf 'exit 4' | base64 -w0)" > "$HOME/n.out" 2>&1; echo "$(grep -o 'exit=.*' "$HOME/n.out") $(PATH=$HOME/gate/bin:$PATH "$script" --free; echo $?)"; }
held() { local fds=() f fd; for f in "$@"; do exec {fd}> "$HOME/gate/$f"; flock "$fd"; fds+=("$fd"); done; now; for fd in "${fds[@]}"; do exec {fd}>&-; done; }
# Four more places, only for the small ones in line: both others are taken here, and the check waits at most 4 s.
third() { # <command> [free lane] → its own exit code, or 124 when it was still waiting
  printf '#!/usr/bin/env bash\nflock -n "$HOME/gate/lock-3" true && echo free > "$HOME/lane-3"; exit 0\n' > "$HOME/gate/bin/pnpm"; chmod +x "$HOME/gate/bin/pnpm"
  exec 5> "$HOME/gate/lock" 6> "$HOME/gate/lock-2"; flock 5; flock 6; [ -z "${2:-}" ] || exec 6>&-
  timeout -k 5 4 "$script" 0 gate/heads/lane-a "$(printf %s "$1" | base64 -w0)" > "$HOME/s.out" 2>&1 5>&- 6>&-; echo $?
  exec 5>&- 6>&-
}
one='pnpm exec vitest run a.test.ts'
runs() { # <unit> <MB in use> <cap in GB>
  mkdir -p "$HOME/scopes/hasznoserver-$1"; printf 'anon %s\nfile 9999999999\n' $(($2 * 1048576)) > "$HOME/scopes/hasznoserver-$1/memory.stat"
  echo $(($3 * 1073741824)) > "$HOME/scopes/hasznoserver-$1/memory.max"
}
two() { runs check-1.scope "$1" 6; runs check-2.scope "$2" 6; }
home 6200; two 4000 4000; ok 'small: beside two others, with a cap of its own' "$(third "$one") $(grep -c MemoryMax=5G "$HOME/units")" '0 1'
home 6200; two 4000 4000; ok 'not small: waits for one of the two places' "$(third 'pnpm run build')" 124
home 5000; two 4000 4000; ok 'small: not without room' "$(third "$one")" 124
home 7000; two 4000 100; ok 'small: leaves room for one that has only started' "$(third "$one")" 124
home 6200; exec 8> "$HOME/gate/lock-3"; flock 8; ok 'small: beside another small one' "$(third "$one" 8>&-)" 0
exec 7> "$HOME/gate/lock-4" 4> "$HOME/gate/lock-5" 3> "$HOME/gate/lock-6"; flock 7; flock 4; flock 3
rm -rf "$HOME/gate/results"; ok 'small: four at most' "$(third "$one" 8>&- 7>&- 4>&- 3>&-)" 124; exec 8>&- 7>&- 4>&- 3>&-
home 6200; runs check-3.scope 100 5; ok 'small: room for one that has only started, up to 3 GB' "$(third "$one")" 0
home 6000; runs check-3.scope 100 5; ok 'small: not with less' "$(third "$one")" 124
home 9000; printf '#!/usr/bin/env bash\n%s\n' "$busy" > "$HOME/gate/bin/pnpm"; chmod +x "$HOME/gate/bin/pnpm"
exec 5> "$HOME/gate/lock" 6> "$HOME/gate/lock-2"; flock 5; flock 6
for d in lane-a lane-b lane-c; do timeout 20 "$script" 0 "gate/heads/$d" "$(printf %s "$one" | base64 -w0)" > "$HOME/$d.out" 2>&1 5>&- 6>&- & sleep 0.2; done; wait; exec 5>&- 6>&-
ok 'small: three at once beside two others' "$(most) $(wc -l < "$HOME/seen")" '3 3'
home 6200; mkdir -p "$HOME/gate/queue"; exec 8> "$HOME/gate/queue/.settle"; flock 8; ok 'small: not while another start settles' "$(third "$one" 8>&-)" 124; exec 8>&-
home 6200; third "$one" > /dev/null; rm -rf "$HOME/gate/results" # a check that could not wait has just started: its use of memory is not to be seen yet
GATE_SETTLE=9 REMOTE_CHECK_NOWAIT=1 "$script" 0 gate/heads/lane-b "$(printf 'sleep 5' | base64 -w0)" > /dev/null 2>&1 & sleep 1.5
timeout -k 5 2 "$script" 0 gate/heads/lane-a "$(printf %s "$one" | base64 -w0)" > /dev/null 2>&1; rc=$?; wait
ok 'small: not while a start without waiting settles' "$rc" 124
quick() { REMOTE_CHECK_NOWAIT=1 timeout 5 "$script" 0 gate/heads/lane-a "$(printf 'bash a.test.sh' | base64 -w0)" 2>&1 | grep -o 'exit=.*'; }
lane_a() { home "$1"; ( cd "$HOME/gate/heads/lane-a" && echo 'exit 0' > a.test.sh && git add -A && git -c user.name=t -c user.email=t@t commit -qm q ); }
lane_a 6200; mkdir -p "$HOME/gate/queue"; exec 8> "$HOME/gate/queue/.settle"; flock 8; ok 'quick: not while another start settles' "$(quick 8>&-)" 'exit=75'; exec 8>&-
lane_a 5200; runs check-3.scope 100 5; ok 'quick: beside a small one that has only started' "$(quick)" 'exit=0'
lane_a 4900; runs check-3.scope 100 5; ok 'quick: leaves room for it' "$(quick)" 'exit=75'
rm "$HOME/scopes/hasznoserver-check-3.scope/memory.max"; exec 8> "$HOME/gate/lock-3"; flock 8; ok 'quick: not beside a small one of unknown size' "$(quick 8>&-)" 'exit=75'; exec 8>&-
for c in 'pnpm -r typecheck' 'pnpm typecheck' 'pnpm run typecheck' 'pnpm -C . typecheck' 'pnpm --filter . typecheck' 'cd web || pnpm typecheck' 'cd web; pnpm typecheck' 'pnpm exec vitest run a.test.ts || cd web && pnpm typecheck'; do
  home 6200; mkdir "$HOME/gate/heads/lane-a/web"; ok "small: both type checks at once are too big: $c" "$(third "$c")" 124
done
for c in 'pnpm --filter api typecheck' 'pnpm -C web typecheck' 'cd web && pnpm typecheck' '(cd web && pnpm typecheck) && (cd web && pnpm typecheck)'; do home 6200; mkdir "$HOME/gate/heads/lane-a/web"; ok "small: $c" "$(third "$c")" 0; done
# Not only the smallest: whatever names what it tests, also with a loop of its own around it.
for c in 'cd web && pnpm exec vitest run src/components src/i18n' 'cd api && pnpm exec vitest run --maxWorkers=2 test/a.test.ts 2>&1' \
  'r=0; (cd api && pnpm exec vitest run test/a.test.ts) || r=1; (cd web && pnpm exec vitest run src/lib) || r=1; exit $r' \
  'pnpm --filter api exec tsc --noEmit; a=$?; (cd web && pnpm exec tsc -b --noEmit); exit $a' 'pnpm exec vitest run test/unit/example.test.ts'; do
  home 6200; mkdir "$HOME/gate/heads/lane-a/web" "$HOME/gate/heads/lane-a/api"; ok "targeted: $c" "$(third "$c")" 0
done
for c in 'pnpm gate' '(cd api && pnpm typecheck) && pnpm typecheck' 'cd web && pnpm exec vitest run src/lib && pnpm run build' 'pnpm --filter api test' 'cd api && pnpm exec vitest run' \
  'cd api && pnpm exec vitest run 2>&1' 'cd api && pnpm exec vitest run test/a.test.ts & pnpm --filter api typecheck; wait' \
  'cd api && pnpm exec vitest run test/a.test.ts && pnpm exec vitest run' 'pnpm -r typecheck && cd web && pnpm exec vitest run src/lib' 'bash scripts/x.sh' 'exit 0' \
  'cd web && pnpm exec vitest run src/' 'cd web && pnpm exec vitest run src' 'cd api && pnpm exec vitest run -t login' 'cd api && pnpm exec vitest run --reporter dot'; do
  home 6200; ok "not targeted: $c" "$(third "$c")" 124
done
# The gate of the same head waits in line and holds the shared copy: a targeted check has its own.
home 6200; two 4000 4000; git clone -q --bare "$HOME/gate/heads/lane-a" "$HOME/gate/repo.git"
git -C "$HOME/gate/repo.git" rev-parse HEAD > "$HOME/gate/heads/lane-a/.ready"; git -C "$HOME/gate/repo.git" rev-parse HEAD > "$HOME/gate/heads/lane-a/.base"; exec 8< "$HOME/gate/heads/lane-a"; flock 8
ok 'targeted: does not wait for a check of the same head' "$(third "$one" 8<&-) $(grep -c 'same head' "$HOME/s.out")" '0 0'; exec 8<&-
ok 'targeted: its copy knows origin/main' "$(cat "$HOME"/gate/heads/lane-a-small-*/.base)" "$(git -C "$HOME/gate/repo.git" rev-parse HEAD)"
rm -rf "$HOME/gate/results"; exec 8< "$(echo "$HOME"/gate/heads/lane-a-small-*)"; flock 8
REMOTE_CHECK_NOWAIT=1 timeout 5 "$script" 0 gate/heads/lane-a "$(printf %s "$one" | base64 -w0)" > "$HOME/n.out" 2>&1 8<&-; exec 8<&-
ok 'targeted, no wait: the same check runs already' "$(grep -o 'exit=.*' "$HOME/n.out")" 'exit=75'
printf '#!/usr/bin/env bash\necho "$PWD" >> "$HOME/copies"\n%s\n' "$busy" > "$HOME/gate/bin/pnpm"
exec 5> "$HOME/gate/lock" 6> "$HOME/gate/lock-2"; flock 5; flock 6
for name in b c; do
  timeout 15 "$script" 0 gate/heads/lane-a "$(printf 'pnpm exec vitest run %s.test.ts' "$name" | base64 -w0)" > "$HOME/$name.out" 2>&1 5>&- 6>&- &
  sleep 0.3
done
wait; exec 5>&- 6>&-
ok 'different targets on one commit run together in separate copies' "$(most) $(sort -u "$HOME/copies" | wc -l)" '2 2'
home 6200; rmdir "$HOME/scopes"; ok 'small: not when the use of memory is unknown' "$(third "$one")" 124
# A full check beside one full and one targeted check: only with room for what those two still grow to.
beside() { exec 8> "$HOME/gate/lock-5"; flock 8; held "$@" 8>&-; exec 8>&-; }
home 9000; runs check-1.scope 4000 6; runs check-3.scope 500 5; ok 'full: not beside two that will still grow' "$(beside lock)" 'exit=75 75'
home 9000; runs check-3.scope 200 5; ok 'full: alone with a small one that will still grow' "$(beside)" 'exit=75 75'
home 9000; runs check-3.scope 2900 5; ok 'full: alone with a small one that has grown' "$(beside)" 'exit=4 0'
home 9000; runs check-1.scope 4000 6; runs check-3.scope 500 5
ok 'full: beside the same one without a third' "$(held lock)" 'exit=4 0'
home 9000; runs check-1.scope 6000 6; runs check-3.scope 5000 5; ok 'full: beside two that have grown' "$(beside lock)" 'exit=4 0'
# With one of the two places free, the first in line comes first, unless it lacks the memory anyway.
home 9000; ok 'small and first: takes the free place' "$(third "$one" free) $(cat "$HOME/lane-3")" '0 free'
behind() { # an old big check is first in line (its client is this test), then a small one asks
  mkdir -p "$HOME/gate/queue"; exec 3> "$HOME/gate/queue/1000000000000000000.t"; printf '%s\n' 1 key '' 0 gate/heads/lane-b what '' >&3; flock 3
  third "$one" free 3>&-; exec 3>&-
}
home 9000; ok 'small: leaves the free place and its memory to the first in line' "$(behind)" 124
home 6000; ok 'small: goes when the first in line cannot' "$(behind)" 0
exit $fail
