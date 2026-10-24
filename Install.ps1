<#
.SYNOPSIS
Installs LocalCoder into Claude Code as a plugin. One command, once per machine.

.DESCRIPTION
  - checks git, gh (logged in), aider and the claude CLI
  - adds this folder as a Claude plugin marketplace and installs the
    'localcoder' plugin for your user. The plugin is read from this folder, so
    a git pull here updates it; restart Claude (or run /reload-plugins) after.
  - -ApiKey asks for your local server's API key without echoing it and saves
    it in the plugin's secure settings. It is never shown, logged, or written
    into a project.

After this, everything happens in Claude: in a project, ask Claude to "turn
LocalCoder on for this project". Nothing is written into the project or its git.

-Uninstall removes the plugin and the marketplace from Claude. Projects you
turned on keep their tool-side state until you ask Claude to turn them off.

This script does not edit your PowerShell profile or the execution policy.

.EXAMPLE
X:\dev\qwen-worker\Install.ps1 -ApiKey
.EXAMPLE
X:\dev\qwen-worker\Install.ps1 -Uninstall
#>
param([switch]$ApiKey, [switch]$Uninstall)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'LocalCoder.psd1') -Force
$mod = Get-Module LocalCoder

$claude = Get-Command claude -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $claude) { Write-Host 'The claude CLI is not on PATH. Install Claude Code first: https://claude.com/claude-code' -ForegroundColor Red; exit 1 }
function Invoke-Claude {
    # Native call with stderr folded in; returns the output, sets $LASTEXITCODE.
    $ErrorActionPreference = 'Continue'
    & $claude.Source @args 2>&1 | ForEach-Object { "$_" }
}

if ($Uninstall) {
    Invoke-Claude plugin uninstall localcoder@localcoder | Write-Host
    Invoke-Claude plugin marketplace remove localcoder | Write-Host
    Write-Host 'LocalCoder removed from Claude. Restart Claude to drop it from open sessions.' -ForegroundColor Green
    exit 0
}

Write-Host 'Prerequisites' -ForegroundColor Cyan
$missing = 0
foreach ($row in & $mod { Get-LocalCoderPrerequisites }) {
    $tag = if ($row.Ok) { 'OK  ' } else { 'MISS'; $missing++ }
    Write-Host ("  [{0}] {1,-8} {2}" -f $tag, $row.Name, $row.Detail) -ForegroundColor $(if ($row.Ok) { 'Green' } else { 'Yellow' })
}

# The skill an earlier Install.ps1 wrote; the plugin carries its own now.
$claudeHome = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $HOME '.claude' }
$oldSkill = Join-Path $claudeHome 'skills\localcoder\SKILL.md'
if ((Test-Path $oldSkill) -and ((Get-Content -Raw $oldSkill) -match 'LocalCoder\.psd1')) {
    Remove-Item -LiteralPath (Split-Path $oldSkill) -Recurse -Force
    Write-Host "`nRemoved the older LocalCoder skill at $(Split-Path $oldSkill); the plugin replaces it."
}

Write-Host "`nClaude plugin" -ForegroundColor Cyan
if ((Invoke-Claude plugin marketplace list) -match '(?m)^\s*\S*\s*localcoder\s*$') {
    Write-Host '  marketplace localcoder already added'
} else {
    Invoke-Claude plugin marketplace add $PSScriptRoot | ForEach-Object { Write-Host "  $_" }
    if ($LASTEXITCODE -ne 0) { Write-Host '  Adding the marketplace failed (above).' -ForegroundColor Red; exit 1 }
}
if ((Invoke-Claude plugin list) -match 'localcoder@localcoder') {
    Write-Host '  plugin localcoder already installed (read live from this folder)'
} else {
    Invoke-Claude plugin install localcoder@localcoder --scope user | ForEach-Object { Write-Host "  $_" }
    if ($LASTEXITCODE -ne 0) { Write-Host '  Installing the plugin failed (above).' -ForegroundColor Red; exit 1 }
}

if ($ApiKey) {
    $secure = Read-Host -AsSecureString 'Local server API key (input hidden; Enter alone to clear)'
    $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr) }
    $json = @{ apiKey = "$plain" } | ConvertTo-Json -Compress
    $plain = $null
    $ErrorActionPreference = 'Continue'
    $null = $json | & $claude.Source plugin configure localcoder@localcoder --values-stdin 2>&1
    $ok = ($LASTEXITCODE -eq 0); $json = $null
    $ErrorActionPreference = 'Stop'
    if ($ok) { Write-Host '  API key saved in the plugin''s secure settings.' -ForegroundColor Green }
    else { Write-Host '  Saving the API key failed. Set it as a variable instead: [Environment]::SetEnvironmentVariable(''LOCALCODER_API_KEY'', ''<key>'', ''User'')' -ForegroundColor Red }
}

Write-Host "`nDone. Restart Claude, then in a project ask: turn LocalCoder on for this project" -ForegroundColor Green
if ($missing) { Write-Host "$missing prerequisite(s) missing; tasks cannot run until they are installed." -ForegroundColor Yellow }
exit 0
