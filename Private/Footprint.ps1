# The footprint check: does the repo look exactly as it did before this tool
# was pointed at it? A snapshot is taken at registration (baseline.json in the
# tool-side state dir) and compared by Test-LocalCoderProject and
# Unregister-LocalCoderProject.
#
#   FAIL  .gitignore changed since the baseline (bytes, SHA-256)
#   FAIL  a tool-shaped file appeared: .aider* in the repo root, or agent/
#   note  other untracked or ignored entries that are new - listed, not failed,
#         because the developer creates those all day
#
# Tool-shaped files already present in the baseline are legacy from a copied
# agent/ setup (see MIGRATING.md): reported, not failed.

$script:ToolShapedRegex = '^(\.aider[^/]*|agent)(/|$)'

function Get-LocalCoderFootprint {
    param([Parameter(Mandatory)][string]$RepoRoot)
    $gi = Join-Path $RepoRoot '.gitignore'
    $hash = if (Test-Path -LiteralPath $gi -PathType Leaf) { (Get-FileHash -LiteralPath $gi -Algorithm SHA256).Hash } else { 'absent' }
    $untracked = @(Invoke-GitChecked $RepoRoot ls-files --others --exclude-standard --directory)
    $ignored = @(Invoke-GitChecked $RepoRoot ls-files --others --ignored --exclude-standard --directory)
    $root = @(Get-ChildItem -LiteralPath $RepoRoot -Force | ForEach-Object { if ($_.PSIsContainer) { "$($_.Name)/" } else { $_.Name } })
    [pscustomobject]@{
        Taken           = (Get-Date).ToString('s')
        GitIgnoreSha256 = $hash
        Untracked       = @($untracked | Where-Object { $_ } | Sort-Object)
        Ignored         = @($ignored | Where-Object { $_ } | Sort-Object)
        ToolShaped      = @($root | Where-Object { $_ -match $script:ToolShapedRegex } | Sort-Object)
    }
}

function Compare-LocalCoderFootprint {
    # Pure. Returns @{ Problems; Notes; Clean }.
    param([Parameter(Mandatory)]$Baseline, [Parameter(Mandatory)]$Current)
    $problems = @(); $notes = @()
    if ("$($Baseline.GitIgnoreSha256)" -ne "$($Current.GitIgnoreSha256)") {
        $problems += ".gitignore changed since registration (was $($Baseline.GitIgnoreSha256), now $($Current.GitIgnoreSha256))."
    }
    $oldTool = @($Baseline.ToolShaped)
    foreach ($t in @($Current.ToolShaped)) {
        if ($oldTool -contains $t) { $notes += "legacy '$t' predates registration (see MIGRATING.md)" }
        else { $problems += "'$t' appeared in the repo root since registration; LocalCoder never writes there." }
    }
    $old = @(@($Baseline.Untracked) + @($Baseline.Ignored))
    $new = @(@(@($Current.Untracked) + @($Current.Ignored)) | Where-Object { $old -notcontains $_ -and $_ -notmatch $script:ToolShapedRegex } | Sort-Object -Unique)
    if ($new.Count) {
        $shown = @($new | Select-Object -First 20)
        $more = if ($new.Count -gt 20) { " (+$($new.Count - 20) more)" } else { '' }
        $notes += "new untracked/ignored entries since registration (yours, not LocalCoder's, unless you know otherwise): $($shown -join ', ')$more"
    }
    [pscustomobject]@{ Problems = @($problems); Notes = @($notes); Clean = ($problems.Count -eq 0) }
}

function Save-LocalCoderBaseline {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$Footprint)
    [IO.File]::WriteAllText($Path, ($Footprint | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
}

function Read-LocalCoderBaseline {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
}

function Get-LocalCoderTaskWorktrees {
    # Task worktrees git knows about for this project (branch has the prefix).
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$BranchPrefix)
    $out = @(); $path = $null
    foreach ($l in @(Invoke-Git $RepoRoot worktree list --porcelain)) {
        if ($l -like 'worktree *') { $path = $l.Substring(9) }
        elseif ($l -like 'branch refs/heads/*') {
            $b = $l.Substring(18)
            if ($b.StartsWith($BranchPrefix)) { $out += [pscustomobject]@{ Path = $path; Branch = $b } }
        }
    }
    @($out)
}

function ConvertTo-LocalCoderGitHubRepo {
    # 'github.com/owner/repo' origin -> 'owner/repo'; anything else -> $null. Pure.
    param([string]$Origin)
    $n = ConvertTo-LocalCoderNormalizedOrigin $Origin
    if ($n -and $n -match '^github\.com/([^/]+/[^/]+)$') { return $Matches[1] }
    $null
}
