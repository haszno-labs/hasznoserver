#!/usr/bin/env bash
# bash test/hud.test.sh — what `hasznoserver hud` prints for a given state. Nothing reaches a server.
set -uo pipefail
hud=$(cd "$(dirname "$0")/../lib" && pwd)/hud.mjs
tmp=$(mktemp -d) || exit 1; trap 'rm -rf "${tmp:?}"' EXIT
export HOME=$tmp XDG_RUNTIME_DIR=$tmp/run XDG_CONFIG_HOME=$tmp NO_COLOR=1 HASZNOSERVER_SSH=
fail=0
ok() { if [ "$2" = "$3" ]; then echo "ok   $1"; else printf 'FAIL %s: got\n%s\nexpected\n%s\n' "$1" "$2" "$3"; fail=1; fi; }
mkdir -p "$tmp/run/hasznoserver" "$tmp/repo"; git -C "$tmp/repo" init -q; git -C "$tmp/repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m t
head=$(git -C "$tmp/repo" rev-parse --short=12 HEAD)
show() { printf '%s' "$1" > "$tmp/run/hasznoserver/status.json"; printf '{"cwd":"%s"}' "$tmp/repo" | node "$hud"; }
w() { printf '{"command":"pnpm test","head":"%s","seconds":5}' "$1"; }
ok 'nothing to say' "$(show '{"running":[],"waiting":[]}')" ''
ok 'running and waiting' "$(show "{\"running\":[{\"command\":\"pnpm typecheck && vitest run a.test.ts b.test.ts\",\"head\":\"aaaaaaaaaaaa\",\"seconds\":190}],\"waiting\":[{\"command\":\"pnpm run build\",\"head\":\"$head\",\"seconds\":45}]}")" \
"h Hasznoserver · 1 running · 1 waiting
├─ ● aaaaaaaa  typecheck + 2 test files  running · 3m
└─ ◯ ${head:0:8}  build                     #1 in line · 45s · yours"
ok 'a small slot' "$(show '{"running":[{"command":"tsc --noEmit","small":true,"head":"ffffffffffff","seconds":8}],"waiting":[]}' | grep -c 'running (small) · 8s')" 1
ok 'a long line: the first three, the own one and a count' "$(show "{\"running\":[],\"waiting\":[$(w a1),$(w a2),$(w a3),$(w a4),$(w "$head")]}" | sed 's/  tests.*in line/ in line/')" \
"h Hasznoserver · 5 waiting
├─ ◯ a1 in line · 5s
├─ ◯ a2 in line · 5s
├─ ◯ a3 in line · 5s
├─ ◯ ${head:0:8} in line · 5s · yours
└─ +1 more"
printf broken > "$tmp/run/hasznoserver/status.json"; ok 'a broken state is silent' "$(node "$hud" < /dev/null 2>&1)" ''
touch -d '-5 minutes' "$tmp/run/hasznoserver/status.json"; ok 'an old state is not shown' "$(node "$hud" < /dev/null 2>&1)" ''
rm -r "$tmp/run/hasznoserver"; HASZNOSERVER_SSH=nobody@127.0.0.1:1 node "$hud" --refresh; ok 'a failure is noted, so that it is not tried again at once' "$(ls "$tmp/run/hasznoserver" | grep -c '^status-.*failed$')" 1
exit $fail
