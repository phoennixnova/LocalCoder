function Unregister-LocalCoderProject {
    <#
    .SYNOPSIS
    Removes a project's tool-side state, and confirms the repo is untouched.

    .DESCRIPTION
    Deletes only <LOCALCODER_HOME>\<project-id>\ (config, conventions, generated
    Aider files, logs, baseline). Never touches the repo. Before deleting, it
    compares the repo against the registration baseline and reports the result.

    Refuses while task worktrees exist (they hold unmerged work and are
    registered in the repo's .git), unless -Force. GitHub labels are left in
    place: they are shared with the issue history.

    Sets $LASTEXITCODE: 0 removed and repo untouched, 1 refused, failed, or
    removed but the footprint check found a difference.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$Project, [switch]$Force)

    # Works even when the config no longer validates: unregistering a broken
    # registration must be possible.
    $all = @(Get-LocalCoderRegisteredProjects)
    $hit = $null
    try {
        if ($Project -and -not (Test-Path -LiteralPath $Project)) {
            $hit = $all | Where-Object { $_.Id -eq $Project -or $_.Config['Name'] -eq $Project } | Select-Object -First 1
        } else {
            $facts = Get-LocalCoderRepoFacts -Path $(if ($Project) { $Project } else { (Get-Location).Path })
            if ($facts) { $hit = Select-LocalCoderProjectMatch -Origin $facts.Origin -RepoRoot $facts.RepoRoot -Candidates $all }
        }
    } catch { }
    if (-not $hit) { Write-Host "No registered project matches '$(if ($Project) { $Project } else { (Get-Location).Path })'." -ForegroundColor Red; $global:LASTEXITCODE = 1; return }

    $stateDir = Split-Path -Parent $hit.ConfigPath
    $root = "$($hit.Config['RepoRoot'])"
    $prefix = if ($hit.Config['BranchPrefix']) { $hit.Config['BranchPrefix'] } else { $script:ConfigDefaults.BranchPrefix }
    $repoOk = $root -and (Test-Path -LiteralPath $root)

    if ($repoOk) {
        $wts = @(Get-LocalCoderTaskWorktrees -RepoRoot $root -BranchPrefix $prefix)
        if ($wts.Count) {
            $list = ($wts | ForEach-Object { "    $($_.Branch)  $($_.Path)" }) -join "`n"
            if (-not $Force) {
                Write-Host "Refusing: task worktrees still exist (unmerged work, registered in the repo's .git):`n$list" -ForegroundColor Red
                Write-Host "Merge them (Merge-LocalCoderTask), or remove them yourself:`n    git -C '$root' worktree remove <path>`n    git -C '$root' branch -D <branch>`nor pass -Force to remove only the tool-side state and leave them." -ForegroundColor Yellow
                $global:LASTEXITCODE = 1; return
            }
            Write-Host "Task worktrees remain (left in place, -Force):`n$list" -ForegroundColor Yellow
        }
    }

    # Footprint before the baseline is deleted along with the state.
    $cmp = $null
    $base = Read-LocalCoderBaseline (Join-Path $stateDir 'baseline.json')
    if ($repoOk -and $base) { $cmp = Compare-LocalCoderFootprint -Baseline $base -Current (Get-LocalCoderFootprint -RepoRoot $root) }

    if (-not $PSCmdlet.ShouldProcess($stateDir, 'Remove LocalCoder tool-side state')) { $global:LASTEXITCODE = 0; return }
    Remove-Item -LiteralPath $stateDir -Recurse -Force
    if (Test-Path -LiteralPath $stateDir) { Write-Host "Could not remove $stateDir" -ForegroundColor Red; $global:LASTEXITCODE = 1; return }
    Write-Host "Removed tool-side state: $stateDir" -ForegroundColor Green

    if (-not $repoOk) { Write-Host "  repo $root not found; footprint not checked" -ForegroundColor Yellow; $global:LASTEXITCODE = 0; return }
    if (-not $cmp) { Write-Host "  no baseline; footprint not checked" -ForegroundColor Yellow; $global:LASTEXITCODE = 0; return }
    foreach ($x in $cmp.Notes) { Write-Host "  note: $x" -ForegroundColor Gray }
    if ($cmp.Clean) {
        Write-Host "  repo untouched: .gitignore byte-identical to registration, no LocalCoder files in $root" -ForegroundColor Green
        $global:LASTEXITCODE = 0
    } else {
        foreach ($x in $cmp.Problems) { Write-Host "  FOOTPRINT: $x" -ForegroundColor Red }
        $global:LASTEXITCODE = 1
    }
}
