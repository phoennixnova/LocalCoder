# The Claude Code skill: a user-level SKILL.md that teaches Claude how to use
# this module. It lives in Claude's own config dir, never in a project repo,
# with this module's absolute path baked in so it works without a profile edit.

function Get-LocalCoderClaudeHome {
    # Claude Code's user config dir: $env:CLAUDE_CONFIG_DIR, else ~\.claude.
    if ($env:CLAUDE_CONFIG_DIR) { return $env:CLAUDE_CONFIG_DIR }
    Join-Path $HOME '.claude'
}

function Get-LocalCoderClaudeSkillDir {
    param([string]$ClaudeHome = (Get-LocalCoderClaudeHome))
    Join-Path (Join-Path $ClaudeHome 'skills') 'localcoder'
}

function New-LocalCoderClaudeSkillText {
    # Pure: the template with this module's paths filled in.
    param([Parameter(Mandatory)][string]$Template, [Parameter(Mandatory)][string]$ModuleDir)
    $Template.Replace('{{MODULE_PATH}}', (Join-Path $ModuleDir 'LocalCoder.psd1')).Replace('{{MODULE_DIR}}', $ModuleDir)
}

function Assert-LocalCoderClaudeSkillOutsideProjects {
    # A registered project is exactly where this must never be written.
    param([Parameter(Mandatory)][string]$SkillDir)
    foreach ($p in @(Get-LocalCoderRegisteredProjects)) {
        $root = $p.Config['RepoRoot']
        if ($root -and (Test-PathInside -Child $SkillDir -Parent $root)) {
            throw "The Claude skill would land inside the registered project $root ($SkillDir). Point CLAUDE_CONFIG_DIR outside it."
        }
    }
}

function Install-LocalCoderClaudeSkill {
    # Writes (or rewrites) SKILL.md. Returns its path.
    param([string]$ClaudeHome = (Get-LocalCoderClaudeHome))
    $dir = Get-LocalCoderClaudeSkillDir -ClaudeHome $ClaudeHome
    Assert-LocalCoderClaudeSkillOutsideProjects -SkillDir $dir
    $template = [IO.File]::ReadAllText((Join-Path $script:ModuleRoot 'templates\claude-skill.md'))
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $path = Join-Path $dir 'SKILL.md'
    [IO.File]::WriteAllText($path, (New-LocalCoderClaudeSkillText -Template $template -ModuleDir $script:ModuleRoot), (New-Object System.Text.UTF8Encoding($false)))
    $path
}

function Uninstall-LocalCoderClaudeSkill {
    # Removes the skill folder if present. Returns $true if something was removed.
    param([string]$ClaudeHome = (Get-LocalCoderClaudeHome))
    $dir = Get-LocalCoderClaudeSkillDir -ClaudeHome $ClaudeHome
    if (-not (Test-Path $dir)) { return $false }
    Remove-Item -LiteralPath $dir -Recurse -Force
    $true
}

function Get-LocalCoderPrerequisites {
    # One row per tool: Name, Ok, Detail. Read-only.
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
