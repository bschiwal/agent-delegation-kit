# Working on this repo

This repo generates agent profiles for two platforms from one source. Read
`README.md` for what it does; this file is about changing it.

## The one rule

**Never put a model name in an agent source.** Agents name a `role`;
`registry/policy.json` maps roles to models. That indirection is the whole point -
Copilot's catalogue changes every few weeks, and a model hardcoded in fifteen
agent files is fifteen files to fix. `build.ps1` drops a stray `model` field and
warns.

## Where to make a change

| I want to... | Edit |
|---|---|
| Change which model a kind of work uses | `registry/policy.json` -> `roles` |
| Satisfy an employer model policy | `registry/policy.json` -> `workplace_overrides` |
| Add or reword an agent's prompt | `registry/agents/<name>.md` |
| Correct a price | Run `scripts/refresh-models.ps1 -Apply` - do not hand-edit |
| Change a merit score or note | `registry/models.json` - these are hand-maintained |
| Record which models your org actually allows | `scripts/set-availability.ps1` - do not hand-edit availability.json |
| Change how work is routed to agents (both orchestrators) | `templates/partials/delegation-core.md` |
| Change the main-session policy wrapper | `templates/claude-delegation.md` |
| Change when a subagent may run on Fable | `templates/claude-delegation.md` (the rule) and `hooks/fable-gate.ps1` (the enforcement) - keep them in step |
| Change when the main session is told to hand off | `$WarnAt` and `$StrongAt` at the top of `hooks/context-meter.ps1`, and the "One session per build pass" section of `templates/claude-delegation.md` |
| Update model prices for the cost estimate | `$Prices` at the top of `hooks/context-meter.ps1` |
| Change when the finish stamp shows | `$ShowAfterSeconds` at the top of `hooks/finish-time.ps1` |
| Change the turn budget deadlines | `Get-BudgetFooter` in `scripts/build.ps1`. `hooks/turn-budget.ps1` reads the numbers from the footer's wording, so reword the footer only together with the hook's regexes |
| Change Copilot's always-on model rules | `templates/model-routing.instructions.md` |
| Change the auto-refresh schedule | `.github/workflows/refresh-models.yml` |
| An agent can't see its MCP tools on some machine | `registry/mcp.json` - the server's name on that platform |
| Change the starter SQL query and lint scripts projects copy | `templates/project-tools/sql/` - starters only; each project owns its copy |
| Give an agent a different description in Copilot | `"copilot": { "description": ... }` in its source - replaces the shared one there |
| Apply an employer's model policy | `registry/policy.local.json` (gitignored; copy the `.example`) - never `policy.json`, which is public |

Record every behaviour change in `CHANGELOG.md`: what changed, why, and the
report that drove it. Check its **Settled decisions** table before you change
agent behaviour - if the change reverses a row, it needs new evidence.

After any change: `.\scripts\build.ps1`. Then `.\scripts\install.ps1` to pick it
up locally.

## In a config-only clone

If `registry/policy.local.json` sets `"config_only_clone": true`, this clone
pulls the kit but never pushes - typically a work machine. Here:

- **Change only** `registry/policy.local.json`, `registry/availability.local.json`
  (through `set-availability.ps1 -Local`) and `docs/feedback/local/`.
- **Never** edit agent sources, templates, scripts, `policy.json` or
  `models.json`, and never run `refresh-models.ps1 -Apply`. Those changes are
  lost or conflict on the next `git pull`, and `build.ps1` refuses to run over
  them.
- **A model update list** (models added, retired or now restricted): record the
  picker's list with `set-availability.ps1 -Local -Preset work`, adjust
  `role_overrides` in `policy.local.json` where a role's first choice is gone,
  then `build.ps1 -Preset work`. Report every SUBSTITUTED and fallback line,
  and never resolve one by editing `policy.json`. A model missing from
  `models.json` arrives with the public catalogue refresh - say so and wait.
- **An idea for the agents or rules** goes in a note in `docs/feedback/local/`,
  for the user to carry home. Don't make the change here.

## Generated files

`build/` and `docs/MODELS.md` are generated. Do not hand-edit them; the next build
overwrites. They are committed anyway so that cloning and running `install.ps1`
works without a build step.

