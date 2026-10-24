# What a machine needs before tasks can run. Read-only.

function Get-LocalCoderPrerequisites {
    # One row per tool: Name, Ok, Detail.
    $rows = @()
    foreach ($t in 'git', 'gh', 'aider') {
        $cmd = Get-Command $t -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        $detail = if ($cmd) { $cmd.Source } elseif ($t -eq 'aider') { 'not on PATH (pip install aider-chat, or set Aider.Exe in the project config)' } else { 'not on PATH' }
        $rows += [pscustomobject]@{ Name = $t; Ok = [bool]$cmd; Detail = $detail }
    }
    if (($rows | Where-Object Name -eq 'gh').Ok) {
        $ErrorActionPreference = 'Continue'
        $null = & gh auth status 2>&1
        $authed = ($LASTEXITCODE -eq 0)
        $rows += [pscustomobject]@{ Name = 'gh auth'; Ok = $authed; Detail = $(if ($authed) { 'logged in' } else { 'not logged in: run gh auth login' }) }
    }
    $rows
}
