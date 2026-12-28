#!/usr/bin/env bash
# What the server is checking now, as one JSON line:
#   {"name":"hasznoserver","places":2,"running":[{"command":"…","head":"…","seconds":1}],"waiting":[…]}
# Read only, from the process list, so checks of older versions of the server script count too; a check with a ticket
# (~/gate/queue) is listed by its place in line, timed from the original request. Server not reachable within the
# time: nothing on stdout, exit 1.
set -uo pipefail

conf=${XDG_CONFIG_HOME:-$HOME/.config}/hasznoserver/host
host=${HASZNOSERVER_SSH:-$(cat "$conf" 2>/dev/null)}
[ -n "$host" ] || { echo "status: no server yet, run: hasznoserver setup user@host" >&2; exit 2; }
list=$(timeout -k 0.5 6 ssh -o BatchMode=yes -o ConnectTimeout=5 -o LogLevel=ERROR "$host" \
  'ps -u "$(id -un)" -ww -o pid=,ppid=,pgid=,etimes=,args= || exit 1
   echo "now $(date +%s)"
   for t in gate/queue/*.t; do [ -f "$t" ] && echo "ticket ${t##*/} $(head -n 1 "$t") $(sed -n 11p "$t")"; done; exit 0' < /dev/null) \
  || { echo "status: $host is not reachable" >&2; exit 1; }

printf '%s\n' "$list" | node -e '
const all = new Map(), tickets = []
let now = Math.floor(Date.now() / 1000)
for (const line of require("fs").readFileSync(0, "utf8").split("\n")) {
  const n = line.match(/^now (\d+)$/), t = line.match(/^ticket (\d+)\.t (\d+) ?(\d*)$/)
  if (n) now = +n[1]
  if (t) tickets.push({ order: +t[1] / 1e9, pid: +t[2], asked: +(t[3] || t[1]) / 1e9 })
  const m = line.match(/^\s*(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(.*)$/)
  if (!m) continue
  const p = { pid: +m[1], ppid: +m[2], pgid: +m[3], seconds: +m[4] }
  // The script itself, not flock, systemd-run or a shell that only names it in its command line.
  const s = m[5].match(/^(?:\S*\/)?bash (?:\S*\/)?remote-check-run(?:-[0-9a-f]+)? (--locked (?:(?:\d+|quick) )?)?[01] gate\/heads\/([0-9a-f]+)(?:-(?:quick|release|small(?:-[0-9a-f]+)?))? ([A-Za-z0-9+\/=]*)/)
  if (s) Object.assign(p, { script: true, small: /^--locked [3-6] /.test(s[1]), locked: !!s[1], head: s[2].slice(0, 12), encoded: s[3] })
  all.set(p.pid, p)
}
// Place in line: the ticket, or for a check without one (an older version) the start of its process.
for (const p of all.values()) p.order = now - p.seconds
for (const t of tickets) {
  const p = all.get(t.pid)
  if (p?.script && !p.locked) Object.assign(p, { order: t.order, seconds: Math.max(0, Math.floor(now - t.asked)) })
}
// Everything above a --locked process belongs to a running check.
const above = new Set()
for (const p of all.values()) {
  if (!p.locked) continue
  for (let up = all.get(p.ppid); up && !above.has(up.pid); up = all.get(up.ppid)) above.add(up.pid)
}
const row = (p) => {
  const text = Buffer.from(p.encoded, "base64").toString("utf8").replace(/[\s\p{Cc}\p{Cf}]+/gu, " ").trim()
  return { command: Array.from(text).slice(0, 600).join(""), head: p.head, seconds: p.seconds, ...(p.small ? { small: true } : {}) }
}
const running = [], waiting = []
for (const p of [...all.values()].sort((a, b) => a.order - b.order)) {
  if (!p.script) continue
  const parent = all.get(p.ppid) // a fork of the script has the same command line: count the first only
  if (p.locked) { if (!parent?.locked) running.push(row(p)) }
  // A group whose first process is gone: a left-behind heartbeat, not a check.
  else if (!parent?.script && !above.has(p.pid) && all.has(p.pgid)) waiting.push(row(p))
}
const longest = (a, b) => b.seconds - a.seconds
console.log(JSON.stringify({ name: "hasznoserver", places: 2, running: running.sort(longest), waiting }))
'
