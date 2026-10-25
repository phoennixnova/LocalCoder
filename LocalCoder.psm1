# LocalCoder.psm1 - loads private helpers, provider plug-ins, then public commands.
# BEHAVIOR.md is the binding spec for everything in here.

$script:ModuleRoot = $PSScriptRoot

foreach ($dir in 'Private', 'Providers', 'Public') {
    $path = Join-Path $PSScriptRoot $dir
    if (-not (Test-Path $path)) { continue }
    foreach ($file in Get-ChildItem -Path $path -Filter '*.ps1' | Sort-Object Name) {
        . $file.FullName
    }
}

Export-ModuleMember -Function @(
    'New-LocalCoderTask'
    'Invoke-LocalCoderTask'
    'Watch-LocalCoderQueue'
    'Merge-LocalCoderTask'
    'Test-LocalCoderModel'
    'Register-LocalCoderProject'
    'Test-LocalCoderProject'
    'Unregister-LocalCoderProject'
    'Get-LocalCoderProject'
    'Get-LocalCoderStatus'
)
