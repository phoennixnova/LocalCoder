function Register-LocalCoderProject {
    <#
    .SYNOPSIS
    Registers a repo with LocalCoder, or updates its registration.

    .DESCRIPTION
    Writes nothing into the repo. Creates tool-side state in
    <LOCALCODER_HOME>\<project-id>\:
      project.psd1    the one config file (edit it freely; re-run to update)
      conventions.md  read-only context for the worker (from templates\)
      baseline.json   footprint snapshot, taken on first registration
    and creates the four state labels on GitHub (unless -SkipLabels).

    The project id comes from the normalised origin URL (or the toplevel path
    when there is no origin), so the right config is found from the main
    checkout, any subdirectory, or a task worktree.

    Re-running on a registered repo updates only the settings you pass and keeps
    the baseline (pass -ResetBaseline to retake it).

    -AutoDelegate $true is the project's standing permission for Claude to hand
    tasks to the local model without asking each time; $false withdraws it.

    -Worker picks the coding agent: 'aider' or 'goose'. A new project without
    -Worker gets this machine's default (LOCALCODER_DEFAULT_WORKER, the
    plugin's 'Default worker' option; aider when unset). A worker switched off
    with LOCALCODER_DISABLED_WORKER is refused. -GooseExe is goose.exe's full
    path when it is not on PATH.

    Credentials: pass where the key lives, never the key.
      -CredentialEnv MY_KEY          read $env:MY_KEY at run time
      -CredentialTarget 'name'       Windows Credential Manager generic credential
      (neither)                      no key (local server)

    .EXAMPLE
    Register-LocalCoderProject -RepoRoot X:\dev\app -TestCommand 'npm.cmd test' -SetupCommand 'npm.cmd ci' -Model 'qwen/qwen3-coder-30b' -ContextWindow 65536
    #>
    [CmdletBinding()]
    param(
        [string]$RepoRoot = (Get-Location).Path,
        [string]$Name,
        [string]$TestCommand,
        [string]$SetupCommand,
        [string]$BaseBranch,
        [string]$GitHubRepo,
        [string]$WorktreeRoot,
        [string[]]$ProtectedPaths,
        [string]$ProviderKind,
        [string]$BaseUrl,
        [string]$Model,
        [int]$ContextWindow,
        [int]$MaxOutputTokens,
        [string]$CredentialEnv,
        [string]$CredentialTarget,
        [switch]$NoCredential,
        [bool]$AutoDelegate,
        [ValidateSet('aider', 'goose')][string]$Worker,
        [string]$GooseExe,
        [switch]$SkipLabels,
        [switch]$ResetBaseline,
        [switch]$PassThru
    )
    try {
        if ($CredentialEnv -and $CredentialTarget) { throw 'Pass either -CredentialEnv or -CredentialTarget, not both.' }

        $facts = Get-LocalCoderRepoFacts -Path $RepoRoot
        if (-not $facts) { throw "'$RepoRoot' is not inside a git repository." }
        $root = $facts.RepoRoot

        $existing = Select-LocalCoderProjectMatch -Origin $facts.Origin -RepoRoot $root -Candidates @(Get-LocalCoderRegisteredProjects)
        $id = if ($existing) { $existing.Id } else { ConvertTo-LocalCoderProjectId -Origin $facts.Origin -RepoRoot $root }
        $stateDir = Get-LocalCoderStateDir $id
        if (Test-PathInside -Child $stateDir -Parent $root) {
            throw "Tool-side state would land inside the repo ($stateDir). Set `$env:LOCALCODER_HOME to a folder outside $root."
        }

        # Start from the existing file (or nothing), then apply what was passed.
        $raw = if ($existing) { Import-PowerShellDataFile -LiteralPath $existing.ConfigPath } else { @{} }
        $cfg = Merge-LocalCoderHashtable $script:ConfigDefaults $raw
        $cfg['RepoRoot'] = $root
        $cfg['Origin'] = if ($facts.Origin) { $facts.Origin } else { '' }
        if (-not $cfg['Name']) { $cfg['Name'] = Split-Path -Leaf $root }
        if (-not $existing -and -not $PSBoundParameters.ContainsKey('BaseBranch')) {
            $head = "$(Invoke-Git $root symbolic-ref --quiet --short refs/remotes/origin/HEAD)".Trim()
            if ($head -match '^origin/(.+)$') { $cfg['BaseBranch'] = $Matches[1] }
        }
        if (-not $cfg['GitHubRepo']) { $gh = ConvertTo-LocalCoderGitHubRepo $facts.Origin; if ($gh) { $cfg['GitHubRepo'] = $gh } }

        $map = @{ Name = 'Name'; TestCommand = 'TestCommand'; SetupCommand = 'SetupCommand'; BaseBranch = 'BaseBranch'; AutoDelegate = 'AutoDelegate'
                  GitHubRepo = 'GitHubRepo'; WorktreeRoot = 'WorktreeRoot'; ProtectedPaths = 'ProtectedPaths' }
        foreach ($k in $map.Keys) { if ($PSBoundParameters.ContainsKey($k)) { $cfg[$map[$k]] = $PSBoundParameters[$k] } }
        $pmap = @{ ProviderKind = 'Kind'; BaseUrl = 'BaseUrl'; Model = 'Model'; ContextWindow = 'ContextWindow'; MaxOutputTokens = 'MaxOutputTokens' }
        foreach ($k in $pmap.Keys) { if ($PSBoundParameters.ContainsKey($k)) { $cfg['Provider'][$pmap[$k]] = $PSBoundParameters[$k] } }
        $policy = Get-LocalCoderWorkerPolicy
        foreach ($w in $policy.Problems) { Write-Host "  warning: $w" -ForegroundColor Yellow }
        if ($Worker) { Assert-LocalCoderWorkerEnabled -Worker $Worker -Policy $policy; $cfg['Worker'] = $Worker }
        elseif (-not $existing) { $cfg['Worker'] = $policy.Default }
        elseif ($policy.Disabled -and $cfg['Worker'] -eq $policy.Disabled) {
            Write-Host "  warning: this project uses worker '$($cfg['Worker'])', which is disabled on this machine; tasks will refuse to run until you pass -Worker $($policy.Default)." -ForegroundColor Yellow
        }
        if ($GooseExe) { $cfg['Goose']['Exe'] = $GooseExe }
        if ($CredentialEnv) { $cfg['Provider']['Credential'] = [ordered]@{ Source = 'env'; Name = $CredentialEnv } }
        elseif ($CredentialTarget) { $cfg['Provider']['Credential'] = [ordered]@{ Source = 'wincred'; Target = $CredentialTarget } }
        elseif ($NoCredential) { $cfg['Provider']['Credential'] = [ordered]@{ Source = 'none' } }

        $errs = @(Test-LocalCoderConfig -Config $cfg)
        if ($errs.Count) { throw ("Cannot register: `n  - " + ($errs -join "`n  - ")) }
        $wt = if ($cfg['WorktreeRoot']) { $cfg['WorktreeRoot'] } else { "$root.worktrees" }
        Assert-LocalCoderWorktreeRoot ([pscustomobject]@{ RepoRoot = $root; WorktreeRoot = $wt })

        if (-not (Test-Path $stateDir)) { New-Item -ItemType Directory -Force -Path $stateDir | Out-Null }
        $header = "# LocalCoder project config for $root`r`n# Tool-side only; nothing here is ever written into the repo.`r`n# Credentials: this file says WHERE a key is (env var name or Credential Manager target), never the key.`r`n"
        [IO.File]::WriteAllText((Join-Path $stateDir 'project.psd1'), $header + (ConvertTo-LocalCoderPsd1 $cfg) + "`r`n", (New-Object System.Text.UTF8Encoding($false)))

        $conv = Join-Path $stateDir 'conventions.md'
        if (-not (Test-Path $conv)) { Copy-Item (Join-Path $script:ModuleRoot 'templates\conventions.md') $conv }

        $basePath = Join-Path $stateDir 'baseline.json'
        $tookBaseline = $false
        if ($ResetBaseline -or -not (Test-Path $basePath)) {
            Save-LocalCoderBaseline -Path $basePath -Footprint (Get-LocalCoderFootprint -RepoRoot $root)
            $tookBaseline = $true
        }

        $verb = if ($existing) { 'Updated' } else { 'Registered' }
        Write-Host "$verb $id" -ForegroundColor Green
        Write-Host "  repo:     $root"
        Write-Host "  origin:   $(if ($facts.Origin) { $facts.Origin } else { '(none; identified by path)' })"
        Write-Host "  config:   $(Join-Path $stateDir 'project.psd1')"
        Write-Host "  baseline: $basePath $(if ($tookBaseline) { '(taken now)' } else { '(kept)' })"

        if (-not $SkipLabels -and $cfg['GitHubRepo']) {
            $proj = [pscustomobject]@{ GitHubRepo = $cfg['GitHubRepo'] }
            $colors = @{ Queued = '0e8a16'; Claimed = 'fbca04'; Review = '1d76db'; Blocked = 'b60205' }
            foreach ($k in 'Queued', 'Claimed', 'Review', 'Blocked') {
                try { Invoke-Gh $proj label create $cfg['Labels'][$k] --color $colors[$k] --description "LocalCoder: $($k.ToLower())" --force | Out-Null }
                catch { Write-Host "  label $($cfg['Labels'][$k]): $($_.Exception.Message)" -ForegroundColor Yellow }
            }
            Write-Host "  labels:   ensured on $($cfg['GitHubRepo'])"
        } elseif (-not $cfg['GitHubRepo']) {
            Write-Host "  labels:   skipped (no GitHub repo; pass -GitHubRepo owner/name)" -ForegroundColor Yellow
        }
        Write-Host "Next: Test-LocalCoderProject   (verify wiring; read-only)" -ForegroundColor Cyan
        $global:LASTEXITCODE = 0
        if ($PassThru) { Resolve-LocalCoderProject -Project $id }
    } catch {
        Write-Host $_.Exception.Message -ForegroundColor Red
        $global:LASTEXITCODE = 1
    }
}
