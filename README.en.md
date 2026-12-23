# hasznoserver

[Magyar](README.md) | **English**

Turns a Linux machine at home or in the office into a server that does the heavy work (type checks, builds, tests)
instead of your development machine. We use it ourselves to build [Haszno](https://haszno.com).

## Why it exists

Several AI agents work on one machine at the same time, and each of them builds and tests. A few of those side by side
use up the memory, the machine freezes, and the browser and the editor get killed. In the cloud you pay for it by the minute.

A spare machine with 16 GB of memory is enough. This package adds:

- **A line.** Any number of sessions can ask for a check. At most two run at a time, the second only with enough memory free.
- **Only committed code is sent**, and only the part the server does not have yet. Your `.env` is not.
- **Small ones first.** A few test files or a type check do not wait behind long builds.
- **Never the same twice.** When the same commit passed the same command within a day, you get that result back.
- **A new commit replaces the old one.** The older check of the same branch ends and the next one starts.
- **What hangs is stopped.** Five minutes without progress, or 90 minutes in all.
- **A throwaway Postgres** for tests (`--db`), in memory, new for every run.

## What you need

- **Server:** Linux with systemd (tested on Ubuntu), Node 20 or newer, git, at least 8 GB of memory (16 recommended),
  25 GB of free disk.
- **Your machine:** Linux, bash, git, Node, ssh. (Not tested on macOS.)
- **The project:** git, with `pnpm-lock.yaml` or `package-lock.json`. In other projects your command installs the dependencies.

## Setup

**1. A separate user on the server**, without `sudo`:

```bash
sudo adduser --disabled-password checks
```

**2. An SSH key.** Put your machine's public key (`~/.ssh/id_ed25519.pub`) into `/home/checks/.ssh/authorized_keys` on
the server, then log in once by hand to accept its fingerprint: `ssh checks@server`. If the server is on another network,
use a private network such as Tailscale. Do not open SSH to the internet.

**3. The package on your own machine:**

```bash
git clone https://github.com/haszno-labs/hasznoserver ~/hasznoserver
mkdir -p ~/.local/bin && ln -s ~/hasznoserver/bin/hasznoserver ~/.local/bin/hasznoserver
hasznoserver setup checks@server
```

`setup` looks for what is missing, puts pnpm and Postgres into `~/gate` on the server, and remembers the server. It needs
no root rights and can be run again.

## Use

In your project's folder, after a commit:

```bash
hasznoserver check "pnpm run build"
hasznoserver check --db "pnpm exec vitest run test/auth.test.ts"
hasznoserver status
```

The exit code is your command's. **96** means there is no result (the server is not reachable, or a newer commit came):
that is not a failed test.

For an AI agent this is enough in `CLAUDE.md` or `AGENTS.md`:

```
Builds, tests and type checks do not run on this machine. Commit, then: hasznoserver check "<command>".
Exit code 96 is not a failure but a missing result: ask again.
```

## Connect it to Haszno

The line works without Haszno and needs no account. If you have a Haszno shop, an agent or a script on the same always-on
machine can watch your shop too.

1. Make a **read** token: [haszno.com → API keys](https://haszno.com/app/api-kulcsok).
2. Do not use the `checks` user for this, but another one. Whatever you send for a check runs as `checks` and could read the token.
3. As that other user, with Claude Code on the machine:

```bash
claude mcp add haszno -e HASZNO_API_TOKEN=haszno_xxxx -- npx -y @haszno/mcp
```

Then ask it for market prices, keywords or your shop's products. From the command line
[haszno-cli](https://github.com/haszno-labs/haszno-cli) does the same, for example watching new orders:
`haszno orders watch --json`. All tools are described in [haszno-mcp](https://github.com/haszno-labs/haszno-mcp).

## Security

- The server **runs what you send it**, including install scripts of dependencies. Read a stranger's branch or pull
  request before you send it.
- Give the `checks` user no `sudo` rights, and keep no keys or passwords there.
- Committed files and check output stay in `~/gate` on the server for a few days at most, git objects for a few weeks.

## How it works

Your machine sends the commit over SSH into a shared repository (`~/gate/repo.git`) and takes a place in line. When its turn
comes, the server writes the files, installs the dependencies and runs the command with a 6 GB memory cap and low priority.
There is no daemon and no open port, only SSH. The details are in the comments of
[`lib/remote-check-run.sh`](lib/remote-check-run.sh).

To remove it: delete `~/gate` on the server, and `~/.config/hasznoserver` and the `hasznoserver` link on your machine.

## License

MIT
