# One task, end to end (worker side). The order is BEHAVIOR.md's:
#   model check (caller) -> claim -> setup on a fresh worktree (5) -> worker
#   with hard timeout (7) -> judge by commits, not exit code (6) -> protected
#   paths, three-dot, before tests (8) -> tests -> push -> PR -> agent:review.
# Worker through tests is one attempt; a retryable failure gets one more
# attempt with the failure fed back (16). Any failure after the claim parks
# the issue in agent:blocked with a comment naming its failure category.

function Enter-LocalCoderWorkerLock {
    # One GPU, one worker. An exclusive handle on <home>\worker.lock, held
    # while a task or the supervisor runs; the OS releases it if the process
    # dies, so there is never a stale lock to clean up.
    $qhome = Get-LocalCoderHome
    if (-not (Test-Path $qhome)) { New-Item -ItemType Directory -Force -Path $qhome | Out-Null }
    $path = Join-Path $qhome 'worker.lock'
    try {
        $fs = [IO.File]::Open($path, 'OpenOrCreate', 'ReadWrite', 'None')
    } catch {
        throw "Another LocalCoder worker is running (it holds $path). One GPU means one worker."
    }
    $bytes = [Text.Encoding]::ASCII.GetBytes("pid $PID since $(Get-Date -Format s)`n")
    $fs.SetLength(0); $fs.Write($bytes, 0, $bytes.Length); $fs.Flush()
    $fs
}

function Exit-LocalCoderWorkerLock {
    param($Lock)
    if ($Lock) { try { $Lock.Dispose() } catch { } }
}

function Get-LocalCoderNextQueuedIssue {
    # Oldest open issue carrying the queued label, or $null.
    param([Parameter(Mandatory)]$Project)
    $json = Invoke-Gh $Project issue list --label $Project.Config.Labels.Queued --state open --limit 100 --json 'number,title,body'
    $items = @(($json -join "`n") | ConvertFrom-Json)
    $items = @($items | Where-Object { $null -ne $_ -and $_.number })
    if ($items.Count -eq 0) { return $null }
    $items | Sort-Object { [int]$_.number } | Select-Object -First 1
}

function Get-LocalCoderIssue {
    param([Parameter(Mandatory)]$Project, [Parameter(Mandatory)][int]$Number)
    $json = Invoke-Gh $Project issue view $Number --json 'number,title,body,state'
    ($json -join "`n") | ConvertFrom-Json
}

function Set-LocalCoderIssueState {
    # Moves an issue to one state label, removing the others.
    param([Parameter(Mandatory)]$Project, [Parameter(Mandatory)][int]$Number,
          [Parameter(Mandatory)][ValidateSet('Queued', 'Claimed', 'Review', 'Blocked')][string]$To,
          [string]$Comment)
    $labels = $Project.Config.Labels
    Invoke-Gh $Project issue edit $Number --add-label $labels[$To] | Out-Null
    foreach ($k in 'Queued', 'Claimed', 'Review', 'Blocked') {
        if ($k -eq $To) { continue }
        try { Invoke-Gh $Project issue edit $Number --remove-label $labels[$k] | Out-Null } catch { }
    }
    if ($Comment) { Invoke-LocalCoderGhWithBodyFile $Project $Comment issue comment $Number | Out-Null }
}

function Invoke-LocalCoderGhWithBodyFile {
    # gh <args...> --body-file <temp>. Bodies go through a file outside every
    # repo so no quoting of multi-line text reaches the command line.
    $project = $args[0]; $body = $args[1]
    $rest = @($args[2..($args.Count - 1)])
    $tmp = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllText($tmp, $body, (New-Object System.Text.UTF8Encoding($false)))
        Invoke-Gh $project @rest --body-file $tmp
    } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

function Assert-LocalCoderWorktreeRoot {
    # Rule 4: worktrees live outside the repo.
    param([Parameter(Mandatory)]$Project)
    if (Test-PathInside -Child $Project.WorktreeRoot -Parent $Project.RepoRoot) {
        throw "WorktreeRoot $($Project.WorktreeRoot) is inside the repo $($Project.RepoRoot). Worktrees must live outside it (default: <repo>.worktrees)."
    }
}

