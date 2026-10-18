function Merge-LocalCoderTask {
    <#
    .SYNOPSIS
    The merge gate: re-verify a worker branch on the current base, then merge.

    .DESCRIPTION
    Run by the reviewer after reviewing the PR. In order:
      1. conflict markers in changed files -> exit 4, nothing fetched (rule 12)
      2. a rebase already in progress      -> exit 2, finish it first
      3. uncommitted changes in the worktree (Aider's repo-map cache is
         disregarded by name)              -> exit 1
      4. fetch, rebase INSIDE the worktree, never the main checkout (rule 10);
         a conflict leaves the worktree mid-rebase -> exit 2
      5. protected paths, three-dot        -> exit 1, issue blocked
      6. tests on the rebased result (rule 11) -> exit 1, issue blocked
      7. push --force-with-lease (rule 13) -> exit 1 if rejected
      8. PR found by head branch (rule 14), squash-merged, remote branch
         deleted, worktree and local branch removed.
    There is no switch to skip the tests: the re-run has already caught a real
    merge of committed conflict markers.

    Anything the project requires the merger to update (an index, a log) goes
    in the same change as the merge, before running this - never after.

    Sets $LASTEXITCODE: 0 merged (or verified, with -NoMerge), 1 failed,
    2 rebase conflict, 4 conflict markers.

    .PARAMETER NoMerge
    Stop after the push: rebased, tested and pushed, not merged.

    .PARAMETER KeepWorktree
    Do not remove the worktree and local branch after merging.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Issue,
        [string]$Project,
        [switch]$NoMerge,
        [switch]$KeepWorktree,
        [switch]$PassThru
    )
    try { $p = Resolve-LocalCoderProject -Project $Project }
    catch { Write-Host $_.Exception.Message -ForegroundColor Red; $global:LASTEXITCODE = 1; return }

    $r = Invoke-LocalCoderMergeCore -Project $p -Number $Issue -NoMerge:$NoMerge -KeepWorktree:$KeepWorktree
    $color = switch ($r.ExitCode) { 0 { 'Green' } default { 'Red' } }
    Write-Host "`n  $($r.Message)" -ForegroundColor $color
    if ($r.Advice) { Write-Host $r.Advice -ForegroundColor Yellow }
    $global:LASTEXITCODE = $r.ExitCode
    if ($PassThru) { $r }
}

