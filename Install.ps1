<#
.SYNOPSIS
Registers a project with LocalCoder (imports the module from this folder and
runs Register-LocalCoderProject with the arguments you pass).

.DESCRIPTION
Nothing is copied into the project and nothing is written into it. The module
stays here, once, for every project.

To have the commands in every session, import it from your profile yourself:
    Import-Module X:\dev\LocalCoder\LocalCoder.psd1
(this installer does not edit your profile).

.EXAMPLE
.\Install.ps1 -RepoRoot X:\dev\app -TestCommand 'npm.cmd test' -SetupCommand 'npm.cmd ci' -Model 'qwen/qwen3-coder-30b' -ContextWindow 65536
#>
# Deliberately no param() block: it would reject the -Name value pairs meant
# for Register-LocalCoderProject (BEHAVIOR.md rule 15). They arrive in $args.
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'LocalCoder.psd1') -Force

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
Register-LocalCoderProject @splat
if ($LASTEXITCODE -eq 0) {
    Write-Host "`nTo use the commands in a new session:  Import-Module '$(Join-Path $PSScriptRoot 'LocalCoder.psd1')'" -ForegroundColor Cyan
}
exit $LASTEXITCODE