function New-LocalCoderTaskWorktree {
    # Creates (or re-enters) the task's worktree. Fresh = the worktree
    # directory was created now, so it needs a setup run (rule 5).
    param([Parameter(Mandatory)]$Project, [Parameter(Mandatory)][int]$Number)
    Assert-LocalCoderWorktreeRoot $Project
    $base = $Project.Config.BaseBranch
    $branch = Get-LocalCoderBranchName -Project $Project -Number $Number
    $path = Get-LocalCoderWorktreePath -Project $Project -Number $Number
    Invoke-GitChecked $Project.RepoRoot fetch origin | Out-Null
    if (Test-Path -LiteralPath $path) {
        return [pscustomobject]@{ Branch = $branch; Path = $path; Fresh = $false }
    }
    if (-not (Test-Path $Project.WorktreeRoot)) { New-Item -ItemType Directory -Force -Path $Project.WorktreeRoot | Out-Null }
    Invoke-Git $Project.RepoRoot worktree prune | Out-Null
    if (Test-LocalCoderGitBranch -Repo $Project.RepoRoot -Branch $branch) {
        Invoke-GitChecked $Project.RepoRoot worktree add $path $branch | Out-Null
    } else {
        Invoke-GitChecked $Project.RepoRoot worktree add --no-track -b $branch $path "origin/$base" | Out-Null
    }
    [pscustomobject]@{ Branch = $branch; Path = $path; Fresh = $true }
}

function Get-LocalCoderNewTaskFiles {
    # Task files not in the worktree's HEAD: files the task creates. An empty
    # untracked file left by an earlier blocked run still counts as new.
    param([Parameter(Mandatory)][string]$Path, [string[]]$Files = @())
    foreach ($f in @($Files)) {
        if (-not $f) { continue }
        Invoke-Git $Path cat-file -e "HEAD:$f" | Out-Null
        if ($script:LastGit.ExitCode -ne 0) { $f }
    }
}

function Get-LocalCoderOutputTail {
    # Last $Lines lines of a process's output, for comments and PR bodies. Pure.
    param([AllowEmptyString()][string]$Text, [int]$Lines = 40)
    $all = @(($Text -replace "`r", '') -split "`n")
    if ($all.Count -le $Lines) { return ($all -join "`n").Trim() }
    ($all[($all.Count - $Lines)..($all.Count - 1)] -join "`n").Trim()
}

function Reset-LocalCoderTaskWorktree {
    # Back to the base branch for a fresh attempt: drops the worker's commits
    # and new files. Ignored files (setup output such as node_modules) stay.
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$BaseRef)
    Invoke-GitChecked $Path reset --hard --quiet $BaseRef | Out-Null
    Invoke-GitChecked $Path clean -fd --quiet | Out-Null
}

function Get-LocalCoderContextText {
    # Context files as @{ Name; Text }, for a worker that takes them inline.
    param([string[]]$Files = @())
    foreach ($f in @($Files)) {
        if ($f) { [pscustomobject]@{ Name = (Split-Path $f -Leaf); Text = [IO.File]::ReadAllText($f) } }
    }
}

