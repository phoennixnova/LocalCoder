function Get-LocalCoderProject {
    <#
    .SYNOPSIS
    Lists registered projects, or resolves one (-Project id/name/path, or -Current
    for the repo containing the current directory).
    #>
    [CmdletBinding()]
    param([string]$Project, [switch]$Current)
    if ($Project -or $Current) {
        try { return Resolve-LocalCoderProject -Project $Project }
        catch { Write-Host $_.Exception.Message -ForegroundColor Red; $global:LASTEXITCODE = 1; return }
    }
    foreach ($p in Get-LocalCoderRegisteredProjects) {
        $pc = $p.Config['Provider']
        [pscustomobject]@{
            Id       = $p.Id
            Name     = $p.Config['Name']
            RepoRoot = $p.Config['RepoRoot']
            Provider = if ($pc) { "$($pc['Kind']) $($pc['Model'])" } else { '' }
            Config   = $p.ConfigPath
        }
    }
}
