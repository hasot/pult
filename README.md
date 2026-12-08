# Pult

A native macOS control panel for coding agents: **Claude Code, Codex and Gemini** in one window.
Every task and chat gets its own git worktree, multi-step flows run agents one after another, and
models can review each other blindly so you see which one actually did the better job.

> **Status:** early prototype (0.1). The interface and agent prompts are in Russian for now.
> [README на русском](README.ru.md)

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
- **Overview screens.** Process tree per agent with CPU/RAM, plugins and skills map, launchd services,
  Linear board (read-only), usage per model.
- **AI-driven setup.** On first launch Pult checks what is installed and installs the ACP adapters. Then
  an agent looks around your Mac (`pult scan`), proposes which projects and vault to add, asks you, and
  applies only what you approved. Any agent can change settings later through the same CLI.

## Requirements

- macOS 14+, Swift 5.10+ toolchain (Xcode or Command Line Tools)
- At least one engine, already logged in:
  [Claude Code](https://docs.anthropic.com/en/docs/claude-code) (`claude`), [Codex CLI](https://github.com/openai/codex) (`codex`),
  or Gemini through the Antigravity CLI (`agy`)
- Node.js and npm (for the ACP adapters of Claude Code and Codex)
- Optional: `gh` (PR status), `LINEAR_API_KEY` in your shell (Linear board), Obsidian

## Run

```bash
git clone https://github.com/hasot/pult && cd pult
bin/pult-app                          # builds a release binary and starts Pult
./bin/build-app.sh && open Pult.app   # or build an app bundle
```

On first launch, follow the setup: install the adapters, then let the setup agent find your projects.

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
```

Data lives in `~/Library/Application Support/Pult` (`PULT_SUPPORT` overrides it, which is useful for a test instance).

## Contributing

Issues and pull requests are welcome. The code is a single Swift package (`Sources/Pult`), with no
dependencies beyond the system frameworks and the ACP adapters. Good first areas: English localization,
tests, and a signed and notarized release build.

## License

MIT, see [LICENSE](LICENSE).
