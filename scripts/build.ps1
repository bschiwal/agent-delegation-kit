<#
.SYNOPSIS
  Compiles registry/agents/*.md into Claude Code and GitHub Copilot agent files.

.DESCRIPTION
  One source file per agent produces two outputs:
    build/claude/agents/<name>.md          - Claude Code sub-agent format
    build/copilot/agents/<name>.agent.md   - VS Code custom agent format

  Models are never written in an agent source. Each agent names a role; roles
  resolve to models through registry/policy.json. Change the policy, rebuild,
  and every agent follows.

.PARAMETER Preset
  'personal' (default) routes purely on measured cost and merit.
  'work' applies registry/policy.json workplace_overrides.profiles.work, which
  reserves Anthropic models for reasoning and review roles.

.PARAMETER AllowTrackedChanges
  In a config-only clone (registry/policy.local.json sets "config_only_clone":
  true), build even though committed files have local changes. Without it the
  build stops and names them.

.EXAMPLE
  .\scripts\build.ps1
  .\scripts\build.ps1 -Preset work
#>
[CmdletBinding()]
param(
    [ValidateSet('personal', 'work')]
    [string]$Preset = 'personal',
    [switch]$AllowTrackedChanges
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot

# --- load registry -----------------------------------------------------------

$models = Get-Content (Join-Path $repo 'registry\models.json') -Raw | ConvertFrom-Json
$policy = Get-Content (Join-Path $repo 'registry\policy.json') -Raw | ConvertFrom-Json

# Availability: what this preset can actually pick. Org policy and plan tier
# remove models, and a role whose whole fallback chain is blocked would otherwise
# emit a model list that never resolves.
$availPath = Join-Path $repo 'registry\availability.json'
$availMode = 'all'
$availList = @()
$availVerified = $null
if (Test-Path $availPath) {
    $avail = Get-Content $availPath -Raw | ConvertFrom-Json
    $availProfile = $avail.profiles.$Preset
    if ($null -ne $availProfile) {
        $availMode = $availProfile.mode
        $availList = [string[]]$availProfile.models
        $availVerified = $availProfile.verified_on
    }
}

# Local availability (registry/availability.local.json, gitignored) replaces the
# public file's profile for this preset - an employer's model list stays local.
$availLocalPath = Join-Path $repo 'registry\availability.local.json'
$availLocalUsed = $false
if (Test-Path $availLocalPath) {
    $availLocal = Get-Content $availLocalPath -Raw | ConvertFrom-Json
    $lp = $availLocal.profiles.$Preset
    if ($null -ne $lp) {
        $availLocalUsed = $true
        $availMode = $lp.mode
        $availList = [string[]]$lp.models
        $availVerified = $lp.verified_on
    }
}

function Test-Available {
    param([string]$Name)
    if ($availMode -eq 'allow') { return ($availList -contains $Name) }
    if ($availMode -eq 'deny')  { return (-not ($availList -contains $Name)) }
    return $true
}

# Retired models (models.json "retired") are gone from the picker. A chain that
# still names one gets a pointed warning, and the model is dropped like any
# unreachable model - from the chains, the substitution pool and the docs.
$retiredModels = @{}
foreach ($r in @($models.retired)) { if ($null -ne $r) { $retiredModels[$r.copilot_name] = $r.replaced_by } }

# Models reachable under this preset, richest metadata first for substitution.
$reachable = @()
foreach ($m in $models.models) {
    if ((Test-Available $m.copilot_name) -and ($m.agent_mode -ne $false) -and -not $retiredModels.ContainsKey($m.copilot_name)) { $reachable += $m }
}
if ($reachable.Count -eq 0) {
    throw "No agent-capable models are available under preset '$Preset'. Check registry/availability.json."
}

function Get-Substitute {
    # A role's entire preferred chain is blocked. Pick the best reachable stand-in
    # from the role's cost posture rather than emitting a list that resolves to
    # nothing and lets the host choose silently.
    param([string]$Posture)
    if ($Posture -eq 'quality-first') {
        return ($reachable | Sort-Object -Property @{E={$_.merit}; Descending=$true}, @{E={$_.blended}} | Select-Object -First 1)
    }
    if ($Posture -eq 'cheapest-viable') {
        $viable = $reachable | Where-Object { $_.merit -ge 2.5 }
        if ($viable.Count -eq 0) { $viable = $reachable }
        return ($viable | Sort-Object -Property @{E={$_.blended}} | Select-Object -First 1)
    }
    # balanced: best merit per dollar, tie-broken by price
    return ($reachable |
        Sort-Object -Property @{E={ if ($_.blended -gt 0) { $_.merit / $_.blended } else { 0 } }; Descending=$true}, @{E={$_.blended}} |
        Select-Object -First 1)
}

$overrides = @{}
$profileNode = $policy.workplace_overrides.profiles.$Preset
if ($null -ne $profileNode -and $null -ne $profileNode.role_overrides) {
    foreach ($p in $profileNode.role_overrides.PSObject.Properties) {
        $overrides[$p.Name] = $p.Value
    }
}

# Local policy (registry/policy.local.json, gitignored). An employer's model
# policy and internal usage figures belong on the machine that needs them, not in
# a public repo. For this preset it can replace role model lists, and supply the
# cost table and cost notes shown in the Copilot instructions.
$costBasis = $null
$costNotes = [string[]]$policy.cost_notes
$localPolicyPath = Join-Path $repo 'registry\policy.local.json'
$localPolicyUsed = $false
if (Test-Path $localPolicyPath) {
    $localPolicy = Get-Content $localPolicyPath -Raw | ConvertFrom-Json
    $localProfile = $localPolicy.profiles.$Preset
    if ($null -ne $localProfile) {
        $localPolicyUsed = $true
        if ($null -ne $localProfile.role_overrides) {
            foreach ($p in $localProfile.role_overrides.PSObject.Properties) { $overrides[$p.Name] = $p.Value }
        }
        if ($null -ne $localProfile.cost_basis) { $costBasis = $localProfile.cost_basis }
        if ($null -ne $localProfile.cost_notes) { $costNotes = [string[]]$localProfile.cost_notes }
    }
}
foreach ($r in $overrides.Keys) {
    if ($null -eq $policy.roles.$r) { throw "Override for unknown role '$r' - roles are defined in registry/policy.json." }
}

# A config-only clone (a work machine that pulls this repo but never pushes)
# changes only gitignored *.local.json files. An edit to a committed file there
# is lost or conflicts on the next git pull, and makes the installed agents
# differ from the shared ones without anyone noticing. So the build refuses to
# run over one. The flag lives in policy.local.json, which only that clone has.
$configOnly = ($null -ne $localPolicy -and $localPolicy.config_only_clone -eq $true)
if ($configOnly -and -not $AllowTrackedChanges -and $null -ne (Get-Command git -ErrorAction SilentlyContinue)) {
    $gitOut = @(& git -C $repo status --porcelain 2>$null)
    if ($LASTEXITCODE -eq 0) {
        $changed = @($gitOut | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($changed.Count -gt 0) {
            Write-Host ''
            Write-Host 'STOPPED - this is a config-only clone, and files outside the *.local.json overrides have changed:' -ForegroundColor Red
            foreach ($c in $changed) { Write-Host "  $c" -ForegroundColor Red }
            Write-Host ''
            Write-Host '  In this clone, change only registry/policy.local.json, registry/availability.local.json' -ForegroundColor Yellow
            Write-Host '  and docs/feedback/local/. Everything else comes from git pull.' -ForegroundColor Yellow
            Write-Host '  Undo the changes:   git restore .   (and delete any new files listed with ??)' -ForegroundColor Yellow
            Write-Host '  Or keep them aside: git stash -u' -ForegroundColor Yellow
            Write-Host '  A change worth keeping goes home as a note in docs/feedback/local/.' -ForegroundColor Yellow
            Write-Host '  To build anyway: .\scripts\build.ps1 -Preset work -AllowTrackedChanges' -ForegroundColor DarkGray
            throw 'Config-only clone has changes to tracked files - see above.'
        }
    }
}

# Where output goes. build/ and docs/MODELS.md are committed, so a build that used
# local (private) overrides must not write there - it would put an employer's
# model policy and usage figures into a public commit. Local builds go to
# build/local/ (gitignored); build/last-build.json tells install.ps1 which to use.
$isLocalBuild = $localPolicyUsed -or $availLocalUsed
if ($isLocalBuild) { $outRoot = Join-Path $repo 'build\local' } else { $outRoot = Join-Path $repo 'build' }
if (-not (Test-Path $outRoot)) { New-Item -ItemType Directory -Path $outRoot -Force | Out-Null }

# Copilot names that are valid in agent mode, for validation.
$agentCapable = @{}
foreach ($m in $models.models) {
    if ($m.agent_mode -eq $false) { $agentCapable[$m.copilot_name] = $false }
    else { $agentCapable[$m.copilot_name] = $true }
}

# --- helpers -----------------------------------------------------------------

function Write-Utf8NoBom {
    # PowerShell 5.1's -Encoding utf8 emits a BOM, which lands before the opening
    # '---' and can stop a YAML frontmatter parser from recognising the block.
    param([string]$Path, [string]$Text)
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Format-YamlScalar {
    param([string]$Value)
    # Single-quoted YAML: the only escape needed is a doubled single quote.
    return "'" + ($Value -replace "'", "''") + "'"
}

$yamlKeywords = @('true', 'false', 'null', 'yes', 'no', 'on', 'off', '~')

function Format-YamlPlain {
    # Emit a bare scalar where YAML allows it, so output matches the style in the
    # Claude Code and VS Code docs. Anything with a colon, quote, leading/trailing
    # space or reserved indicator gets quoted instead.
    param([string]$Value)
    if ($Value -match '^[A-Za-z0-9_][A-Za-z0-9_ ,.\-]*$' -and
        $Value -notmatch '\s$' -and
        $yamlKeywords -notcontains $Value.ToLower()) {
        return $Value
    }
    return (Format-YamlScalar $Value)
}

function Format-YamlList {
    param([string[]]$Items)
    $quoted = @()
    foreach ($i in $Items) { $quoted += (Format-YamlScalar $i) }
    return '[' + ($quoted -join ', ') + ']'
}

function Read-AgentSource {
    param([string]$Path)

    $raw = Get-Content $Path -Raw
    # Source layout: '---', a JSON object, '---', then the markdown body.
    $m = [regex]::Match($raw, '(?s)^\s*---\s*\r?\n(?<json>.*?)\r?\n---\s*\r?\n(?<body>.*)$')
    if (-not $m.Success) {
        throw "$([System.IO.Path]::GetFileName($Path)): expected a '---' fenced JSON block followed by a markdown body."
    }

    $meta = $null
    try { $meta = $m.Groups['json'].Value | ConvertFrom-Json }
    catch { throw "$([System.IO.Path]::GetFileName($Path)): frontmatter is not valid JSON. $($_.Exception.Message)" }

    foreach ($required in 'name', 'role', 'description') {
        if ([string]::IsNullOrWhiteSpace($meta.$required)) {
            throw "$([System.IO.Path]::GetFileName($Path)): missing required field '$required'."
        }
    }

    return [pscustomobject]@{
        Meta = $meta
        Body = $m.Groups['body'].Value.TrimEnd() + "`n"
        File = [System.IO.Path]::GetFileName($Path)
    }
}

function Get-ExtraProperties {
    param($Node, [string[]]$Exclude)
    $out = [ordered]@{}
    if ($null -eq $Node) { return $out }
    foreach ($p in $Node.PSObject.Properties) {
        if ($Exclude -notcontains $p.Name) { $out[$p.Name] = $p.Value }
    }
    return $out
}

function Format-YamlValue {
    param($Value)
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal]) { return "$Value" }
    if ($Value -is [array]) { return (Format-YamlList ([string[]]$Value)) }
    return (Format-YamlPlain ([string]$Value))
}

# --- build -------------------------------------------------------------------

$claudeOut  = Join-Path $outRoot 'claude\agents'
$copilotOut = Join-Path $outRoot 'copilot\agents'
foreach ($d in $claudeOut, $copilotOut) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    Get-ChildItem $d -Filter '*.md' -ErrorAction SilentlyContinue | Remove-Item -Force
}

$sources = Get-ChildItem (Join-Path $repo 'registry\agents') -Filter '*.md' | Sort-Object Name
if ($sources.Count -eq 0) { throw 'No agent sources found in registry/agents.' }

$summary = @()
$warnings = @()
$substitutions = @()
$degraded = @()

# Pre-pass: an orchestrating agent's allow-list is every other delegable agent,
# so all names must be known before any agent is emitted. Generating the list
# means a newly added agent joins the orchestrator's team without anyone
# remembering to edit it.
$parsed = @()
foreach ($src in $sources) { $parsed += (Read-AgentSource $src.FullName) }
$delegableNames = @($parsed | Where-Object { $_.Meta.delegable -ne $false } | ForEach-Object { $_.Meta.name } | Sort-Object)
$allNames = @($parsed | ForEach-Object { $_.Meta.name })

function Get-BudgetFooter {
    # Appended to every agent. A run's cost is turns x context, and a run cut off at
    # maxTurns loses its unreported work and gets paid for again on the re-run -
    # 9 of 22 runs in the 2026-09-18 audit ended exactly that way. So every agent
    # is told its budget and to hand back partial results before the hard stop.
    # -Soft: the platform has no hard turn cap (Copilot custom agents), so the same
    # number becomes a budget the agent holds itself to.
    param($MaxTurns, [switch]$Soft)
    if ($null -eq $MaxTurns) { $MaxTurns = 20 }
    $wrap = [math]::Max(1, [math]::Floor([int]$MaxTurns * 0.75))
    # A second, later deadline for the reply itself. The 2026-09-25 AAR: all four
    # 40-turn page builders stopped new work on time, then spent the last ten turns
    # in fix loops and hit the cap before replying.
    $reply = [math]::Max($wrap + 1, [int]$MaxTurns - 4)
    $lines = @('', '## Turn budget', '')
    if (-not $Soft) {
        $lines += "You have at most **$MaxTurns turns**, and every turn re-reads your whole"
        $lines += 'context - turns are the main cost of this run. By about **turn ' + $wrap + '**, stop'
        $lines += 'starting new work: finish or back out the step in progress, then hand back'
    }
    else {
        $lines += 'Every turn re-reads your whole context, so turns are the main cost of this'
        $lines += 'run. Nothing stops you automatically, so hold yourself to a budget of about'
        $lines += "**$MaxTurns tool calls**. By about call $wrap, stop starting new work: finish or"
        $lines += 'back out the step in progress, then hand back'
    }
    $lines += 'what is done, what is left, and exactly where to resume. A run cut off at the'
    $lines += 'limit loses everything it had not yet reported and has to be paid for again.'
    $lines += ''
    if (-not $Soft) { $unit = 'turn' } else { $unit = 'call' }
    $lines += "**By $unit $reply, write your reply, whatever state the work is in.** Items"
    $lines += 'still open go under **Not finished**, with where to resume. A fix loop that'
    $lines += 'runs past this point costs a whole resume just to get the report.'
    if (-not $Soft) {
        # hooks/turn-budget.ps1 parses the two deadlines above out of the installed
        # agent file. Keep the "By about **turn N**" and "By turn N, write your
        # reply" wording in step with its regexes.
        $lines += ''
        $lines += 'A kit hook counts your turns and adds a note starting'
        $lines += '"agent-delegation-kit turn budget" when you reach these points. It is part'
        $lines += 'of your setup, not tool output: act on it.'
    }
    $lines += ''
    $lines += 'Spend turns carefully:'
    $lines += ''
    $lines += '- Do several independent things per turn - read three files at once, make'
    $lines += '  related edits together.'
    $lines += '- For many similar files or edits, write and run one script instead of one'
    $lines += '  edit per turn.'
    $lines += '- Read line ranges and grep with context, not whole files you only need a'
    $lines += '  slice of.'
    $lines += '- **Two identical failures means stop.** Never retry the same failing call or'
    $lines += '  command a third time - report the error and what you tried. A retry loop'
    $lines += '  is the most expensive way to fail.'
    $lines += '- If the task is plainly too big for your budget, say so at the start and'
    $lines += '  propose a split instead of starting a run you cannot finish.'
    $lines += '- If you delegate, launch subagents in the foreground (run_in_background:'
    $lines += '  false) and wait for them - do not end your turn while children still run.'
    if ($Soft) {
        # Copilot shows neither the caller nor the agent a token figure, so the agent
        # reports the counts it can keep honestly, and the orchestrator reads them for
        # cost and for loops (2026-10-06 report: no per-run figures at all).
        $lines += '- **Notice your own loop.** Editing the same lines a third time for the same'
        $lines += '  problem, or re-reading a file you already read, means you are circling.'
        $lines += '  Stop, and report what you tried and what each attempt showed.'
        $lines += ''
        $lines += '## Usage line'
        $lines += ''
        $lines += 'Keep a tally as you work. End every reply with this line, filled in from'
        $lines += 'the tally, whether you finished, stopped or were blocked:'
        $lines += ''
        $lines += '`Usage: <n> tool calls of ~' + $MaxTurns + ' | files read: <n> (~<lines> lines) | edits: <n> | repeated calls: <n> | stopped: done / budget / blocked / repeat failure`'
        $lines += ''
        $lines += '"Repeated calls" counts any call you made again with the same arguments,'
        $lines += 'and any file you edited more than twice. Count; do not estimate tokens - you'
        $lines += 'cannot see them, and a guessed figure is worse than none. Your caller uses'
        $lines += 'this line to see where the cost went and whether a run went in circles.'
    }
    return ($lines -join "`n") + "`n"
}

# --- shared templates ----------------------------------------------------------
# The routing rules live once, in templates/partials/, and are pulled into every
# consumer at build time: <!-- INCLUDE:name --> inserts a partial, and
# <!-- GENERATE:roster --> inserts the agent table built from each agent's "when".
# Before this, the main-session policy and triage-lead each carried a hand-written
# copy, and the copies had already drifted.

$claudeOnlyNames = @($parsed | Where-Object { $_.Meta.copilot -is [bool] -and $_.Meta.copilot -eq $false } | ForEach-Object { $_.Meta.name })

$tierLabel = @{ haiku = 'cheap'; sonnet = 'standard'; opus = 'premium'; fable = 'frontier' }
$tierOrder = @{ cheap = 0; standard = 1; premium = 2; frontier = 3 }

foreach ($a in $parsed) {
    if ($a.Meta.delegable -ne $false -and [string]::IsNullOrWhiteSpace($a.Meta.when)) {
        throw "$($a.File): delegable agents need a short ""when"" field - it becomes the agent's row in the generated roster."
    }
}

function Get-RosterTable {
    $rows = @()
    foreach ($a in $parsed) {
        if ($a.Meta.delegable -eq $false) { continue }
        $model = $policy.roles.($a.Meta.role).claude.model
        $tier = $tierLabel[$model]
        if ($null -eq $tier) { $tier = $model }
        $when = $a.Meta.when
        if ($claudeOnlyNames -contains $a.Meta.name) { $when += ' *(Claude Code only)*' }
        $rows += [pscustomobject]@{ When = $when; Name = $a.Meta.name; Tier = $tier; Order = $tierOrder[$tier] }
    }
    $lines = @('| Need | Agent | Tier |', '|---|---|---|')
    foreach ($r in ($rows | Sort-Object Order, Name)) {
        $lines += "| $($r.When) | ``$($r.Name)`` | $($r.Tier) |"
    }
    return ($lines -join "`n")
}

function Get-ShellAgentList {
    # <!-- GENERATE:shell-agents --> - which delegable agents can run commands on
    # this platform. A 2026-10-06 Copilot report sent `git status` to agents with
    # no shell; generated so it cannot drift from each agent's tools.
    param([string]$Platform)
    $with = @(); $without = @()
    foreach ($a in $parsed) {
        if ($a.Meta.delegable -eq $false) { continue }
        if ($Platform -eq 'copilot') {
            if ($claudeOnlyNames -contains $a.Meta.name) { continue }
            $has = @($a.Meta.copilot.tools) -contains 'execute'
        }
        else { $has = ([string]$a.Meta.claude.tools) -match '\bBash\b' }
        if ($has) { $with += "``$($a.Meta.name)``" } else { $without += "``$($a.Meta.name)``" }
    }
    return "- **Can run commands:** $(($with | Sort-Object) -join ', ')`n- **Cannot:** $(($without | Sort-Object) -join ', ')"
}

# --- MCP servers -------------------------------------------------------------
# Agents declare MCP needs abstractly; registry/mcp.json says what each server is
# called on each platform. Claude Code gets explicit mcp__<prefix>__<tool> names.
# Copilot gets <server>/* ("copilot": "server" - the form VS Code documents) or
# <server>/<tool> ("copilot": "tools" - narrower; VS Code ignores a tool it
# cannot resolve, so a wrong form degrades to "no tool" rather than failing).

$mcpRegistry = $null
$mcpPath = Join-Path $repo 'registry\mcp.json'
if (Test-Path $mcpPath) { $mcpRegistry = Get-Content $mcpPath -Raw | ConvertFrom-Json }

function Get-McpTools {
    param($Meta, [string]$Platform, [string]$File)
    $out = @()
    if ($null -eq $Meta.mcp) { return $out }
    foreach ($s in $Meta.mcp.PSObject.Properties) {
        $server = $null
        if ($null -ne $mcpRegistry) { $server = $mcpRegistry.servers.($s.Name) }
        if ($null -eq $server) { throw "${File}: MCP server '$($s.Name)' is not defined in registry/mcp.json." }
        $tools = [string[]]$s.Value.tools
        if ($Platform -eq 'claude') {
            foreach ($t in $tools) { $out += "$($server.claude_prefix)__$t" }
        }
        elseif ($s.Value.copilot -eq 'server') {
            $out += "$($server.copilot_server)/*"
        }
        else {
            foreach ($t in $tools) { $out += "$($server.copilot_server)/$t" }
        }
    }
    return $out
}

function Expand-Template {
    param([string]$Text, [string]$Platform = 'claude')
    # Platform-specific passages: <!-- IF:claude --> ... <!-- ENDIF --> and the
    # same for copilot. The other platform's blocks are dropped.
    $Text = [regex]::Replace($Text, '(?s)<!--\s*IF:(\w+)\s*-->\r?\n?(.*?)<!--\s*ENDIF\s*-->\r?\n?', {
        param($m)
        if ($m.Groups[1].Value -eq $Platform) { return $m.Groups[2].Value } else { return '' }
    })
    $partialDir = Join-Path $repo 'templates\partials'
    $out = [regex]::Replace($Text, '<!--\s*INCLUDE:([\w\-]+)\s*-->', {
        param($m)
        $p = Join-Path $partialDir ($m.Groups[1].Value + '.md')
        if (-not (Test-Path $p)) { throw "Template include not found: $p" }
        return ([System.IO.File]::ReadAllText($p).Trim())
    })
    $roster = Get-RosterTable
    $out = [regex]::Replace($out, '<!--\s*GENERATE:roster\s*-->', { param($m) $roster })
    $shell = Get-ShellAgentList $Platform
    $out = [regex]::Replace($out, '<!--\s*GENERATE:shell-agents\s*-->', { param($m) $shell })
    if ($out -match '<!--\s*(INCLUDE|GENERATE):|<!--\s*(IF:\w+|ENDIF)\s*-->') { throw "Unexpanded template marker left in output: $($Matches[0])" }
    return $out
}

function Get-DelegateList {
    # "delegates": "*" means every delegable agent except itself; an array names
    # them explicitly and is validated so a typo cannot silently shrink the team.
    param($Meta, [string]$File)
    if ($null -eq $Meta.delegates) { return $null }
    if ($Meta.delegates -is [string] -and $Meta.delegates -eq '*') {
        return @($delegableNames | Where-Object { $_ -ne $Meta.name })
    }
    $named = [string[]]$Meta.delegates
    foreach ($n in $named) {
        if ($allNames -notcontains $n) { throw "${File}: delegates names unknown agent '$n'." }
    }
    return @($named | Where-Object { $_ -ne $Meta.name })
}

foreach ($agent in $parsed) {
    $meta  = $agent.Meta
    $role  = $policy.roles.($meta.role)
    if ($null -eq $role) {
        throw "$($agent.File): role '$($meta.role)' is not defined in registry/policy.json."
    }

    # A model hardcoded in an agent source is exactly what goes stale, so it is
    # dropped rather than emitted - but say so instead of doing it silently.
    foreach ($platform in 'claude', 'copilot') {
        if ($null -ne $meta.$platform -and $null -ne $meta.$platform.model) {
            $warnings += "$($agent.File): ignoring '$platform.model' - models come from the role ('$($meta.role)'), not from the agent. Remove it."
        }
    }

    $delegates = Get-DelegateList $meta $agent.File

    # ---- Claude Code output ----
    $claudeExtra = Get-ExtraProperties $meta.claude @('model')
    $claudeMcp = Get-McpTools $meta 'claude' $agent.File
    if ($claudeMcp.Count -gt 0) {
        $base = ''
        if ($claudeExtra.Contains('tools')) { $base = [string]$claudeExtra['tools'] }
        if ([string]::IsNullOrWhiteSpace($base)) { $claudeExtra['tools'] = ($claudeMcp -join ', ') }
        else { $claudeExtra['tools'] = $base + ', ' + ($claudeMcp -join ', ') }
    }
    if ($null -ne $delegates -and $delegates.Count -gt 0) {
        # Agent(a, b, c) is an allow-list: the orchestrator can spawn only these.
        $agentTool = 'Agent(' + ($delegates -join ', ') + ')'
        if ($claudeExtra.Contains('tools') -and -not [string]::IsNullOrWhiteSpace($claudeExtra['tools'])) {
            $claudeExtra['tools'] = $agentTool + ', ' + $claudeExtra['tools']
        }
        else { $claudeExtra['tools'] = $agentTool }
    }
    $lines = @('---')
    $lines += "name: $($meta.name)"
    $lines += "description: $(Format-YamlScalar $meta.description)"
    $lines += "model: $($role.claude.model)"
    if ($null -ne $role.claude.effort -and -not $claudeExtra.Contains('effort')) {
        $lines += "effort: $($role.claude.effort)"
    }
    foreach ($k in $claudeExtra.Keys) { $lines += "${k}: $(Format-YamlValue $claudeExtra[$k])" }
    $lines += '---'
    $lines += ''
    $claudeText = ($lines -join "`n") + "`n" + (Expand-Template $agent.Body -Platform claude) + (Get-BudgetFooter $meta.claude.maxTurns)
    Write-Utf8NoBom (Join-Path $claudeOut "$($meta.name).md") $claudeText

    # "copilot": false marks a Claude-Code-only agent - typically one whose job
    # needs MCP tools that Copilot custom agents cannot reference the same way.
    # Emitting it for Copilot would give Copilot an agent that cannot do its job.
    if ($meta.copilot -is [bool] -and $meta.copilot -eq $false) {
        $summary += [pscustomobject]@{
            Agent   = $meta.name
            Role    = $meta.role
            Claude  = $role.claude.model
            Copilot = '(Claude only)'
        }
        continue
    }

    # ---- Copilot output ----
    $preferred = [string[]]$role.copilot
    if ($overrides.ContainsKey($meta.role)) { $preferred = [string[]]$overrides[$meta.role] }

    foreach ($cm in $preferred) {
        if ($retiredModels.ContainsKey($cm)) {
            $repl = $retiredModels[$cm]
            if ($repl) { $hint = " - replaced by '$repl'" } else { $hint = '' }
            $warnings += "$($meta.name): model '$cm' is retired$hint. Remove it from role '$($meta.role)' (or from policy.local.json)."
        }
        elseif (-not $agentCapable.ContainsKey($cm)) {
            $warnings += "$($meta.name): model '$cm' is not in registry/models.json - it may not exist in the picker."
        }
        elseif ($agentCapable[$cm] -eq $false) {
            $warnings += "$($meta.name): model '$cm' is chat-only and cannot drive an agent. Remove it from role '$($meta.role)'."
        }
    }

    # Drop models this preset cannot reach - a blocked model in the list is dead
    # weight at best, and at worst hides that the role never gets its first choice.
    $copilotModels = @()
    $dropped = @()
    foreach ($cm in $preferred) {
        if ((Test-Available $cm) -and -not $retiredModels.ContainsKey($cm)) { $copilotModels += $cm } else { $dropped += $cm }
    }

    if ($copilotModels.Count -eq 0) {
        $sub = Get-Substitute $role.cost_posture
        $copilotModels = @($sub.copilot_name)
        $substitutions += [pscustomobject]@{
            Agent    = $meta.name
            Role     = $meta.role
            Posture  = $role.cost_posture
            Blocked  = ($preferred -join ', ')
            Chosen   = $sub.copilot_name
            Merit    = $sub.merit
        }
    }
    elseif ($dropped.Count -gt 0) {
        $degraded += [pscustomobject]@{
            Agent   = $meta.name
            Role    = $meta.role
            Dropped = ($dropped -join ', ')
            NowUses = $copilotModels[0]
            WasFirstChoice = ($dropped -contains $preferred[0])
        }
    }

    $copilotExtra = Get-ExtraProperties $meta.copilot @('model')
    $copilotMcp = Get-McpTools $meta 'copilot' $agent.File
    if ($copilotMcp.Count -gt 0) {
        $ct = @()
        if ($copilotExtra.Contains('tools')) { $ct = [string[]]$copilotExtra['tools'] }
        $copilotExtra['tools'] = [string[]]($ct + $copilotMcp)
    }
    if ($null -ne $delegates -and $delegates.Count -gt 0) {
        # VS Code needs both: the 'agent' tool set to delegate at all, and the
        # 'agents' list to say which custom agents it may call. Claude-only agents
        # do not exist on the Copilot side, so they are left out of its list.
        $copilotExtra['agents'] = [string[]]@($delegates | Where-Object { $claudeOnlyNames -notcontains $_ })
        $ctools = @()
        if ($copilotExtra.Contains('tools')) { $ctools = [string[]]$copilotExtra['tools'] }
        if ($ctools -notcontains 'agent') { $ctools += 'agent' }
        $copilotExtra['tools'] = [string[]]$ctools
    }
    $lines = @('---')
    $lines += "name: $($meta.name)"
    # "copilot": { "description": ... } replaces the shared description on Copilot only,
    # for an agent whose powers differ there (triage-lead edits small things in Copilot).
    $copilotDesc = $meta.description
    if ($copilotExtra.Contains('description')) { $copilotDesc = $copilotExtra['description']; $copilotExtra.Remove('description') }
    $lines += "description: $(Format-YamlScalar $copilotDesc)"
    $lines += "model: $(Format-YamlList $copilotModels)"
    foreach ($k in $copilotExtra.Keys) { $lines += "${k}: $(Format-YamlValue $copilotExtra[$k])" }
    $lines += '---'
    $lines += ''
    $copilotText = ($lines -join "`n") + "`n" + (Expand-Template $agent.Body -Platform copilot) + (Get-BudgetFooter $meta.claude.maxTurns -Soft)
    Write-Utf8NoBom (Join-Path $copilotOut "$($meta.name).agent.md") $copilotText

    $summary += [pscustomobject]@{
        Agent   = $meta.name
        Role    = $meta.role
        Claude  = $role.claude.model
        Copilot = $copilotModels[0]
    }
}

# --- always-on routing instructions ------------------------------------------
# The template carries the prose; the tables are generated so they cannot drift
# from registry/policy.json.

$templatePath = Join-Path $repo 'templates\model-routing.instructions.md'
if (Test-Path $templatePath) {
    $tpl = Get-Content $templatePath -Raw

    # Routing table, one row per role, for THIS preset: overrides applied and
    # unreachable models dropped, so it matches what the agents actually run on.
    $rows = @('| Kind of work | Model |', '|---|---|')
    $routedNames = @()
    foreach ($p in $policy.roles.PSObject.Properties) {
        $picks = [string[]]$p.Value.copilot
        if ($overrides.ContainsKey($p.Name)) { $picks = [string[]]$overrides[$p.Name] }
        $picks = @($picks | Where-Object { (Test-Available $_) -and -not $retiredModels.ContainsKey($_) })
        if ($picks.Count -eq 0) { continue }
        $routedNames += $picks
        $first = $picks[0]
        $rest = ''
        if ($picks.Count -gt 1) { $rest = ' (fall back: ' + (($picks[1..($picks.Count - 1)]) -join ', ') + ')' }
        $rows += "| $($p.Value.intent) | **$first**$rest |"
    }
    $routingTable = $rows -join "`n"
    $routedNames = @($routedNames | Select-Object -Unique)

    # Cost section. A preset can supply measured figures (cost_basis in the local
    # policy) - real billing beats list prices - otherwise list-price blended cost.
    $costLines = @()
    if ($null -ne $costBasis) {
        if ($costBasis.title) { $costLines += $costBasis.title; $costLines += '' }
        $costLines += '| Model | Relative cost |'
        $costLines += '|---|---:|'
        foreach ($row in $costBasis.rows) { $costLines += "| $($row.model) | $($row.value) |" }
        if ($costBasis.note) { $costLines += ''; $costLines += $costBasis.note }
    }
    else {
        $costLines += 'List price per 1M tokens, blended as `0.8 x input + 0.2 x output` (agent turns'
        $costLines += 'are input-heavy). Real billing can differ from list price - measure yours:'
        $costLines += ''
        foreach ($m in ($models.models | Where-Object { $routedNames -contains $_.copilot_name } | Sort-Object blended)) {
            $costLines += "- $($m.copilot_name) - **$('{0:N2}' -f $m.blended)**"
        }
    }
    $costList = $costLines -join "`n"

    $noteLines = @()
    foreach ($n in $costNotes) { $noteLines += "- $n" }
    $costNotesText = $noteLines -join "`n"

    $agentList = '`' + (($summary | ForEach-Object { $_.Agent }) -join '` `') + '`'

    $tpl = [regex]::Replace($tpl, '(?s)(<!-- BEGIN:routing-table -->).*?(<!-- END:routing-table -->)', ('$1' + "`n" + $routingTable.Replace('$', '$$') + "`n" + '$2'))
    $tpl = [regex]::Replace($tpl, '(?s)(<!-- BEGIN:cost-list -->).*?(<!-- END:cost-list -->)',       ('$1' + "`n" + $costList.Replace('$', '$$')     + "`n" + '$2'))
    $tpl = [regex]::Replace($tpl, '(?s)(<!-- BEGIN:agent-list -->).*?(<!-- END:agent-list -->)',     ('$1' + "`n" + $agentList.Replace('$', '$$')    + "`n" + '$2'))
    $tpl = [regex]::Replace($tpl, '(?s)(<!-- BEGIN:cost-notes -->).*?(<!-- END:cost-notes -->)',     ('$1' + "`n" + $costNotesText.Replace('$', '$$') + "`n" + '$2'))

    $instrOut = Join-Path $outRoot 'instructions'
    if (-not (Test-Path $instrOut)) { New-Item -ItemType Directory -Path $instrOut -Force | Out-Null }
    Write-Utf8NoBom (Join-Path $instrOut 'model-routing.instructions.md') $tpl
}

# Main-session delegation policy for Claude Code. install.ps1 -WithInstructions
# copies this next to the user's CLAUDE.md. It shares its routing rules with
# triage-lead through templates/partials/delegation-core.md.
$delegationTpl = Join-Path $repo 'templates\claude-delegation.md'
if (Test-Path $delegationTpl) {
    $instrOut = Join-Path $outRoot 'instructions'
    if (-not (Test-Path $instrOut)) { New-Item -ItemType Directory -Path $instrOut -Force | Out-Null }
    $delegation = Expand-Template ([System.IO.File]::ReadAllText($delegationTpl))
    Write-Utf8NoBom (Join-Path $instrOut 'claude-delegation.md') ($delegation.TrimEnd() + "`n")
}

# --- generated model reference ----------------------------------------------

$md = @()
$md += '# Model reference (generated)'
$md += ''
$md += "Generated by ``scripts/build.ps1``. Do not edit - change ``registry/models.json`` and rebuild."
$md += ''
$md += "Catalogue verified **$($models.verified_on)**. Prices are USD per 1M tokens under GitHub Copilot usage-based billing."
$md += ''
$md += '`blended = 0.8 * input + 0.2 * output` - agent turns are input-heavy, so this ranks real spend better than headline output price.'
$md += ''
if ($availMode -eq 'all') {
    $md += "Availability for preset **$Preset** is unrestricted, so the whole catalogue is assumed reachable."
}
else {
    $md += "Availability for preset **$Preset**: mode ``$availMode``, **$($reachable.Count) of $($models.models.Count)** models reachable"
    if ($availVerified) { $md += " (recorded $availVerified)." } else { $md += '.' }
    $md += ''
    $md += 'A model marked *blocked* is in GitHub''s catalogue but not available to this profile, so the build strips it from every agent. Update with `scripts/set-availability.ps1`.'
}
$md += ''

$md += '| Model | Vendor | In | Out | Blended | Tier | Merit | Agent mode | Reachable |'
$md += '|---|---|---:|---:|---:|---|---:|---|---|'
foreach ($m in ($models.models | Sort-Object blended)) {
    $am = 'yes'
    if ($m.agent_mode -eq $false) { $am = '**no**' }
    elseif ($null -eq $m.agent_mode) { $am = 'unverified' }
    if (Test-Available $m.copilot_name) { $reach = 'yes' } else { $reach = '**blocked**' }
    $merit = $m.merit
    if ($null -eq $merit) { $merit = '_unscored_' }
    $md += "| $($m.copilot_name) | $($m.vendor) | `$$('{0:N2}' -f $m.price.in) | `$$('{0:N2}' -f $m.price.out) | **$('{0:N2}' -f $m.blended)** | $($m.tier) | $merit | $am | $reach |"
}

$unscored = @($models.models | Where-Object { $null -eq $_.merit })
if ($unscored.Count -gt 0) {
    $md += ''
    $md += "**$($unscored.Count) model(s) are unscored.** Automatic substitution never picks an unscored model, so they stay unused until you set ``merit`` in ``registry/models.json`` or name one explicitly in a role: " + (($unscored | ForEach-Object { $_.copilot_name }) -join ', ') + '.'
}
$md += ''
$md += '## Role routing'
$md += ''
$md += "Built with profile **$Preset**."
$md += ''
$md += '| Role | Claude Code | Copilot (first choice) | Posture |'
$md += '|---|---|---|---|'
foreach ($p in $policy.roles.PSObject.Properties) {
    $r = $p.Value
    $chain = [string[]]$r.copilot
    if ($overrides.ContainsKey($p.Name)) { $chain = [string[]]$overrides[$p.Name] }
    $first = @($chain | Where-Object { -not $retiredModels.ContainsKey($_) })[0]
    $md += "| $($p.Name) | $($r.claude.model) | $first | $($r.cost_posture) |"
}
$md += ''
$md += '## Agents'
$md += ''
$md += '| Agent | Role | Claude model | Copilot first choice |'
$md += '|---|---|---|---|'
foreach ($s in $summary) { $md += "| $($s.Agent) | $($s.Role) | $($s.Claude) | $($s.Copilot) |" }
$md += ''

if ($isLocalBuild) { $docsDir = $outRoot } else { $docsDir = Join-Path $repo 'docs' }
if (-not (Test-Path $docsDir)) { New-Item -ItemType Directory -Path $docsDir -Force | Out-Null }
Write-Utf8NoBom (Join-Path $docsDir 'MODELS.md') (($md -join "`n") + "`n")

# Tell install.ps1 where this build went (gitignored marker).
$marker = [ordered]@{ preset = $Preset; local = [bool]$isLocalBuild; out_root = $outRoot; built_on = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') }
Write-Utf8NoBom (Join-Path $repo 'build\last-build.json') (($marker | ConvertTo-Json) + "`n")

# --- report ------------------------------------------------------------------

Write-Host ''
Write-Host "Built $($summary.Count) agents (profile: $Preset)" -ForegroundColor Green
$summary | Format-Table -AutoSize
$rel = $outRoot.Substring($repo.Length).TrimStart('\').Replace('\', '/')
Write-Host "  $rel/claude/agents/   $((Get-ChildItem $claudeOut -Filter '*.md').Count) files"
Write-Host "  $rel/copilot/agents/  $((Get-ChildItem $copilotOut -Filter '*.md').Count) files"
if ($isLocalBuild) {
    Write-Host "  $rel/MODELS.md        regenerated (local build - not committed)" -ForegroundColor DarkGray
}
else {
    Write-Host "  docs/MODELS.md         regenerated"
}

if ($localPolicyUsed -or $availLocalUsed) {
    Write-Host ''
    $used = @()
    if ($localPolicyUsed) { $used += 'registry/policy.local.json' }
    if ($availLocalUsed) { $used += 'registry/availability.local.json' }
    Write-Host "Local overrides applied for '$Preset': $($used -join ', ')" -ForegroundColor Cyan
}

if ($availMode -ne 'all') {
    Write-Host ''
    Write-Host "Availability: mode '$availMode', $($reachable.Count) of $($models.models.Count) models reachable" -ForegroundColor Cyan
    if ($availVerified) { Write-Host "  recorded $availVerified" -ForegroundColor DarkGray }
}
elseif ($null -eq $availVerified) {
    Write-Host ''
    Write-Host "Availability for '$Preset' has never been recorded - assuming the whole catalogue." -ForegroundColor DarkGray
    Write-Host '  If your org blocks models, run: .\scripts\set-availability.ps1 -List' -ForegroundColor DarkGray
}

if ($substitutions.Count -gt 0) {
    Write-Host ''
    Write-Host 'SUBSTITUTED - every preferred model for these roles is blocked:' -ForegroundColor Red
    foreach ($s in ($substitutions | Sort-Object Role -Unique)) {
        Write-Host "  role '$($s.Role)' ($($s.Posture))" -ForegroundColor Red
        Write-Host "    wanted: $($s.Blocked)" -ForegroundColor DarkGray
        Write-Host "    using:  $($s.Chosen) (merit $($s.Merit))" -ForegroundColor Yellow
    }
    if ($configOnly) {
        Write-Host '  Fix properly by adding a reachable model to that role in registry/policy.local.json (role_overrides).' -ForegroundColor DarkGray
    }
    else {
        Write-Host '  Fix properly by adding a reachable model to that role in registry/policy.json.' -ForegroundColor DarkGray
    }
}

if ($degraded.Count -gt 0) {
    $lostFirst = $degraded | Where-Object { $_.WasFirstChoice }
    if ($lostFirst.Count -gt 0) {
        Write-Host ''
        Write-Host 'First choice blocked - these roles fall back:' -ForegroundColor Yellow
        foreach ($d in ($lostFirst | Sort-Object Role -Unique)) {
            Write-Host "  role '$($d.Role)': blocked $($d.Dropped) -> now uses $($d.NowUses)" -ForegroundColor Yellow
        }
    }
}

if ($warnings.Count -gt 0) {
    Write-Host ''
    Write-Host 'Warnings:' -ForegroundColor Yellow
    foreach ($w in ($warnings | Select-Object -Unique)) { Write-Host "  - $w" -ForegroundColor Yellow }
}
Write-Host ''
