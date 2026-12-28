#!/usr/bin/env node
// `hasznoserver hud`: the server's line for a status line (Claude Code hands its JSON on stdin) or a terminal.
// Prints nothing when nothing runs or waits. The state is kept for 10 seconds for all sessions together, and is never
// waited for: an old one starts a refresh in the background, and the next status line shows it.
// After a failure it is left alone for 3 minutes: some servers lock out who fails to log in often.
// HASZNOSERVER_LOGO=1: draw the logo, for terminals with assets/HasznoserverMarks.ttf (see the README).
import { spawn, spawnSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { mkdirSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

const self = fileURLToPath(import.meta.url)
const dir = join(process.env.XDG_RUNTIME_DIR || join(homedir(), '.cache'), 'hasznoserver')
// One state for each server, for a session that names another one in HASZNOSERVER_SSH.
const key = process.env.HASZNOSERVER_SSH ? `-${createHash('sha256').update(process.env.HASZNOSERVER_SSH).digest('hex').slice(0, 8)}` : ''
const file = join(dir, `status${key}.json`), failed = `${file}.failed`, lock = `${file}.lock`
const age = (path) => { try { return (Date.now() - statSync(path).mtimeMs) / 1000 } catch { return Infinity } }

if (process.argv[2] === '--refresh') {
  mkdirSync(dir, { recursive: true, mode: 0o700 })
  if (age(lock) > 30) rmSync(lock, { recursive: true, force: true }) // left by a killed refresh
  try { mkdirSync(lock) } catch { process.exit(0) }
  try {
    const run = spawnSync(join(dirname(self), 'status.sh'), { encoding: 'utf8' })
    if (run.status === 0) { writeFileSync(`${file}.new`, run.stdout); renameSync(`${file}.new`, file); rmSync(failed, { force: true }) }
    else writeFileSync(failed, '')
  } finally { rmSync(lock, { recursive: true, force: true }) }
  process.exit(0)
}

let input = {}
if (!process.stdin.isTTY) try { input = JSON.parse(readFileSync(0, 'utf8')) } catch { /* not a status line */ }
if (age(file) > 10 && age(failed) > 180) spawn(process.execPath, [self, '--refresh'], { detached: true, stdio: 'ignore' }).unref()
if (age(file) > 90) process.exit(0)
let state
try { state = JSON.parse(readFileSync(file, 'utf8')) } catch { process.exit(0) }
if (!state.running.length && !state.waiting.length) process.exit(0)

const color = !process.env.NO_COLOR
const paint = (code) => (text) => color ? `\x1b[${code}m${text}\x1b[0m` : text
const dim = paint('2'), bold = paint('1'), green = paint('32'), yellow = paint('33'), cyan = paint('1;36')
const time = (n) => n < 60 ? `${n}s` : n < 3600 ? `${Math.floor(n / 60)}m` : `${Math.floor(n / 3600)}h ${String(Math.floor(n % 3600 / 60)).padStart(2, '0')}m`
/** What a command does, in a few words; the command itself when it is none of the usual ones. */
function label(cmd) {
  const parts = [], tests = new Set(cmd.match(/\S+\.test\.\w+/g)).size
  if (/\btsc\b|typecheck/.test(cmd)) parts.push('typecheck')
  if (tests) parts.push(tests === 1 ? '1 test file' : `${tests} test files`)
  else if (/vitest|\btest\b/.test(cmd)) parts.push('tests')
  if (/\bbuild\b/.test(cmd)) parts.push('build')
  return (parts.join(' + ') || cmd.replace(/[\p{Cc}\p{Cf}]/gu, ' ')).slice(0, 34)
}
const folder = input.workspace?.current_dir || input.cwd || process.cwd()
const head = spawnSync('git', ['-C', folder, 'rev-parse', '--short=12', 'HEAD'], { encoding: 'utf8' }).stdout?.trim()
const rows = [
  ...state.running.map((r) => ({ ...r, mark: green('●'), where: green(r.small ? 'running (small)' : 'running') })),
  // Of those that wait: the first three, and the ones for this folder's commit wherever they stand.
  ...state.waiting.map((r, i) => ({ ...r, i, mark: yellow('◯'), where: yellow(`#${i + 1} in line`) })).filter((r) => r.i < 3 || r.head === head),
].map((r) => ({ ...r, what: label(r.command) }))
const wide = Math.max(...rows.map((r) => r.what.length))
const counts = [state.running.length && `${state.running.length} running`, state.waiting.length && `${state.waiting.length} waiting`].filter(Boolean)
const more = state.running.length + state.waiting.length - rows.length
const lines = rows.map((r) => `${r.mark} ${dim(r.head.slice(0, 8))}  ${(r.head === head ? bold : String)(r.what.padEnd(wide))}  ${r.where}${dim(` · ${time(r.seconds)}`)}${r.head === head ? cyan(' · yours') : ''}`)
if (more > 0) lines.push(dim(`+${more} more`))
console.log([`${process.env.HASZNOSERVER_LOGO ? '\u{1F9FF}' : color ? '\x1b[1;97m┣\x1b[38;2;74;222;128m┓\x1b[0m' : 'h'} ${cyan('Hasznoserver')} ${dim('·')} ${counts.join(' · ')}`,
  ...lines.map((l, i) => `${i === lines.length - 1 ? '└─' : '├─'} ${l}`)].join('\n'))
