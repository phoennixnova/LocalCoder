function Test-LocalCoderProject {
    <#
    .SYNOPSIS
    Verifies a project's wiring and that the repo is untouched. Read-only.

    .DESCRIPTION
    Checks: config loads and validates; state and worktrees live outside the
    repo; the repo and origin match the registration; the credential resolves
    (the value is never shown); the worker (Aider or Goose) and context files
    are found; GitHub is reachable and the four labels exist; the model's
    readiness (read-only,
    reported with its guarantee - an unloaded model is a note, not a failure);
    and the footprint against the registration baseline.

    Sets $LASTEXITCODE: 0 no failures, 1 at least one failure.
    #>
    [CmdletBinding()]
    param([string]$Project, [switch]$SkipGitHub, [switch]$SkipModel, [switch]$PassThru)

    $checks = New-Object System.Collections.Generic.List[object]
    $add = { param($Level, $What, $Detail = '') $checks.Add([pscustomobject]@{ Level = $Level; Check = $What; Detail = $Detail }) }

    $p = $null
    try { $p = Resolve-LocalCoderProject -Project $Project; & $add OK 'config' $p.ConfigPath }
    catch { & $add FAIL 'config' $_.Exception.Message }

    if ($p) {
        $cfg = $p.Config
        if (Test-PathInside -Child $p.StateDir -Parent $p.RepoRoot) { & $add FAIL 'state outside repo' $p.StateDir } else { & $add OK 'state outside repo' $p.StateDir }
        if (Test-PathInside -Child $p.WorktreeRoot -Parent $p.RepoRoot) { & $add FAIL 'worktrees outside repo' $p.WorktreeRoot } else { & $add OK 'worktrees outside repo' $p.WorktreeRoot }

        $facts = Get-LocalCoderRepoFacts -Path $p.RepoRoot
        if (-not $facts) { & $add FAIL 'repo' "$($p.RepoRoot) is not a git repository" }
        else {
            $o1 = ConvertTo-LocalCoderNormalizedOrigin $facts.Origin; $o2 = ConvertTo-LocalCoderNormalizedOrigin $cfg['Origin']
            if ($o1 -ne $o2) { & $add FAIL 'origin' "repo has '$($facts.Origin)', config has '$($cfg['Origin'])'; re-run Register-LocalCoderProject" }
            else { & $add OK 'repo and origin' "$($p.RepoRoot) $($facts.Origin)" }
            if (-not (Test-LocalCoderGitBranch -Repo $p.RepoRoot -Branch $cfg.BaseBranch) -and -not [bool](Invoke-Git $p.RepoRoot branch -r --list "origin/$($cfg.BaseBranch)")) {
                & $add FAIL 'base branch' "'$($cfg.BaseBranch)' exists neither locally nor on origin"
            } else { & $add OK 'base branch' $cfg.BaseBranch }
        }

        try { $null = Resolve-LocalCoderCredential $cfg.Provider.Credential; & $add OK 'credential' (Get-LocalCoderCredentialDescription $cfg.Provider.Credential) }
        catch { & $add FAIL 'credential' $_.Exception.Message }

        $policy = Get-LocalCoderWorkerPolicy
        foreach ($w in $policy.Problems) { & $add WARN 'worker options' $w }
        if ($policy.Disabled -and $cfg.Worker -eq $policy.Disabled) {
            & $add FAIL 'worker' "this project uses '$($cfg.Worker)', which is disabled on this machine; re-register with -Worker $($policy.Default)"
        } elseif ($cfg.Worker -eq 'goose') {
            try { & $add OK 'goose' (Resolve-LocalCoderGooseExe $p) } catch { & $add FAIL 'goose' $_.Exception.Message }
            if (-not (Get-LocalCoderProvider $cfg.Provider.Kind).GooseEnv) { & $add FAIL 'goose provider' "provider '$($cfg.Provider.Kind)' has no Goose mapping" }
        } else {
            try { & $add OK 'aider' (Resolve-LocalCoderAiderExe $p) } catch { & $add FAIL 'aider' $_.Exception.Message }
        }
        $ctx = Resolve-LocalCoderContextFiles -Project $p
        if ($ctx.Missing.Count) { & $add WARN 'context files' ("missing: " + ($ctx.Missing -join ', ')) } else { & $add OK 'context files' ($ctx.Files -join ', ') }

        if (-not $SkipGitHub) {
            if (-not $p.GitHubRepo) { & $add WARN 'github' 'no GitHubRepo configured; the queue cannot work' }
            else {
                try {
                    $names = @((Invoke-Gh $p label list --limit 200 --json 'name') -join "`n" | ConvertFrom-Json | ForEach-Object { $_.name })
                    $missing = @($cfg.Labels.Values | Where-Object { $names -notcontains $_ })
                    if ($missing.Count) { & $add FAIL 'labels' "missing on $($p.GitHubRepo): $($missing -join ', ') (re-run Register-LocalCoderProject)" }
                    else { & $add OK 'github and labels' $p.GitHubRepo }
                } catch { & $add FAIL 'github' $_.Exception.Message }
            }
        }

        if (-not $SkipModel) {
            $r = Get-LocalCoderReadiness -Project $p
            $lvl = if ($r.Ok) { 'OK' } else { 'NOTE' }
            $detail = if ($r.Ok) { "ready; $($r.GuaranteeText)" } else { "$($r.Reason) [$($r.Guarantee)]" }
            & $add $lvl 'model (read-only)' $detail
        }

        $base = Read-LocalCoderBaseline (Join-Path $p.StateDir 'baseline.json')
        if (-not $base) { & $add WARN 'footprint' 'no baseline.json; re-run Register-LocalCoderProject -ResetBaseline' }
        elseif ($facts) {
            $cmp = Compare-LocalCoderFootprint -Baseline $base -Current (Get-LocalCoderFootprint -RepoRoot $p.RepoRoot)
            foreach ($x in $cmp.Problems) { & $add FAIL 'footprint' $x }
            foreach ($x in $cmp.Notes) { & $add NOTE 'footprint' $x }
            if ($cmp.Clean) { & $add OK 'footprint' ".gitignore unchanged since $($base.Taken); no tool files in the repo" }
        }
    }

    $colors = @{ OK = 'Green'; WARN = 'Yellow'; NOTE = 'Gray'; FAIL = 'Red' }
    foreach ($c in $checks) { Write-Host ("  {0,-4} {1,-22} {2}" -f $c.Level, $c.Check, $c.Detail) -ForegroundColor $colors[$c.Level] }
    $failed = @($checks | Where-Object Level -eq 'FAIL').Count
    $global:LASTEXITCODE = if ($failed) { 1 } else { 0 }
    if ($PassThru) { [pscustomobject]@{ Ok = ($failed -eq 0); Checks = $checks.ToArray() } }
}
