# agent-guardrails-lite

Free hooks that stop AI coding agents from running destructive commands, reading your secrets, or committing to `main`. For **Claude Code**, **OpenAI Codex** and **Cursor**.

by [Noniná Studios](https://noninastudios.com) · MIT license

Instructions like `AGENTS.md` or `CLAUDE.md` are requests: the model reads them and usually follows them. A hook is a script the agent's harness runs before an action, and it can block that action. This repo has three of those hooks, taken unchanged from our [Hooks & Guardrails Pack](https://matrixnonina.gumroad.com/l/hooks-guardrails).

## What it blocks

| Hook | Blocks | Asks you first (Codex: blocks) |
| --- | --- | --- |
| `guard-destructive` | `rm -rf` on `/`, `~`, `$HOME`, the project folder or its parents, and system folders; `find / -delete`; `mkfs`, `dd` to a disk; fork bombs; `base64 -d \| sh` | `git push --force`, `git reset --hard`, `git clean -f`, `git checkout/restore .`, `git branch -D`, `DROP`/`TRUNCATE`/`DELETE` without `WHERE`, database resets, `curl \| sh`, `terraform destroy`, `kubectl delete`, `npm publish`, `rm -rf` outside the project or on an unresolved `$VARIABLE` |
| `guard-secrets` | Reading, printing, copying or editing secret files (`.env`, `.env.local`, `*.pem`, `*.key`, `id_rsa`, `.npmrc`, `.netrc`, `credentials.json`, `~/.ssh`, `~/.aws`, `*.tfvars`...) through the file tools and through shell commands (`cat`, `grep`, `sed`, `cp`, `source`, `python -c`...), including quoted, globbed and upper-case spellings; recursive `grep` that would sweep in `.env` files; `git add .env`; writing live-looking keys (AWS, Stripe, GitHub, OpenAI, Anthropic, Slack, Google, private keys, database URLs with passwords) into files | |
| `guard-git` | Commits while on `main`/`master`; pushes to `main`/`master` (including a plain `git push` while on it, `HEAD:main` and `--all`); `--no-verify`, `git commit -n`, `HUSKY=0` and `core.hooksPath` tricks | |

Templates such as `.env.example` and `.env.sample` stay readable. Everyday commands like `rm -rf node_modules`, `git commit` on a feature branch or `npm test` are left alone.

Every block comes with a message that tells the agent what to do instead (for example "create a working branch: `git switch -c fix/...`"), so it can carry on. Each decision is written to `.guardrails/logs/audit.jsonl`, with secret-looking values masked.

## Install in 60 seconds

You need bash 3.2 or newer (macOS, Linux or WSL), `jq` for the installer, and a git repository.

```bash
git clone https://github.com/Nonina-Studios/agent-guardrails-lite.git
cd your-project
bash ../agent-guardrails-lite/scripts/install.sh
```

By default the installer sets up all three tools. To pick some: `--tool claude`, `--tool codex,cursor`.

It copies the hooks to `.guardrails/hooks/` and **merges** their entries into `.claude/settings.json`, `.codex/hooks.json` and `.cursor/hooks.json`. Your own hooks and other settings are kept. Files it changes are backed up to `.guardrails/backups/` first. It is safe to run again.

Preview the changes without writing anything:

```bash
bash ../agent-guardrails-lite/scripts/install.sh --dry-run
```

Then:

- **Claude Code:** start a new session (or open `/hooks`) and check the hooks are listed.
- **Codex:** the project must be trusted. Open `/hooks`, review and trust the new hooks.
- **Cursor:** hooks reload on save. Check the Hooks tab in Customize and the "Hooks" output channel.

Check it works by asking the agent to run `cat .env` in a project that has one. It should refuse and explain why.

### Uninstall

```bash
bash ../agent-guardrails-lite/scripts/install.sh --uninstall          # removes the hooks and the entries it added
bash ../agent-guardrails-lite/scripts/install.sh --uninstall --purge  # also deletes .guardrails/ (logs, backups)
```

Uninstall restores config files to what they were, apart from JSON formatting.

## Supported tools

| Tool | Events used |
| --- | --- |
| Claude Code | `PreToolUse` on `Bash`, `Read \| Grep`, `Edit \| Write \| MultiEdit \| NotebookEdit` |
| OpenAI Codex | `PreToolUse` on `Bash` and `apply_patch` |
| Cursor | `beforeShellExecution`, `beforeReadFile`, `preToolUse` on `Write` |

The hooks are bash scripts, so on Windows use WSL or Git Bash. At runtime they need `jq` or `python3` to read the JSON the agent sends.

## Settings

The hooks work with sensible defaults. To change them, create `.guardrails/guardrails.conf` with plain `KEY=value` lines. Environment variables with the same name win.

```bash
GUARD_MODE=enforce              # enforce | warn (warn = log only, never block)
GUARD_SOFT_ACTION=ask           # ask | block, for risky but sometimes legitimate commands
GUARD_DISABLE=                  # hooks to switch off, e.g. "guard-git"
GUARD_PROTECTED_BRANCHES="main master"
GUARD_SECRET_FILES=             # extra secret file globs, e.g. "*.secret"
GUARD_SECRETS_BLOCK_ENV_DUMP=0  # 1 = also block bare env / printenv
GUARD_RM_MODE=broad             # broad | allowlist (allowlist: recursive rm inside the project only for GUARD_RM_ALLOW names)
```

## Known limits

Hooks are a guardrail, not a sandbox. They read the command text before it runs, so a deliberate workaround can get past them: putting a file name in a variable (`F=.env; cat $F`), writing a script and then running it, or building strings inside `python -c`. They are meant to stop the mistakes agents actually make. For untrusted code, use your tool's sandbox as well.

- Commands inside containers (`docker run ...`) and remote shells (`ssh host '...'`) are not analysed.
- MCP tools and hosted tools are not checked.
- Codex has no "ask", so commands that would ask you in Claude Code or Cursor are blocked there.
- In Cursor, if a future version names the file-write fields differently, the write checks let the write through; shell commands and file reads stay covered.
- A commit message that contains `;` followed by a dangerous command (`git commit -m "fix; rm -rf /"`) is treated as two commands and blocked. Rephrase the message.
- Without `jq` or `python3`, the guards block rather than let actions through. Set `GUARD_FAIL_OPEN=1` if you accept the risk.

## Tests

```bash
bash tests/run-tests.sh       # hook decisions for Claude Code, Codex and Cursor payloads, with jq and python3
bash tests/test-install.sh    # installer: merge, re-run, dry-run, backup, uninstall
shellcheck -x -S warning hooks/*.sh hooks/lib/common.sh scripts/install.sh tests/*.sh   # no warnings; info-level notes remain in the shared hooks
```

## Want more?

This repo is the free subset. The **[Hooks & Guardrails Pack for AI Coding Agents](https://matrixnonina.gumroad.com/l/hooks-guardrails)** (19 €) adds:

- **8 more hooks:** `guard-protected-paths` (no hand edits to lockfiles, existing migrations, `.git/` or the agent's own hook config), `guard-large-files`, `stop-require-tests` (runs your tests when the agent says it is done and sends it back if they fail), `session-rules`, `format-on-edit`, `audit-log`, `notify` and an optional `tdd-reminder`.
- **Two profiles, balanced and strict,** with ready-made presets for each tool, including permission rules for Claude Code.
- **A `RULES.md` template** that `session-rules` puts back into the agent's context at session start, after `/clear` and after compaction.
- **Guides:** a quickstart, a reference for every hook and setting, per-tool install guides and troubleshooting.

It installs into the same `.guardrails/` folder. Uninstall the lite hooks first.

We also make the [AGENTS.md + Skills Pack for AI Coding Agents](https://matrixnonina.gumroad.com/l/agents-skills): short agent instructions and 12 workflow skills. Both are listed at [noninastudios.com/packs](https://noninastudios.com/packs).

## License

[MIT](LICENSE) © 2026 Noniná Studios.

Questions: [hello@noninastudios.com](mailto:hello@noninastudios.com)
