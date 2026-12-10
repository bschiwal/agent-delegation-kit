<#
.SYNOPSIS
  Installs the built agent profiles into Claude Code and/or GitHub Copilot.

.DESCRIPTION
  Runs build.ps1 first, then copies the generated agents to the right place:

    Claude Code / Claude Desktop
      user     ~/.claude/agents/
      project  <Path>/.claude/agents/

    GitHub Copilot in VS Code
      user     ~/.copilot/agents/
      project  <Path>/.github/agents/

  Every install writes a manifest next to the files it copied, so -Uninstall
  removes exactly what this kit put there and never touches your own agents.

.PARAMETER Target
  claude | copilot | both (default: both)

.PARAMETER Scope
  user (default) installs for every project on this machine.
  project installs into the repo given by -Path, to be committed and shared.

.PARAMETER Path
  Workspace root for -Scope project. Defaults to the current directory.

.PARAMETER Preset
  personal (default) or work. Passed through to build.ps1.

.PARAMETER Force
  Overwrite files that exist but are not in this kit's manifest.

.PARAMETER Uninstall
  Remove previously installed files instead of installing.

.PARAMETER WithInstructions
  Also install the always-on rules. For Copilot: a model-routing
  .instructions.md file. For Claude Code: agent-delegation.md next to CLAUDE.md,
  plus a marked @import block in CLAUDE.md so every new session acts as triage
  lead. Only that block is ever added or removed; the rest of CLAUDE.md is left
  alone.

.EXAMPLE
  .\scripts\install.ps1
  .\scripts\install.ps1 -Target copilot -Preset work -WithInstructions
  .\scripts\install.ps1 -Scope project -Path C:\repos\my-app
  .\scripts\install.ps1 -Uninstall
