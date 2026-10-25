# What a machine needs before tasks can run. Read-only.

function Get-LocalCoderPrerequisites {
    # One row per tool: Name, Ok, Detail.
    # A worker switched off with LOCALCODER_DISABLED_WORKER is not required.
    $policy = Get-LocalCoderWorkerPolicy
    $rows = @()
    foreach ($t in 'git', 'gh', 'aider', 'goose') {
        if ($t -eq $policy.Disabled) { $rows += [pscustomobject]@{ Name = $t; Ok = $true; Detail = 'disabled on this machine (not needed)' }; continue }
        $cmd = Get-Command $t -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        $path = if ($cmd) { $cmd.Source } elseif ($t -eq 'goose' -and $policy.GooseExe -and (Test-Path -LiteralPath $policy.GooseExe)) { $policy.GooseExe } else { '' }
        $detail = if ($path) { $path }
            elseif ($t -eq 'aider') { 'not on PATH (pip install aider-chat, set Aider.Exe in the project config, or disable Aider in the plugin options)' }
            elseif ($t -eq 'goose') { 'not found (install Goose and set the plugin''s Goose path option, or disable Goose in the plugin options)' }
            else { 'not on PATH' }
        # Only the default worker is required; the other is optional.
        $optional = (-not $path) -and ($t -in $script:WorkerKinds) -and ($t -ne $policy.Default)
        if ($optional) { $detail = "not installed (optional: only needed for projects with Worker = '$t')" }
        $rows += [pscustomobject]@{ Name = $t; Ok = ([bool]$path -or $optional); Detail = $detail }
    }
    $rows += [pscustomobject]@{ Name = 'workers'; Ok = (-not $policy.Problems.Count); Detail = $(if ($policy.Problems.Count) { $policy.Problems -join ' ' } else { "default $($policy.Default)$(if ($policy.Disabled) { "; $($policy.Disabled) disabled" })" }) }
    if (($rows | Where-Object Name -eq 'gh').Ok) {
        $ErrorActionPreference = 'Continue'
        $null = & gh auth status 2>&1
        $authed = ($LASTEXITCODE -eq 0)
        $rows += [pscustomobject]@{ Name = 'gh auth'; Ok = $authed; Detail = $(if ($authed) { 'logged in' } else { 'not logged in: run gh auth login' }) }
    }
    $rows
}
