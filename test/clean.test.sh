#!/usr/bin/env bash
# bash test/clean.test.sh — which copies `remote-check-run.sh --clean` removes, in a throwaway HOME.
set -uo pipefail
export HASZNOSERVER_SSH=test@server
script=$(cd "$(dirname "$0")/../lib" && pwd)/remote-check-run.sh
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "${tmp:?}"' EXIT
mkdir "$tmp/bin"
# Free space grows by 10 GB with every copy removed, starting from $START; BROKEN answers nothing.
cat > "$tmp/bin/df" <<'EOF'
#!/usr/bin/env bash
[ -n "${BROKEN:-}" ] && exit 1
left=$(find "$HOME/gate/heads" -mindepth 1 -maxdepth 1 -type d ! -name '.new.*' | wc -l)
printf 'Avail\n%sG\n' $((START + 10 * (TOTAL - left)))
EOF
chmod +x "$tmp/bin/df"; fail=0
check() { # <name> <expected names> <env…> -- <dir:minutes…>
  local name=$1 want=$2 env=() total=0 d got home; shift 2
  while [ "$1" != -- ]; do env+=("$1"); shift; done; shift
  home=$(mktemp -d "$tmp/home.XXXX"); mkdir -p "$home/gate/heads"
  for d in "$@"; do
    mkdir "$home/gate/heads/${d%:*}"; touch -d "-${d#*:} minutes" "$home/gate/heads/${d%:*}"
    case $d in .new.*) ;; *) total=$((total + 1)) ;; esac
  done
  env HOME="$home" PATH="$tmp/bin:$PATH" TOTAL=$total "${env[@]}" bash "$script" --clean
  got=$(find "$home/gate/heads" -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort | paste -sd' ')
  if [ "$got" = "$want" ]; then echo "ok   $name"; else echo "FAIL $name: kept [$got], expected [$want]"; fail=1; fi
}
check 'enough space: only a day-old copy goes'        'a b'      START=50 -- a:130 b:1400 c:1450
check 'half-unpacked: gone after an hour'             '.new.x a' START=50 -- a:5 .new.x:50 .new.y:70
check 'low space: oldest first, stops at 20 GB'       'a b'      START=0 -- a:130 b:200 c:300 d:400
check 'low space: copies of the last half hour stay'  'a b'      START=0 -- a:5 b:25 c:35
# A check of an older script version does not touch its copy: its command line still names it.
(exec -a 'remote-check-run 0 gate/heads/slow' sleep 30) & busy=$!
check 'low space: a copy in use stays'                'a slow'   START=0 -- a:5 slow:300 c:35
kill "$busy" 2>/dev/null
check 'free space unknown: only a day-old copy goes'  'a b'      BROKEN=1 START=0 -- a:130 b:200 c:1450
closed=$tmp/closed/gate/heads/old
mkdir -p "$closed/cache/files"; chmod 000 "$closed/cache"; touch -d '-2 days' "$closed"
HOME=$tmp/closed bash "$script" --clean
if [ -n "$(ls -A "$tmp/closed/gate/heads")" ]; then echo 'FAIL closed directory left on disk'; fail=1; fi
exit $fail
