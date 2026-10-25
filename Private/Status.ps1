# The heartbeat: <state>\status.json, rewritten at every phase change and,
# while a streaming worker runs, about once a second. It is the one place to
# look for "what is the worker doing right now" (Get-LocalCoderStatus), and
# what an outside watchdog reads: a running phase whose UpdatedAt stops moving,
# or whose Pid is gone, means LocalCoder itself died.

$script:StatusTerminalPhases = @('review', 'blocked', 'idle')

function Get-LocalCoderStatusPath {
    param([Parameter(Mandatory)]$Project)
    Join-Path $Project.StateDir 'status.json'
}

function New-LocalCoderStatus {
    param([Parameter(Mandatory)]$Project, [Parameter(Mandatory)]$Issue)
    $now = (Get-Date).ToString('o')
    [ordered]@{
        Issue        = [int]$Issue.number
        Title        = "$($Issue.title)"
        Worker       = "$($Project.Config.Worker)"
        Model        = "$($Project.Config.Provider.Model)"
        Phase        = 'claimed'
        Attempt      = 0
        MaxAttempts  = 1 + [int]$Project.Config.WorkerRetries
        Pid          = $PID
        WorkerPid    = $null
        StartedAt    = $now
        PhaseSince   = $now
        UpdatedAt    = $now
        LastEventAt  = $null
        Events       = 0
        ToolCalls    = 0
        ToolErrors   = 0
        LastTool     = ''
        InputTokens  = 0
        OutputTokens = 0
        Outcome      = ''
        Category     = ''
        Reason       = ''
        PullRequest  = ''
        History      = @()
    }
}

function Write-LocalCoderStatus {
    # Writes via a temp file and a rename, so a reader never sees half a file.
    # A failed write never fails the task.
    param([Parameter(Mandatory)]$Project, [Parameter(Mandatory)]$Status)
    try {
        $Status.UpdatedAt = (Get-Date).ToString('o')
        $path = Get-LocalCoderStatusPath $Project
        $tmp = "$path.tmp"
        [IO.File]::WriteAllText($tmp, ($Status | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
        if (Test-Path -LiteralPath $path) { [IO.File]::Replace($tmp, $path, [NullString]::Value) } else { [IO.File]::Move($tmp, $path) }
    } catch {
        Write-Verbose "status write failed: $($_.Exception.Message)"
    }
}

function Set-LocalCoderStatusPhase {
    param([Parameter(Mandatory)]$Project, [Parameter(Mandatory)]$Status, [Parameter(Mandatory)][string]$Phase)
    $Status.Phase = $Phase
    $Status.PhaseSince = (Get-Date).ToString('o')
    Write-LocalCoderStatus -Project $Project -Status $Status
}

function Get-LocalCoderStatusVerdict {
    # Is a status alive, finished, or orphaned? Pure given its inputs.
    #   finished  terminal phase
    #   running   recent heartbeat and the LocalCoder process exists
    #   silent    worker phase with no worker event for StallSeconds (the
    #             in-process stall watchdog should be about to act)
    #   orphaned  running phase but the LocalCoder process is gone
    param([Parameter(Mandatory)]$Status, [Parameter(Mandatory)][datetime]$Now, [bool]$ProcessAlive = $true, [int]$StallSeconds = 600)
    if ($script:StatusTerminalPhases -contains "$($Status.Phase)") { return 'finished' }
    if (-not $ProcessAlive) { return 'orphaned' }
    if ("$($Status.Phase)" -eq 'worker' -and $Status.LastEventAt) {
        $quiet = ($Now - [datetime]$Status.LastEventAt).TotalSeconds
        if ($quiet -ge $StallSeconds) { return 'silent' }
    }
    'running'
}
