#!/usr/bin/env bash
# bash test/fresh-server.sh user@host — the README's steps against a real, empty server.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
XDG_CONFIG_HOME=$(mktemp -d); export XDG_CONFIG_HOME # not the saved server of whoever runs this
fail=0
ok() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got [$2], expected [$3]"; fail=1; fi; }
bin/hasznoserver setup "$1"; ok 'setup' $? 0
out=$(bin/hasznoserver check 'git rev-parse HEAD' 2>&1); rc=$?; echo "$out"
ok 'a check runs on the committed head' "$rc $(grep -cx "$(git rev-parse HEAD)" <<< "$out")" '0 1'
out=$(bin/hasznoserver check 'git rev-parse HEAD' 2>&1); ok 'a passed check is not run twice' "$(grep -c 'reused the passed result' <<< "$out")" 1
bin/hasznoserver check 'exit 3' > /dev/null 2>&1; ok 'a failed check keeps its exit code' $? 3
out=$(bin/hasznoserver check --db 'node -e "require(\"net\").connect(new URL(process.env.DATABASE_URL).port, \"127.0.0.1\", () => { console.log(\"db-up\"); process.exit(0) })"' 2>&1); rc=$?; echo "$out"
ok 'a throwaway Postgres answers' "$rc $(grep -cx db-up <<< "$out")" '0 1'
ok 'status' "$(bin/hasznoserver status)" 'Nothing runs and nothing waits.'
exit $fail
