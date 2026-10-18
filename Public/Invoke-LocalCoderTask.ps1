function Invoke-LocalCoderTask {
    <#
    .SYNOPSIS
    Runs exactly one task end to end: the oldest queued issue, or -Issue.

    .DESCRIPTION
    Checks the model read-only BEFORE claiming anything (rule 1). Not ready
    means nothing is claimed, no worktree is made, and the exit code is 3.

    Sets $LASTEXITCODE: 0 ready for review (or queue empty), 1 blocked or
    failed, 3 model not ready.
    #>
    [CmdletBinding()]
    param([int]$Issue = 0, [string]$Project, [switch]$PassThru)

    try { $p = Resolve-LocalCoderProject -Project $Project }
    catch { Write-Host $_.Exception.Message -ForegroundColor Red; $global:LASTEXITCODE = 1; return }

    $ready = Get-LocalCoderReadiness -Project $p
    if (-not $ready.Ok) {
        Write-Host "MODEL NOT READY - nothing claimed." -ForegroundColor Red
        foreach ($l in Format-LocalCoderReadiness -Readiness $ready -Model $p.Config.Provider.Model) { Write-Host "  $l" -ForegroundColor Yellow }
        $global:LASTEXITCODE = 3
        if ($PassThru) { return [pscustomobject]@{ Outcome = 'model-not-ready'; Reason = $ready.Reason; Readiness = $ready } }
        return
    }
    if ($ready.Guarantee -ne 'resident') { Write-Host "  note: $($ready.GuaranteeText)" -ForegroundColor Yellow }
    if (@($ready.OtherModels).Count) { Write-Host "  warning: also loaded, sharing VRAM: $(@($ready.OtherModels) -join ', ')" -ForegroundColor Yellow }

    $lock = $null
    try {
        $lock = Enter-LocalCoderWorkerLock
        $item = if ($Issue -gt 0) { Get-LocalCoderIssue -Project $p -Number $Issue } else { Get-LocalCoderNextQueuedIssue -Project $p }
        if (-not $item) {
            Write-Host "Queue empty."
            $global:LASTEXITCODE = 0
            if ($PassThru) { [pscustomobject]@{ Outcome = 'queue-empty' } }
            return
        }
        if ($item.state -and "$($item.state)" -ne 'OPEN') { throw "Issue #$($item.number) is $($item.state), not open." }
        Write-Host "Task #$($item.number): $($item.title)" -ForegroundColor Cyan
        $r = Invoke-LocalCoderTaskCore -Project $p -Issue $item
        $global:LASTEXITCODE = if ($r.Outcome -eq 'review') { 0 } else { 1 }
        if ($PassThru) { $r }
    } catch {
        Write-Host $_.Exception.Message -ForegroundColor Red
        $global:LASTEXITCODE = 1
    } finally {
        Exit-LocalCoderWorkerLock $lock
    }
}