In `templates/model-routing.instructions.md`, the regions between
`<!-- BEGIN:x -->` and `<!-- END:x -->` are filled in by `build.ps1`. Edit the
prose around them, not inside them.

## Agent source format

A `---` fenced **JSON** block, then the prompt as markdown. JSON rather than YAML
because PowerShell 5.1 parses JSON natively and has no YAML support without a
module, and this repo deliberately has no dependencies.

```markdown
---
{
  "name": "kebab-case-name",
  "role": "must exist in policy.json",
  "description": "When to delegate to this agent - this is what Claude and Copilot match on.",
  "claude":  { "tools": "Read, Grep", "maxTurns": 30 },
  "copilot": { "tools": ["read", "search"] }
}
---

You are a ...
```

Everything under `claude` or `copilot` passes through to that platform's
frontmatter verbatim, so any field either platform supports works without changing
the build script. `tools` is a comma-separated string for Claude and an array for
Copilot - that difference is in the platforms, not this repo.

**MCP tools** are declared abstractly, never as raw tool names in `tools`:

```json
"mcp": {
  "powerbi-modeling": { "tools": ["dax_query_operations"], "copilot": "tools" }
}
```

`registry/mcp.json` maps each server id to its Claude prefix
(`mcp__<prefix>__<tool>`) and its VS Code server name (`<server>/<tool>`). With
`"copilot": "server"` the Copilot build gets `<server>/*`, the form VS Code
documents. With `"copilot": "tools"` it gets single tools, which is narrower (the
reviewer gets only read-only DAX). VS Code silently ignores tools it can't
resolve, so write prompts that notice a missing tool and say so, rather than
assuming it's there.

**Local overrides.** `registry/policy.local.json` and `registry/availability.local.json` are
gitignored and override the matching preset. A build that uses either one writes to
`build/local/` (also gitignored) and records that in `build/last-build.json`, which
`install.ps1` reads. That separation is the protection: `build/` and `docs/MODELS.md`
are committed, so private policy must never be built into them. Before committing
after a work build, run a plain `.scriptsuild.ps1` so the committed output is the
public default.

**Platform-specific text** goes inside `<!-- IF:claude -->` ... `<!-- ENDIF -->`
or `<!-- IF:copilot -->` ... `<!-- ENDIF -->`. Use it only where the platforms
genuinely differ - skill preloading, whether the agent can be picked directly and
has to connect on its own. `"copilot": false` leaves an agent out of Copilot
entirely, but nothing uses it now. Don't reach for it without checking that
Copilot really can't do the job: that assumption was wrong once already, for MCP.

Two top-level fields control orchestration, and neither is emitted as-is:

| Field | Effect |
|---|---|
| `"delegates": "*"` | This agent orchestrates. The build generates its allow-list from every delegable agent except itself: `Agent(a, b, ...)` prepended to Claude `tools`, and `agents: [...]` plus the `agent` tool set for Copilot. An array of names instead of `"*"` restricts it, and unknown names fail the build. |
| `"delegable": false` | Keep this agent out of every orchestrator's allow-list. Set on `triage-lead`, so no orchestrator calls another. |

Delegable agents need a short `"when"` field: their row in the generated roster.
The routing rules live once, in `templates/partials/delegation-core.md`, and are
pulled into both `templates/claude-delegation.md` (the main-session policy) and
`triage-lead` by `<!-- INCLUDE:delegation-core -->`. `<!-- GENERATE:roster -->`
expands to the agent table built from every `when`. `<!-- GENERATE:shell-agents -->`
lists which delegable agents can run commands on the platform being built,
from each agent's tools. Edit the partial, not the
built copies - the build fails on a missing `when` or an unexpanded marker.

Every agent also gets a generated **Turn budget** footer (`Get-BudgetFooter` in
`build.ps1`): its `maxTurns`, the turn at which to stop starting new work (75%),
and how to spend turns - batch work, script repetitive edits, delegate in the
foreground. Do not repeat that guidance in agent prompts; change it in one place.
In Claude Code, `hooks/turn-budget.ps1` enforces those deadlines by counting the
subagent's turns and adding a note at each one.

Because the allow-list and the roster are both generated, a new agent with a
`when` field joins both orchestrators on the next build with no other edits.

## Writing agent prompts

