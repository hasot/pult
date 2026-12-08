# Pult

A native macOS control panel for coding agents: **Claude Code, Codex and Gemini** in one window.
Every task and chat gets its own git worktree, multi-step flows run agents one after another, and
models can review each other blindly so you see which one actually did the better job.

> **Status:** early prototype (0.1). The interface and agent prompts are in Russian for now.
> [README на русском](README.ru.md)

## Install

1. Download `Pult-<version>.dmg` from [Releases](https://github.com/hasot/pult/releases/latest).
2. Open the DMG and drag **Pult** onto **Applications**.
3. Start Pult from Applications or Launchpad (the app is called «Пульт»).

**"Pult can't be opened" or "Apple could not verify…".** Builds that are not notarized yet are blocked
by Gatekeeper on first launch. Allow Pult once, using any one of these:

- **System Settings → Privacy & Security**, scroll down to the message about Pult, click **Open Anyway**
  and confirm. This works on every macOS version.
- On macOS 14: right-click Pult.app in Finder → **Open** → **Open**.
- In Terminal: `xattr -dr com.apple.quarantine /Applications/Pult.app`

Notarized builds open after the usual "downloaded from the internet" confirmation.

**First launch.** The setup wizard checks what is on your Mac and walks you through the rest:

- At least one engine must be installed and logged in: `claude` (Claude Code), `codex` (Codex CLI) or `agy`
  (Gemini through Antigravity). Log in from Terminal first, then start Pult.
- Node.js with npm: the wizard installs the ACP adapters for Claude Code and Codex with npm into
  `~/Library/Application Support/Pult/adapters`.
- Xcode Command Line Tools (`xcode-select --install`) for `git` and `python3`, which the bundled `pult` CLI uses.
- Then a setup agent looks around (`pult scan`), suggests projects and an Obsidian vault, and adds only what you approve.

Pult reads your login shell environment at start (`zsh -lic env`), so `PATH` and API keys from `~/.zshrc`
work even when it is opened from Finder. macOS may ask Pult for access to folders such as Documents where your
projects live; agents need that access to work there.

To update, replace Pult.app with the one from a newer DMG. Your data stays in `~/Library/Application Support/Pult`.

## Highlights

- **Three opinions, blind cross-review.** Claude, Codex and Gemini answer the same question independently,
  then grade each other's answers under hidden letters (accuracy, evidence, completeness, applicability,
  calibration). The best-rated author writes the final summary.
- **Team mode.** One model leads and the other two review and push back, for up to N rounds, until they agree
  or the dispute is escalated to you.
- **Blind judge and model rating.** After a task ends (or a chat goes quiet for 20 minutes), a model from a different
  family scores every step (work / review / summary) and lists the claims it checked; if it is unavailable, a third
  family steps in. The rating screen shows averages with 95% intervals, trends, per-criterion charts, a Bradley–Terry
  pairwise rating from "three opinions", judge-vs-you agreement and judge-free signals (review rounds, merged PRs).
  You can override any score and choose how the average is computed.
- **Worktree per task and chat.** Tasks run in parallel on their own branches with their own `PORT`, an env and
  packages setup script, PR status from `gh`, and running dev servers.
- **Flows.** Templates of stages (analysis, plan, work, review, verification, summary). Each stage can use
  its own engine and model.
- **Case file.** Every task keeps a feed, decisions and a summary. Optionally it is mirrored to an Obsidian vault.
- **Schedules.** Run a flow or a chat in a project on a schedule (weekdays at 09:00, every 6 hours…), with run history,
  pause and "run now". Missed runs catch up once when Pult starts. The Schedule screen also shows what is running now.
- **Retro.** Every Friday (or on demand, for any dates) Pult counts the period since the previous retro without a model:
  tasks, merged PRs, errors, how often you had to step in, usage, model scores, review outcomes, and how all of that
  changed since the previous retro. A model then checks each "what to change" item from the previous retro (done or
  not, with evidence), checks progress against your goals (notes tagged `цель` in `<vault>/goals`), and writes a
  section per project, the topics the time went to, how you talk to agents (where they misread you), the topics you
  were tagged on in Slack, how each model did, broken processes with a fix for each, and what to change next.
  Pult shows it as metric cards with change since last time, charts (activity by day, projects, your hours,
  work vs own projects, Slack tags, models) and one card per section; Obsidian gets the note with mermaid charts.
  A retro can cover everything or a single project (`pult retro --project <name>`, a scheduled retro with a project).
- **Overview screens.** Process tree per agent with CPU/RAM, plugins and skills map, launchd services,
  Linear board (read-only), usage per model.
- **AI-driven setup.** On first launch Pult checks what is installed and installs the ACP adapters. Then
  an agent looks around your Mac (`pult scan`), proposes which projects and vault to add, asks you, and
  applies only what you approved. Any agent can change settings later through the same CLI.

## Requirements

- macOS 14+ (Apple silicon or Intel)
- At least one engine, already logged in:
  [Claude Code](https://docs.anthropic.com/en/docs/claude-code) (`claude`), [Codex CLI](https://github.com/openai/codex) (`codex`),
  or Gemini through the Antigravity CLI (`agy`)
- Node.js and npm (for the ACP adapters of Claude Code and Codex)
- Optional: `gh` (PR status), `LINEAR_API_KEY` in your shell (Linear board), Obsidian

## Run from source

Building needs a Swift 5.10+ toolchain (Xcode or Command Line Tools).

```bash
git clone https://github.com/hasot/pult && cd pult
bin/pult-app                          # builds a release binary and starts Pult
./bin/build-app.sh && open Pult.app   # or build an app bundle
```

On first launch, follow the setup: install the adapters, then let the setup agent find your projects.

`bin/build-app.sh` writes `Pult.app` into the repo root. Release builds (DMG, zip, signing, notarization)
are described in [docs/RELEASING.md](docs/RELEASING.md).

## ⚠️ Safety

Agents run in **full-access mode** (`bypassPermissions` for Claude Code, `full-access` for Codex), and Pult
approves their permission requests automatically. They can run any command your user can run. Use Pult only
on repositories and machines where you are fine with that. Worktrees isolate branches, not the file system.

## Scripting and agent control

`bin/pult` is the entry point for scripts and agents:

```bash
pult scan                                        # projects, Obsidian vaults, tools on this Mac (JSON)
pult project add ~/code/my-app --group Work      # add a project
pult config set vault ~/Documents/Notes          # settings: vault, vaultFolder, worktreeSetup, envDonors, requestsDir, adapters
pult task create --project my-app --template chat --title "…" --body "…"
pult task status <id> | answer <id> "text" | stop <id> | resume <id>
pult schedule list | add --title "…" --project my-app --days weekdays --time 09:00 --body "…" | run <id>
pult retro [--from 2026-11-01] [--to 2026-12-08]  # retro now; default: since the previous retro
```

Data lives in `~/Library/Application Support/Pult` (`PULT_SUPPORT` overrides it, which is useful for a test instance).

## Contributing

Issues and pull requests are welcome. The code is a single Swift package (`Sources/Pult`), with no
dependencies beyond the system frameworks and the ACP adapters. Good first areas: English localization,
tests, and a signed and notarized release build.

## License

MIT, see [LICENSE](LICENSE).
