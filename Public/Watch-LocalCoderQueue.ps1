function Watch-LocalCoderQueue {
    <#
    .SYNOPSIS
    The supervisor: polls the queue and runs tasks one at a time.

    .DESCRIPTION
    Waits on the model; it does not drain the queue (rule 9). While the model
    is not ready nothing is claimed: the reason is printed once on the way
    down, the loop keeps polling, and a line is printed once on the way back
    up. An overnight run with the server crashed wakes to a full queue.

    One GPU means one worker: a second supervisor (or Invoke-LocalCoderTask)
    refuses while this one holds the worker lock.

    .PARAMETER MaxPolls
    Stop after this many polls (0 = forever). For testing.

    .PARAMETER MaxTasks
    Stop after running this many tasks (0 = forever).

    .PARAMETER PollSeconds
    Override the project's PollSeconds.
    #>
    [CmdletBinding()]
    param([string]$Project, [int]$MaxPolls = 0, [int]$MaxTasks = 0, [int]$PollSeconds = 0)

    try { $p = Resolve-LocalCoderProject -Project $Project }
    catch { Write-Host $_.Exception.Message -ForegroundColor Red; $global:LASTEXITCODE = 1; return }
    $sleep = if ($PollSeconds -gt 0) { $PollSeconds } else { [int]$p.Config.PollSeconds }

    $lock = $null
    try { $lock = Enter-LocalCoderWorkerLock }
    catch { Write-Host $_.Exception.Message -ForegroundColor Red; $global:LASTEXITCODE = 1; return }

    $polls = 0; $done = 0; $down = $false; $lastQueueError = ''
    $stamp = { "[$(Get-Date -Format HH:mm:ss)]" }
    Write-Host "$(& $stamp) Watching $($p.Id) (label $($p.Config.Labels.Queued), every ${sleep}s). Ctrl+C to stop." -ForegroundColor Cyan
    try {
        while ($true) {
            if ($MaxTasks -gt 0 -and $done -ge $MaxTasks) { break }
            if ($MaxPolls -gt 0 -and $polls -ge $MaxPolls) { break }
            if ($polls -gt 0) { Start-Sleep -Seconds $sleep }
            $polls++

            $ready = Get-LocalCoderReadiness -Project $p
            if (-not $ready.Ok) {
                if (-not $down) {
                    Write-Host "$(& $stamp) waiting on the model - nothing will be claimed" -ForegroundColor Yellow
                    Write-Host "  $($ready.Reason)" -ForegroundColor Yellow
                    $down = $true
                }
                continue
            }
            if ($down) {
                $ctx = if ($ready.LoadedContext) { ", context $($ready.LoadedContext)" } else { '' }
                Write-Host "$(& $stamp) model ready$ctx - resuming" -ForegroundColor Green
                $down = $false
            }

            try { $item = Get-LocalCoderNextQueuedIssue -Project $p; $lastQueueError = '' }
            catch {
                $msg = $_.Exception.Message
                if ($msg -ne $lastQueueError) { Write-Host "$(& $stamp) queue poll failed: $msg" -ForegroundColor Yellow; $lastQueueError = $msg }
                continue
            }
            if (-not $item) { continue }

            Write-Host "$(& $stamp) #$($item.number) $($item.title)" -ForegroundColor Cyan
            try { $r = Invoke-LocalCoderTaskCore -Project $p -Issue $item }
            catch { Write-Host "  not claimed: $($_.Exception.Message)" -ForegroundColor Red; continue }
            $done++
        }
        $global:LASTEXITCODE = 0
    } finally {
        Exit-LocalCoderWorkerLock $lock
    }
}