#>
[CmdletBinding()]
param(
    [ValidateSet('claude', 'copilot', 'both')] [string]$Target = 'both',
    [ValidateSet('user', 'project')]           [string]$Scope  = 'user',
    [string]$Path,
    [ValidateSet('personal', 'work')]          [string]$Preset = 'personal',
    [switch]$Force,
    [switch]$Uninstall,
    [switch]$WithInstructions
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$manifestName = '.agent-delegation-kit.json'

function Write-Utf8NoBom {
    param([string]$Path, [string]$Text)
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

if ($Scope -eq 'project') {
    if ([string]::IsNullOrWhiteSpace($Path)) { $Path = (Get-Location).Path }
    if (-not (Test-Path $Path)) { throw "Workspace path not found: $Path" }
    $Path = (Resolve-Path $Path).Path
}

# --- resolve destinations ----------------------------------------------------

$userHome = $env:USERPROFILE
if ([string]::IsNullOrWhiteSpace($userHome)) { $userHome = $HOME }

$plans = @()
if ($Target -eq 'claude' -or $Target -eq 'both') {
    if ($Scope -eq 'user') { $dest = Join-Path $userHome '.claude\agents' }
    else { $dest = Join-Path $Path '.claude\agents' }
    $plans += [pscustomobject]@{ Name = 'Claude Code'; Source = 'claude\agents'; Dest = $dest; Filter = '*.md' }
}
if ($Target -eq 'copilot' -or $Target -eq 'both') {
    if ($Scope -eq 'user') { $dest = Join-Path $userHome '.copilot\agents' }
    else { $dest = Join-Path $Path '.github\agents' }
    $plans += [pscustomobject]@{ Name = 'GitHub Copilot'; Source = 'copilot\agents'; Dest = $dest; Filter = '*.agent.md' }

    if ($WithInstructions -or $Uninstall) {
        # Always-on routing rules, so ad-hoc chat follows the cost policy too and
        # not only the named agents. Included on uninstall so they get cleaned up.
        if ($Scope -eq 'user') { $idest = Join-Path $userHome '.copilot\instructions' }
        else { $idest = Join-Path $Path '.github\instructions' }
        $plans += [pscustomobject]@{ Name = 'Copilot instructions'; Source = 'instructions'; Dest = $idest; Filter = '*.instructions.md' }
    }
}

# --- Claude Code delegation instructions ---------------------------------------
# The policy file is copied next to CLAUDE.md and pulled in with a single @import
# inside a marked block. CLAUDE.md belongs to the user, so the kit only ever adds
# or removes its own block and never rewrites anything else in the file.

# The kit's hooks ship with the policy, which states the rules they enforce: the
# Fable gate (Fable by request only) and the turn budget (a subagent is told
# which turn it is on). Project scope registers them in settings.local.json,
# which is not committed, because each hook command holds an absolute path.
if ($Scope -eq 'user') {
    $claudeSpec = [pscustomobject]@{
        PolicyFile = Join-Path $userHome '.claude\agent-delegation.md'
        ClaudeMd   = Join-Path $userHome '.claude\CLAUDE.md'
        Import     = '@~/.claude/agent-delegation.md'
        HookDir    = Join-Path $userHome '.claude\hooks'
        Settings   = Join-Path $userHome '.claude\settings.json'
    }
}
else {
    $claudeSpec = [pscustomobject]@{
        PolicyFile = Join-Path $Path '.claude\agent-delegation.md'
        ClaudeMd   = Join-Path $Path 'CLAUDE.md'
        Import     = '@.claude/agent-delegation.md'
        HookDir    = Join-Path $Path '.claude\hooks'
        Settings   = Join-Path $Path '.claude\settings.local.json'
    }
}
$claudeTarget = ($Target -eq 'claude' -or $Target -eq 'both')
$claudeInstr = $null
if ($claudeTarget -and ($WithInstructions -or $Uninstall)) { $claudeInstr = $claudeSpec }

$blockBegin = '<!-- agent-delegation-kit:begin -->'
$blockEnd   = '<!-- agent-delegation-kit:end -->'
$policyMarker = 'Installed by agent-delegation-kit'

# With the policy in place the main session is already the orchestrator, so an
# orchestrator agent (one with an Agent(...) allow-list, i.e. triage-lead) would
# be a second front door - two relays, double context, and it cannot reach MCP.
# The policy counts as active if this run installs it or CLAUDE.md already
# imports it, so a later plain reinstall does not bring triage-lead back.
$policyActive = $false
if ($claudeTarget) {
    if ($WithInstructions) { $policyActive = $true }
    elseif ((Test-Path $claudeSpec.ClaudeMd) -and [System.IO.File]::ReadAllText($claudeSpec.ClaudeMd).Contains($blockBegin)) {
        $policyActive = $true
    }
}

# Every hook the kit installs: which event, which tools, and the script in hooks/.
# A $null matcher is for events that take none (UserPromptSubmit, Stop).
$kitHooks = @(
    [pscustomobject]@{ Name = 'Fable gate';  Script = 'fable-gate.ps1';  Event = 'PreToolUse';  Matcher = 'Agent|Task'; Timeout = 15 },
    [pscustomobject]@{ Name = 'Turn budget'; Script = 'turn-budget.ps1'; Event = 'PostToolUse'; Matcher = '*';          Timeout = 15 },
    [pscustomobject]@{ Name = 'Context meter'; Script = 'context-meter.ps1'; Event = 'UserPromptSubmit'; Matcher = $null; Timeout = 15 },
    [pscustomobject]@{ Name = 'Finish time';   Script = 'finish-time.ps1';   Event = 'Stop';             Matcher = $null; Timeout = 15 }
)

function Test-OrchestratorAgent {
    param([string]$File)
    $head = [System.IO.File]::ReadAllText($File)
    return ($head -match '(?m)^tools:.*Agent\(')
}

# Adds or removes one kit hook entry in a Claude settings file. The entry is
# recognised by its command naming the hook's script; every other setting and
# hook is kept. Writes only when something changes, after copying the file to
# <name>.kit-backup. Returns a short description of what it did, or $null.
function Set-KitHook {
    param([string]$SettingsPath, $Hook, [string]$HookFile, [switch]$Remove)

    $hadFile = Test-Path $SettingsPath
    if ($hadFile) {
        $raw = [System.IO.File]::ReadAllText($SettingsPath)
        if ([string]::IsNullOrWhiteSpace($raw)) { $settings = New-Object PSObject }
        else { $settings = $raw | ConvertFrom-Json }
    }
    else {
        if ($Remove) { return $null }
        $settings = New-Object PSObject
    }

    $command = 'powershell -NoProfile -ExecutionPolicy Bypass -File "' + $HookFile + '"'
    $hookEvent = $Hook.Event
    $scriptPattern = [regex]::Escape($Hook.Script)
    $hooks = $settings.hooks
    $groups = @()
    if ($null -ne $hooks -and $null -ne $hooks.PSObject.Properties[$hookEvent]) { $groups = @($hooks.$hookEvent) }

    # Drop our hook from every group, and any group it leaves empty.
    $found = $false
    $alreadyCurrent = $false
    $kept = @()
    foreach ($g in $groups) {
        if ($null -eq $g) { continue }
        $inner = @($g.hooks | Where-Object { $null -ne $_ })
        $others = @($inner | Where-Object { "$($_.command)" -notmatch $scriptPattern })
        if ($others.Count -ne $inner.Count) {
            $found = $true
            if ($inner.Count -eq 1 -and $inner[0].command -eq $command -and $g.matcher -eq $Hook.Matcher) { $alreadyCurrent = $true }
            if ($others.Count -eq 0) { continue }
            $g.hooks = $others
        }
        $kept += $g
    }

    if ($Remove -and -not $found) { return $null }
    if (-not $Remove -and $alreadyCurrent) { return 'already registered' }

    if (-not $Remove) {
        $entry = [ordered]@{}
        if ($null -ne $Hook.Matcher) { $entry.matcher = $Hook.Matcher }
        $entry.hooks = @([pscustomobject][ordered]@{ type = 'command'; command = $command; timeout = $Hook.Timeout })
        $kept += [pscustomobject]$entry
    }

    if ($null -eq $hooks) {
        $hooks = New-Object PSObject
        $settings | Add-Member -NotePropertyName hooks -NotePropertyValue $hooks
    }
    if ($kept.Count -gt 0) {
        if ($null -eq $hooks.PSObject.Properties[$hookEvent]) {
            $hooks | Add-Member -NotePropertyName $hookEvent -NotePropertyValue $kept
        }
        else { $hooks.$hookEvent = $kept }
    }
    else {
        $hooks.PSObject.Properties.Remove($hookEvent)
        if (@($hooks.PSObject.Properties).Count -eq 0) { $settings.PSObject.Properties.Remove('hooks') }
    }

    if ($hadFile) { Copy-Item $SettingsPath ($SettingsPath + '.kit-backup') -Force }
    else {
        $dir = Split-Path $SettingsPath -Parent
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    }
    Write-Utf8NoBom $SettingsPath ((ConvertTo-Json -InputObject $settings -Depth 32) + "`n")
    if ($Remove) { return "$($Hook.Name) hook entry in $SettingsPath" }
    return 'registered'
}

function Remove-ClaudeInstructions {
    param($Spec)
    $removed = @()
    foreach ($h in $kitHooks) {
        $hookFile = Join-Path $Spec.HookDir $h.Script
        $hookEntryGone = $true
        try {
            $r = Set-KitHook -SettingsPath $Spec.Settings -Hook $h -HookFile $hookFile -Remove
            if ($null -ne $r) { $removed += $r }
        }
        catch {
            $hookEntryGone = $false
            Write-Warning "Could not read $($Spec.Settings) ($($_.Exception.Message)). Remove the $($h.Event) entry naming $($h.Script) by hand; the hook script is left in place until then."
        }
        if ($hookEntryGone -and (Test-Path $hookFile) -and [System.IO.File]::ReadAllText($hookFile).Contains($policyMarker)) {
            Remove-Item $hookFile -Force
            $removed += $hookFile
        }
    }
    if (Test-Path $Spec.ClaudeMd) {
        $text = [System.IO.File]::ReadAllText($Spec.ClaudeMd)
        $pattern = '(\r?\n)?' + [regex]::Escape($blockBegin) + '.*?' + [regex]::Escape($blockEnd) + '(\r?\n)?'
        $new = [regex]::Replace($text, $pattern, "`n", 'Singleline')
        if ($new -ne $text) {
            if ([string]::IsNullOrWhiteSpace($new)) {
                # The file only ever held our block - leave nothing behind.
                Remove-Item $Spec.ClaudeMd -Force
                $removed += "$($Spec.ClaudeMd) (only held the kit's import)"
            }
            else {
                Write-Utf8NoBom $Spec.ClaudeMd ($new.TrimEnd() + "`n")
                $removed += "import block from $($Spec.ClaudeMd)"
            }
        }
    }
    if (Test-Path $Spec.PolicyFile) {
        # Only delete it if it is ours - never a same-named file the user wrote.
        if ([System.IO.File]::ReadAllText($Spec.PolicyFile).Contains($policyMarker)) {
            Remove-Item $Spec.PolicyFile -Force
            $removed += $Spec.PolicyFile
        }
    }
    return $removed
}

# --- uninstall ---------------------------------------------------------------

if ($Uninstall) {
    if ($null -ne $claudeInstr) {
        foreach ($r in (Remove-ClaudeInstructions $claudeInstr)) {
            Write-Host "Claude instructions: removed $r" -ForegroundColor Green
        }
    }
    $removedTotal = 0
    foreach ($p in $plans) {
        $manifestPath = Join-Path $p.Dest $manifestName
        if (-not (Test-Path $manifestPath)) {
            Write-Host "$($p.Name): nothing installed at $($p.Dest)" -ForegroundColor DarkGray
            continue
        }
        $manifest = Get-Content $manifestPath -Raw | ConvertFrom-Json
        $removed = 0
        foreach ($f in $manifest.files) {
            $fp = Join-Path $p.Dest $f
            if (Test-Path $fp) { Remove-Item $fp -Force; $removed++ }
        }
        Remove-Item $manifestPath -Force
        Write-Host "$($p.Name): removed $removed file(s) from $($p.Dest)" -ForegroundColor Green
        $removedTotal += $removed
    }
    Write-Host ''
    Write-Host "Uninstalled $removedTotal file(s). Restart Claude Code / reload VS Code to pick up the change."
    return
}

# --- build -------------------------------------------------------------------

Write-Host "Building agents (profile: $Preset)..." -ForegroundColor Cyan
& (Join-Path $PSScriptRoot 'build.ps1') -Preset $Preset | Out-Null

# A build that used local (private) overrides writes to build/local/ so it can
# never be committed; the marker says which folder this build used.
$buildRoot = Join-Path $repo 'build'
$markerPath = Join-Path $repo 'build\last-build.json'
if (Test-Path $markerPath) {
    $marker = Get-Content $markerPath -Raw | ConvertFrom-Json
    if ($marker.preset -eq $Preset -and (Test-Path $marker.out_root)) { $buildRoot = $marker.out_root }
}
if ($buildRoot -ne (Join-Path $repo 'build')) {
    Write-Host "Using local build (private overrides): $buildRoot" -ForegroundColor DarkGray
}

# --- install -----------------------------------------------------------------

$blocked = @()

foreach ($p in $plans) {
    $srcDir = Join-Path $buildRoot $p.Source
    if (-not (Test-Path $srcDir)) { throw "Missing build output: $srcDir. Run scripts/build.ps1." }
    if (-not (Test-Path $p.Dest)) { New-Item -ItemType Directory -Path $p.Dest -Force | Out-Null }

    $manifestPath = Join-Path $p.Dest $manifestName
    $known = @()
    if (Test-Path $manifestPath) {
        $known = (Get-Content $manifestPath -Raw | ConvertFrom-Json).files
    }

    $files = Get-ChildItem $srcDir -Filter $p.Filter
    $written = @()
    $skippedOrch = @()
    foreach ($f in $files) {
        if ($p.Name -eq 'Claude Code' -and $policyActive -and (Test-OrchestratorAgent $f.FullName)) {
            $skippedOrch += $f.BaseName
            continue
        }
        $targetPath = Join-Path $p.Dest $f.Name
        if ((Test-Path $targetPath) -and ($known -notcontains $f.Name) -and (-not $Force)) {
            # A file we did not install already lives here. Do not clobber it.
            $blocked += "$($p.Dest)\$($f.Name)"
            continue
        }
        Copy-Item $f.FullName $targetPath -Force
        $written += $f.Name
    }

    # Retire files from an older version of the kit that no longer exist.
    $stale = @()
    foreach ($k in $known) {
        if ($written -notcontains $k) {
            $kp = Join-Path $p.Dest $k
            if (Test-Path $kp) { Remove-Item $kp -Force; $stale += $k }
        }
    }

    $manifest = [ordered]@{
        kit          = 'agent-delegation-kit'
        installed_on = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        preset       = $Preset
        scope        = $Scope
        source_repo  = $repo
        files        = $written
    }
    Write-Utf8NoBom $manifestPath (($manifest | ConvertTo-Json -Depth 4))

    Write-Host "$($p.Name) -> $($p.Dest)" -ForegroundColor Green
    Write-Host "  $($written.Count) file(s) installed" -NoNewline
    if ($stale.Count -gt 0) { Write-Host ", $($stale.Count) stale removed ($($stale -join ', '))" } else { Write-Host '' }
    if ($skippedOrch.Count -gt 0) {
        Write-Host "  skipped $($skippedOrch -join ', ') - the delegation policy makes every session the orchestrator" -ForegroundColor DarkGray
    }
}

if ($null -ne $claudeInstr) {
    # The built copy, with the shared routing rules and roster expanded in.
    $src = Join-Path $buildRoot 'instructions\claude-delegation.md'
    $ours = $true
    if ((Test-Path $claudeInstr.PolicyFile) -and -not $Force) {
        $ours = [System.IO.File]::ReadAllText($claudeInstr.PolicyFile).Contains($policyMarker)
    }
    if (-not $ours) {
        $blocked += $claudeInstr.PolicyFile
    }
    else {
        $dir = Split-Path $claudeInstr.PolicyFile -Parent
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        # Session reviews are saved into this clone's gitignored feedback folder,
        # wherever the clone lives on this machine.
        $feedbackDir = (Join-Path (Join-Path (Join-Path $repo 'docs') 'feedback') 'local').Replace('\', '/')
        Write-Utf8NoBom $claudeInstr.PolicyFile ([System.IO.File]::ReadAllText($src).Replace('{{FEEDBACK_DIR}}', $feedbackDir))

        $block = "$blockBegin`n$($claudeInstr.Import)`n$blockEnd"
        if (-not (Test-Path $claudeInstr.ClaudeMd)) {
            Write-Utf8NoBom $claudeInstr.ClaudeMd ($block + "`n")
            $mdAction = 'created'
        }
        else {
            $existing = [System.IO.File]::ReadAllText($claudeInstr.ClaudeMd)
            if ($existing.Contains($blockBegin)) {
                $mdAction = 'already imports it'
            }
            else {
                Write-Utf8NoBom $claudeInstr.ClaudeMd ($existing.TrimEnd() + "`n`n" + $block + "`n")
                $mdAction = 'import appended'
            }
        }
        Write-Host "Claude instructions -> $($claudeInstr.PolicyFile)" -ForegroundColor Green
        Write-Host "  $($claudeInstr.ClaudeMd): $mdAction"
    }

    foreach ($h in $kitHooks) {
        $hookFile = Join-Path $claudeInstr.HookDir $h.Script
        $hookOurs = $true
        if ((Test-Path $hookFile) -and -not $Force) {
            $hookOurs = [System.IO.File]::ReadAllText($hookFile).Contains($policyMarker)
        }
        if (-not $hookOurs) {
            $blocked += $hookFile
            continue
        }
        if (-not (Test-Path $claudeInstr.HookDir)) { New-Item -ItemType Directory -Path $claudeInstr.HookDir -Force | Out-Null }
        Write-Utf8NoBom $hookFile ([System.IO.File]::ReadAllText((Join-Path (Join-Path $repo 'hooks') $h.Script)))
        Write-Host "$($h.Name) hook -> $hookFile" -ForegroundColor Green
        try {
            $hookAction = Set-KitHook -SettingsPath $claudeInstr.Settings -Hook $h -HookFile $hookFile
            Write-Host "  $($claudeInstr.Settings): $hookAction"
        }
        catch {
            Write-Warning "Could not update $($claudeInstr.Settings) ($($_.Exception.Message)). The $($h.Name) hook is NOT active. Add a $($h.Event) entry by hand: matcher '$($h.Matcher)', command: powershell -NoProfile -ExecutionPolicy Bypass -File `"$hookFile`""
        }
    }
}

if ($blocked.Count -gt 0) {
    Write-Host ''
    Write-Host 'Skipped - a file not installed by this kit is already there:' -ForegroundColor Yellow
    foreach ($b in $blocked) { Write-Host "  $b" -ForegroundColor Yellow }
    Write-Host '  Re-run with -Force to overwrite.' -ForegroundColor Yellow
}

Write-Host ''
Write-Host 'Next steps:' -ForegroundColor Cyan
if ($Target -eq 'claude' -or $Target -eq 'both') {
    Write-Host '  Claude Code : start a new session (VS Code: Reload Window), then ask'
    Write-Host '                "which subagents do you have?" to confirm.'
}
if ($Target -eq 'copilot' -or $Target -eq 'both') {
    Write-Host '  VS Code     : reload the window, then open Chat and pick an agent from the dropdown.'
}
if ($null -ne $claudeInstr) {
    Write-Host '                New sessions now act as triage lead by default: they delegate'
    Write-Host '                to the specialists and keep Opus, MCP, skills and memory.'
}
Write-Host ''
