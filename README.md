# agent-ops

[![CI Status](https://github.com/yakubzze/agent-ops/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/yakubzze/agent-ops/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Platforms](https://img.shields.io/badge/OS-Linux%20%7C%20macOS%20%7C%20Windows-708090.svg)](#)

`// durable context for real agent work`

Three things break when you run AI coding agents on real projects, in this order:

1. **Your agent's memory quietly stops persisting.** Not with an error — it just
   starts reading somewhere else.
2. **Two agents on one checkout commingle their work.** One commit sweeps up the
   other's half-finished edits.
3. **Your notes rot.** A file that was true when written is wrong an hour later,
   and the agent reading it can't tell.

Every rule here exists because one of those happened first. The failure is
written next to the rule, with what it cost.

> **v0.2 preview.** The rules are stable; the scripts and file formats may still
> change before v1. Preview a dry run before migrating real memory, and keep the
> backup until you have verified the result.

## What each failure cost

**Memory that stops persisting.** Agents key per-project state by where the
project lives. Move the repo, clone it somewhere else, rename a parent folder —
the key changes, the agent finds nothing, and starts fresh. Nothing warns you.
That burned roughly six weeks of accumulated project memory before anyone noticed,
then hit a second project twice and a third three times, because the symptom
("the agent forgot") looks like a model problem rather than a filesystem one.

There is a sharper edge on the way out. When you finally move memory to a stable
home, both sides may already hold notes — and they may not be the same notes. One
project had four on one side and eighteen entirely different ones on the other. A
blind copy would have destroyed the eighteen. That is why `link-memory` refuses to
run when both sides have content.

**Two agents, one checkout.** Their edits interleave. `git status` changes between
one agent's own consecutive tool calls, so anything it reasoned about a moment ago
may already be false. `git add -A` — the natural thing for an agent to reach for —
sweeps the other session's half-finished work into your commit. If push deploys,
that ships.

Measured the other way too: three sessions, one repo, one day, zero lost work, and
one session independently verified another's commits and caught a real error in
them. The difference was a written claim and a rule about who commits what.

**Notes that rot.** A fresh entry gets appended next to a stale one. Both are
dated, both are confident, neither is marked wrong. The agent reads whichever sits
higher or sounds more certain — and reports it as fact. One handoff confidently
described an open task that had been finished for days, because three stale
entries outweighed one fresh correction in the same file.

## The three rules

1. **Choose your memory location explicitly.** It must not be derived from where
   your code happens to sit.
2. **One working tree has one writer.**
3. **Exactly one file is allowed to go stale, and it carries its own expiry
   rules.**

[PROTOCOL.md](PROTOCOL.md) is the full specification: the reasoning, the edge
cases, and the concurrency model. This README gets you running.

## What is universal, and what ships today

The three rules are about how agents and filesystems behave, not about one
product. They apply wherever an agent persists state per project, more than one
session can touch a tree, or notes are read back later.

The **tooling** currently implements one adapter: Claude Code. That is what the
scripts audit and what the templates name, because it is what has been tested
end to end. Everything else here — the rules, `NOW.md`, the note format, the claim
protocol — is plain Markdown and transfers directly.

If you use another agent, [PROTOCOL.md](PROTOCOL.md#applying-the-invariants-elsewhere)
has the questions to ask of your tool, and both scripts take a
`--projects-dir` / `-ProjectsDir` argument so they can audit any equivalent layout.
Adapters for other tools are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md).

## Start here

Clone it and read before you run anything. Nothing installs globally; the scripts
run from the checkout and the templates are yours to copy.

```bash
git clone https://github.com/yakubzze/agent-ops.git
cd agent-ops
```

Audit what you have. The doctor is read-only:

```bash
# macOS / Linux
./scripts/memory-doctor.sh

# Windows
pwsh ./scripts/memory-doctor.ps1
```

It reports, per project, whether memory sits somewhere stable or at a path that
will orphan itself the next time the code moves. It exits non-zero when anything
needs attention, so it works as a pre-flight check. Pass `-StableRoot` (or
`--stable-root`) to have it verify that links actually land inside the store you
chose, rather than just that they resolve.

A link whose store is gone is `ORPHAN`. A link whose store is there but holds a
file that cannot be read — a permission error, or a cloud placeholder that failed
to download — is `UNREADABLE`: still a failure, but not a missing store, so do not
recreate it. Let sync settle and run the doctor again.

It also reads the `.claude` settings of the current directory and reports a
declared `autoMemoryDirectory` that cannot work as written — a relative value the
agent will ignore, a directory that does not exist, or an absolute path in a
settings file that is itself inside a synced folder. It does not resolve settings
precedence, so this tells you the declaration would fail if applied, not that it
was applied. Point it elsewhere with `--project-dir` (repeatable), or turn it off
with `--skip-settings-check`.

### Give Claude Code a stable memory directory

Claude Code can be told where to keep memory, which is cleaner than any
filesystem surgery. Put this in the project's `.claude/settings.local.json`
(personal) or `.claude/settings.json` (team-shared, after review):

```json
{
  "autoMemoryDirectory": "~/agent-memory/my-app"
}
```

The value must be absolute or begin with `~/`. Project and local settings take
effect only after you accept Claude Code's workspace-trust dialog for that folder.
Inspect the path before accepting — the gate exists because a cloned repository
can otherwise redirect where memory gets written.

> **If the project itself lives in a synced folder, use a link instead.**
> `.claude/settings.local.json` is per-machine only while it sits on one machine.
> Put the project inside iCloud, Dropbox or OneDrive and that file syncs like any
> other, carrying one machine's absolute path to a machine where it does not
> exist. The agent then writes memory somewhere local and nothing warns you —
> rule 1's own failure, arriving through rule 1's own fix.
>
> `~/agent-memory/my-app` survives syncing because `~` resolves per machine. A
> path *into* the synced folder usually does not: the same store is
> `~/Library/Mobile Documents/…` on macOS and `~/iCloudDrive/…` on Windows, so no
> single string is correct on both. There, a per-machine link is the mechanism and
> the setting is the fallback — the reverse of the advice above. The doctor flags
> this case.

The same JSON is in [`examples/claude-settings.json`](examples/claude-settings.json):

```bash
cd /path/to/my-app
mkdir -p .claude
cp /path/to/agent-ops/examples/claude-settings.json .claude/settings.local.json
```

You can also keep one settings file per repository outside the repository and
start with `claude --settings /absolute/path/to/my-app.json`. User settings at
`~/.claude/settings.json` apply to every project, so do not put a project-specific
directory there unless that profile serves exactly one project.

### Verify what actually loaded

Inside Claude Code:

```text
/memory
/context
```

`/memory` browses configured locations and opens the memory directory — but it
lists files that may not exist, so it is not proof that anything loaded.
`/context` shows what is actually in the live context. Check there.

Claude loads only the first **200 lines or 25 KB of `MEMORY.md`**, whichever comes
first. Keep it a concise index and let detail live in topic files it reads on
demand.

### Run it on every session

A check you have to remember is a check you will skip. Claude Code's `SessionStart`
hook runs the doctor before you type anything:

```json
{
  "hooks": {
    "SessionStart": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "pwsh",
            "args": [
              "-NoProfile",
              "-File",
              "<path-to>/agent-ops/scripts/memory-doctor.ps1",
              "-Hook",
              "-StableRoot",
              "<your-store-root>"
            ],
            "timeout": 30
          }
        ]
      }
    ]
  }
}
```

On macOS and Linux, run `bash` against `<path-to>/agent-ops/scripts/memory-doctor.sh`
with `--hook --stable-root <your-store-root>`. Hook mode prints nothing while
everything is healthy, so a clean setup adds nothing to your session. Otherwise it
prints a short report: the entries that need attention (at most 12, so the report
stays well inside the 10,000 characters of hook output Claude Code passes on
whole), the counts, one line per problem category, and the command that shows the
full report.

**The hook must exit 0, or the agent never sees the report.** Claude Code adds a
`SessionStart` hook's plain-text stdout to the agent's context only when the hook
exits 0; on any other exit code the output is dropped and the session shows at
most a one-line hook error ([hooks reference](https://code.claude.com/docs/en/hooks),
read 2026-09-30, Claude Code 2.1.283). The doctor's own exit 1 therefore silenced
its diagnosis. Measured on 2026-09-30: a setup running this hook with `-Quiet`
found dangling memory links at every session start, exited 1 every time, and the
links went unnoticed for weeks. `-Hook` / `--hook` exits 0 whatever it finds, and
names in its last line the code a manual run returns. Without the flag, manual and
CI runs keep exit codes 1 and 2. One gap is PowerShell's own: a parameter it
cannot bind at all, such as `-StableRoot` with no value, fails before the script
runs and still shows only as a hook error, so run the hook command once by hand.

**Put this in `~/.claude/settings.json`, not in a repository.** Both values in it
are facts about one machine — where you cloned this repo and where your store
lives — and neither is true on anyone else's. User settings apply to every
project, which is what you want: the failure this catches is not project-specific,
and a per-project copy would miss the projects you forgot to configure. Nothing
about wiring the check needs to be committed anywhere.

> **A check that always fails is not a check.** The doctor flags anything that
> needs attention — a non-zero exit when run by hand, a report in the session when
> run as a hook. That is what makes it usable as a gate — and useless the moment
> you leave something unattended. Two entries you have decided to live with mean
> every session opens with a report, and the day a third one appears, nothing
> about the output looks different.
>
> Measured: a setup running the doctor at every session start carried two
> `AT RISK` entries for months, so a failing doctor was already the normal state.
> When a directory move silently orphaned two more links, no session looked any
> different — and, as the hooks reference above says, the report of a hook that
> exits 1 never reached the agent at all. Both orphans were found later, by hand,
> during an unrelated audit — with the doctor detecting them correctly at every
> session start the whole time.
>
> Drive it to zero and keep it there. Fix an entry, or move its data somewhere the
> doctor calls stable. "Known bad, ignore it" is not a state you can hold for one
> entry — it costs you the whole alarm.

## Moving existing memory safely

Pointing at a new directory selects a new location. **It does not move what is
already in the old one.** For an existing project:

1. Record the current directory with `/memory` before changing anything.
2. Stop every session that could write either location.
3. Back up both. If the new location already has entries, compare and merge them
   deliberately — never copy one side over the other.
4. Copy the complete old tree, including hidden and non-Markdown files.
5. Apply the setting, restart, and verify with `/memory`, `/context` and a
   harmless read and write.
6. Keep the old copy until the new one has survived normal use and a restart.

### Link fallback

The link scripts are for when a native setting is unavailable, or when you must
preserve a layout that already expects `~/.claude/projects/<project>/memory`.

Stop sessions that can write either path, then preview:

```bash
# macOS / Linux
./scripts/link-memory.sh --project <slug> --store ~/agent-memory --dry-run

# Windows
pwsh ./scripts/link-memory.ps1 -Project <slug> -Store "$HOME\agent-memory" -DryRun
```

If the preview is right, repeat without the dry-run flag. The linker refuses to
guess when both sides hold entries, and keeps a timestamped backup — hold onto it
until `/memory`, `/context` and a direct file check all agree.

Both linkers also refuse nested links inside either memory tree. A relative link
can resolve to a different target once the tree moves, so replace it with
deliberate, self-contained content first.

> **Windows: link with PowerShell.** Git Bash can implement `ln -s` as a copy,
> which leaves two directories silently drifting apart — exactly the failure this
> repo exists to prevent. The shell linker detects that and refuses. The doctor
> is read-only and runs fine there.

The doctor reads the on-disk layout; it does not resolve settings. A directory it
calls `AT RISK` may be an inactive old location after you have configured a native
one — confirm with `/memory` before migrating anything.

## Worktrees: code is isolated, memory is not

A Git worktree is another checkout of the **same repository**, and Claude Code
shares one memory directory across a repository's worktrees and subdirectories.
Worktrees isolate branches and dirty files. They do not stop two sessions racing
on `MEMORY.md` or the same topic note.

An independent `git clone` is a different location and gets its own memory. Point
two clones at one store only when sharing is intentional, and coordinate writes
when they run at the same time.

```bash
git worktree add -b feat/agent-b ../app-agent-b
```

Claims in `NOW.md` help sessions coordinate, but they are signals, not locks. See
[the concurrency rule](PROTOCOL.md#rule-2--one-working-tree-one-writer) and the
[worked claim](examples/claim.md).

## Getting back to a session

Claude Code files every session under the folder it was started in, and
`claude --resume` finds it only from there. Once sessions spread over many
folders, getting back to yesterday's work starts with remembering where you
stood when you began it. `/resume` lists every project with Ctrl+A, but for a session from another folder
it prints a `cd … && claude --resume …` line for you to run instead.

`claude-sessions` does both steps. It lists the latest sessions from every
folder, newest first, and resumes the one you pick in its own folder:

```text
$ cr
Recent Claude Code sessions, newest first:
  1  now    ● Release notes for 0.3 · check the changelog wording…  agent-ops
  2  2 h      Invoice export · why does the CSV drop the VAT column…  billing-api
  3  1 d    × Logo sketches · try a heavier weight…                   logo-2026
     ● open in another window
     × folder no longer exists
Number to resume, words to search, Enter to quit:
```

Type a number to resume it, or words to search titles, last prompts and folders;
case and common accents are ignored. A session open in another window is marked,
and opening it a second time asks first: two windows writing one session breaks
the [one-writer rule](PROTOCOL.md#rule-2--one-working-tree-one-writer) too. It
reads Claude Code's transcripts, an undocumented format, and never writes to them.

```bash
# ~/.zshrc or ~/.bashrc
alias cr="$HOME/git/agent-ops/scripts/claude-sessions.sh"
```

```powershell
# $PROFILE
function cr { & "$HOME/git/agent-ops/scripts/claude-sessions.ps1" @args }
```

## Files in this repository

| Path | Purpose |
|---|---|
| `PROTOCOL.md` | The rules in full, with reasoning and edge cases |
| `templates/AGENTS.md` | Tool-neutral project guidance, in the open format |
| `templates/CLAUDE.md` | The Claude Code adapter: imports `@AGENTS.md`, adds only what is tool-specific |
| `templates/NOW.md` | Expiring short-term status and work claims |
| `templates/MEMORY.md` | Concise index for durable memory |
| `templates/memory-note.md` | One durable note = one fact |
| `scripts/memory-doctor.*` | Read-only audit of the on-disk memory layout and of a declared `autoMemoryDirectory` |
| `scripts/link-memory.*` | Migration with dry run, conflict refusal and rollback |
| `scripts/claude-sessions.*` | Lists recent Claude Code sessions from every folder and resumes one in its own folder |
| `examples/claim.md` | A worked coordination claim |
| `examples/claude-settings.json` | Minimal native memory-directory settings file |

`AGENTS.md` is an open format read by a growing set of tools, though support and
precedence differ by product. Claude Code does **not** read it natively, so the
included `CLAUDE.md` uses Claude Code's `@AGENTS.md` import — one source of
guidance, two tools, no second copy to drift.

## Compatibility

| Surface | Tested scope in this preview |
|---|---|
| Claude Code memory | Native memory-directory setting on current builds; verify yours with `claude --version` |
| Bash tooling | macOS and Linux; exercised in CI on GitHub-hosted macOS and Ubuntu runners |
| PowerShell tooling | PowerShell 7 on Windows, macOS and Linux; Windows uses a directory junction |
| Git Bash on Windows | Read-only doctor; the Bash linker refuses, so use the PowerShell one |
| Session picker | Claude Code 2.1.322 to 2.1.334 transcripts, an undocumented format; in Git Bash it cannot see which sessions are open |
| Other coding agents | Rules and templates transfer; no storage adapter ships yet |

This describes what has been tested, not everything these files might happen to
work with.

## Choosing a store

`~/agent-memory/my-app` — local, per project — is the least surprising default and
the right answer for most people. You get rule 1's protection without depending on
anything else.

| Store | When it makes sense |
|---|---|
| Local directory | One machine. Simplest thing that works. |
| A private Git repo | You want history and diffs on your notes. |
| Cloud folder (OneDrive, Google Drive, iCloud, Dropbox) | You work from more than one machine. |
| Syncthing or similar | Same, without a provider in the middle. |

Nothing in the protocol changes between these — the store is a path.

**If you sync, three things will bite you.** Each machine needs its own link or
setting, because the path differs per machine; set one up, forget the other, and
that one silently writes somewhere local. Worse, if the project lives inside the
synced folder, its `.claude` settings sync too — so a correct absolute path
written on one machine arrives broken on the other, and you did not forget
anything. And on-demand files — OneDrive Files
On-Demand, Google Drive streaming, iCloud Optimise Storage — leave placeholders
that look like real files in a listing but fail on read. An agent hits a cloud
error instead of the note, which surfaces as "permission denied" or an empty read.
Neither looks like "this was never downloaded". The doctor reports it as
`UNREADABLE` rather than calling the store missing. Pin the store to
always-keep-local, and watch for conflict copies like `MEMORY 2.md`.

### Before you sync anything

Memory can contain filenames, internal URLs, architecture notes, names, customer
context, and text pasted from tool output. **Never put credentials, tokens,
private keys or regulated data there.** Git preserves removed text in history;
sync providers keep additional copies and often retain deleted versions. Check the
provider, repository visibility, access controls, retention and your
organisation's policy first. [SECURITY.md](SECURITY.md) has the compact threat
model.

## What this is not

Not a framework, not a dependency, not a methodology to adopt wholesale. A set of
conventions that survived contact with real projects, plus the scripts that make
the first rule enforceable.

Take the parts that map to how you already work. The file layout matters least —
start from what each failure cost.

## Why this exists

I run several projects with agents doing real work in them — shipping code,
holding context across weeks, sometimes three sessions at once. Everything here
was learned the expensive way and is written down so you don't have to pay for it
twice.

Contributions welcome — start with [CONTRIBUTING.md](CONTRIBUTING.md), and follow
[CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md).

Built by [yakubzze](https://gtlr.studio). MIT.

## References

- [Claude Code: memory and the memory directory setting](https://code.claude.com/docs/en/memory)
- [Claude Code: debug configuration with `/memory` and `/context`](https://code.claude.com/docs/en/debug-your-config)
- [Claude Code CLI: `--settings`](https://code.claude.com/docs/en/cli-usage)