The prompts are the actual product; the scripts are plumbing. What makes them work:

- **Say what is out of scope.** "Do not report style or naming" is why the code
  reviewer returns three real bugs instead of twelve nits.
- **Set a standard of proof.** Every review agent has to name a concrete failure
  case. Without that, cheaper models pad the list with hypotheticals.
- **Specify output shape.** Unspecified output means prose, and prose from an agent
  is context the caller pays for.
- **For cheap agents, forbid the expensive habit.** `repo-scout` is told not to
  dump file contents, because dumping files defeats the reason it exists.
- **Tell it to admit what it did not check.** "Say which classes you cleared" turns
  a confident summary into an honest one.

## Testing a change

There is no test suite. Verify by hand:

```powershell
.\scripts\build.ps1                  # must report 16 agents, no warnings
.\scripts\build.ps1 -Preset work     # review roles must still be Claude
.\scripts\refresh-models.ps1         # must parse ~29 models, no broken routes
.\scripts\set-availability.ps1 -List # every role must resolve to something
```

Availability filtering is the part most likely to break silently, so exercise the
blocked path rather than trusting the unrestricted default:

```powershell
# Simulate an org that blocks the whole premium tier
.\scripts\set-availability.ps1 -Preset work -Mode allow `
  -Models 'GPT-6.1 Terra','Claude Haiku 5.5','GPT-6 Luna'
.\scripts\build.ps1 -Preset work     # must SUBSTITUTE review-critical to GPT-6.1 Terra, loudly
.\scripts\set-availability.ps1 -Preset work -Mode all   # reset
```

Two properties matter there: no role silently ends up on a cheap model, and no
unscored model is ever substituted in.

The `refresh-models.ps1` JSON emitter must be idempotent - run it with `-Apply`
three times and `registry/models.json` must stop changing after the first. Escape
drift in `Format-JsonString` is how that breaks.

The workflow's embedded PowerShell is not covered by the script parse check. After
editing `.github/workflows/refresh-models.yml`, extract each `run: |` block and
run it through `[System.Management.Automation.Language.Parser]::ParseInput`, or
trigger the workflow manually with `apply` unchecked.

Then install into a scratch directory rather than your real config:

```powershell
.\scripts\install.ps1 -Scope project -Path $env:TEMP\kit-test -WithInstructions
.\scripts\install.ps1 -Scope project -Path $env:TEMP\kit-test -Uninstall
```

Check the generated frontmatter by eye - `build/claude/agents/*.md` and
`build/copilot/agents/*.agent.md`. Two things have broken before and are worth
looking for: a UTF-8 BOM before the opening `---` (which stops frontmatter being
recognised, hence `Write-Utf8NoBom`), and over-quoted YAML scalars.

## PowerShell constraints

Targets **Windows PowerShell 5.1**, so:

- No `&&` or `||`, no ternary, no `??`, no `?.`
- `ConvertFrom-Json` returns `PSCustomObject`, not a hashtable - no `-AsHashtable`
- `Set-Content -Encoding utf8` writes a BOM. Use `Write-Utf8NoBom`.
- Do not name a parameter `$Profile` - it shadows an automatic variable. Hence
  `-Preset`.
- **Variable names are case-insensitive.** A local `$list` assigns to the
  `[switch]$List` parameter and throws a type-conversion error from the call site,
  which makes it look like a parameter-binding bug. This has bitten twice
  (`$Profile`, `$list`). Prefix locals that shadow a parameter - `$profModels`,
  `$profMode`.
- In a double-quoted string the backtick is the escape character, so three
  literal backticks need six. Use a single-quoted `'```'` instead, especially in
  the workflow's embedded PowerShell.
- In `-replace`, the replacement operand is a literal string where `\` is not
  special. To emit a JSON-escaped backslash the replacement is `'\\'`, not
  `'\\\\'` - the latter produces four and compounds on every rewrite.

## Refresh script fragility

`refresh-models.ps1` parses GitHub's docs markdown. Each vendor publishes its own
table with different columns - only OpenAI has `Cache write`, only some have
`Tier` - so columns are mapped by header name per table. If GitHub restructures
those pages the script throws rather than writing a half-parsed registry. Fix
`Get-PricingRows`; do not fall back to hand-maintaining prices.