function Invoke-LocalCoderAiderRun {
    # One Aider run, streaming: each output line updates the parser state, the
    # status file is rewritten about once a second as the heartbeat, and a
    # retry loop against a dead server is cut short. Returns @{ Failure;
    # NoChange; Note }: Failure is set when the process itself failed;
    # NoChange is the reason to give if git then shows no commits.
    param($Project, $Task, [string]$PromptPath, [string]$LogPrefix, [string[]]$TaskFiles, [string[]]$ContextFiles, [string[]]$NewFiles, $ChildEnv, $TaskStatus)
    $cfg = $Project.Config
    $paths = Write-LocalCoderAiderFiles -Project $Project
    $editFormat = Select-LocalCoderEditFormat -Configured $cfg.Aider.EditFormat -NewFiles $NewFiles
    if ($editFormat -ne $cfg.Aider.EditFormat) {
        Write-Host "  edit format: $editFormat (task creates $($NewFiles -join ', '))" -ForegroundColor DarkGray
    }
    $aiderArgs = Get-LocalCoderAiderArgs -Paths $paths -MessageFile $PromptPath -HistoryPrefix $LogPrefix `
        -ContextFiles $ContextFiles -TaskFiles $TaskFiles -EditFormat $editFormat -ExtraArgs @($cfg.Aider.ExtraArgs)
    $exe = Resolve-LocalCoderAiderExe $Project
    $aiderEnv = [ordered]@{}
    foreach ($k in $ChildEnv.Keys) { $aiderEnv[$k] = $ChildEnv[$k] }
    $aiderEnv['PYTHONUNBUFFERED'] = '1'
    $aiderState = New-LocalCoderAiderState
    Write-Host "  worker: aider in $($Task.Path) (timeout $($cfg.WorkerTimeoutSeconds)s, stall $($cfg.WorkerStallSeconds)s)" -ForegroundColor DarkGray
    # Distinct names: these blocks run inside Invoke-LocalCoderStreamingProcess
    # and see this function's variables through dynamic scope.
    $onStart = { param($ProcessId) $TaskStatus.WorkerPid = $ProcessId }
    $onLine = {
        param($l)
        $before = $aiderState.Edits
        Update-LocalCoderAiderState -State $aiderState -Line $l
        if ($aiderState.Edits -gt $before) { Write-Host "    edit: $($aiderState.LastEdit)" -ForegroundColor DarkGray }
    }
    $onTick = {
        $TaskStatus.LastEventAt = $aiderState.LastEventAt
        $TaskStatus.Events = $aiderState.Lines
        $TaskStatus.ToolCalls = $aiderState.Edits
        $TaskStatus.LastTool = if ($aiderState.LastEdit) { "edit $($aiderState.LastEdit)" } else { '' }
        $TaskStatus.InputTokens = $aiderState.SentTokens
        $TaskStatus.OutputTokens = $aiderState.ReceivedTokens
        Write-LocalCoderStatus -Project $Project -Status $TaskStatus
    }
    $shouldAbort = {
        if ($aiderState.ConnectionRetries -ge $script:AiderConnectionRetryLimit) { "the model server refused $($aiderState.ConnectionRetries) connections in a row" }
    }
    $w = Invoke-LocalCoderStreamingProcess -FilePath $exe -Arguments $aiderArgs -WorkingDirectory $Task.Path `
        -TimeoutSeconds $cfg.WorkerTimeoutSeconds -StallSeconds $cfg.WorkerStallSeconds -LogPath "$LogPrefix.aider.log" `
        -Environment $aiderEnv -OnStart $onStart -OnLine $onLine -OnTick $onTick -ShouldAbort $shouldAbort
    $aiderEnv = $null
    $TaskStatus.WorkerPid = $null
    & $onTick
    $c = Get-LocalCoderAiderFailure -State $aiderState -Run $w -EditFormat $editFormat -TimeoutSeconds $cfg.WorkerTimeoutSeconds -StallSeconds $cfg.WorkerStallSeconds
    [pscustomobject]@{
        Failure  = $c.Failure
        NoChange = $c.NoChange
        Note     = "aider: $($aiderState.Edits) edit(s) applied, $($aiderState.Retries) provider retr$(if ($aiderState.Retries -eq 1) { 'y' } else { 'ies' }), $($aiderState.SentTokens) sent / $($aiderState.ReceivedTokens) received tokens, exit $($w.ExitCode), $($w.Seconds)s"
    }
}

function Invoke-LocalCoderGooseRun {
    # One Goose run, streaming: every event updates the parser state, and the
    # status file is rewritten about once a second as the heartbeat.
    param($Project, $Task, [string]$PromptPath, [string]$LogPrefix, $ChildEnv, $TaskStatus)
    $cfg = $Project.Config
    $exe = Resolve-LocalCoderGooseExe $Project
    $gooseArgs = Get-LocalCoderGooseArgs -PromptFile $PromptPath -MaxTurns $cfg.Goose.MaxTurns -Extensions @($cfg.Goose.Extensions) -ExtraArgs @($cfg.Goose.ExtraArgs)
    $gooseState = New-LocalCoderGooseState
    Write-Host "  worker: goose in $($Task.Path) (timeout $($cfg.WorkerTimeoutSeconds)s, stall $($cfg.WorkerStallSeconds)s, max $($cfg.Goose.MaxTurns) turns)" -ForegroundColor DarkGray
    # Distinct names: these blocks run inside Invoke-LocalCoderStreamingProcess
    # and see this function's variables through dynamic scope.
    $onStart = { param($ProcessId) $TaskStatus.WorkerPid = $ProcessId }
    $onLine = {
        param($l)
        $before = $gooseState.ToolCalls
        if ((Update-LocalCoderGooseState -State $gooseState -Line $l) -and $gooseState.ToolCalls -gt $before) {
            Write-Host "    tool: $($gooseState.LastTool)" -ForegroundColor DarkGray
        }
    }
    $onTick = {
        $TaskStatus.LastEventAt = $gooseState.LastEventAt
        $TaskStatus.Events = $gooseState.Events
        $TaskStatus.ToolCalls = $gooseState.ToolCalls
        $TaskStatus.ToolErrors = $gooseState.ToolErrors
        $TaskStatus.LastTool = $gooseState.LastTool
        $TaskStatus.InputTokens = $gooseState.InputTokens
        $TaskStatus.OutputTokens = $gooseState.OutputTokens
        Write-LocalCoderStatus -Project $Project -Status $TaskStatus
    }
    $w = Invoke-LocalCoderStreamingProcess -FilePath $exe -Arguments $gooseArgs -WorkingDirectory $Task.Path `
        -TimeoutSeconds $cfg.WorkerTimeoutSeconds -StallSeconds $cfg.WorkerStallSeconds -LogPath "$LogPrefix.goose.jsonl" `
        -Environment $ChildEnv -OnStart $onStart -OnLine $onLine -OnTick $onTick
    $TaskStatus.WorkerPid = $null
    & $onTick
    [pscustomobject]@{
        Failure  = (Get-LocalCoderGooseFailure -State $gooseState -Run $w -TimeoutSeconds $cfg.WorkerTimeoutSeconds -StallSeconds $cfg.WorkerStallSeconds)
        NoChange = (Get-LocalCoderGooseNoChangeFailure -State $gooseState -MaxTurns $cfg.Goose.MaxTurns)
        Note     = "goose: $($gooseState.ToolCalls) tool call(s), $($gooseState.ToolErrors) failed, $($gooseState.InputTokens) in / $($gooseState.OutputTokens) out tokens, $($w.Seconds)s"
    }
}

function Invoke-LocalCoderAttempt {
    # One attempt: worker -> commit what it left (Goose) -> judge by commits
    # (6) -> protected paths, three-dot (8) -> tests. Never pushes.
    # Returns @{ Failure; Commits; Tests; Note }; Failure $null = green.
    param($Project, $Task, $TaskStatus, $Issue, [int]$Attempt, [string]$PromptPath, [string]$LogPrefix,
          [string[]]$TaskFiles, [string[]]$ContextFiles, [string[]]$NewFiles, $ChildEnv)
    $cfg = $Project.Config
    $baseRef = "origin/$($cfg.BaseBranch)"
    $out = [pscustomobject]@{ Failure = $null; Commits = 0; Tests = $null; Note = '' }

    Set-LocalCoderStatusPhase -Project $Project -Status $TaskStatus -Phase 'worker'
    $w = if ($cfg.Worker -eq 'goose') {
        Invoke-LocalCoderGooseRun -Project $Project -Task $Task -PromptPath $PromptPath -LogPrefix $LogPrefix -ChildEnv $ChildEnv -TaskStatus $TaskStatus
    } else {
        Invoke-LocalCoderAiderRun -Project $Project -Task $Task -PromptPath $PromptPath -LogPrefix $LogPrefix `
            -TaskFiles $TaskFiles -ContextFiles $ContextFiles -NewFiles $NewFiles -ChildEnv $ChildEnv -TaskStatus $TaskStatus
    }
    $out.Note = $w.Note
    if ($w.Failure) { $out.Failure = $w.Failure; return $out }

    if ($cfg.Worker -eq 'goose') {
        $msg = "localcoder: #$($Issue.number) $($Issue.title)`n`nWorker: goose ($($cfg.Provider.Model)), attempt $Attempt.`n"
        [void](Save-LocalCoderWorkerCommit -Path $Task.Path -Message $msg)
    }

    # 6. Judge by git, not by the driver's exit code.
    $count = Invoke-GitChecked $Task.Path rev-list --count "$baseRef..HEAD"
    $out.Commits = [int]("$count".Trim())
    if ($out.Commits -eq 0) { $out.Failure = $w.NoChange; return $out }

    # 8. Protected paths, three-dot, before tests.
    $changed = @(Invoke-GitChecked $Task.Path diff --name-only "$baseRef...HEAD")
    $hits = @(Find-LocalCoderProtectedHit -Files $changed -Patterns @($cfg.ProtectedPaths))
    if ($hits.Count) {
        $list = ($hits | ForEach-Object { "- ``$($_.File)`` (protected by ``$($_.Pattern)``)" }) -join "`n"
        $out.Failure = New-LocalCoderFailure 'protected-path' "The worker's diff touches protected paths, so the whole attempt is rejected:`n$list"
        return $out
    }

    # Tests.
    Set-LocalCoderStatusPhase -Project $Project -Status $TaskStatus -Phase 'tests'
    Write-Host "  tests: $($cfg.TestCommand)" -ForegroundColor DarkGray
    $t = Invoke-LocalCoderShellCommand -Command $cfg.TestCommand -Path $Task.Path -TimeoutSeconds $cfg.TestTimeoutSeconds -LogPath "$LogPrefix.test.log"
    if ($t.TimedOut) { $out.Failure = New-LocalCoderFailure 'tests' "Tests exceeded $($cfg.TestTimeoutSeconds)s and were killed."; return $out }
    if ($t.ExitCode -ne 0) {
        $out.Failure = New-LocalCoderFailure 'tests' ("The worker committed $($out.Commits) change(s) but tests fail (exit $($t.ExitCode)).`n``````text`n" + (Get-LocalCoderOutputTail $t.Output 40) + "`n``````")
        return $out
    }
    $out.Tests = $t
    $out
}

