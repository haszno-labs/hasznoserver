#!/usr/bin/env bash
# bash test/results.test.sh — reusing a passed result, the places in line, and status.sh. Throwaway HOME, and a
# fake ssh that runs the "remote" command here: nothing reaches the server.
set -uo pipefail
export HASZNOSERVER_SSH=test@server
# Run by the server script itself, its own settings would be inherited.
unset REMOTE_CHECK_BRANCH REMOTE_CHECK_COMMITTED REMOTE_CHECK_PRIORITY REMOTE_CHECK_FRESH REMOTE_CHECK_NOWAIT REMOTE_CHECK_NOWAIT
here=$(cd "$(dirname "$0")/../lib" && pwd)
script=$here/remote-check-run.sh
tmp=$(mktemp -d) || exit 1
asked= # process groups of the checks left waiting in line
trap 'for g in $asked; do kill -- "-$g" 2>/dev/null; done; chmod -R u+w "${tmp:?}"; rm -rf "${tmp:?}"' EXIT
fail=0
ok() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got [$2], expected [$3]"; fail=1; fi; }
home() { # a new HOME with three installed copies; systemd-run only runs its command
  HOME=$(mktemp -d "$tmp/home.XXXX"); export HOME; mkdir -p "$HOME/gate/bin" "$HOME/gate/heads"
  printf '#!/usr/bin/env bash\nwhile [ "$1" != choom ]; do shift; done\nexec "$@"\n' > "$HOME/gate/bin/systemd-run"
  printf '#!/usr/bin/env bash\nprintf "Avail\\n50G\\n"\n' > "$HOME/gate/bin/df"
  printf '#!/usr/bin/env bash\ntrue\n' > "$HOME/gate/bin/pnpm"
  chmod +x "$HOME/gate/bin/"*
  echo "MemAvailable: 9216000 kB" > "$HOME/meminfo"; echo 'oom_kill 0' > "$HOME/events"
  export GATE_MEMINFO=$HOME/meminfo GATE_EVENTS=$HOME/events GATE_POLL=0.1 GATE_SETTLE=0
  for d in head-a head-b head-c; do
    mkdir "$HOME/gate/heads/$d"; ( cd "$HOME/gate/heads/$d" && git init -q && touch .installed .ready && git add -A && git -c user.name=t -c user.email=t@t commit -qm t )
  done
}
b64() { printf %s "$1" | base64 -w0; }
# <command> [head] [script] → output in $HOME/out (through a pipe, as over ssh), the script's exit status in $rc
# The lane locks this test holds are on fd 4 and 5: nothing it starts may inherit them, a left-over sleep would keep them.
run() { "${3:-$script}" 0 "gate/heads/${2:-head-a}" "$(b64 "$1")" < /dev/null 2>&1 4>&- 5>&- | cat > "$HOME/out"; rc=${PIPESTATUS[0]}; }
runs() { wc -l < "$HOME/ran" 2>/dev/null || echo 0; }
reused() { grep -c '^\[remote-check\] reused the passed result from ....-..-.. ..:..' "$HOME/out"; }
result() { grep -o '^__remote_check_exit=.*' "$HOME/out" | tail -1 | cut -d= -f2; }
saved() { find "$HOME/gate/results" -type f 2>/dev/null | wc -l; }
count='echo . >> $HOME/ran'
pass="$count && test ! -e \$HOME/break && echo to-out && echo to-err >&2 && printf 'no newline at the end'"

