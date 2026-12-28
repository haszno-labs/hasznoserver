#!/usr/bin/env bash
# Server side of remote-check.sh: remote-check-run <db 0|1> <head dir> <base64 command>
# A passed check is kept for a day: the same head, command, db flag and version of this script get its output again.
# A waiting check has a ticket, ~/gate/queue/<arrival time>.t. A client that goes away keeps its place for GATE_GRACE
# seconds (20 minutes); nothing runs without a client, the ticket is only passed over until the same check is asked again.
# REMOTE_CHECK_READY=1 (the last check before a merge) names the ticket an hour earlier: older versions of this script
# sort by the name too, and a check that has waited an hour longer still goes first. A small check (see small)
# goes ahead the same way, by less.
set -uo pipefail

# A full disk stops every session's checks: drop copies unused for a day and half-unpacked ones, then the oldest until
# 20 GB is free. A waiting or running check touches its copy every ten minutes and has its path in its command line, so
# one untouched for half an hour that no process names is idle. (Two hours was too long: a busy afternoon makes over a
# hundred copies, and 74 idle ones filled the disk while none was old enough to go.)
clean_heads() {
  local heads=${HOME:?}/gate/heads old free trash
  find "$heads" -mindepth 1 -maxdepth 1 -type d -name '.new.*' -mmin +60 -exec rm -rf {} + 2>/dev/null
  while IFS= read -r old; do
    if [ -z "$(find "$old" -maxdepth 0 -mmin +1440 2>/dev/null)" ]; then
      free=$(df --output=avail -BG "$heads/" 2>/dev/null | tail -1 | tr -dc 0-9)
      { [ -z "$free" ] || [ "$free" -ge 20 ]; } && break
    fi
    # Taken by a check since the list was made? Moved aside first, so nobody ever starts in a half-deleted copy.
    [ -n "$(find "$old" -maxdepth 0 -mmin +30 2>/dev/null)" ] || continue
    pgrep -f "gate/heads/${old##*/}( |$)" > /dev/null 2>&1 && continue
    needed "gate/heads/${old##*/}" && continue
    trash=.new.trash.$$.${old##*/}
    if mv -T "$old" "$heads/$trash" 2>/dev/null; then
      find "$heads/$trash" -type d ! -perm -u=rwx -exec chmod u+rwx {} \; 2>/dev/null
      rm -rf "${heads:?}/${trash:?}"
    fi
  done < <(find "$heads" -mindepth 1 -maxdepth 1 -type d ! -name '.new.*' -mmin +30 -printf '%T@ %p\n' 2>/dev/null | sort -n | cut -d' ' -f2-)
  clean_results
}

# Saved results (and half-written ones) go after a day, then the oldest until the folder is under 200 MB.
clean_results() {
  local results=${HOME:?}/gate/results total=0 size file
  [ -d "$results" ] || return 0
  find "$results" -mindepth 1 -maxdepth 1 -type f -mmin +1440 -delete 2>/dev/null
  while read -r _ size file; do
    total=$((total + size))
    [ "$total" -le $((200 * 1024 * 1024)) ] || rm -f "$file"
  done < <(find "$results" -mindepth 1 -maxdepth 1 -type f ! -name '.part.*' -printf '%T@ %s %p\n' 2>/dev/null | sort -rn)
}
# Whether 0 from this command (base64) surely means that all of it passed: its parts are joined by && only. After `;`, `|`
# or in $(…) a failure can end with 0, as in `tsc; echo TSC=$?`, and must never be given again as a pass.
tells_all() {
  local text; text=$(printf %s "$1" | base64 -d | sed -E 's/&&|[0-9]*>&[0-9]//g; $!s/$/;/') || return
  case $text in *[\;\|\&\`]* | *'$('* | *'<('* | *'>('*) return 1 ;; esac
}
key_of() { printf '%s\0' "$@" | sha256sum | cut -c1-64; } # <script hash> <db> <head dir> <base64 command>
stored() { [ -n "$(find "$HOME/gate/results/$1" -maxdepth 0 -type f -mmin -1440 2>/dev/null)" ]; }
# Prints the saved output, which ends with its result line, and leaves. Returns when there is nothing to reuse.
reuse() {
  local file=$HOME/gate/results/$key at
  { [ -z "${REMOTE_CHECK_FRESH:-}" ] && stored "$key"; } || return 0
  # Opened first: a cleanup by another check cannot take it away in the middle.
  { exec 6< "$file"; } 2>/dev/null || return 0
  at=$(date -r "$file" '+%F %H:%M %Z')
  # Out of the line first: a client that reads slowly must not hold up the checks behind.
  if_mine rm -f "${ticket:-}" "${ticket:-}.busy"
  echo "[remote-check] reused the passed result from $at; REMOTE_CHECK_FRESH=1 runs it again"
  cat <&6
  exit 0
}

# Only named Vitest targets and single-package type checks can use a spare small slot.
# Accept simple chains and groups with status bookkeeping. Unknown commands stay in the main line.
targeted() {
  local text part scoped= outer= closed= into= found= path='[A-Za-z0-9_][A-Za-z0-9_./-]*'
  local prefix='(pnpm ((--filter|-C) [@A-Za-z0-9_./-]+ )?exec )?'
  local target='([A-Za-z0-9_.-]+\.test\.[jt]sx?|[A-Za-z0-9_-]+/[A-Za-z0-9_][A-Za-z0-9_./-]*)'
  text=$(printf %s "$1" | base64 -d) || return 1
  [[ $text != *$'\n'* && $text != *..* ]] || return 1
  text=${text// 2>&1/}
  text=${text//&&/$'\n'}; text=${text//;/$'\n;'}; text=${text//||/$'\n|'}
  while read -r part; do
    # A folder entered in a group holds until its end.
    [ -z "$closed" ] || { scoped=$outer closed=; }
    # After || the folder was not entered, and after cd …; nobody knows.
    [[ $part != \|* && ( $part != \;* || -z $into ) ]] || scoped=
    [[ ! $part =~ ^\|\ *cd\  ]] || return 1 # … || cd web && …: goes on in the wrong folder when it was skipped
    into=; part=${part#[|;]}; part=${part#"${part%%[! ]*}"}
    [[ $part != \(* ]] || { outer=$scoped; part=${part#(}; }
    [[ $part != *\) ]] || { closed=1; part=${part%)}; }
    if [[ $part =~ ^cd\ $path$ ]]; then scoped=1 into=1; continue
    elif [[ $part =~ ^[a-zA-Z_]+=(0|1|\$\?)$ || $part =~ ^exit\ \$[a-zA-Z_]+$ ]]; then continue
    elif [[ $part =~ ^${prefix}vitest\ run(\ --[A-Za-z]+=[A-Za-z0-9_-]+)*(\ $target)+$ ||
            $part =~ ^${prefix}tsc(\ -b)?\ --noEmit$ ||
            $part =~ ^pnpm\ (--filter\ [@A-Za-z0-9_./-]*[A-Za-z0-9_-]|-C\ $path)\ (run\ )?typecheck$ ||
            ( -n $scoped && $part =~ ^pnpm\ (run\ )?typecheck$ ) ]]; then found=1
    else return 1; fi
  done <<< "$text"
  [ -n "$found" ]
}

# The line of tickets. A ticket's lines: pid, key (db, head, command), branch (hash), commit time, head dir, key of db
# and command alone, priority, small slot eligibility, window, original place and real arrival time in ns.
# Its owner holds a flock on it (fd 3) while the client is attached; <ticket>.busy means the owner
# still waits for another check of the same head. gate/queue/.lock guards every change of the line.
owned() {
  local fd st
  { exec {fd}< "$1"; } 2>/dev/null || return 1
  flock -n -s "$fd"; st=$?
  exec {fd}<&-
  [ "$st" != 0 ]
}
recent() { [ $(($(date +%s) - $(stat -c %Y "$1" 2>/dev/null || echo 0))) -lt "${GATE_GRACE:-1200}" ]; }
# Whether a ticket still needs this head copy.
needed() {
  local t
  for t in "${HOME:?}"/gate/queue/*.t; do
    [ "$(sed -n 5p "$t" 2>/dev/null)" = "$1" ] && { recent "$t" || owned "$t"; } && return
  done
  return 1
}
# <base64 command>: prints how many minutes a small check goes ahead in line: 45 for at most 12 named test files, 30 with a
# typecheck. It is over in a few minutes, while a build or a whole test suite holds a place much longer. Nothing for any
# other command: every part must be one of the forms below. One that has waited that much longer still goes first.
small() {
  local text part files=0 types=
  local tsc='^(pnpm exec )?tsc( -b)? --noEmit$' typecheck='^pnpm ((-r|--filter [a-z]+|-C [a-z]+) )?(run )?typecheck$'
  local tests='^(pnpm (--filter [a-z]+ |-C [a-z]+ )?exec )?vitest run(( [A-Za-z0-9_./-]+\.test\.tsx?)+)$' cd='^cd [A-Za-z0-9_./-]+$'
  text=$(printf %s "$1" | base64 -d 2>/dev/null)
  case $text in *$'\n'*) return ;; esac
  while IFS= read -r part; do
    part=${part# } part=${part% }
    if [[ $part =~ $cd ]]; then :
    elif [[ $part =~ $tsc || $part =~ $typecheck ]]; then types=1
    elif [[ $part =~ $tests ]]; then files=$((files + $(wc -w <<< "${BASH_REMATCH[3]}")))
    else return; fi
  done <<< "${text//&&/$'\n'}"
  if [ "$files" -gt 12 ]; then return; elif [ -n "$types" ]; then echo 30; elif [ "$files" -gt 0 ]; then echo 45; fi
}
# <db> <head dir> <base64 command>: sets $ticket. The same check asked again takes its old place over; a newer commit of
# the same branch ends every check of the older ones, whatever their command, and gets the oldest place among those with
# the same command. The places of the others stay free for the branch as long as those of a client that went away.
enqueue() {
  local queue=$HOME/gate/queue mine what branch=${REMOTE_CHECK_BRANCH:-} committed=${REMOTE_CHECK_COMMITTED:-0}
  local t f old= place= new ahead why= another= asked=
  late=
  mine=$(key_of "$@") what=$(key_of "$1" "$3")
  mkdir -p "$queue"
  exec 5> "$queue/.lock"; flock 5
  for t in "$queue"/*.t; do
    [ -f "$t" ] || continue
    { recent "$t" || owned "$t"; } || { rm -f "$t" "$t.busy"; continue; }
    mapfile -t f < "$t"
    if [ "${f[1]:-}" = "$mine" ]; then
      [ -n "$old" ] || owned "$t" || { old=$t; late=${f[9]:-} asked=${f[10]:-}; }
    elif [ -n "$branch" ] && [ "${f[2]:-}" = "$branch" ] && [ "${f[5]:-}" = "$what" ] && [ "${f[4]:-}" != "$2" ] \
      && [ "${f[3]:-0}" -le "$committed" ]; then
      rm -f "$t" "$t.busy"
      [ -n "$place" ] || { place=$t; [ -n "$old" ] || late=${f[9]:-} asked=${f[10]:-}; }
    elif [ -n "$branch" ] && [ "${f[2]:-}" = "$branch" ] && [ "${f[4]:-}" != "$2" ] && [ "${f[3]:-0}" -lt "$committed" ] \
      && owned "$t"; then
      # Another file under the same name: its owner sees that and leaves.
      cp "$t" "$t.new" && mv "$t.new" "$t"; rm -f "$t.busy"
    elif [ -n "$session" ] && [ "${f[8]:-}" = "$session" ] && owned "$t"; then another=1
    fi
  done
  end_older "$2" "$branch" "$committed"
  ahead=$(small "$3")
  [ -z "$ahead" ] || why=small
  [ -z "$ready" ] || { ahead=60; why=ready; }
  new=$queue/$(($(date +%s%N) - ${ahead:-0} * 60000000000)).t
  if [ -n "$another" ] && [ -z "$ahead$old$place" ]; then
    late=${new##*/} late=${late%.t}
    new=$queue/$((late + 1800000000000)).t
    echo "[remote-check] this window waits for another check already: this one stands up to half an hour further back"
  fi
  # Ahead: the earlier of the place taken over and its own.
  [ -z "$ahead" ] || [[ -n $place && $place < $new ]] || place=$new
  if [ -n "$old" ]; then
    echo "[remote-check] this check was in line already: taking its place"
    rm -f "$old.busy"
    ticket=$old
    if [ -n "$place" ] && [[ $place < $old ]]; then mv "$old" "$place" && ticket=$place; fi
  else
    ticket=${place:-$new}
  fi
  # Without the lock the ticket would never count as waiting, and this check would wait for ever.
  exec 3<> "$ticket"; flock -w 10 3 || { echo "[remote-check] could not take a place in line: no result"; exit 96; }
  printf '%s\n' $$ "$mine" "$branch" "$committed" "$2" "$what" "$why" "$little" "$session" "$late" "${asked:-$(date +%s%N)}" > "$ticket"
  exec 5>&-
}
# <head dir> <branch> <commit time>: ends the running checks of older commits of the branch. A running check has a file
# gate/running/<pid> with its branch, commit time, head dir and $part; its watcher ends it when $part.stopped has a reason.
# Only checks that stood in line have one: not a release, a quick check or one that did not wait.
end_older() {
  local file f
  [ -n "$2" ] || return 0
  for file in "$HOME"/gate/running/*; do
    [ -f "$file" ] || continue
    kill -0 "${file##*/}" 2>/dev/null || { rm -f "$file"; continue; }
    mapfile -t f < "$file"
    [ "${f[0]:-}" = "$2" ] && [ "${f[1]:-0}" -lt "$3" ] && [ "${f[2]:-}" != "$1" ] && [ -n "${f[3]:-}" ] || continue
    [ -s "${f[3]}.stopped" ] || echo "$outdated" > "${f[3]}.stopped"
  done
}
outdated='a newer commit of this branch is being checked; ask for the newest commit instead, do not run this one again'
superseded() {
  echo "[remote-check] dropped, no result: $outdated"
  exit 96
}
# Called while waiting: the ticket is still this process's own file, and its client is still here.
alive() {
  [ -n "$ticket" ] || return 0
  [ "$ticket" -ef "/proc/$$/fd/3" ] || superseded
  touch -c "$ticket"
}
# Runs <command…> only while the ticket is still this process's own, with the line held still: a newer check may have
# taken over its path.
if_mine() {
  [ -n "${ticket:-}" ] || return 0
  exec 5> "$HOME/gate/queue/.lock"; flock 5
  [ ! "$ticket" -ef "/proc/$$/fd/3" ] || "$@"
  exec 5>&-
}
# A check that stood further back gets the place of its arrival once no other check of its window waits ahead of it.
regain() {
  local t f queue=$HOME/gate/queue
  exec 5> "$queue/.lock"; flock 5
  for t in "$queue"/*.t; do
    [[ $t < $ticket ]] || break
    [ ! -e "$t.busy" ] || continue # it may wait for this very check
    mapfile -t f < "$t"
    [ -z "$session" ] || [ "${f[8]:-}" != "$session" ] || ! owned "$t" || { exec 5>&-; return; }
  done
  if [ "$ticket" -ef "/proc/$$/fd/3" ]; then
    [[ $queue/$late.t < $ticket ]] && mv "$ticket" "$queue/$late.t" && ticket=$queue/$late.t
    late=
  fi
  exec 5>&-
}
# The oldest ticket a client waits for.
first_ticket() {
  local t
  for t in "$HOME"/gate/queue/*.t; do
    [ ! -e "$t.busy" ] && owned "$t" && { echo "$t"; return; }
  done
}
# Sets $spot, the ticket's place in line. From the names alone, cheap enough for every poll: it also counts the tickets
# that keep their place without a client.
line_spot() {
  local t
  spot=1
  for t in "$HOME"/gate/queue/*.t; do
    [[ $t < $ticket ]] && [ ! -e "$t.busy" ] && spot=$((spot + 1))
  done
}
# Waits for the lock on <fd> in the background, so this process can meanwhile look at its ticket; sets $waiter.
lock_later() {
  case $1 in
    7) flock 7 3<&- 8>&- < /dev/null & ;;
    8) flock 8 3<&- 7<&- < /dev/null & ;;
  esac
  waiter=$!
}

# Two general checks may run at once, the second only with room for it: the memory cap of a check plus 1 GB for whatever else
# runs on this machine, and disk for its files. Lane 1 is the lock that older versions of this script wait for.
room() {
  local grow=0
  if small_busy; then grow=$(growth) || return 1; fi
  [ $(($(awk '/^MemAvailable:/ { print int($2 / 1024) }' "${GATE_MEMINFO:-/proc/meminfo}") - grow)) -ge "${GATE_SECOND_MB:-7168}" ] \
    && [ "$(df --output=avail -BG "$HOME/gate/heads/" | tail -1 | tr -dc 0-9)" -ge 5 ]
}
# Reserve growth before starting another check. Small checks get a 5 GB cap
# and need 3 GB free after the reserve. Ignore reclaimable file cache.
small_places="3 4 5 6"
# Whether a big check can start without a look at the memory: nothing else runs, not even a small one. (While both big places
# are free no small one starts, see line_waits, so the first in line gets its turn.)
alone() { flock -n "$HOME/gate/lock-2" true && ! small_busy; }
small_busy() { local n; for n in $small_places; do flock -n -s "$HOME/gate/lock-$n" true || return 0; done; return 1; }
growth() {
  local dir max all=() base=${GATE_SCOPES:-/sys/fs/cgroup/user.slice/user-$UID.slice/user@$UID.service/app.slice}
  [ -d "$base" ] || return 1 # unknown: no small place
  for dir in "$base"/hasznoserver-check-*.scope; do
    [ -d "$dir" ] || continue
    max=$(cat "$dir/memory.max" 2>/dev/null) || return 1
    [ "$max" = max ] && max=6442450944
    all+=("$(awk -v m="$max" '$1 == "anon" {
      m = int(m / 1048576)
      u = int($2 / 1048576)
      a = m / 4
      if (m / 2 - u > a) a = m / 2 - u
      if (m == 5120) a = u < 2304 ? 3072 - u : 768
      if (m - u < a) a = m - u
      print (a > 0 ? int(a) : 0)
    }' "$dir/memory.stat" 2>/dev/null)") || return 1
  done
  printf '%s\n' 0 "${all[@]}" | awk '{ sum += $1 } END { print sum }'
}
small_room() {
  local grow
  grow=$(growth) || return 1
  [ $(($(awk '/^MemAvailable:/ { print int($2 / 1024) }' "${GATE_MEMINFO:-/proc/meminfo}") - grow)) -ge 3072 ] \
    && [ "$(df --output=avail -BG "$HOME/gate/heads/" | tail -1 | tr -dc 0-9)" -ge 5 ]
}
# Whether the first in line has no use for a free place: both are taken, or one is and the memory is too little for it.
# So it never waits longer than for that one check: beside an empty lane it needs no room.
line_waits() {
  if flock -n "$HOME/gate/lock" true; then ! flock -n "$HOME/gate/lock-2" true && ! room
  else ! flock -n "$HOME/gate/lock-2" true || ! room; fi
}
# From the look at the memory until a start has settled, nobody else looks (fd 6).
hold_settle() { exec 6> "$HOME/gate/queue/.settle"; flock -n 6 && return; exec 6>&-; return 1; }
# The oldest eligible ticket can take a small place when the main line cannot move.
try_small() {
  local t f n
  [ -n "$little" ] && flock -n -s "$HOME/gate/priority" true || return
  for t in "$HOME"/gate/queue/*.t; do
    [ "$t" != "$ticket" ] || break
    mapfile -t f < "$t" 2>/dev/null
    [ "${f[7]:-}" = small ] && [ ! -e "$t.busy" ] && owned "$t" && return 1
  done
  hold_settle || return
  if line_waits && small_room; then
    for n in $small_places; do
      lane=$n; exec 9> "$HOME/gate/lock-$n"
      flock -n 9 && { cap=5G; return; }
      exec 9>&-
    done
  fi
  exec 6>&-
  return 1
}
# A quick check: only `node --test …` and `bash …test.sh` runs, no database. It needs
# minutes and little memory, so it does not wait behind the builds: a lane of its own, one at a time, with a cap of 2 GB.
# `node --test` without files only as `cd workers/<name> && node --test`: in the root it would run every test there is.
# <db> <base64 command>
quick() {
  local cmd one all files='( [A-Za-z0-9_.*/][A-Za-z0-9_./*-]*)' node='node( --no-warnings)? --test'
  one="($node$files+|bash [A-Za-z0-9_./]([A-Za-z0-9_./-]*[./])?test\\.sh)"
  all="^(cd workers/[a-z0-9-]+ && $node$files*|$one)( && $one)*\$"
  cmd=$(printf %s "$2" | base64 -d 2>/dev/null)
  [ "$1" = 0 ] && [[ $cmd =~ $all ]]
}
quick_room() { # 3 GB now, and its own 2 GB after what the others still grow to
  local free grow
  free=$(awk '/^MemAvailable:/ { print int($2 / 1024) }' "${GATE_MEMINFO:-/proc/meminfo}") || return
  grow=$(growth) || { ! small_busy || return; grow=0; } # unknown: no place beside a small one
  [ "$free" -ge 3072 ] && [ $((free - grow)) -ge 2048 ] \
    && [ "$(df --output=avail -BG "$HOME/gate/heads/" | tail -1 | tr -dc 0-9)" -ge 5 ]
}
take_quick() {
  local said=
  mkdir -p "$HOME/gate/queue"
  lane=quick; exec 9> "$HOME/gate/lock-quick"
  flock -n 9 || { [ -z "$nowait" ] || taken; said=1; echo "[remote-check] waiting for the quick lane…"; flock 9; }
  until hold_settle && quick_room; do
    exec 6>&-
    [ -z "$nowait" ] || taken
    [ -n "$said" ] || { said=1; echo "[remote-check] waiting for the quick lane…"; }
    sleep "${GATE_POLL:-3}"
  done
  ( settle ) < /dev/null > /dev/null 2>&1 7>&- 9>&- &
  exec 6>&-
}
# With REMOTE_CHECK_NOWAIT=1 the caller has another place for the check: tell it at once instead of waiting.
taken() { printf '\n__remote_check_exit=75\n'; exit 75; }
# Whether a check could start now; a look before anything is copied here. take_lane decides again, with the locks held.
free_now() {
  mkdir -p "$HOME/gate/heads" "$HOME/gate/queue" && flock -n "$HOME/gate/priority" true && flock -n "$HOME/gate/turn" true \
    && flock -n -s "$HOME/gate/queue/.settle" true || return
  if flock -n "$HOME/gate/lock" true; then alone || room
  else flock -n "$HOME/gate/lock-2" true && room; fi
}
# One try for a lane: sets $lane and holds its lock on fd 9.
try_lane() {
  lane=1; exec 9> "$HOME/gate/lock"
  # Beside a check in lane 2 or a small one it needs the room too.
  flock -w "${GATE_POLL:-3}" 9 && { alone || room; } \
    && { [ "$line" != turn ] || flock -n -s "$HOME/gate/priority" true; } && return # a release may have come meanwhile
  lane=2; exec 9> "$HOME/gate/lock-2"
  room && flock -n 9 && return
  exec 9>&-
  return 1
}
# The next in line looks at the memory only when this check has started to use it, or has already ended.
# A targeted or a quick one is counted with all it may use from its first second (see growth), so there the wait is short.
settle() { local i s=30; [[ $lane == [12] ]] || s=5; for ((i = 0; i < ${GATE_SETTLE:-$s}; i++)); do kill -0 $$ 2>/dev/null || break; sleep 1; done; }
# Sets $lane and holds its lock on fd 9. The turn (fd 8) keeps the order: only the first in line looks for a lane.
# With REMOTE_CHECK_PRIORITY=1 (a release) it has a line of its own, and the first in the other line lets it go first.
# This one is for releases and no-wait callers, who keep no ticket.
take_lane() {
  local said=
  mkdir -p "$HOME/gate/queue"
  exec 8> "$HOME/gate/$line"
  flock -n 8 || { [ -z "$nowait" ] || taken; said=1; echo "[remote-check] waiting for a free place…"; flock 8; }
  while :; do
    if [ "$line" = turn ] && ! flock -n -s "$HOME/gate/priority" true; then
      [ -z "$nowait" ] || taken
      sleep "${GATE_POLL:-3}"; continue
    fi
    # As in take_place: nobody else looks at the memory until this start has settled, a small check neither.
    if hold_settle; then try_lane && break; exec 6>&-; fi
    [ -z "$nowait" ] || taken
    [ -n "$said" ] || { said=1; echo "[remote-check] waiting for a free place…"; }
    sleep "${GATE_POLL:-3}"
  done
  ( settle ) < /dev/null > /dev/null 2>&1 7>&- 9>&- &
  exec 6>&- 8>&-
}
# The same for a check with a ticket. Every attached one also stands in the line for the turn, where older versions of
# this script wait, but whichever of them gets it, the oldest ticket uses it: the one that got it holds it open
# (gate/queue/.held) until a check has started (gate/queue/.served changes), then stands in line again. <head dir>
take_place() {
  local queue=$HOME/gate/queue said= have= seen=
  exec 8> "$HOME/gate/turn"
  if flock -n 8; then have=1; else lock_later 8; fi
  while :; do
    alive
    [ -z "$late" ] || regain
    try_small && break
    [ -n "$have" ] || kill -0 "$waiter" 2>/dev/null || have=1
    if [ -n "$seen" ] && [ "$seen" != "$(cat "$queue/.served" 2>/dev/null)." ]; then
      exec 4>&- 8>&-
      seen= have=
      exec 8> "$HOME/gate/turn"; lock_later 8
    fi
    if [ "$(first_ticket)" != "$ticket" ]; then
      if [ -n "$have" ] && [ -z "$seen" ]; then
        exec 4>> "$queue/.held"
        if flock -n 4; then seen="$(cat "$queue/.served" 2>/dev/null)."; echo "$seen" > "$queue/.held"; else exec 4>&-; fi
      fi
    elif { [ -n "$have" ] || { ! flock -n -s "$queue/.held" true && [ "$(cat "$queue/.held")" = "$(cat "$queue/.served" 2>/dev/null)." ]; }; } \
      && flock -n -s "$HOME/gate/priority" true && hold_settle && { try_lane || { exec 6>&-; false; }; }; then
      break
    fi
    line_spot
    if [ -z "$said" ]; then
      said=$spot; echo "[remote-check] waiting for a free place… (number $spot in line)"
    elif [ $((spot - said)) -ge 10 ] || [ $((said - spot)) -ge 10 ]; then
      said=$spot; echo "[remote-check] now number $spot in line"
    fi
    sleep "${GATE_POLL:-3}"
  done
  # Running from here: out of the line, a newer commit finds it in gate/running now. .settle is locked before the ticket
  # goes, so the next in line cannot look at the memory in between.
  exec 5> "$queue/.lock"; flock 5
  alive
  if [ -n "${REMOTE_CHECK_BRANCH:-}" ]; then
    mkdir -p "$HOME/gate/running"
    printf '%s\n' "$REMOTE_CHECK_BRANCH" "${REMOTE_CHECK_COMMITTED:-0}" "$1" "$part" > "$HOME/gate/running/$$"
  fi
  rm -f "$ticket"; ticket=
  exec 3<&- 5>&-
  [ -n "$have" ] || { kill "$waiter" 2>/dev/null; wait "$waiter" 2>/dev/null; exec 8>&-; }
  exec 4>&-
  ( settle; echo "$BASHPID.$RANDOM" > "$queue/.served" ) < /dev/null > /dev/null 2>&1 7>&- 9>&- &
  exec 6>&- 8>&-
  waiter=
}
# Ends a check that no longer gets anywhere, so it cannot hold up everyone behind it: under 2 s of processor time in
# five minutes (it hangs, or its client stopped reading and it is stuck writing its output), or 90 minutes in all. Also
# one that a newer commit has made pointless (end_older).
# <systemd unit>; the reason goes to $part.stopped. tee goes too: it may be the one that cannot write.
watch_check() {
  local group now last=0 since=$SECONDS start=$SECONDS why
  while sleep "${GATE_WATCH:-5}" && kill -0 $$ 2>/dev/null; do
    # No group: the command is over (or never started) and only its last output is still on its way. That is no progress,
    # and without a name the path below would be the processor time of the whole machine.
    group=$(systemctl --user show -P ControlGroup "$1" 2>/dev/null)
    now=; [ -z "$group" ] || now=$(sed -n 's/^usage_usec //p' "${GATE_CPU:-/sys/fs/cgroup$group/cpu.stat}" 2>/dev/null)
    if [ $((${now:-last} - last)) -ge 2000000 ]; then last=$now since=$SECONDS; fi
    if [ -s "$part.stopped" ]; then why=$(cat "$part.stopped")
    elif [ $((SECONDS - since)) -ge "${GATE_STALL:-300}" ]; then why='it made no progress for 5 minutes'
    elif [ $((SECONDS - start)) -ge "${GATE_MAX:-5400}" ]; then why='it ran for more than 90 minutes'
    else continue; fi
    echo "$why" > "$part.stopped"
    systemctl --user kill -s TERM "$1" 2>/dev/null
    sleep "${GATE_TERM:-5}"
    systemctl --user kill -s KILL "$1" 2>/dev/null
    # A client that does read gets the last lines first.
    for _ in 1 2 3 4 5; do pgrep -P $$ -x tee > /dev/null || return; sleep "${GATE_TERM:-1}"; done
    pkill -KILL -P $$ -x tee
    return
  done
}
if [ "${1:-}" = --clean ]; then clean_heads; exit 0; fi
# --repo: the one repository that every head is sent to. A head's own ref goes after two days; git removes what no ref
# needs two weeks later, long after the last copy that could still read it.
if [ "${1:-}" = --repo ]; then
  repo=$HOME/gate/repo.git
  if [ ! -f "$repo/.set" ]; then
    git init -q --bare "$repo" && git -C "$repo" config gc.packRefs false && touch "$repo/.set" || exit 1
  fi
  find "$repo/refs/checks" -type f -mmin +2880 -delete 2>/dev/null
  # Once a week, in the background: what no ref has needed for two weeks is removed from the disk.
  if [ -z "$(find "$repo/.swept" -mtime -7 2>/dev/null)" ]; then
    touch "$repo/.swept"; nice -n 19 git -C "$repo" gc --quiet --prune=2.weeks.ago < /dev/null > /dev/null 2>&1 &
  fi
  exit 0
fi
# --free [<script hash> <db> <head dir> <base64 command>]: a saved result needs no free place.
if [ "${1:-}" = --free ]; then
  if [ $# -eq 5 ] && quick "$3" "$5" && mkdir -p "$HOME/gate/heads" "$HOME/gate/queue" && flock -n "$HOME/gate/lock-quick" true \
    && flock -n -s "$HOME/gate/queue/.settle" true && quick_room; then exit 0; fi
  free_now || { [ $# -eq 5 ] && stored "$(key_of "${@:2}")"; } || exit 75
  exit 0
fi
# --waiting [<script hash> <db> <head dir> <base64 command>]: how many checks wait in line; 0 for one that needs no line.
if [ "${1:-}" = --waiting ]; then
  waiting=0
  if [ $# -ne 5 ] || { ! quick "$3" "$5" && { [ -n "${REMOTE_CHECK_FRESH:-}" ] || ! stored "$(key_of "${@:2}")"; }; }; then
    for t in "$HOME"/gate/queue/*.t; do [ -f "$t" ] && owned "$t" && waiting=$((waiting + 1)); done
  fi
  echo "waiting=$waiting"; exit 0
fi
if [ "${1:-}" != --locked ]; then
  nowait=; [ "${REMOTE_CHECK_NOWAIT:-}" = 1 ] && nowait=1
  line=turn; [ "${REMOTE_CHECK_PRIORITY:-}" = 1 ] && line=priority
  # Not passed on to the command.
  ready=; [ "${REMOTE_CHECK_READY:-}" = 1 ] && ready=1; unset REMOTE_CHECK_READY
  export PATH=$HOME/gate/bin:$HOME/.local/bin:$PATH XDG_RUNTIME_DIR=/run/user/$(id -u) DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$(id -u)/bus
  key=$(key_of "$(sha256sum < "$0" | cut -d' ' -f1)" "$@")
  reuse
  session=${REMOTE_CHECK_SESSION:-} late= little= head_dir=$2
  unset REMOTE_CHECK_SESSION
  cap=6G own=
  [ "$line" = priority ] && own=release
  if [ "$line" = turn ] && quick "$1" "$3"; then line=quick cap=2G own=quick; fi
  if [ "$line" = turn ] && targeted "$3"; then little=small own=small-${key:0:12}; fi
  # Separate copies for different targeted commands. Identical requests still share a lock.
  # An empty .ready marks an older, fully unpacked copy.
  if [ -n "$own" ] && [ -s "$HOME/$2/.ready" ]; then
    mkdir -p "$HOME/$2-$own" && cp "$HOME/$2/.ready" "$HOME/$2-$own/.ready.$$" \
      && mv "$HOME/$2-$own/.ready.$$" "$HOME/$2-$own/.ready" || exit 96
    [ ! -s "$HOME/$2/.base" ] || cp "$HOME/$2/.base" "$HOME/$2-$own/.base" || exit 96
    set -- "$1" "$2-$own" "$3"
  fi
  ( while kill -0 $$ 2>/dev/null; do touch -c "$HOME/$2"; sleep 600; done ) < /dev/null > /dev/null 2>&1 &
  beat=$!
  part=$HOME/gate/results/.part.$$
  ticket= waiter= watcher=
  rm -f "$part.stopped" "$HOME/gate/running/$$" # of a killed check that had this pid
  trap 'pkill -P "$beat"; [ -z "$watcher" ] || pkill -P "$watcher"; kill "$beat" $waiter $watcher 2>/dev/null; rm -f "$part" "$part.stopped" "$HOME/gate/running/$$"' EXIT
  [ -n "$nowait" ] || [ "$line" != turn ] || enqueue "$1" "$head_dir" "$3"
  # Checks sharing a copy run one after the other.
  exec 7< "$HOME/$2" || exit 96
  if ! flock -n 7; then
    [ -z "$nowait" ] || taken
    if_mine touch "${ticket:-}.busy"
    echo "[remote-check] waiting for another check of the same head…"
    lock_later 7
    while kill -0 "$waiter" 2>/dev/null; do alive; sleep "${GATE_POLL:-3}"; done
    waiter=
    alive # a newer commit may have come during the last sleep
    if_mine rm -f "${ticket:-}.busy"
  fi
  # The check of this head that was just waited for may have been this very one.
  reuse
  if [ "$line" = quick ]; then take_quick; elif [ -n "$ticket" ]; then take_place "$head_dir"; else take_lane; fi
  # From here on only this run counts, also when it fails.
  rm -f "$HOME/gate/results/$key" 2>/dev/null
  mkdir -p "$HOME/gate/results" 2>/dev/null
  # No terminal for the tools inside: plain logs, and nothing can wait for input while it holds the lock. When the whole
  # machine runs out of memory, a check goes first (choom), not another service.
  unit=hasznoserver-check-$$-$(date +%s).scope
  watch_check "$unit" < /dev/null > /dev/null 2>&1 7>&- 9>&- &
  watcher=$!
  # Without stderr: bash reports a killed tee there, and that is the client who may not read, with the place still taken.
  { systemd-run --user --scope --unit="$unit" -q -p MemoryMax=$cap -p MemorySwapMax=1G -p CPUWeight=20 -p IOWeight=20 \
    choom -n 500 -- nice -n 10 "$0" --locked "$lane" "$@" < /dev/null 2>&1 \
    | ( trap '' XFSZ; ulimit -f 5120; exec tee "$part" 2>/dev/null ) # a copy of at most 5 MB
  status=("${PIPESTATUS[@]}"); } 2> /dev/null
  { pkill -P "$watcher"; kill "$watcher"; wait "$watcher"; } 2> /dev/null; watcher=
  # The watcher may have ended here before its KILL: nothing that ignored TERM stays beside the next check.
  [ ! -s "$part.stopped" ] || systemctl --user kill -s KILL "$unit" 2> /dev/null
  stopped=$(cat "$part.stopped" 2>/dev/null)
  # Kept only when the copy is whole (tee: 0) and ends in a pass. A failed write never changes the result of the check.
  if [ -z "$stopped" ] && tells_all "$3" && [ "${status[*]}" = '0 0' ] && [ "$(tail -n 1 "$part" 2>/dev/null)" = __remote_check_exit=0 ]; then
    mv -f "$part" "$HOME/gate/results/$key" 2>/dev/null
    clean_results
  fi
  # The next one can start. The files go at once: writing them again takes seconds, keeping them took the whole disk.
  # Still under the lock of this head (fd 7), so another check of it waits and then writes its own.
  exec 9>&-
  rm -f "$HOME/gate/running/$$"
  if [ -s "$HOME/$2/.ready" ]; then
    # Retry only on leftovers, changing directories alone. Files can be hard links to the package store.
    find "$HOME/$2" -mindepth 1 -maxdepth 1 ! -name .ready ! -name .base -exec rm -rf {} + 2>/dev/null || {
      find "$HOME/$2" -type d ! -perm -u=rwx -exec chmod u+rwx {} \; 2>/dev/null
      find "$HOME/$2" -mindepth 1 -maxdepth 1 ! -name .ready ! -name .base -exec rm -rf {} + 2>/dev/null
    }
  fi
  # Said only now that the place is free, and not for ever: the client may be the one that does not read.
  [ -z "$stopped" ] || { timeout 10 printf '\n[remote-check] stopped: %s; no result, the next one starts\n' "$stopped"; exit 96; }
  exit "${status[0]}"
fi
lane=$2; shift 2
# Keep temporary files off memory-backed /tmp. The lane lock protects leftovers from a killed check.
# Only folders are made writable again: a file can be a hard link to one of the package store.
mkdir -p "$HOME/gate/tmp"
wipe() { find "$1" -type d ! -perm -u=rwx -exec chmod u+rwx {} \;; rm -rf "$1"; }
while IFS= read -r -d '' old; do wipe "$old"; done 2>/dev/null \
  < <(find "$HOME/gate/tmp" -mindepth 1 -maxdepth 1 \( -name "$lane.*" -o -mmin +1440 \) -print0)
own_tmp=$(mktemp -d "$HOME/gate/tmp/$lane.XXXXXX") || exit 96
export TMPDIR=$own_tmp
drop_tmp() { [ -z "$own_tmp" ] || wipe "$own_tmp" 2>/dev/null; }
trap drop_tmp EXIT
db=$1 dir=$HOME/$2 cmd=$(printf %s "$3" | base64 -d)
# The package store must sit on the same disk as the copies, or pnpm cannot hard-link.
export npm_config_store_dir=$HOME/gate/pnpm-store
export COREPACK_ENABLE_DOWNLOAD_PROMPT=0 NODE_OPTIONS=--max-old-space-size=4608 NO_COLOR=1 TERM=dumb
cd "$dir" || exit 96
touch .
clean_heads
# Its turn has come: write the files. The history stays in the shared repository. (.ready is empty in a copy that an
# older version of remote-check.sh unpacked; that one is complete.) No HEAD yet: never written, or stopped halfway.
if ! git rev-parse -q --verify HEAD > /dev/null 2>&1; then
  { git init -q && echo "$HOME/gate/repo.git/objects" > .git/objects/info/alternates \
    && printf '/%s\n' .ready .base .installed install.log > .git/info/exclude && git reset -q --hard "$(cat .ready)"; } \
    || { rm -rf .git; echo "[remote-check] the head could not be written"; exit 96; }
fi
# An earlier check of this head may have changed files or left build output; only node_modules stays.
{ git reset -q --hard && git clean -ffdxq -e node_modules -e /.ready -e /.base -e /.installed -e /install.log; } || exit 96
base=$(cat .base 2>/dev/null)
[[ ! $base =~ ^[0-9a-f]{40}$ ]] || git update-ref refs/remotes/origin/main "$base" 2>/dev/null
if [ ! -f .installed ]; then
  if [ -f pnpm-lock.yaml ]; then install=(pnpm install --frozen-lockfile --prefer-offline)
  elif [ -f package-lock.json ]; then install=(npm ci --prefer-offline --no-audit --no-fund)
  else install=(true); fi
  "${install[@]}" > install.log 2>&1 || { tail -5 install.log; echo "${install[*]} failed"; exit 96; }
  touch .installed
fi
if [ "$db" = 1 ]; then
  native=$HOME/gate/pgsql/package/native port=$((${GATE_PG_PORT:-55761} + lane - 1))
  # Lane 1 keeps the old name: an older version of this script there removes every gate-pg.* it finds.
  pgdir=/dev/shm/gate-pg; [ "$lane" = 1 ] || pgdir=/dev/shm/gate-lane$lane-pg
  [ -x "$native/bin/postgres" ] || { echo "no Postgres in ~/gate/pgsql"; exit 96; }
  rm -rf "$pgdir".* # left by a killed check; only one runs in a lane
  data=$(mktemp -d "$pgdir.XXXXXX") pg=
  stop() { [ -n "$pg" ] && { kill -INT "$pg" 2>/dev/null; wait "$pg" 2>/dev/null; }; find "$data" -delete 2>/dev/null; }
  trap 'stop; drop_tmp' EXIT
  trap 'exit 129' HUP INT TERM
  head -c 18 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' > "$data/pw"
  LD_LIBRARY_PATH=$native/lib "$native/bin/initdb" -D "$data/db" -U postgres -A scram-sha-256 --pwfile="$data/pw" -E UTF8 --locale=C.UTF-8 > "$data/init.log" 2>&1 \
    || { tail -5 "$data/init.log"; exit 96; }
  LD_LIBRARY_PATH=$native/lib "$native/bin/postgres" -D "$data/db" -p "$port" -c listen_addresses=127.0.0.1 -c unix_socket_directories="$data" \
    -c fsync=off -c synchronous_commit=off -c full_page_writes=off -c max_wal_size=256MB > "$data/pg.log" 2>&1 &
  pg=$!
  for _ in $(seq 60); do grep -q 'ready to accept connections' "$data/pg.log" && break; kill -0 "$pg" 2>/dev/null || { tail -5 "$data/pg.log"; exit 96; }; sleep 0.5; done
  grep -q 'ready to accept connections' "$data/pg.log" || { tail -5 "$data/pg.log"; echo "Postgres did not become ready"; exit 96; }
  DATABASE_URL="postgres://postgres:$(cat "$data/pw")@127.0.0.1:$port/postgres"
  export DATABASE_URL TEST_DATABASE_ADMIN_URL=$DATABASE_URL
fi
# Without the locks: a process that the command leaves behind would keep the lane taken.
# Warn once at five sixths of the scope limit, excluding reclaimable file cache.
case $lane in quick) limit=2048 ;; 1|2) limit=6144 ;; *) limit=5120 ;; esac
( nap=; trap '[ -z "$nap" ] || kill "$nap"; exit' TERM # its sleep must not outlive it
  stat=${GATE_STAT:-/sys/fs/cgroup$(sed -n 's/^0:://p' /proc/self/cgroup)/memory.stat}
  while kill -0 $$ && [ -r "$stat" ]; do
    held=$(awk '$1 == "anon" || $1 == "shmem" { sum += $2 } END { print int(sum / 1048576) }' "$stat")
    if (( held * 6 >= limit * 5 )); then
      printf '\n[remote-check] near the memory limit (%s of %s MB)\n' "$held" "$limit"
      break
    fi
    sleep 2 > /dev/null & nap=$!
    wait "$nap"
  done
) < /dev/null 2>/dev/null 7<&- 9>&- &
sampler=$!
# Nobody types here: a test runner that sees a terminal as its input (vitest) would wait for changes and never end.
bash -c "$cmd" < /dev/null 7<&- 9>&-
rc=$?
{ kill "$sampler"; wait "$sampler"; } 2>/dev/null
# A command stopped for lack of memory says nothing about the code: end without a result (96) instead of a failure.
if [ "$rc" != 0 ] && grep -qE '^oom_kill [1-9]' "${GATE_EVENTS:-/sys/fs/cgroup$(sed -n 's/^0:://p' /proc/self/cgroup)/memory.events}" 2>/dev/null; then
  echo "[remote-check] out of memory on the server: no result"; exit 96
fi
# The client takes the result from this line only, so a lost connection or a failed start is never read as a failed check.
printf '\n__remote_check_exit=%s\n' "$rc"
