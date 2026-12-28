<div align="center">

<img src="assets/logo.svg" alt="" width="72">

# hasznoserver

**Your spare Linux machine runs the builds and tests. Your own machine stays fast.**

<img src="assets/gb.svg" alt="🇬🇧"> **English** &nbsp;·&nbsp; <a href="README.hu.md"><img src="assets/hu.svg" alt="🇭🇺"> Magyar</a>

[![test](https://github.com/haszno-labs/hasznoserver/actions/workflows/test.yml/badge.svg)](https://github.com/haszno-labs/hasznoserver/actions/workflows/test.yml)

<img src="assets/how-en.svg" alt="Your machine sends commits over SSH; the server runs them in a line and sends back the output" width="860">

</div>

Turns a Linux machine at home or in the office into a server that does the heavy work (type checks, builds, tests)
instead of your development machine. We use it ourselves to build [Haszno](https://haszno.com).

## Why it exists

Several AI agents work on one machine at the same time, and each of them builds and tests. A few of those side by side
use up the memory, the machine freezes, and the browser and the editor get killed. In the cloud you pay for it by the minute.

A spare machine with 16 GB of memory is enough. This package adds:

- **A line.** Two big checks can run at once. If memory allows, up to four small checks can run alongside them,
  each in its own copy. One script test (`node --test <files>` or `bash ….test.sh`, without `--db`) has a separate place.
- **Only committed code is sent**, and only the part the server does not have yet. Your `.env` is not.
- **Small checks** run Vitest on named files or subfolders, or check types in one package (`pnpm --filter app typecheck`
  or `pnpm exec tsc --noEmit`). Up to 12 named Vitest test files or a type check go ahead of waiting builds.
  A project-wide `pnpm typecheck` gets that priority but needs a big place.
- **Never the same twice.** When the same commit passed the same command within a day, you get that result back
  (for one command, or several joined with `&&`).
- **A new commit replaces the old one.** The older check of the same branch ends and the next one starts.
- **What hangs is stopped.** Five minutes without progress, or 90 minutes in all.
- **A throwaway Postgres** for tests (`--db`), in memory, new for every run.

## What you need

- **Server:** Linux with systemd (tested on Ubuntu 24.04), an SSH server (`sudo apt install openssh-server git`), Node 20
  or newer, at least 8 GB of memory (16 recommended), 25 GB of free disk. Ubuntu's own `nodejs` package can be too old: take
  it from [nodesource](https://github.com/nodesource/distributions), not from snap.
- **Your machine:** Linux, bash, git, Node, ssh. (Not tested on macOS.)
- **The project:** git, with `pnpm-lock.yaml` or `package-lock.json`. In other projects your command installs the dependencies.

## Setup

**1. A separate user on the server**, without `sudo`:

```bash
sudo adduser --disabled-password checks
```

**2. An SSH key.** On your own machine (the first line only if you have no `~/.ssh/id_ed25519.pub` yet):

```bash
ssh-keygen -t ed25519
scp ~/.ssh/id_ed25519.pub you@server:/tmp/checks.pub
```

On the server, with your own user:

```bash
sudo install -d -m 700 -o checks -g checks /home/checks/.ssh
sudo install -m 600 -o checks -g checks /tmp/checks.pub /home/checks/.ssh/authorized_keys
```

Then log in once by hand (`ssh checks@server`), accept the server's fingerprint, and leave with `exit`. A key with a passphrase has to be in
`ssh-agent`. Another port or a jump host goes into `~/.ssh/config`. If the server is on another network, use a private
network such as Tailscale. Do not open SSH to the internet, and turn off password logins.

**3. The package on your own machine:**

```bash
git clone https://github.com/haszno-labs/hasznoserver ~/hasznoserver
mkdir -p ~/.local/bin && ln -s ~/hasznoserver/bin/hasznoserver ~/.local/bin/hasznoserver
hasznoserver setup checks@server
```

`setup` looks for what is missing, puts pnpm and Postgres into `~/gate` on the server, and remembers the server. It needs
no root rights and can be run again. If the command is not found, log in again: a new `~/.local/bin` is only then on the PATH.

## Use

In your project's folder, after a commit:

```bash
hasznoserver check "pnpm run build"
hasznoserver check --db "pnpm exec vitest run test/auth.test.ts"
hasznoserver status
```

<img src="assets/check.svg" alt="A check from the terminal" width="720">

The exit code is your command's. **96** means there is no result, and the message says why: the server is not reachable, a
newer commit came, the dependencies could not be installed, the check hung, or it ran out of memory.

For an AI agent this is enough in `CLAUDE.md` or `AGENTS.md`:

```
Builds, tests and type checks do not run on this machine. Commit, then: hasznoserver check "<command>".
Exit code 96 is no test result: read the message. Server not reachable: ask once more. Install failed, stopped or out of
memory: fix the cause first. A newer commit came: do not repeat it.
```

## See it in Claude Code

`hasznoserver hud` prints the same state as a few coloured lines, and marks the check of the commit you are on. In
`~/.claude/settings.json`:

```json
{ "statusLine": { "type": "command", "command": "~/.local/bin/hasznoserver hud", "refreshInterval": 10 } }
```

It asks the server at most every 10 seconds for all sessions together, never makes the status line wait, and prints
nothing when the server is idle or not reachable.

### Together with FreeSwarm

[FreeSwarm](https://github.com/opencue/freeswarm) runs small tasks on free models side by side, and has a status line of its
own. The two belong together: many workers edit on your machine, one line on the server checks their commits.

<img src="assets/hud-freeswarm.svg" alt="Claude Code status line: the server's line, and the FreeSwarm workers under it" width="720">

Save this as `~/.local/bin/statusline`, make it executable (`chmod +x`), and name it as the `command` above:

```bash
#!/usr/bin/env bash
input=$(cat)
~/.local/bin/hasznoserver hud <<< "$input"
~/.local/bin/claude-fcc-hud <<< "$input"
```

**The logos** need a font, and a terminal that can give it single characters. In [kitty](https://sw.kovidgoyal.net/kitty/)
copy `assets/HasznoserverMarks.ttf` to `~/.local/share/fonts`, add the line below to `kitty.conf`, and put
`HASZNOSERVER_LOGO=1` in front of `~/.local/bin/hasznoserver hud`. Then restart kitty. Without the font you see plain characters.

```
symbol_map U+1F9FF,U+1F41D Hasznoserver Marks
```

## Options

| | |
| --- | --- |
| `--db` | a throwaway Postgres; its address is in `DATABASE_URL` and `TEST_DATABASE_ADMIN_URL` |
| `--ready` | for the last check before a merge: goes ahead in line, if the branch contains the newest `origin/main` |
| `HASZNOSERVER_SSH` | the server for this one command, instead of the saved one |
| `HASZNOSERVER_GATE` | the full check of your project, `pnpm gate` by default; `--ready` counts only with this command |
| `REMOTE_CHECK_FRESH=1` | run again although the same commit has passed |

Not handled: shallow clones (run `git fetch --unshallow` first), submodules, and Git LFS files.

## Connect it to Haszno

The line works without Haszno and needs no account. If you have a Haszno shop, an agent or a script on the same always-on
machine can watch your shop too.

1. Make a **read** token: [haszno.com → API keys](https://haszno.com/app/api-kulcsok).
2. Do not use the `checks` user for this, but another one. Whatever you send for a check runs as `checks` and could read the token.
3. As that other user, with Claude Code on the machine:

```bash
claude mcp add haszno -e HASZNO_API_TOKEN=haszno_xxxx -- npx -y @haszno/mcp
```

The token stays in that user's Claude settings and shell history: use a read token, and delete it on the site when you
no longer need it.

Then ask it for market prices, keywords or your shop's products. From the command line
[haszno-cli](https://github.com/haszno-labs/haszno-cli) does the same, for example watching new orders:
`haszno orders watch --json`. All tools are described in [haszno-mcp](https://github.com/haszno-labs/haszno-mcp).

## Security

- The server **runs what you send it**, including install scripts of dependencies. Read a stranger's branch or pull
  request before you send it.
- **One server is one circle of trust.** Every project runs as the same user, so a harmful dependency of one can read the
  others' code, change stored results, and reach your home network. For work you trust less, use another user or machine.
- Give the `checks` user no `sudo` rights, and keep no keys or passwords there.
- The whole git history of the commit is sent, so also a password that a later commit removed. Files and output are deleted
  after a few days; git objects that nothing needs any more in a weekly cleanup, once they are two weeks old. The
  package store (`~/gate/pnpm-store`) is not emptied.

## How it works

Your machine sends the commit over SSH into a shared repository (`~/gate/repo.git`) and takes a place in line. When its turn
comes, the server writes the files, installs the dependencies and runs the command with a memory cap of 6 GB (5 GB in a small place, 2 GB for script tests) and low priority.
There is no daemon and no open port, only SSH. The details are in the comments of
[`lib/remote-check-run.sh`](lib/remote-check-run.sh).

To remove it: delete `~/gate` on the server, and `~/.config/hasznoserver` and the `hasznoserver` link on your machine.

## License

MIT. The Haszno name and logo are not part of it.
