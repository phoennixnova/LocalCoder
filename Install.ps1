<#
.SYNOPSIS
One-step install: adds LocalCoder to Claude Code, and optionally turns it on for
a project.

.DESCRIPTION
Always:
  - checks git, gh (and that it is logged in) and aider
  - writes the Claude Code skill to <claude home>\skills\localcoder\SKILL.md,
    where <claude home> is $env:CLAUDE_CONFIG_DIR or ~\.claude. It is a
    user-level skill, outside every repo, so Claude can use LocalCoder in any
    project that is turned on. Re-running rewrites it (after a git pull, say).

With any Register-LocalCoderProject argument (-RepoRoot, -TestCommand, ...):
  - registers that project, which is what turns LocalCoder on for it, then runs
    Test-LocalCoderProject. All project state is tool-side; nothing is written
    into the project or its git.

-Uninstall removes the Claude skill. Registered projects are left alone; turn
each off with Unregister-LocalCoderProject.
-NoClaude skips the skill (register only).

This script does not edit your PowerShell profile or the execution policy.

.EXAMPLE
.\Install.ps1
.EXAMPLE
.\Install.ps1 -RepoRoot X:\dev\app -TestCommand 'npm.cmd test' -SetupCommand 'npm.cmd ci' -Model 'qwen/qwen3-coder-30b' -ContextWindow 65536 -CredentialEnv LOCALCODER_API_KEY
.EXAMPLE
.\Install.ps1 -Uninstall
#>
# Deliberately no param() block: it would reject the -Name value pairs meant
# for Register-LocalCoderProject (BEHAVIOR.md rule 15). They arrive in $args.
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'LocalCoder.psd1') -Force
$mod = Get-Module LocalCoder

# Re-assemble -Name value pairs for splatting.
$splat = @{}
$i = 0
$list = @($args)
while ($i -lt $list.Count) {
    $a = "$($list[$i])"
    if ($a -notmatch '^-(\w+)$') { throw "Unexpected argument '$a'. Use -Name value pairs, as for Register-LocalCoderProject." }
    $key = $Matches[1]
    $next = if ($i + 1 -lt $list.Count) { $list[$i + 1] } else { $null }
    if ($null -eq $next -or "$next" -match '^-\w+$') { $splat[$key] = $true; $i++ }
    else { $splat[$key] = $next; $i += 2 }
}
$uninstall = $splat.ContainsKey('Uninstall'); $splat.Remove('Uninstall')
$noClaude = $splat.ContainsKey('NoClaude'); $splat.Remove('NoClaude')

if ($uninstall) {
    if ($splat.Count) { throw '-Uninstall takes no other arguments.' }
    $removed = & $mod { Uninstall-LocalCoderClaudeSkill }
    $dir = & $mod { Get-LocalCoderClaudeSkillDir }
    if ($removed) { Write-Host "Removed the Claude skill: $dir" -ForegroundColor Green } else { Write-Host "No Claude skill at $dir; nothing to remove." }
    Write-Host 'Registered projects are untouched. Turn one off with: Unregister-LocalCoderProject -Project <path>'
    exit 0
}

Write-Host 'Prerequisites' -ForegroundColor Cyan
$missing = 0
foreach ($row in & $mod { Get-LocalCoderPrerequisites }) {
    $tag = if ($row.Ok) { 'OK  ' } else { 'MISS'; $missing++ }
    Write-Host ("  [{0}] {1,-8} {2}" -f $tag, $row.Name, $row.Detail) -ForegroundColor $(if ($row.Ok) { 'Green' } else { 'Yellow' })
}

if (-not $noClaude) {
    $skill = & $mod { Install-LocalCoderClaudeSkill }
    Write-Host "`nClaude Code skill installed: $skill" -ForegroundColor Green
    Write-Host '  Claude picks it up in new sessions; invoke it with /localcoder.'
}

$code = 0
if ($splat.Count) {
    Write-Host "`nTurning LocalCoder on for the project" -ForegroundColor Cyan
    Register-LocalCoderProject @splat
    $code = $LASTEXITCODE
    if ($code -eq 0) {
        $proj = if ($splat.ContainsKey('RepoRoot')) { $splat['RepoRoot'] } else { (Get-Location).Path }
        Write-Host ''
        Test-LocalCoderProject -Project $proj
        $code = $LASTEXITCODE
    }
} elseif (-not $noClaude) {
    Write-Host "`nTo turn it on for a project, ask Claude in that project: /localcoder enable" -ForegroundColor Cyan
    Write-Host '  or run this again with the project settings, e.g.:'
    Write-Host "  & '$PSCommandPath' -RepoRoot X:\dev\app -TestCommand 'npm.cmd test' -Model 'qwen/qwen3-coder-30b' -ContextWindow 65536"
}

if ($missing) { Write-Host "`n$missing prerequisite(s) missing; tasks cannot run until they are installed." -ForegroundColor Yellow }
exit $code