function Invoke-LocalCoderTaskCore {
    # Runs one already-chosen issue. The caller has checked the model and holds
    # the worker lock. Returns a result object; never throws after the claim.
    param([Parameter(Mandatory)]$Project, [Parameter(Mandatory)]$Issue)
    $cfg = $Project.Config
    $n = [int]$Issue.number
    $logDir = Get-LocalCoderLogDir $Project
    $prefix = Join-Path $logDir "task-$n"
    $maxAttempts = 1 + [int]$cfg.WorkerRetries
    $history = @()
    $result = [pscustomobject]@{ Number = $n; Outcome = ''; Category = ''; Gate = ''; Reason = ''; Branch = ''; Worktree = ''; Commits = 0
                                 Attempts = 0; History = @(); Worker = "$($cfg.Worker)"; LogDir = $logDir; PullRequest = '' }
    $status = New-LocalCoderStatus -Project $Project -Issue $Issue

    Assert-LocalCoderWorkerEnabled -Worker "$($cfg.Worker)"           # throws before any claim
    $task = New-LocalCoderTaskWorktree -Project $Project -Number $n   # throws before any claim
    $result.Branch = $task.Branch; $result.Worktree = $task.Path
    Set-LocalCoderIssueState -Project $Project -Number $n -To Claimed -Comment "Claimed by LocalCoder ($($cfg.Worker)). Branch ``$($task.Branch)``, worktree ``$($task.Path)``."
    Set-LocalCoderStatusPhase -Project $Project -Status $status -Phase 'claimed'
    Write-Host "  claimed #$n -> $($task.Branch) at $($task.Path)" -ForegroundColor DarkGray

    $block = {
        param($Category, $Reason)
        $result.Outcome = 'blocked'; $result.Category = $Category; $result.Gate = $Category; $result.Reason = $Reason
        $result.History = $history
        $status.Outcome = 'blocked'; $status.Category = $Category; $status.Reason = Get-LocalCoderFirstLine $Reason 300
        Set-LocalCoderStatusPhase -Project $Project -Status $status -Phase 'blocked'
        $comment = Format-LocalCoderBlockedComment -Category $Category -Reason $Reason -History $history -MaxAttempts $maxAttempts -LogDir $logDir -Worktree $task.Path
        try { Set-LocalCoderIssueState -Project $Project -Number $n -To Blocked -Comment $comment }
        catch { Write-Host "  could not label #$n blocked: $($_.Exception.Message)" -ForegroundColor Red }
        Write-Host "  BLOCKED ($Category): $(Get-LocalCoderFirstLine $Reason 200)" -ForegroundColor Red
        $result
    }

    $childEnv = $null
    try {
        # 5. Setup, only on a freshly created worktree.
        if ($task.Fresh -and $cfg.SetupCommand) {
            Set-LocalCoderStatusPhase -Project $Project -Status $status -Phase 'setup'
            Write-Host "  setup: $($cfg.SetupCommand)" -ForegroundColor DarkGray
            $s = Invoke-LocalCoderShellCommand -Command $cfg.SetupCommand -Path $task.Path -TimeoutSeconds $cfg.SetupTimeoutSeconds -LogPath "$prefix.setup.log"
            if ($s.TimedOut) { return & $block 'setup' "Setup exceeded $($cfg.SetupTimeoutSeconds)s and was killed." }
            if ($s.ExitCode -ne 0) { return & $block 'setup' ("Setup exited $($s.ExitCode).`n``````text`n" + (Get-LocalCoderOutputTail $s.Output 30) + "`n``````") }
        }

        $tf = Get-LocalCoderTaskFiles -Body "$($Issue.body)"
        if ($tf.Problems.Count) { return & $block 'task-files' ("The issue's Files: line is not usable: " + ($tf.Problems -join '; ')) }

        $ctx = Resolve-LocalCoderContextFiles -Project $Project
        foreach ($m in $ctx.Missing) { Write-Host "  warning: context file not found, skipped: $m" -ForegroundColor Yellow }
        $basePrompt = New-LocalCoderWorkerPrompt -Issue $Issue -ProtectedPaths @($cfg.ProtectedPaths)
        if ($cfg.Worker -eq 'goose') {
            $basePrompt = New-LocalCoderGoosePrompt -BasePrompt $basePrompt -TaskFiles $tf.Files -TestCommand $cfg.TestCommand -Context @(Get-LocalCoderContextText $ctx.Files)
        }
        $newFiles = @(Get-LocalCoderNewTaskFiles -Path $task.Path -Files $tf.Files)

        $pc = $cfg.Provider
        $prov = Get-LocalCoderProvider $pc.Kind
        if ($cfg.Worker -eq 'goose' -and -not $prov.GooseEnv) { return & $block 'error' "Provider '$($pc.Kind)' has no Goose mapping (GooseEnv); use Worker = 'aider' with it." }
        $key = Resolve-LocalCoderCredential $pc.Credential          # in memory only
        $childEnv = Get-LocalCoderChildGitEnv
        $driverEnv = if ($cfg.Worker -eq 'goose') {
            Get-LocalCoderGooseEnv -Config $cfg -StateDir $Project.StateDir -ProviderEnv (& $prov.GooseEnv $pc $key)
        } else { & $prov.DriverEnv $pc $key }
        foreach ($k in $driverEnv.Keys) { $childEnv[$k] = $driverEnv[$k] }
        $key = $null; $driverEnv = $null

        # The worker, with at most WorkerRetries more attempts. A retry gets the
        # failure in its prompt. After failing tests it keeps the commits (fix,
        # don't restart); after anything else the worktree is reset first.
        $tests = $null; $notes = @(); $previous = $null
        for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
            $result.Attempts = $attempt; $status.Attempt = $attempt
            $prompt = if ($previous) {
                Add-LocalCoderRetryFeedback -Prompt $basePrompt -Category $previous.Category -Reason $previous.Reason -KeptChanges ($previous.Category -eq 'tests')
            } else { $basePrompt }
            $attemptPrefix = "$prefix.a$attempt"
            $promptPath = "$attemptPrefix.prompt.md"
            [IO.File]::WriteAllText($promptPath, $prompt, (New-Object System.Text.UTF8Encoding($false)))
            if ($maxAttempts -gt 1) { Write-Host "  attempt $attempt of $maxAttempts" -ForegroundColor DarkGray }

            $a = Invoke-LocalCoderAttempt -Project $Project -Task $task -TaskStatus $status -Issue $Issue -Attempt $attempt `
                -PromptPath $promptPath -LogPrefix $attemptPrefix -TaskFiles $tf.Files -ContextFiles $ctx.Files -NewFiles $newFiles -ChildEnv $childEnv
            $result.Commits = $a.Commits
            if ($a.Note) { $notes += "attempt ${attempt}: $($a.Note)" }
            if (-not $a.Failure) { $tests = $a.Tests; break }

            $history += [pscustomobject]@{ Attempt = $attempt; Category = $a.Failure.Category; Reason = $a.Failure.Reason }
            $status.History = @($history | ForEach-Object { "$($_.Attempt): $($_.Category)" })
            if ($attempt -ge $maxAttempts -or -not (Test-LocalCoderRetryable $a.Failure.Category)) {
                return & $block $a.Failure.Category $a.Failure.Reason
            }
            Write-Host "  attempt $attempt failed ($($a.Failure.Category)): $(Get-LocalCoderFirstLine $a.Failure.Reason 160)" -ForegroundColor Yellow
            if ($a.Failure.Category -ne 'tests') { Reset-LocalCoderTaskWorktree -Path $task.Path -BaseRef "origin/$($cfg.BaseBranch)" }
            $previous = $a.Failure
        }
        $childEnv = $null

        # Push and PR.
        Set-LocalCoderStatusPhase -Project $Project -Status $status -Phase 'push'
        Invoke-Git $task.Path push --force-with-lease -u origin $task.Branch | Out-Null
        if ($script:LastGit.ExitCode -ne 0) { return & $block 'push' "git push failed: $($script:LastGit.StdErr)" }

        $existing = @((Invoke-Gh $Project pr list --head $task.Branch --state open --json 'number,url') -join "`n" | ConvertFrom-Json)
        $existing = @($existing | Where-Object { $null -ne $_ -and $_.number })
        if ($existing.Count) {
            $result.PullRequest = "$($existing[0].url)"
        } else {
            $attemptText = if ($history.Count) {
                "Attempts: $($result.Attempts). Earlier attempt(s) failed and were retried with the failure fed back:`n" + (Format-LocalCoderAttemptHistory $history)
            } else { 'Attempts: 1' }
            $noteText = if ($notes.Count) { "`n`n" + (($notes | ForEach-Object { "- $_" }) -join "`n") } else { '' }
            $body = "Automated by the LocalCoder worker. **A human (or Claude) is the merge gate; nothing merges itself.**`n`nCloses #$n`n`nWorker: $($cfg.Worker), model ``$($cfg.Provider.Model)``. $attemptText$noteText`n`nTests: passing (``$($cfg.TestCommand)``)`n``````text`n$(Get-LocalCoderOutputTail $tests.Output 30)`n``````"
            try {
                $out = Invoke-LocalCoderGhWithBodyFile $Project $body pr create --base $cfg.BaseBranch --head $task.Branch --title "localcoder: $($Issue.title)"
                $result.PullRequest = "$(@($out) | Where-Object { $_ -match '^https?://' } | Select-Object -Last 1)"
            } catch { return & $block 'pull-request' "Pushed $($task.Branch) but could not open a PR: $($_.Exception.Message)" }
        }

        $retried = if ($history.Count) { " on attempt $($result.Attempts) (after ``$($history[-1].Category)``)" } else { '' }
        Set-LocalCoderIssueState -Project $Project -Number $n -To Review -Comment "LocalCoder finished$retried`: $($result.Commits) commit(s) on ``$($task.Branch)``, tests green. PR: $($result.PullRequest). Awaiting review."
        $result.Outcome = 'review'; $result.History = $history
        $status.Outcome = 'review'; $status.PullRequest = $result.PullRequest
        Set-LocalCoderStatusPhase -Project $Project -Status $status -Phase 'review'
        Write-Host "  READY FOR REVIEW: $($task.Branch) $($result.PullRequest)" -ForegroundColor Green
        return $result
    } catch {
        return & $block 'error' "Unexpected failure: $($_.Exception.Message)"
    } finally {
        $childEnv = $null
    }
}