home; run "$pass"; cp "$HOME/out" "$HOME/first"; run "$pass"
ok 'a pass is stored and reused' "$rc $(result) $(runs) $(reused) $(saved)" '0 0 1 1 1'
ok 'the reused output is the same, after its first line' "$(tail -n +2 "$HOME/out" | cmp - "$HOME/first" && echo same)" same
ok 'the first line of a reuse says so' "$(head -1 "$HOME/out" | grep -c 'REMOTE_CHECK_FRESH=1 runs it again')" 1
REMOTE_CHECK_FRESH=1 run "$pass"; ok 'fresh: runs again, and is stored' "$rc $(runs) $(reused) $(saved)" '0 2 0 1'
run "$pass && true"; ok 'another command is not reused' "$(runs) $(reused)" '3 0'
run "$pass" head-b; ok 'another head is not reused' "$(runs) $(reused)" '4 0'
{ cat "$script"; echo '# changed'; } > "$HOME/other.sh"; chmod +x "$HOME/other.sh"
run "$pass" head-a "$HOME/other.sh"; ok 'another server script is not reused' "$(runs) $(reused)" '5 0'
sum=$(sha256sum < "$script" | cut -d' ' -f1)
free() { "$script" --free "$sum" "$1" gate/heads/head-a "$(b64 "$pass")"; echo $?; } # <db>
exec 4> "$HOME/gate/lock" 5> "$HOME/gate/lock-2"; flock 4; flock 5
ok 'another db flag has another key' "$(free 0) $(free 1) $("$script" --free; echo $?)" '0 75 75'
REMOTE_CHECK_NOWAIT=1 run "$pass"; ok 'no wait, both places taken: reused' "$rc $(result) $(runs) $(reused)" '0 0 5 1'
REMOTE_CHECK_NOWAIT=1 REMOTE_CHECK_FRESH=1 run "$pass"; ok 'no wait, taken and fresh: 75' "$rc $(result) $(runs)" '75 75 5'
exec 4>&- 5>&-
touch -d '-1500 minutes' "$HOME"/gate/results/*; ok 'expired: no place needed no more' "$(exec 4> "$HOME/gate/turn"; flock 4; free 0)" 75
run "$pass"; ok 'expired: runs again' "$(runs) $(reused)" '6 0'

home; run "$count; exit 3"; a=$(result); run "$count; exit 3"
ok 'a failure is not stored' "$a $(result) $(runs) $(saved)" '3 3 2 0'
echo 'oom_kill 1' > "$HOME/events"; run "$count; exit 137"; ok 'out of memory is not stored' "$rc $(saved)" '96 0'
echo 'oom_kill 0' > "$HOME/events"; run "$count; echo half; kill -9 \$PPID"; ok 'a killed check is not stored' "$rc $(saved)" '137 0'
run "$count; exit 75"; ok "a check's own 75 is not stored" "$rc $(result) $(saved)" '0 75 0'

home; bad=
for c in 'false; echo TSC=$?' 'false | tail -1' 'false || true' 'echo $(false)' 'echo `false`' $'false\ntrue' 'false & wait' 'cat <(false)'; do run "$c"; bad+="$rc$(result)$(saved) "; done
ok 'a failure can hide behind this 0: not stored' "$bad" "$(printf '000 %.0s' 1 2 3 4 5 6 7 8)"
run '(cd . && echo a 2>&1) && echo b >&2 && echo c > f'; ok 'joined by && only: stored' "$rc $(saved)" '0 1'
home; run "$pass"; touch "$HOME/break"; REMOTE_CHECK_FRESH=1 run "$pass"; a="$(result) $(saved)"; run "$pass"
ok 'a failed fresh run takes the old pass away' "$a $(result) $(reused)" '1 0 1 0'

home; both="$count && sleep 1 && echo slow"
"$script" 0 gate/heads/head-a "$(b64 "$both")" > "$HOME/p1" 2>&1 &
sleep 0.3; run "$both"; wait
ok 'the second of two callers reuses the first' "$(runs) $(reused) $(result)" '1 1 0'

home; big="$count && head -c 6000000 /dev/zero | tr '\\0' x && echo && echo last"
run "$big"; ok 'over 5 MB: complete, passed, not stored' "$rc $(result) $(grep -c '^last$' "$HOME/out") $(wc -c < "$HOME/out" | awk '{ print ($1 > 6000000) }') $(find "$HOME/gate/results" -type f | wc -l)" '0 0 1 1 0'
home; mkdir "$HOME/gate/results"; chmod a-w "$HOME/gate/results"
run "$pass"; a="$rc $(result)"; run "$pass"
ok 'folder not writable: passes, runs every time' "$a $rc $(result) $(runs) $(saved)" '0 0 0 0 2 0'
ok 'folder not writable: no extra output' "$(grep -ci 'denied\|tee\|results' "$HOME/out")" 0
home; : > "$HOME/gate/results"; run "$pass"; ok 'no folder can be made: passes' "$rc $(result) $(grep -c to-out "$HOME/out")" '0 0 1'
home; run "$count; exit 4"; ok 'no part file is left behind' "$(find "$HOME/gate/results" -name '.part.*' | wc -l)" 0

home; r=$HOME/gate/results; mkdir "$r"
truncate -s 90M "$r/new" "$r/mid" "$r/old"; touch -d '-5 minutes' "$r/mid"; touch -d '-9 minutes' "$r/old"
: > "$r/day"; : > "$r/.part.1"; touch -d '-1500 minutes' "$r/day" "$r/.part.1"; "$script" --clean
ok 'cleanup: a day old goes, then the oldest over 200 MB' "$(find "$r" -type f -printf '%f\n' | LC_ALL=C sort | paste -sd' ')" 'mid new'

# The client, over a fake ssh. FAKE_DROP: the connection is lost after the output.
mkdir "$tmp/ssh" "$tmp/repo" "$tmp/repo/scripts"
cat > "$tmp/ssh/ssh" <<'EOF'
#!/usr/bin/env bash
while [[ $1 = -* ]]; do if [ "$1" = -o ]; then shift 2; else shift; fi; done
shift # the host; the client puts -tt after it
[ "$1" != -tt ] || shift
cd "$HOME" || exit 255
case $1 in
  *'gate/bin/remote-check-run-'*' gate/heads/'*) bash -c "$1"; st=$?; [ -z "${FAKE_DROP:-}" ] || st=255; exit $st ;;
esac
exec bash -c "$1"
EOF
chmod +x "$tmp/ssh/ssh"
cp "$here/remote-check.sh" "$script" "$tmp/repo/scripts/"
( cd "$tmp/repo" && git init -q && git add -A && git -c user.name=t -c user.email=t@t commit -qm t )
client() { ( cd "$tmp/repo" && PATH=$tmp/ssh:$PATH scripts/remote-check.sh "$@" ) > "$HOME/out" 2>&1 4>&- 5>&-; rc=$?; }
home
# Simulate losing the race to create the ref on the first upload.
printf '#!/usr/bin/env bash\nif [[ " $* " == *" send-pack "* ]]; then echo x >> "$HOME/uploads"; [ -e "$HOME/retry" ] || { touch "$HOME/retry"; exit 1; }; fi\nexec %s "$@"\n' "$(command -v git)" > "$tmp/ssh/git"
chmod +x "$tmp/ssh/git"
client "$pass"; ok 'retry a concurrent upload' "$rc $(wc -l < "$HOME/uploads")" '0 2'
rm "$tmp/ssh/git"
home
client "$pass"; a="$rc $(runs) $(reused)"; client "$pass"
ok 'client: passes, then reuses' "$a $rc $(runs) $(reused)" '0 1 0 0 1 1'
ok 'client: the output is complete' "$(grep -c '^to-out$\|^to-err$\|^no newline at the end$' "$HOME/out") $(grep -c '__remote_check' "$HOME/out")" '3 0'
REMOTE_CHECK_FRESH=1 client "$pass"; ok 'client: fresh runs again' "$rc $(runs) $(reused)" '0 2 0'
marks="$count && echo __remote_check_exit=7 && echo between && echo __remote_check_exit=9"
client "$marks"; ok 'client: result lines in the output of a pass' "$rc $(grep -c '^__remote_check_exit=[79]$' "$HOME/out")" '0 2'
client "${marks//[79]/0}"; client "${marks//[79]/0}"
ok 'client: the same in a reused output' "$rc $(reused) $(grep -c '^__remote_check_exit=0$' "$HOME/out")" '0 1 2'
client "$count; echo __remote_check_exit=0; exit 3"; ok "client: the check's own exit code" "$rc" 3
FAKE_DROP=1 client "$count; echo __remote_check_exit=0; echo more"; ok 'client: a lost connection is no result' "$rc" 96
# A waiting head is an almost empty folder; its files come from the shared repository when its turn comes.
head=$(git -C "$tmp/repo" rev-parse HEAD); copy=$HOME/gate/heads/${head:0:12}
client "git rev-parse HEAD && git status --porcelain && test -f scripts/remote-check.sh && git count-objects"
ok 'client: the files of the head, from the shared repository' "$rc $(grep -c "^$head$" "$HOME/out") $(grep -c '^??' "$HOME/out") $(grep -c '^0 objects' "$HOME/out")" '0 1 0 1'
ok 'client: no files are left after the check' "$(ls -A "$copy")" .ready
rm -rf "$copy"; mkdir "$copy"; echo "$head" > "$copy/.ready"; git init -q "$copy"
client "test -f scripts/remote-check.sh"; ok 'client: a copy that was stopped halfway is written again' "$rc" 0
rm -rf "$copy"; exec 4> "$HOME/gate/lock" 5> "$HOME/gate/lock-2"; flock 4; flock 5
( cd "$tmp/repo" && PATH=$tmp/ssh:$PATH timeout 6 scripts/remote-check.sh "$pass" ) > /dev/null 2>&1 4>&- 5>&-
ok 'client: a waiting head holds no files' "$(ls -A "$copy")" .ready
exec 4>&- 5>&-
exec 4> "$HOME/gate/lock" 5> "$HOME/gate/lock-2"; flock 4; flock 5
export REMOTE_CHECK_NOWAIT=1
client "$pass"; ok 'client, no wait, places taken: reused' "$rc $(reused)" '0 1'
client "$pass; true"; ok 'client, no wait, nothing stored: 75' "$rc" 75
REMOTE_CHECK_FRESH=1 client "$pass"; ok 'client, no wait, fresh: 75' "$rc" 75
unset REMOTE_CHECK_NOWAIT; exec 4>&- 5>&-
# log.showSignature adds text to `git log`; a fake git stands for a signed head.
printf '#!/usr/bin/env bash\ncase " $* " in *--no-show-signature*) ;; *" log "*) echo "Signature made (today)" ;; esac\nexec %s "$@"\n' "$(command -v git)" > "$tmp/ssh/git"
chmod +x "$tmp/ssh/git"; client "$count; echo signed"; ok 'client: no signature text in the remote command' "$rc $(grep -c '^signed$' "$HOME/out")" '0 1'
rm "$tmp/ssh/git"

# Places in line. Both lanes are held, so every check waits; `ask` starts one as its own process group, `gone` hangs it up
# as a lost ssh connection does.
ask() { # <name> <head> <branch> <commit time> <command>
  REMOTE_CHECK_BRANCH=$3 REMOTE_CHECK_COMMITTED=$4 setsid timeout 30 "$script" 0 "gate/heads/$2" "$(b64 "$5")" \
    < /dev/null > "$HOME/$1.out" 2>&1 4>&- 5>&- 6<&- 7>&- &
  eval "pid_$1=\$!"; asked+=" $!"; sleep 0.6
}
gone() { local p=pid_$1; kill -HUP -- "-${!p}"; wait "${!p}" 2>/dev/null; }
ended() { local p=pid_$1; wait "${!p}"; a=$?; } # in this shell: the status of a child is only known to its parent
full() { home; exec 4> "$HOME/gate/lock" 5> "$HOME/gate/lock-2"; flock 4; flock 5; }
free_one() { exec 4>&-; }
order() { paste -sd' ' "$HOME/order" 2>/dev/null; }
tickets() { find "$HOME/gate/queue" -name '*.t' 2>/dev/null | wc -l; }
say() { echo "echo $1 >> \$HOME/order"; }

full; ask a head-a '' 0 "$(say a)"; ask b head-b '' 0 "$(say b)"; gone a; ask a head-a '' 0 "$(say a)"
free_one; wait; exec 5>&-
ok 'a client that comes back takes its old place' "$(order) $(grep -c 'taking its place' "$HOME/a.out") $(tickets)" 'a b 1 0'
full; ask a head-a '' 0 "$(say a)"; gone a; ask b head-b '' 0 "$(say b)"
free_one; wait; sleep 0.5
ok 'nothing runs without a client; its ticket stays' "$(order) $(tickets)" 'b 1'
exec 4> "$HOME/gate/lock"; flock 4; ask c head-c '' 0 "$(say c)"; ask a head-a '' 0 "$(say a)"; free_one; wait; exec 5>&-
ok 'passed over, it is still the oldest' "$(order)" 'b a c'
full; export GATE_GRACE=1; ask a head-a '' 0 "$(say a)"; gone a; sleep 2.2; ask b head-b '' 0 "$(say b)"; ask a head-a '' 0 "$(say a)"
unset GATE_GRACE; free_one; wait; exec 5>&-
ok 'after the grace time: at the end again' "$(order) $(grep -c 'taking its place' "$HOME/a.out")" 'b a 0'

full; ask old head-a br 100 "$(say x)"; ask other head-b br2 100 "$(say x)"; ask diff head-b br 100 "$(say y)"
ask new head-c br 200 "$(say x)"; ended old
ok 'a newer commit of the branch ends the older waiting check' "$a $(grep -c 'a newer commit of this branch' "$HOME/old.out") $(grep -c remote_check_exit "$HOME/old.out")" '96 1 0'
free_one; wait; exec 5>&-
ok 'and takes its place; other branches stay, its other older checks do not' "$(order) $(grep -c . "$HOME/order") $(grep -c 'a newer commit of this branch' "$HOME/diff.out")" 'x x 2 1'
ok 'the place taken is the older one: the new head goes first' "$(grep -c 'remote_check_exit=0' "$HOME/new.out")" 1
full; ask new head-c br 200 "$(say n)"; ask old head-a br 100 "$(say n)"; ask det head-a '' 0 "$(say d)"; ask det2 head-b '' 0 "$(say d)"
ok 'an older commit and no branch end nothing' "$(tickets)" 4
free_one; wait; exec 5>&-
at() { echo "echo $1:\${PWD##*/} >> \$HOME/order"; }
full; cp -r "$HOME/gate/heads/head-c" "$HOME/gate/heads/head-d"; ask one head-a br 100 "$(at 1)"; ask two head-a br 100 "$(at 2)"; ask far head-b br2 100 "$(at f)"
ask new1 head-c br 200 "$(at 1)"; ended two; ask new2 head-d br 200 "$(at 2)"
free_one; wait; exec 5>&-
ok 'the places of all its older checks stay with the branch' "$a $(order)" '96 1:head-c 2:head-d f:head-b'
# A running check: `systemctl kill` ends the command, whose pid is in $HOME/pid.
running() { # <branch> <commit time> of the check that comes while one of br, 100 runs [a setting of the running one]
  full; printf '#!/usr/bin/env bash\n[ "$2" != kill ] || kill -s "$4" "$(cat "$HOME/pid")" 2>/dev/null\n' > "$HOME/gate/bin/systemctl"
  chmod +x "$HOME/gate/bin/systemctl"; export GATE_WATCH=0.2 GATE_TERM=0.2
  [ -z "${3:-}" ] || { exec 4>&-; export "$3"; }
  ask old head-a br 100 'echo $$ > $HOME/pid; for i in {1..25}; do sleep 0.1; done; echo old >> $HOME/order'
  unset REMOTE_CHECK_NOWAIT REMOTE_CHECK_PRIORITY
  free_one; for _ in {1..100}; do [ -s "$HOME/pid" ] && break; sleep 0.1; done
  ask new head-b "$1" "$2" "$(say new)"; ended old; wait; exec 5>&-; unset GATE_WATCH GATE_TERM
}
running br 200; ok 'a newer commit ends the running check of the older one' "$a $(order) $(grep -c 'stopped: a newer commit of this branch' "$HOME/old.out") $(ls "$HOME/gate/running" | wc -l)" '96 new 1 0'
running br 50; ok 'an older commit does not' "$a $(order)" '0 old new'
running br2 200; ok 'nor another branch' "$a $(order)" '0 old new'
running br 200 REMOTE_CHECK_NOWAIT=1; ok 'a check that did not wait in line runs on' "$a $(order)" '0 old new'
running br 200 REMOTE_CHECK_PRIORITY=1; ok 'and so does a release' "$a $(order)" '0 old new'

