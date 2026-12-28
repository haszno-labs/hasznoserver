#!/usr/bin/env bash
# bash test/ready.test.sh — `--ready` goes ahead in line, and only when it is honest. Throwaway HOME, and
# a fake ssh that runs the "remote" command here: nothing reaches the server.
set -uo pipefail
export HASZNOSERVER_SSH=test@server
# Run through remote-check.sh, this file would inherit its settings.
unset REMOTE_CHECK_SESSION CLAUDE_CODE_SESSION_ID REMOTE_CHECK_BRANCH REMOTE_CHECK_COMMITTED REMOTE_CHECK_FRESH REMOTE_CHECK_NOWAIT REMOTE_CHECK_PRIORITY REMOTE_CHECK_READY REMOTE_CHECK_NOWAIT
here=$(cd "$(dirname "$0")/../lib" && pwd)
script=$here/remote-check-run.sh
tmp=$(mktemp -d) || exit 1
asked= # process groups of the checks left waiting in line
trap 'for g in $asked; do kill -- "-$g" 2>/dev/null; done; rm -rf "${tmp:?}"' EXIT
fail=0
ok() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got [$2], expected [$3]"; fail=1; fi; }
home() { # a new HOME with installed copies and both places taken (fd 4 and 5), so every check waits
  HOME=$(mktemp -d "$tmp/home.XXXX"); export HOME; mkdir -p "$HOME/gate/bin" "$HOME/gate/heads" "$HOME/gate/queue"
  printf '#!/usr/bin/env bash\nwhile [ "$1" != choom ]; do shift; done\nexec "$@"\n' > "$HOME/gate/bin/systemd-run"
  printf '#!/usr/bin/env bash\nprintf "Avail\\n50G\\n"\n' > "$HOME/gate/bin/df"
  chmod +x "$HOME/gate/bin/"*
  echo "MemAvailable: 5120000 kB" > "$HOME/meminfo"; echo 'oom_kill 0' > "$HOME/events"
  export GATE_MEMINFO=$HOME/meminfo GATE_EVENTS=$HOME/events GATE_POLL=0.1 GATE_SETTLE=0 GATE_SCOPES=$HOME/scopes
  for d in head-a head-b head-c; do
    mkdir "$HOME/gate/heads/$d"; ( cd "$HOME/gate/heads/$d" && git init -q && touch .installed .ready && git add -A && git -c user.name=t -c user.email=t@t commit -qm t )
  done
  exec 4> "$HOME/gate/lock" 5> "$HOME/gate/lock-2"; flock 4; flock 5
}
b64() { printf %s "$1" | base64 -w0; }
ask() { # <name> <head> <ready 0|1> [branch] [commit time] [command]
  REMOTE_CHECK_READY=$3 REMOTE_CHECK_BRANCH=${4:-} REMOTE_CHECK_COMMITTED=${5:-0} setsid timeout 30 "$script" 0 "gate/heads/$2" \
    "$(b64 "${6:-echo $1 >> \$HOME/order}")" < /dev/null > "$HOME/$1.out" 2>&1 4>&- 5>&- &
  last=$!; asked+=" $last"; sleep 0.6
}
# Too little memory for two: one at a time, in the order of the line.
go() { exec 4>&- 5>&-; wait; }
order() { paste -sd' ' "$HOME/order" 2>/dev/null; }
# <seconds> then as `ask`: a check that has waited that much longer. Its ticket is renamed while its client is away,
# then the same check is asked again and takes it.
aged() {
  local s=$1 t n; shift; ask "$@"; kill -HUP -- "-$last"; wait "$last" 2>/dev/null
  t=$(grep -lx "gate/heads/$2" "$HOME"/gate/queue/*.t); n=${t##*/}; mv "$t" "$HOME/gate/queue/$((${n%.t} - s * 1000000000)).t"
  ask "$@"
}

