# Installed by agent-delegation-kit. Edit hooks/context-meter.ps1 in the kit and
# reinstall rather than editing this copy.
#
# UserPromptSubmit hook. Tells the main session how big its own context is.
# Every after-action report so far said "I can't see my own token count", and
# the rule to hand off at a gate was skipped four sessions running while that
# context grew past 100K (2026-09-28 reviews).
#
# On each user message it reads the session transcript and adds one line:
# the current context (the last assistant turn's input + cache write + cache
# read tokens) and the total input read so far (the same sum over every turn).
# It also estimates the session's cost in dollars, each kind of token at its
# own price: a raw token total overstates long sessions, because most of it is
# cache reads at a few percent of the input price (2026-12-08).
# Above $WarnAt it adds the hand-off conditions; above $StrongAt, more firmly.
# Subagent transcripts live in separate files, so only the main session counts.
# Any error produces no output: the prompt goes through unchanged.
#
# Windows PowerShell 5.1, no dependencies.

$WarnAt = 120000
$StrongAt = 200000

# Dollars per million tokens: fresh input, and cache read. Cache writes cost
# 1.25x input (5-minute) or 2x input (1-hour); output costs 5x input. A model
# not listed is priced at $DefaultPrice, with reads at a tenth of input.
$Prices = @{
    'claude-fable-5-2'  = @(8.0, 0.20)
    'claude-opus-5-5'   = @(4.0, 0.20)
    'claude-opus-5'     = @(5.0, 0.50)
    'claude-sonnet-5-5' = @(2.0, 0.10)
    'claude-sonnet-5'   = @(2.0, 0.20)
    'claude-haiku-5-5'  = @(0.10, 0.01)
}
$DefaultPrice = 5.0

$ErrorActionPreference = 'Stop'

function Get-TurnCost {
    param([string]$Usage, [string]$Model)
    $p = $Prices[$Model]
    if ($null -eq $p) { $p = @($DefaultPrice, ($DefaultPrice / 10.0)) }
    $in = [double]$p[0]
    $write = Get-Count $Usage 'cache_creation_input_tokens'
    $write1h = Get-Count $Usage 'ephemeral_1h_input_tokens'
    if ($write1h -gt $write) { $write1h = $write }
    $write5m = $write - $write1h
    $usd = (Get-Count $Usage 'input_tokens') * $in +
        $write5m * $in * 1.25 + $write1h * $in * 2.0 +
        (Get-Count $Usage 'cache_read_input_tokens') * [double]$p[1] +
        (Get-Count $Usage 'output_tokens') * $in * 5.0
    return $usd / 1000000.0
}

function Get-Count {
    param([string]$Text, [string]$Key)
    $m = [regex]::Match($Text, '"' + $Key + '":(\d+)')
    if ($m.Success) { return [long]$m.Groups[1].Value }
    return [long]0
}

function Format-Tokens {
    param([long]$N)
    if ($N -ge 1000000) { return (($N / 1000000.0).ToString('0.0', [Globalization.CultureInfo]::InvariantCulture) + 'M') }
    return ('{0}k' -f [math]::Round($N / 1000.0))
}

try {
    $in = [Console]::In.ReadToEnd() | ConvertFrom-Json
    $tp = [string]$in.transcript_path
    if ([string]::IsNullOrEmpty($tp) -or -not (Test-Path -LiteralPath $tp)) { exit 0 }

    # One entry per assistant message id: a message is written as several lines,
    # one per content block, each carrying the same usage.
    $turns = @{}
    $costs = @{}
    $lastId = $null
    $fs = New-Object System.IO.FileStream($tp, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    $reader = New-Object System.IO.StreamReader($fs)
    try {
        while ($null -ne ($line = $reader.ReadLine())) {
            if ($line.IndexOf('"role":"assistant"') -lt 0) { continue }
            if ($line.IndexOf('"isSidechain":true') -ge 0) { continue }
            $u = $line.IndexOf('"usage":')
            if ($u -lt 0) { continue }
            $id = [regex]::Match($line, '"id":"(msg_[^"]+)"')
            if (-not $id.Success) { continue }
            $usage = $line.Substring($u)
            $turns[$id.Groups[1].Value] = (Get-Count $usage 'input_tokens') +
                (Get-Count $usage 'cache_creation_input_tokens') +
                (Get-Count $usage 'cache_read_input_tokens')
            $model = [regex]::Match($line, '"model":"([^"]+)"').Groups[1].Value
            $costs[$id.Groups[1].Value] = Get-TurnCost $usage $model
            $lastId = $id.Groups[1].Value
        }
    }
    finally { $reader.Dispose() }
    if ($null -eq $lastId) { exit 0 }

    $current = [long]$turns[$lastId]
    $total = [long]0
    foreach ($v in $turns.Values) { $total += [long]$v }
    $usd = 0.0
    foreach ($v in $costs.Values) { $usd += [double]$v }

    $note = 'agent-delegation-kit context: this session''s context is about ' +
        (Format-Tokens $current) + ' tokens, and it has read about ' +
        (Format-Tokens $total) + ' input tokens so far over ' + $turns.Count +
        ' turns, an estimated $' + $usd.ToString('0.00', [Globalization.CultureInfo]::InvariantCulture) +
        ' at API prices (most of the token total is' +
        ' cache reads, which are cheap). Use these figures for the Main session line' +
        ' of the team report.'
    if ($current -ge $StrongAt) {
        $note += ' This is past ' + (Format-Tokens $StrongAt) + '. At the next gate, unless the' +
            ' next pass is only a few turns, write the resume note and ask the user the' +
            ' Hand off? question.'
    }
    elseif ($current -ge $WarnAt) {
        $note += ' This is past ' + (Format-Tokens $WarnAt) + '. If the last step was a gate and' +
            ' the next pass is long (15 turns or more), or the user is about to be away' +
            ' for over an hour, write the resume note and ask the Hand off? question.'
    }

    $out = [ordered]@{
        hookSpecificOutput = [ordered]@{
            hookEventName     = 'UserPromptSubmit'
            additionalContext = $note
        }
    }
    [Console]::Out.Write((ConvertTo-Json -InputObject $out -Depth 4 -Compress))
    exit 0
}
catch {
    exit 0
}
