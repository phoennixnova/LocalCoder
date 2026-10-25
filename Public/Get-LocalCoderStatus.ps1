function Get-LocalCoderStatus {
    <#
    .SYNOPSIS
    What the worker is doing right now, or how the last task ended.

    .DESCRIPTION
    Reads the heartbeat file (<state>\status.json) the worker rewrites at every
    phase change and, while the worker runs, about once a second.
    Read-only; works while a task runs.

    Verdict:
      running   the worker process exists and the heartbeat is current
      silent    the worker has printed nothing for WorkerStallSeconds; the
                stall watchdog kills it and blocks or retries the task
      orphaned  a task phase is recorded but the LocalCoder process is gone
                (killed, crashed, machine slept); the issue stays on
                agent:claimed until it is re-run
      finished  the last task ended (review or blocked)

    Sets $LASTEXITCODE: 0 running or finished, 1 no status yet, 2 silent or
    orphaned - so a scheduled watchdog can act on the exit code alone.
    #>
    [CmdletBinding()]
    param([string]$Project, [switch]$PassThru)

    try { $p = Resolve-LocalCoderProject -Project $Project }
    catch { Write-Host $_.Exception.Message -ForegroundColor Red; $global:LASTEXITCODE = 1; return }

    $path = Get-LocalCoderStatusPath $p
    if (-not (Test-Path -LiteralPath $path)) {
        Write-Host "No task has run for $($p.Name) yet."
        $global:LASTEXITCODE = 1
        return
    }
    $s = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    $alive = [bool](Get-Process -Id ([int]$s.Pid) -ErrorAction SilentlyContinue)
    $now = Get-Date
    $verdict = Get-LocalCoderStatusVerdict -Status $s -Now $now -ProcessAlive $alive -StallSeconds ([int]$p.Config.WorkerStallSeconds)
    $age = { param($t) if ($t) { "$([int]($now - [datetime]$t).TotalSeconds)s ago" } else { 'never' } }

    $color = switch ($verdict) { 'running' { 'Cyan' } 'finished' { if ($s.Outcome -eq 'review') { 'Green' } else { 'Red' } } default { 'Yellow' } }
    Write-Host "#$($s.Issue) $($s.Title)" -ForegroundColor $color
    Write-Host "  verdict:  $verdict"
    Write-Host "  phase:    $($s.Phase) (since $(& $age $s.PhaseSince)); attempt $($s.Attempt) of $($s.MaxAttempts)"
    Write-Host "  worker:   $($s.Worker), model $($s.Model)"
    if ("$($s.Worker)" -eq 'goose') {
        Write-Host "  activity: $($s.Events) event(s), $($s.ToolCalls) tool call(s), $($s.ToolErrors) failed; last tool '$($s.LastTool)'; last event $(& $age $s.LastEventAt)"
    } else {
        Write-Host "  activity: $($s.Events) line(s) of output, $($s.ToolCalls) edit(s) applied$(if ($s.LastTool) { "; last: $($s.LastTool)" }); last output $(& $age $s.LastEventAt)"
    }
    Write-Host "  tokens:   $($s.InputTokens) in / $($s.OutputTokens) out"
    Write-Host "  heartbeat: $(& $age $s.UpdatedAt) (LocalCoder pid $($s.Pid) $(if ($alive) { 'alive' } else { 'gone' }))"
    if (@($s.History).Count) { Write-Host "  failed attempts: $(@($s.History) -join '; ')" }
    if ($s.Outcome -eq 'blocked') { Write-Host "  blocked:  $($s.Category) - $($s.Reason)" -ForegroundColor Red }
    if ($s.PullRequest) { Write-Host "  PR:       $($s.PullRequest)" }

    $global:LASTEXITCODE = if ($verdict -in 'silent', 'orphaned') { 2 } else { 0 }
    if ($PassThru) { $s | Add-Member -NotePropertyName Verdict -NotePropertyValue $verdict -PassThru }
}
