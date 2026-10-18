# Rule 12: refuse while conflict markers remain. git accepts `git add` on a
# file still holding <<<<<<< as a resolution, and a rebase then commits the
# markers. Checked BEFORE anything is fetched or rebased, over the files git
# reports as changed (never a tree walk: node_modules has ~100k files, and an
# unchanged fixture containing marker syntax is not a conflict).

$script:ConflictMarkerRegex = '^(<<<<<<< |>>>>>>> |=======$)'

function Find-LocalCoderConflictMarker {
    # Returns @{ Line (1-based); Text } for each marker line. Pure.
    param([AllowEmptyCollection()][string[]]$Lines)
    $hits = @()
    $i = 0
    foreach ($l in @($Lines)) {
        $i++
        if ($null -eq $l) { continue }
        $t = $l.TrimEnd("`r")
        if ($t -match $script:ConflictMarkerRegex) { $hits += [pscustomobject]@{ Line = $i; Text = $t } }
    }
    @($hits)
}

function Get-LocalCoderConflictMarkerHit {
    # Markers in the files git reports as changed in $Path (unmerged, staged,
    # unstaged, and branch-vs-base). Returns @{ File; Line; Text }.
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$BaseRef)
    $hits = @()
    foreach ($name in @(Get-LocalCoderGitChangedFile -Path $Path -BaseRef $BaseRef)) {
        $full = Join-Path $Path $name
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }   # deleted
        $info = Get-Item -LiteralPath $full
        if ($info.Length -gt 20MB) { continue }
        $bytes = [IO.File]::ReadAllBytes($full)
        if ([Array]::IndexOf($bytes, [byte]0) -ge 0) { continue }              # binary
        $text = [Text.Encoding]::UTF8.GetString($bytes)
        foreach ($h in @(Find-LocalCoderConflictMarker -Lines ($text -split "`n"))) {
            $hits += [pscustomobject]@{ File = $name; Line = $h.Line; Text = $h.Text }
        }
    }
    @($hits)
}
