@{
    RootModule        = 'LocalCoder.psm1'
    ModuleVersion     = '0.1.0'
    GUID              = '5b0f3c3e-6a1d-4f0e-9d3a-2a7e8c1b4f60'
    Author            = 'phoennixnova'
    Description       = 'Local-model worker loop: GitHub Issue queue, isolated git worktrees, a merge gate. Writes nothing into the projects it works on.'
    PowerShellVersion = '5.1'
    FunctionsToExport = @(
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
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()
}
