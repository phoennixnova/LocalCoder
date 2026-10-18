function New-LocalCoderTask {
    <#
    .SYNOPSIS
    Files a task onto the project's queue (a GitHub issue labelled queued).

    .DESCRIPTION
    Filing and the model gate are separate steps (a known, accepted wart): a
    task filed while the model is down waits on the queue.

    .PARAMETER Files
    Repo-relative files the worker should edit. Written as a "Files:" line in
    the issue body and passed to Aider as --file.

    .EXAMPLE
    New-LocalCoderTask -Title 'Add subtract()' -Body 'Add subtract(a, b) to calc.py with a test.' -Files src/calc.py, tests/test_calc.py
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$Body,
        [string[]]$Files,
        [string]$Project,
        [switch]$PassThru
    )
    try {
        $p = Resolve-LocalCoderProject -Project $Project
        $full = $Body
        if ($Files) {
            $tf = Get-LocalCoderTaskFiles -Body ("Files: " + ($Files -join ', '))
            if ($tf.Problems.Count) { throw ("Unusable -Files: " + ($tf.Problems -join '; ')) }
            $full += "`n`nFiles: " + ($tf.Files -join ', ')
        }
        $out = Invoke-LocalCoderGhWithBodyFile $p $full issue create --title $Title --label $p.Config.Labels.Queued
        $url = "$(@($out) | Where-Object { $_ -match '^https?://' } | Select-Object -Last 1)"
        Write-Host "Queued: $url" -ForegroundColor Green
        $global:LASTEXITCODE = 0
        if ($PassThru) { [pscustomobject]@{ Url = $url; Title = $Title } }
    } catch {
        Write-Host $_.Exception.Message -ForegroundColor Red
        $global:LASTEXITCODE = 1
    }
}
