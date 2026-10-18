function Test-LocalCoderModel {
    <#
    .SYNOPSIS
    Read-only check that a project's model is ready to take work.

    .DESCRIPTION
    Runs the configured provider's readiness check. It never sends an inference
    request, so it can never cause the load it reports on (BEHAVIOR.md rule 1).
    Prints which guarantee the provider can give: 'resident' (load state and
    loaded context read from the server) or 'listed' (reachable and the model is
    listed; residency and context unknown).

    Sets $LASTEXITCODE: 0 ready, 3 not ready.

    .PARAMETER Project
    Registered project id or name, or a path inside the repo. Defaults to the
    repo containing the current directory.

    .PARAMETER PassThru
    Return the readiness object as well as printing it.
    #>
    [CmdletBinding()]
    param([string]$Project, [switch]$PassThru)

    try { $p = Resolve-LocalCoderProject -Project $Project }
    catch { Write-Host $_.Exception.Message -ForegroundColor Red; $global:LASTEXITCODE = 1; return }

    $pc = $p.Config['Provider']
    Write-Host "Project:  $($p.Id)"
    Write-Host "Provider: $($pc['Kind']) at $($pc['BaseUrl']), model $($pc['Model']), credential $(Get-LocalCoderCredentialDescription $pc['Credential'])"

    $r = Get-LocalCoderReadiness -Project $p
    $color = if ($r.Ok) { 'Green' } else { 'Yellow' }
    foreach ($line in Format-LocalCoderReadiness -Readiness $r -Model $pc['Model']) { Write-Host $line -ForegroundColor $color; $color = 'Gray' }

    $global:LASTEXITCODE = if ($r.Ok) { 0 } else { 3 }
    if ($PassThru) { $r }
}