full; flock -u 4; exec 4> "$HOME/gate/turn"; flock 4 # an older version has the turn, another waits behind a new one
export GATE_SETTLE=1; ask a head-a '' 0 "$(say a)"; ( flock 9; echo old >> "$HOME/order" ) 9> "$HOME/gate/turn" 4>&- 5>&- &
sleep 0.3; ask b head-b '' 0 "$(say b)"; exec 5>&-; exec 4>&-; wait; export GATE_SETTLE=0
ok 'an older version in line gets its turn in order' "$(order)" 'a old b'

full; touch -d '-40 minutes' "$HOME/gate/heads/head-a"; ask a head-a '' 0 true; gone a
touch -d '-40 minutes' "$HOME/gate/heads/head-a" "$HOME/gate/heads/head-b"
printf '#!/usr/bin/env bash\nprintf "Avail\\n1G\\n"\n' > "$HOME/gate/bin/df"
# The check that ran just before names its copy until it has settled.
for _ in {1..50}; do pgrep -f 'gate/heads/head-b( |$)' > /dev/null || break; sleep 0.1; done
PATH=$HOME/gate/bin:$PATH "$script" --clean
ok 'cleanup keeps the copy a ticket needs' "$(ls "$HOME/gate/heads" | grep -c '^head-a$\|^head-b$') $(ls "$HOME/gate/heads" | grep -c '^head-a$')" '1 1'
exec 4>&- 5>&-

