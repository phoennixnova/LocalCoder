# Where tool-side state lives. Nothing here ever points inside a project repo.
#
#   <home>\<project-id>\project.psd1     the one config file for that project
#   <home>\<project-id>\conventions.md   default read-only context for the driver
#   <home>\<project-id>\aider\           generated driver files (rewritten every run)
#   <home>\<project-id>\logs\            prompts, driver output, driver history
#   <home>\<project-id>\baseline.json    footprint snapshot taken at registration
#
# <home> is $env:LOCALCODER_HOME if set, otherwise .\projects under the module
# root. The module's own .gitignore excludes .\projects so state never lands in
# this repo's history.

function Get-LocalCoderHome {
    if ($env:LOCALCODER_HOME) { return $env:LOCALCODER_HOME }
    Join-Path $script:ModuleRoot 'projects'
}

function Get-LocalCoderStateDir {
    param([Parameter(Mandatory)][string]$ProjectId)
    Join-Path (Get-LocalCoderHome) $ProjectId
}

function Get-LocalCoderConfigPath {
    param([Parameter(Mandatory)][string]$ProjectId)
    Join-Path (Get-LocalCoderStateDir $ProjectId) 'project.psd1'
}

function Get-LocalCoderLogDir {
    param([Parameter(Mandatory)]$Project)
    $d = Join-Path $Project.StateDir 'logs'
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
    $d
}

function Get-LocalCoderWorktreePath {
    param([Parameter(Mandatory)]$Project, [Parameter(Mandatory)][int]$Number)
    Join-Path $Project.WorktreeRoot "task-$Number"
}

function Get-LocalCoderBranchName {
    param([Parameter(Mandatory)]$Project, [Parameter(Mandatory)][int]$Number)
    "$($Project.Config.BranchPrefix)$Number"
}

function Test-PathInside {
    # True when $Child is $Parent or below it. Case-insensitive (Windows).
    param([Parameter(Mandatory)][string]$Child, [Parameter(Mandatory)][string]$Parent)
    $c = [IO.Path]::GetFullPath($Child).TrimEnd('\', '/') + '\'
    $p = [IO.Path]::GetFullPath($Parent).TrimEnd('\', '/') + '\'
    $c.StartsWith($p, [StringComparison]::OrdinalIgnoreCase)
}
