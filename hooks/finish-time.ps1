# Installed by agent-delegation-kit. Edit hooks/finish-time.ps1 in the kit and
# reinstall rather than editing this copy.
#
# Stop hook. When the main session finishes a reply that took longer than
# $ShowAfterSeconds, shows the user the local time it finished and how long the
# reply took. The user bills model time and steps away during long replies; the
# stamp tells them when to stop the clock (2026-12-08).
#
# The start is the timestamp of the last user message in the transcript that is
# not a tool result: the prompt, or a background agent's notification that
# woke the session. Subagents fire SubagentStop, not Stop, so only the main
# session is stamped. The stamp goes to the user as a systemMessage; the model
# does not see it. Any error produces no output.
#
# Windows PowerShell 5.1, no dependencies.

$ShowAfterSeconds = 60

$ErrorActionPreference = 'Stop'

try {
    $endUtc = [DateTime]::UtcNow
    $in = [Console]::In.ReadToEnd() | ConvertFrom-Json
    # A second Stop after another hook blocked: the reply is not finished yet.
    if ($in.stop_hook_active -eq $true) { exit 0 }
    $tp = [string]$in.transcript_path
    if ([string]::IsNullOrEmpty($tp) -or -not (Test-Path -LiteralPath $tp)) { exit 0 }

    $startText = $null
    $fs = New-Object System.IO.FileStream($tp, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    $reader = New-Object System.IO.StreamReader($fs)
    try {
        while ($null -ne ($line = $reader.ReadLine())) {
            if ($line.IndexOf('"type":"user"') -lt 0) { continue }
            if ($line.IndexOf('"isSidechain":true') -ge 0) { continue }
            if ($line.IndexOf('"isMeta":true') -ge 0) { continue }
            if ($line.IndexOf('"isCompactSummary":true') -ge 0) { continue }
            if ($line.IndexOf('"tool_result"') -ge 0) { continue }
            $ts = [regex]::Match($line, '"timestamp":"([^"]+)"')
            if ($ts.Success) { $startText = $ts.Groups[1].Value }
        }
    }
    finally { $reader.Dispose() }
    if ($null -eq $startText) { exit 0 }

    # Subtract in UTC so a reply across a DST change is timed correctly.
    $startUtc = [datetime]::Parse($startText, [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
    $took = $endUtc - $startUtc
    $start = $startUtc.ToLocalTime()
    $end = $endUtc.ToLocalTime()
    if ($took.TotalSeconds -lt $ShowAfterSeconds) { exit 0 }

    if ($took.TotalHours -ge 1) { $span = '{0}h {1:00}m' -f [math]::Floor($took.TotalHours), $took.Minutes }
    else { $span = '{0}m {1:00}s' -f $took.Minutes, $took.Seconds }
    $msg = 'Finished ' + $end.ToString('h:mm:ss tt') + ' (started ' + $start.ToString('h:mm tt') +
        ', took ' + $span + ')'

    $out = [ordered]@{ systemMessage = $msg }
    [Console]::Out.Write((ConvertTo-Json -InputObject $out -Compress))
    exit 0
}
catch {
    exit 0
}