home; ask a head-a 0; ask b head-b 1; go
ok 'ready goes before an older normal check' "$(order)" 'b a'
home; aged 3700 a head-a 0; ask b head-b 1; go
ok 'a check that has waited over an hour longer goes first' "$(order)" 'a b'
heads() { for t in "$HOME"/gate/queue/*.t; do sed -n '5s/.*\///p' "$t"; done | paste -sd' '; }
home; ask a head-a 1; t=$(sed -n 11p "$HOME"/gate/queue/*.t); go
ok 'the ticket knows when it was asked, not an hour earlier' "$(($(date +%s) - t / 1000000000 < 30))" 1
home; ask a head-a 1 br 100 'echo x >> $HOME/order'; kill -HUP -- "-$last"; wait "$last" 2>/dev/null; sed -i 11s/.*/777/ "$HOME"/gate/queue/*.t
ask a head-a 1 br 100 'echo x >> $HOME/order'
ok 'asked again it still knows the first time' "$(sed -n 11p "$HOME"/gate/queue/*.t)" 777
ask c head-c 1 br 200 'echo x >> $HOME/order'
ok 'and so does the newer commit that takes its place' "$(heads) $(cat "$HOME"/gate/queue/*.t | sed -n 11p)" 'head-c 777'; go
home; ask a head-a 1; ask b head-b 1; go
ok 'two ready checks keep their order' "$(order)" 'a b'
home; ask a head-a 0; ask b head-b 0 br 100 'echo x >> $HOME/order'; ask c head-c 1 br 200 'echo x >> $HOME/order'; go
ok 'a ready newer commit goes before those ahead of the old one' "$(order)" 'x a'
home; aged 7200 a head-a 0 br 100 'echo x >> $HOME/order'; aged 5400 b head-b 0; ask c head-c 1 br 200 'echo x >> $HOME/order'; go
ok 'and keeps the older place when that is earlier' "$(order)" 'x b'
home; ask a head-a 0; ask b head-b 0; go
ok 'the place in line is said once' "$(grep -c 'in line' "$HOME/b.out") $(grep -c 'number 2 in line' "$HOME/b.out")" '1 1'
# A window that waits for one check goes before the further checks of another.
home; REMOTE_CHECK_SESSION=w1 ask a head-a 0; REMOTE_CHECK_SESSION=w1 ask b head-b 0; REMOTE_CHECK_SESSION=w2 ask c head-c 0
ok 'a second check of a window stands further back' "$(heads)" 'head-a head-c head-b'
g_a=$(echo "$asked" | awk '{ print $(NF - 2) }'); kill -HUP -- "-$g_a"; sleep 1
ok 'and gets its place back when it is the only one left' "$(heads)" 'head-a head-b head-c'
go; ok 'both still run' "$(order)" 'b c'
home; REMOTE_CHECK_SESSION=w1 ask a head-a 0; REMOTE_CHECK_SESSION=w1 ask b head-b 1; ask c head-c 0; go
ok 'ready stays ahead, also as the second check of a window' "$(order)" 'b a c'
home; REMOTE_CHECK_SESSION=w1 ask a head-a 0; g_a=$last; REMOTE_CHECK_SESSION=w1 ask b head-b 0; REMOTE_CHECK_SESSION=w1 ask d head-b 1; ask c head-c 0
kill -HUP -- "-$g_a"; rm "$(grep -lx gate/heads/head-a "$HOME"/gate/queue/*.t)"; sleep 1
ok 'a check of its window that waits for this one does not hold it back' "$(heads)" 'head-b head-b head-c'; go
home; ask a head-a 0; ask b head-b 0; go
ok 'no window known: the order of arrival' "$(order)" 'a b'
home; REMOTE_CHECK_SESSION=w1 ask a head-a 0; REMOTE_CHECK_SESSION=w1 ask b head-b 0; kill -HUP -- "-$last"; wait "$last" 2>/dev/null
REMOTE_CHECK_SESSION=w1 ask b head-b 0; REMOTE_CHECK_SESSION=w2 ask c head-c 0; go
ok 'asked again it keeps the place further back, and all run' "$(order)" 'a b c'
# Small checks: a fake pnpm notes the last word of what ran.
smalls() { home; printf '#!/usr/bin/env bash\necho "${@: -1}" >> "$HOME/order"\n' > "$HOME/gate/bin/pnpm"; chmod +x "$HOME/gate/bin/pnpm"; }
one='pnpm exec vitest run a.test.ts' types='pnpm exec tsc --noEmit && pnpm exec vitest run b.test.ts'
smalls; ask a head-a 0; ask b head-b 0 '' 0 "$types"; ask c head-c 0 '' 0 "$one"; go
ok 'small ones go before an older big check, without typecheck first' "$(order)" 'a.test.ts --noEmit b.test.ts a'
smalls; ask a head-a 0 '' 0 "$one"; ask b head-b 1; go
ok 'ready goes before a small one' "$(order)" 'b a.test.ts'
smalls; aged 2800 a head-a 0; ask b head-b 0 '' 0 "$one"; go
ok 'a big check that has waited 45 minutes longer goes first' "$(order)" 'a a.test.ts'
smalls; ask a head-a 0 '' 0 "$one"; ok 'the ticket says why' "$(sed -n 7p "$HOME"/gate/queue/*.t)" small; go
eval "$(sed -n '/^small() {$/,/^}$/p' "$script")"
size() { small "$(b64 "$1")"; }
ok 'small: the forms in use' "$(size 'cd api && pnpm exec vitest run test/a.test.ts src/b.test.tsx') $(size 'pnpm --filter api typecheck && cd web && pnpm exec tsc -b --noEmit') $(size 'pnpm -r typecheck')" '45 30 30'
many=$(printf ' t%s.test.ts' {1..13})
ok 'not small: build, gate, folders, whole suites, many files, anything unknown' "$(for c in 'pnpm --filter web build' 'pnpm gate' \
  'cd web && pnpm exec vitest run src/i18n' 'pnpm exec vitest run' "pnpm exec vitest run$many" "$one; pnpm run build" "$one || sleep 9" \
  "$one & sleep 9" "$one \$(sleep 9)" "$one"$'\nsleep 9' 'cd web' ''; do size "$c"; done)" ''
# Ten tickets ahead whose names sort first; nobody holds them, so they only count.
home; touch "$HOME"/gate/queue/0{01..10}.t
ask a head-a 0; rm "$HOME"/gate/queue/0??.t; sleep 0.5; go
ok 'and again when it has moved by ten' "$(grep -c 'number 11 in line' "$HOME/a.out") $(grep -c 'now number 1 in line' "$HOME/a.out")" '1 1'

# The client: what it sends along. The fake ssh notes the command of the check and runs nothing of it.
mkdir "$tmp/ssh" "$tmp/repo" "$tmp/repo/scripts"
cat > "$tmp/ssh/ssh" <<'EOS'
#!/usr/bin/env bash
case "${@: -1}" in *'remote-check-run-'*' gate/heads/'*) echo "${@: -1}" > "$HOME/sent"; echo __remote_check_exit=0 ;; *) cat > /dev/null 2>&1 ;; esac
EOS
chmod +x "$tmp/ssh/ssh"
cp "$here/remote-check.sh" "$script" "$tmp/repo/scripts/"
g() { git -C "$tmp/repo" -c user.name=t -c user.email=t@t "$@"; }
git init -q "$tmp/repo"; g add -A; g commit -qm t; g update-ref refs/remotes/origin/main HEAD # no origin: the fetch fails
client() { rm -f "$HOME/sent"; ( cd "$tmp/repo" && PATH=$tmp/ssh:$PATH scripts/remote-check.sh "$@" ) < /dev/null > "$HOME/out" 2>&1 4>&- 5>&-; }
sent() { grep -c 'REMOTE_CHECK_READY=1 ' "$HOME/sent"; }
said() { grep -c -- "$1" "$HOME/out"; }
home; exec 4>&- 5>&-
client --ready 'pnpm gate'; ok 'ready: the gate of a head that holds origin/main' "$(sent) $(said 'ready ignored') $(said 'while developing')" '1 0 0'
client --db --ready 'pnpm gate --api'; ok 'ready: beside --db, in either order' "$(sent)" 1
REMOTE_CHECK_READY=1 client 'pnpm gate'; ok 'ready: from the environment' "$(sent)" 1
client --ready 'pnpm test'; ok 'not ready: no gate in the command' "$(sent) $(said 'ready ignored')" '0 1'
client 'pnpm gate'; ok 'a gate without --ready gets the hint' "$(sent) $(said 'while developing')" '0 1'
client 'pnpm test'; ok 'another command gets none' "$(said 'while developing')" 0
g update-ref refs/remotes/origin/main "$(g commit-tree -p HEAD -m main "$(g rev-parse 'HEAD^{tree}')")"
client --ready 'pnpm gate'; ok 'not ready: origin/main is not in the head' "$(sent) $(said 'ready ignored')" '0 1'
CLAUDE_CODE_SESSION_ID=0a-b client 'pnpm test'; ok 'the window goes along' "$(grep -c 'REMOTE_CHECK_SESSION=0a-b ' "$HOME/sent")" 1
HASZNOSERVER_SSH= XDG_CONFIG_HOME=$HOME client true
ok 'no server: desktop alternative' "$? $(said 'blue test "<command>"')" '2 1'
exit $fail