function Invoke-LocalCoderMergeCore {
    # Returns @{ ExitCode; Stage; Message; Advice; PullRequest; Markers }.
    param([Parameter(Mandatory)]$Project, [Parameter(Mandatory)][int]$Number, [switch]$NoMerge, [switch]$KeepWorktree)
    $cfg = $Project.Config
    $base = $cfg.BaseBranch
    $branch = Get-LocalCoderBranchName -Project $Project -Number $Number
    $wt = Get-LocalCoderWorktreePath -Project $Project -Number $Number
    $logDir = Get-LocalCoderLogDir $Project
    $res = [pscustomobject]@{ ExitCode = 1; Stage = ''; Message = ''; Advice = ''; PullRequest = ''; Markers = @() }
    $done = { param($Code, $Stage, $Msg, $Advice = '') $res.ExitCode = $Code; $res.Stage = $Stage; $res.Message = $Msg; $res.Advice = $Advice; $res }
    $note = { param($m) Write-Host "  $m" -ForegroundColor DarkGray }

    Write-Host "Merge gate: $branch" -ForegroundColor Cyan
    if (-not (Test-Path -LiteralPath $wt)) {
        return & $done 1 'worktree' "No worktree at $wt. If it was already removed, review and merge the PR directly with gh."
    }

    try {
        # 1. Conflict markers - before anything is fetched or rebased.
        $markers = @(Get-LocalCoderConflictMarkerHit -Path $wt -BaseRef "origin/$base")
        if ($markers.Count) {
            $res.Markers = $markers
            $list = ($markers | Group-Object File | ForEach-Object {
                "    $($_.Name)`n" + (($_.Group | Select-Object -First 4 | ForEach-Object { "      line $($_.Line): $($_.Text)" }) -join "`n")
            }) -join "`n"
            return & $done 4 'conflict markers' 'Conflict markers remain in changed files. Nothing was fetched, rebased or merged.' @"
$list

  Resolve them in the worktree, then verify BEFORE continuing:
      Set-Location '$wt'
      # remove every <<<<<<< ======= >>>>>>> line
      $($cfg.TestCommand)
      git add -A
      git rebase --continue      # only if a rebase is in progress
  Then re-run: Merge-LocalCoderTask -Issue $Number
"@
        }

        # 2. A rebase left mid-way by an earlier run.
        if (Test-LocalCoderRebaseInProgress -Path $wt) {
            return & $done 2 'rebase in progress' "A rebase is in progress in $wt." @"
  Finish it there (markers are already gone):
      Set-Location '$wt'
      git add -A; git rebase --continue      # or: git rebase --abort
  Then re-run: Merge-LocalCoderTask -Issue $Number
"@
        }

        # 3. Uncommitted work would be eaten by the rebase.
        $dirt = @(Get-LocalCoderWorktreeDirt -Path $wt)
        if ($dirt.Count) {
            return & $done 1 'dirty worktree' "The worktree has uncommitted changes; commit or discard them first:`n    $($dirt -join "`n    ")"
        }

        # 4. Fetch and rebase inside the worktree.
        & $note 'fetching origin'
        Invoke-GitChecked $wt fetch origin | Out-Null
        & $note "rebasing onto origin/$base (in the worktree)"
        Invoke-Git $wt rebase "origin/$base" | Out-Null
        if ($script:LastGit.ExitCode -ne 0) {
            if (Test-LocalCoderRebaseInProgress -Path $wt) {
                return & $done 2 'rebase conflict' "Rebase conflicted. The worktree is mid-rebase; the base branch and the main checkout are untouched." @"
  Resolve it IN THE WORKTREE, not the main checkout:
      Set-Location '$wt'
      git status
      # remove every <<<<<<< ======= >>>>>>> line, then:
      git add -A; git rebase --continue      # or abandon: git rebase --abort
  Then re-run: Merge-LocalCoderTask -Issue $Number   (it checks for leftover markers first)
"@
            }
            return & $done 1 'rebase' "git rebase failed: $($script:LastGit.StdErr)"
        }

        # 5. Protected paths on the rebased branch.
        $changed = @(Invoke-GitChecked $wt diff --name-only "origin/$base...HEAD")
        if ($changed.Count -eq 0) {
            return & $done 1 'empty' "After rebasing, $branch has no changes against origin/$base (already merged?). Nothing to merge."
        }
        $hits = @(Find-LocalCoderProtectedHit -Files $changed -Patterns @($cfg.ProtectedPaths))
        if ($hits.Count) {
            $list = ($hits | ForEach-Object { "- ``$($_.File)`` (protected by ``$($_.Pattern)``)" }) -join "`n"
            try { Set-LocalCoderIssueState -Project $Project -Number $Number -To Blocked -Comment "Merge gate: the rebased branch touches protected paths:`n$list" } catch { }
            return & $done 1 'protected path' "The rebased branch touches protected paths; issue moved to blocked:`n$list"
        }

        # 6. Tests on the rebased result.
        & $note "tests on the rebased result: $($cfg.TestCommand)"
        $t = Invoke-LocalCoderShellCommand -Command $cfg.TestCommand -Path $wt -TimeoutSeconds $cfg.TestTimeoutSeconds -LogPath (Join-Path $logDir "task-$Number.merge-test.log")
        if ($t.TimedOut -or $t.ExitCode -ne 0) {
            $why = if ($t.TimedOut) { "timed out after $($cfg.TestTimeoutSeconds)s" } else { "exit $($t.ExitCode)" }
            $tail = Get-LocalCoderOutputTail $t.Output 40
            try {
                Set-LocalCoderIssueState -Project $Project -Number $Number -To Blocked -Comment ("Merge gate: tests fail after rebasing onto ``$base`` ($why). The change worked against its original base; the base has moved. Needs fixing in the worktree.`n``````text`n$tail`n``````")
            } catch { }
            return & $done 1 'tests' "Tests red after rebase ($why). Issue moved to blocked. Log: $(Join-Path $logDir "task-$Number.merge-test.log")`n$tail"
        }
        & $note 'tests green'

        # 7. Push the rewritten branch.
        Invoke-Git $wt push --force-with-lease origin $branch | Out-Null
        if ($script:LastGit.ExitCode -ne 0) {
            return & $done 1 'push' "Push rejected; something else moved $branch. Inspect it before doing anything else. $($script:LastGit.StdErr)"
        }
        if ($NoMerge) { return & $done 0 'verified' 'Rebase clean, tests green, branch pushed. Stopped before merging (-NoMerge).' }

        # 8. PR by head branch - never by issue number.
        $prs = @((Invoke-Gh $Project pr list --head $branch --state open --json 'number,url') -join "`n" | ConvertFrom-Json)
        $prs = @($prs | Where-Object { $null -ne $_ -and $_.number })
        if ($prs.Count -eq 0) { return & $done 1 'pull request' "No open PR has head $branch." }
        $pr = $prs[0]
        $res.PullRequest = "$($pr.url)"
        & $note "squash-merging PR #$($pr.number)"
        Invoke-Gh $Project pr merge $pr.number --squash | Out-Null
        Invoke-Git $wt push origin --delete $branch | Out-Null     # may already be gone (auto-delete)

        if (-not $KeepWorktree) {
            & $note 'removing worktree and local branch'
            Invoke-Git $Project.RepoRoot worktree remove --force $wt | Out-Null
            Invoke-Git $Project.RepoRoot worktree prune | Out-Null
            Invoke-Git $Project.RepoRoot branch -D $branch | Out-Null
            if (Test-Path $Project.WorktreeRoot) {
                if (-not (Get-ChildItem -LiteralPath $Project.WorktreeRoot -Force | Select-Object -First 1)) { Remove-Item -LiteralPath $Project.WorktreeRoot -Force }
            }
        }

        # Bring the main checkout up only if it is on the base branch and clean.
        Invoke-Git $Project.RepoRoot fetch origin | Out-Null
        $cur = "$(Invoke-Git $Project.RepoRoot rev-parse --abbrev-ref HEAD)".Trim()
        $mainDirt = @(Get-LocalCoderWorktreeDirt -Path $Project.RepoRoot)
        if ($cur -eq $base -and $mainDirt.Count -eq 0) {
            Invoke-Git $Project.RepoRoot merge --ff-only "origin/$base" | Out-Null
        } else {
            & $note "main checkout is on '$cur'$(if ($mainDirt.Count) { ' with local changes' }); not fast-forwarded"
        }
        return & $done 0 'merged' "MERGED: #$Number via PR #$($pr.number) $($pr.url)"
    } catch {
        return & $done 1 'error' "Merge gate failed: $($_.Exception.Message)"
    }
}
