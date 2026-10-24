# One task, end to end (worker side). The order is BEHAVIOR.md's:
#   model check (caller) -> claim -> setup on a fresh worktree (5) -> worker
#   with hard timeout (7) -> judge by commits, not exit code (6) -> protected
#   paths, three-dot, before tests (8) -> tests -> push -> PR -> agent:review.
# Any failure after the claim parks the issue in agent:blocked with a comment
# naming the gate.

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

function Invoke-LocalCoderTaskCore {
    # Runs one already-chosen issue. The caller has checked the model and holds
    # the worker lock. Returns a result object; never throws after the claim.
    param([Parameter(Mandatory)]$Project, [Parameter(Mandatory)]$Issue)
    $cfg = $Project.Config
    $n = [int]$Issue.number
    $logDir = Get-LocalCoderLogDir $Project
    $prefix = Join-Path $logDir "task-$n"
    $result = [pscustomobject]@{ Number = $n; Outcome = ''; Gate = ''; Reason = ''; Branch = ''; Worktree = ''; Commits = 0; LogDir = $logDir; PullRequest = '' }

    $task = New-LocalCoderTaskWorktree -Project $Project -Number $n   # throws before any claim
    $result.Branch = $task.Branch; $result.Worktree = $task.Path
    Set-LocalCoderIssueState -Project $Project -Number $n -To Claimed -Comment "Claimed by LocalCoder. Branch ``$($task.Branch)``, worktree ``$($task.Path)``."
    Write-Host "  claimed #$n -> $($task.Branch) at $($task.Path)" -ForegroundColor DarkGray

    $block = {
        param($Gate, $Reason)
        $result.Outcome = 'blocked'; $result.Gate = $Gate; $result.Reason = $Reason
        $comment = "LocalCoder blocked this task at the **$Gate** gate.`n`n$Reason`n`nLogs (on the worker machine): ``$logDir```nWorktree left in place: ``$($task.Path)``"
        try { Set-LocalCoderIssueState -Project $Project -Number $n -To Blocked -Comment $comment }
        catch { Write-Host "  could not label #$n blocked: $($_.Exception.Message)" -ForegroundColor Red }
        Write-Host "  BLOCKED at $Gate`: $Reason" -ForegroundColor Red
        $result
    }

    try {
        # 5. Setup, only on a freshly created worktree.
        if ($task.Fresh -and $cfg.SetupCommand) {
            Write-Host "  setup: $($cfg.SetupCommand)" -ForegroundColor DarkGray
            $s = Invoke-LocalCoderShellCommand -Command $cfg.SetupCommand -Path $task.Path -TimeoutSeconds $cfg.SetupTimeoutSeconds -LogPath "$prefix.setup.log"
            if ($s.TimedOut) { return & $block 'setup' "Setup exceeded $($cfg.SetupTimeoutSeconds)s and was killed." }
            if ($s.ExitCode -ne 0) { return & $block 'setup' ("Setup exited $($s.ExitCode).`n``````text`n" + (Get-LocalCoderOutputTail $s.Output 30) + "`n``````") }
        }

        $tf = Get-LocalCoderTaskFiles -Body "$($Issue.body)"
        if ($tf.Problems.Count) { return & $block 'task files' ("The issue's Files: line is not usable: " + ($tf.Problems -join '; ')) }

        # The worker.
        $paths = Write-LocalCoderAiderFiles -Project $Project
        $ctx = Resolve-LocalCoderContextFiles -Project $Project
        foreach ($m in $ctx.Missing) { Write-Host "  warning: context file not found, skipped: $m" -ForegroundColor Yellow }
        $promptPath = "$prefix.prompt.md"
        [IO.File]::WriteAllText($promptPath, (New-LocalCoderWorkerPrompt -Issue $Issue -ProtectedPaths @($cfg.ProtectedPaths)), (New-Object System.Text.UTF8Encoding($false)))
        $newFiles = @(Get-LocalCoderNewTaskFiles -Path $task.Path -Files $tf.Files)
        $editFormat = Select-LocalCoderEditFormat -Configured $cfg.Aider.EditFormat -NewFiles $newFiles
        if ($editFormat -ne $cfg.Aider.EditFormat) {
            Write-Host "  edit format: $editFormat (task creates $($newFiles -join ', '))" -ForegroundColor DarkGray
        }
        $aiderArgs = Get-LocalCoderAiderArgs -Paths $paths -MessageFile $promptPath -HistoryPrefix $prefix `
            -ContextFiles $ctx.Files -TaskFiles $tf.Files -EditFormat $editFormat -ExtraArgs @($cfg.Aider.ExtraArgs)

        $pc = $cfg.Provider
        $prov = Get-LocalCoderProvider $pc.Kind
        $key = Resolve-LocalCoderCredential $pc.Credential          # in memory only
        $childEnv = Get-LocalCoderChildGitEnv
        $driverEnv = & $prov.DriverEnv $pc $key
        foreach ($k in $driverEnv.Keys) { $childEnv[$k] = $driverEnv[$k] }
        $key = $null; $driverEnv = $null

        $exe = Resolve-LocalCoderAiderExe $Project
        Write-Host "  worker: aider in $($task.Path) (timeout $($cfg.WorkerTimeoutSeconds)s)" -ForegroundColor DarkGray
        $w = Invoke-LocalCoderProcess -FilePath $exe -Arguments $aiderArgs -WorkingDirectory $task.Path `
            -TimeoutSeconds $cfg.WorkerTimeoutSeconds -LogPath "$prefix.aider.log" -Environment $childEnv
        $childEnv = $null
        if ($w.TimedOut) { return & $block 'worker timeout' "The worker exceeded $($cfg.WorkerTimeoutSeconds)s and was killed." }

        # 6. Judge by git, not by the driver's exit code.
        $count = Invoke-GitChecked $task.Path rev-list --count "origin/$($cfg.BaseBranch)..HEAD"
        $result.Commits = [int]("$count".Trim())
        if ($result.Commits -eq 0) { return & $block 'no commits' (Get-LocalCoderNoCommitReason -Output "$($w.Output)" -EditFormat $editFormat -ExitCode $w.ExitCode) }

        # 8. Protected paths, three-dot, before tests.
        $changed = @(Invoke-GitChecked $task.Path diff --name-only "origin/$($cfg.BaseBranch)...HEAD")
        $hits = @(Find-LocalCoderProtectedHit -Files $changed -Patterns @($cfg.ProtectedPaths))
        if ($hits.Count) {
            $list = ($hits | ForEach-Object { "- ``$($_.File)`` (protected by ``$($_.Pattern)``)" }) -join "`n"
            return & $block 'protected path' "The worker's diff touches protected paths, so the whole task is rejected:`n$list"
        }

        # Tests.
        Write-Host "  tests: $($cfg.TestCommand)" -ForegroundColor DarkGray
        $t = Invoke-LocalCoderShellCommand -Command $cfg.TestCommand -Path $task.Path -TimeoutSeconds $cfg.TestTimeoutSeconds -LogPath "$prefix.test.log"
        if ($t.TimedOut) { return & $block 'tests' "Tests exceeded $($cfg.TestTimeoutSeconds)s and were killed." }
        if ($t.ExitCode -ne 0) {
            return & $block 'tests' ("The worker committed $($result.Commits) change(s) but tests fail (exit $($t.ExitCode)).`n``````text`n" + (Get-LocalCoderOutputTail $t.Output 40) + "`n``````")
        }

        # Push and PR.
        Invoke-Git $task.Path push --force-with-lease -u origin $task.Branch | Out-Null
        if ($script:LastGit.ExitCode -ne 0) { return & $block 'push' "git push failed: $($script:LastGit.StdErr)" }

        $existing = @((Invoke-Gh $Project pr list --head $task.Branch --state open --json 'number,url') -join "`n" | ConvertFrom-Json)
        $existing = @($existing | Where-Object { $null -ne $_ -and $_.number })
        if ($existing.Count) {
            $result.PullRequest = "$($existing[0].url)"
        } else {
            $body = "Automated by the LocalCoder worker. **A human (or Claude) is the merge gate; nothing merges itself.**`n`nCloses #$n`n`nTests: passing (``$($cfg.TestCommand)``)`n``````text`n$(Get-LocalCoderOutputTail $t.Output 30)`n``````"
            try {
                $out = Invoke-LocalCoderGhWithBodyFile $Project $body pr create --base $cfg.BaseBranch --head $task.Branch --title "localcoder: $($Issue.title)"
                $result.PullRequest = "$(@($out) | Where-Object { $_ -match '^https?://' } | Select-Object -Last 1)"
            } catch { return & $block 'pull request' "Pushed $($task.Branch) but could not open a PR: $($_.Exception.Message)" }
        }

        Set-LocalCoderIssueState -Project $Project -Number $n -To Review -Comment "LocalCoder finished: $($result.Commits) commit(s) on ``$($task.Branch)``, tests green. PR: $($result.PullRequest). Awaiting review."
        $result.Outcome = 'review'
        Write-Host "  READY FOR REVIEW: $($task.Branch) $($result.PullRequest)" -ForegroundColor Green
        return $result
    } catch {
        return & $block 'error' "Unexpected failure: $($_.Exception.Message)"
    }
}