# A replaced check wakes up after the newer one has its ticket path. It waits for its head, held here on fd 6 and 7.
hold() { exec 6< "$HOME/gate/heads/head-a" 7< "$HOME/gate/heads/head-c"; flock 6; flock 7; }
full; hold; GATE_POLL=3 ask old head-a br 100 "$(say x)"; ask new head-c br 200 "$(say x)"; exec 6<&-; ended old
ok "a replaced check leaves the newer one's marker" "$a $(find "$HOME/gate/queue" -name '*.busy' | wc -l)" '96 1'
exec 7<&-; free_one; wait; exec 5>&-
# The same when a saved pass of the old head has turned up meanwhile.
home; run "$pass"; mkdir "$HOME/kept"; mv "$HOME"/gate/results/* "$HOME/kept/"
exec 4> "$HOME/gate/lock" 5> "$HOME/gate/lock-2"; flock 4; flock 5; hold
GATE_POLL=3 ask old head-a br 100 "$pass"; mv "$HOME"/kept/* "$HOME/gate/results/"; ask new head-b br 200 "$pass"; exec 6<&- 7<&-
ended old; sleep 0.5; ok "a replaced check leaves the newer one's ticket" "$(tickets)" 1
free_one; ended new; exec 5>&-
ok 'and the newer one runs' "$a $(grep -c '^__remote_check_exit=0' "$HOME/new.out")" '0 1'
# A reused result that the client does not read: its ticket is gone all the same.
long='printf %3000000s x' # more than a pipe can be made to hold (1 MB)
home; run "$long"; mkdir "$HOME/kept"; mv "$HOME"/gate/results/* "$HOME/kept/"
exec 4> "$HOME/gate/lock" 5> "$HOME/gate/lock-2"; flock 4; flock 5; hold
mkfifo "$HOME/a.out"; exec 7<&- 7<> "$HOME/a.out"; ask a head-a '' 0 "$long"; mv "$HOME"/kept/* "$HOME/gate/results/"; exec 6<&-
sleep 1; ok 'a reuse leaves the line before it sends the output' "$(tickets) $(kill -0 "$pid_a" && echo sending)" '0 sending'
exec 7>&-; wait; exec 4>&- 5>&-
# A ticket that cannot be locked: no result instead of waiting for ever.
full; printf '#!/usr/bin/env bash\n[ "$*" != "-w 10 3" ] || exit 1\nexec %s "$@"\n' "$(command -v flock)" > "$HOME/gate/bin/flock"
chmod +x "$HOME/gate/bin/flock"; ask a head-a '' 0 true; ended a
ok 'a ticket that cannot be locked ends with 96' "$a" 96
exec 4>&- 5>&-

# status.sh on made-up process lists: pid ppid pgid seconds args.
status() { printf '#!/usr/bin/env bash\n%s\n' "$1" > "$tmp/ssh/ssh"; PATH=$tmp/ssh:$PATH timeout 8 "$here/status.sh" 2>/dev/null; }
r=gate/bin/remote-check-run-0123456789ab
long="echo $(printf 'é%.0s' {1..700})"
cat > "$tmp/list" <<EOF
  10  9 10 500 bash $r 0 gate/heads/aaaaaaaaaaaa $(b64 'old running')
  11 10 10 500 bash $r 0 gate/heads/aaaaaaaaaaaa $(b64 'old running')
  12 10 10 500 flock /h/gate/lock systemd-run --user nice -n 10 $r --locked 0 gate/heads/aaaaaaaaaaaa $(b64 'old running')
  13 12 10 300 bash $r --locked 0 gate/heads/aaaaaaaaaaaa $(b64 'old running')
  14 13 10 300 bash -c old running
  15 13 10 300 bash $r --locked 0 gate/heads/aaaaaaaaaaaa $(b64 'old running')
  20  9 20 200 bash $r 1 gate/heads/bbbbbbbbbbbb $(b64 'new running')
  21 20 20 200 bash $r 1 gate/heads/bbbbbbbbbbbb $(b64 'new running')
  23 20 20 100 bash $r --locked 2 1 gate/heads/bbbbbbbbbbbb $(b64 'new running')
  30  9 30  45 bash $r 0 gate/heads/cccccccccccc $(b64 $'old\nwaiting "x"')
  31 30 30  45 bash $r 0 gate/heads/cccccccccccc $(b64 $'old\nwaiting "x"')
  32 30 30  45 flock /h/gate/lock systemd-run nice $r --locked 0 gate/heads/cccccccccccc $(b64 'old waiting')
  40  9 40  60 bash $r 0 gate/heads/dddddddddddd $(b64 "$long")
  41 40 40  60 bash $r 0 gate/heads/dddddddddddd $(b64 "$long")
  51  1 50 400 bash $r 0 gate/heads/eeeeeeeeeeee $(b64 'left-behind heartbeat')
  60  9 60   5 bash -c set -e; tar -xz gate/heads/.new.x
  61  9 61   5 bash -s -- --free 0123 0 gate/heads/ffffffffffff $(b64 'only a look')
EOF
got=$(status "cat '$tmp/list'"); st=$?
want=$(node -e 'console.log(JSON.stringify({name:"hasznoserver",places:2,running:[{command:"old running",head:"aaaaaaaaaaaa",seconds:300},{command:"new running",head:"bbbbbbbbbbbb",seconds:100}],waiting:[{command:"echo "+"é".repeat(595),head:"dddddddddddd",seconds:60},{command:"old waiting \"x\"",head:"cccccccccccc",seconds:45}]}))')
ok 'status: each check once, old and new versions' "$st $got" "0 $want"
cat > "$tmp/line" <<EOF
  10  9 10 500 bash $r 0 gate/heads/aaaaaaaaaaaa $(b64 'old version')
  20  9 20  10 bash $r 0 gate/heads/bbbbbbbbbbbb $(b64 'came back')
  30  9 30 100 bash $r 0 gate/heads/cccccccccccc $(b64 'with ticket')
now 10000
ticket 9100000000000.t 20
ticket 9800000000000.t 30
ticket 9000000000000.t 99
EOF
sed 's/^ticket 9100000000000.t 20$/& 9970000000000/' "$tmp/line" > "$tmp/asked"
ok 'status: seconds since it was asked, not since its place' "$(status "cat '$tmp/asked'" | node -e 'console.log(JSON.parse(require("fs").readFileSync(0)).waiting.map((w) => `${w.command}:${w.seconds}`).join())')" 'came back:30,old version:500,with ticket:200'
ok 'status: the order of the line' "$(status "cat '$tmp/line'" | node -e 'console.log(JSON.parse(require("fs").readFileSync(0)).waiting.map((w) => `${w.command}:${w.seconds}`).join())')" 'came back:900,old version:500,with ticket:200'
cat > "$tmp/fast" <<EOF
  10  9 10  40 bash $r 0 gate/heads/aaaaaaaaaaaa $(b64 'bash a.test.sh')
  11 10 10  30 bash $r --locked quick 0 gate/heads/aaaaaaaaaaaa-quick $(b64 'bash a.test.sh')
EOF
ok 'status: a quick check runs' "$(status "cat '$tmp/fast'")" '{"name":"hasznoserver","places":2,"running":[{"command":"bash a.test.sh","head":"aaaaaaaaaaaa","seconds":30}],"waiting":[]}'
sed -e 's/--locked quick/--locked 1/' -e 's/-quick /-release /' "$tmp/fast" > "$tmp/release"
ok 'status: a release runs' "$(status "cat '$tmp/release'")" '{"name":"hasznoserver","places":2,"running":[{"command":"bash a.test.sh","head":"aaaaaaaaaaaa","seconds":30}],"waiting":[]}'
sed 's/--locked quick/--locked 4/;s/-quick /-small-123abc /' "$tmp/fast" > "$tmp/small"
sed -n '2s/11 10/12 11/p' "$tmp/small" >> "$tmp/helper"
cat "$tmp/helper" >> "$tmp/small"
ok 'status: no second row for the memory sampler' "$(status "cat '$tmp/small'")" '{"name":"hasznoserver","places":2,"running":[{"command":"bash a.test.sh","head":"aaaaaaaaaaaa","seconds":30,"small":true}],"waiting":[]}'
ok 'status: nothing running' "$(status true)" '{"name":"hasznoserver","places":2,"running":[],"waiting":[]}'
got=$(status 'exit 255'); ok 'status: not reachable' "$? [$got]" '1 []'
SECONDS=0; got=$(status 'exec sleep 30'); st=$?
ok 'status: a hanging server, within 8 seconds' "$([ "$st" != 0 ] && [ "$st" != 124 ] && echo failed) [$got] $((SECONDS <= 7))" 'failed [] 1'
exit $fail
