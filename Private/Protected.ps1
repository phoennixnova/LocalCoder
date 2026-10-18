# Rule 8: protected paths. The worker's diff (three-dot, origin/<base>...HEAD)
# is compared against the project's ProtectedPaths and the whole task is
# rejected on any hit, before tests run.
#
# Pattern syntax (repo-relative, forward or back slashes, case-insensitive):
#   *        any characters within one path segment
#   ?        one character within a segment
#   **       any characters across segments (**/ also matches zero segments)
#   dir/     everything under dir
#   name     a pattern with no slash (other than a trailing one) matches at any
#            depth, like .gitignore does ('.gitignore' protects nested
#            .gitignore files too; 'docs/' protects every docs directory)
#   a/b      a pattern with a slash elsewhere is anchored at the repo root
# Any pattern also covers everything below a directory it names, so 'docs'
# protects docs/x.md.

function ConvertTo-LocalCoderPathRegex {
    # Pure.
    param([Parameter(Mandatory)][string]$Pattern)
    $p = ($Pattern.Trim() -replace '\\', '/')
    while ($p.StartsWith('./')) { $p = $p.Substring(2) }
    $p = $p.TrimStart('/')
    # As in .gitignore, only a slash before the end anchors: 'docs/' matches
    # a docs directory at any depth, 'src/docs/' only at the root.
    $anywhere = -not $p.TrimEnd('/').Contains('/')
    if ($p.EndsWith('/')) { $p = $p.TrimEnd('/') }

    $sb = New-Object System.Text.StringBuilder
    $i = 0
    while ($i -lt $p.Length) {
        $c = $p[$i]
        if ($c -eq '*') {
            if ($i + 1 -lt $p.Length -and $p[$i + 1] -eq '*') {
                if ($i + 2 -lt $p.Length -and $p[$i + 2] -eq '/') { [void]$sb.Append('(?:.*/)?'); $i += 3; continue }
                [void]$sb.Append('.*'); $i += 2; continue
            }
            [void]$sb.Append('[^/]*')
        } elseif ($c -eq '?') {
            [void]$sb.Append('[^/]')
        } else {
            [void]$sb.Append([regex]::Escape([string]$c))
        }
        $i++
    }
    $prefix = if ($anywhere) { '^(?:.*/)?' } else { '^' }
    $prefix + $sb.ToString() + '(?:/.*)?$'
}

function Test-LocalCoderProtectedPath {
    # Returns the first pattern that $Path matches, or $null. Pure.
    param([Parameter(Mandatory)][string]$Path, [string[]]$Patterns)
    $norm = ($Path.Trim().Trim('"') -replace '\\', '/')
    while ($norm.StartsWith('./')) { $norm = $norm.Substring(2) }
    $norm = $norm.TrimStart('/')
    foreach ($pat in @($Patterns)) {
        if (-not $pat -or -not $pat.Trim()) { continue }
        $rx = ConvertTo-LocalCoderPathRegex $pat
        if ([regex]::IsMatch($norm, $rx, [Text.RegularExpressions.RegexOptions]::IgnoreCase)) { return $pat }
    }
    $null
}

function Find-LocalCoderProtectedHit {
    # Returns @{ File; Pattern } for every changed file that is protected. Pure.
    param([string[]]$Files, [string[]]$Patterns)
    $hits = @()
    foreach ($f in @($Files)) {
        if (-not $f) { continue }
        $m = Test-LocalCoderProtectedPath -Path $f -Patterns $Patterns
        if ($m) { $hits += [pscustomobject]@{ File = $f; Pattern = $m } }
    }
    @($hits)
}
