# How a project is identified.
#
# Decision: the normalised `origin` URL wins; the repo's main toplevel path is
# the fallback for a repo with no origin, and the tie-breaker when two
# registrations share an origin. Reasons:
#   - origin survives moving or re-cloning the checkout, so config follows the
#     project rather than a folder;
#   - the toplevel is always available, so a local-only repo still works;
#   - inside a task worktree, `--show-toplevel` is the WORKTREE. We use
#     `--git-common-dir` to find the main checkout, so commands run from a
#     worktree resolve to the same project as the main checkout.
#
# The project id (the tool-side folder name) is derived from the same key.

function ConvertTo-LocalCoderNormalizedOrigin {
    # 'https://github.com/Owner/Repo.git', 'git@github.com:owner/repo',
    # 'ssh://git@github.com/owner/repo.git' all -> 'github.com/owner/repo'.
    # Pure.
    param([string]$Url)
    if (-not $Url) { return $null }
    $u = $Url.Trim()
    if ($u -match '^(?:[a-z][a-z0-9+.\-]*://)(?:[^@/]+@)?([^/:]+)(?::\d+)?/(.+)$') {
        $hostName = $Matches[1]; $path = $Matches[2]
    } elseif ($u -match '^(?:[^@/]+@)?([^/:]+):(.+)$' -and $u -notmatch '^[A-Za-z]:[\\/]') {
        $hostName = $Matches[1]; $path = $Matches[2]
    } else {
        # A local path used as a remote.
        return 'file/' + (ConvertTo-LocalCoderNormalizedPath $u)
    }
    $path = ($path -replace '\\', '/').Trim('/')
    $path = $path -replace '\.git$', ''
    ("$hostName/$path").ToLowerInvariant()
}

function ConvertTo-LocalCoderNormalizedPath {
    # Full path, forward slashes, no trailing slash, lower case. Pure apart from
    # GetFullPath's resolution of relative segments.
    param([string]$Path)
    if (-not $Path) { return $null }
    $full = [IO.Path]::GetFullPath($Path)
    ($full -replace '\\', '/').TrimEnd('/').ToLowerInvariant()
}

function ConvertTo-LocalCoderProjectId {
    # Filesystem-safe id from origin (preferred) or path. Pure.
    param([string]$Origin, [string]$RepoRoot)
    $key = if ($Origin) { ConvertTo-LocalCoderNormalizedOrigin $Origin } else { 'local/' + (ConvertTo-LocalCoderNormalizedPath $RepoRoot) }
    $id = ($key -replace '[^a-z0-9._\-]+', '-').Trim('-')
    if ($id.Length -gt 80) { $id = $id.Substring($id.Length - 80).Trim('-') }
    $id
}

function Select-LocalCoderProjectMatch {
    # Given what we know about the repo in front of us and the registered
    # configs, pick the one that owns it. Pure.
    #   $Candidates: objects with .Id, .Config (Origin, RepoRoot)
    # Returns the match or $null.
    param([string]$Origin, [string]$RepoRoot, [object[]]$Candidates)
    $o = ConvertTo-LocalCoderNormalizedOrigin $Origin
    $r = ConvertTo-LocalCoderNormalizedPath $RepoRoot

    if ($o) {
        $byOrigin = @($Candidates | Where-Object { $_.Config['Origin'] -and (ConvertTo-LocalCoderNormalizedOrigin $_.Config['Origin']) -eq $o })
        if ($byOrigin.Count -eq 1) { return $byOrigin[0] }
        if ($byOrigin.Count -gt 1) {
            $exact = @($byOrigin | Where-Object { (ConvertTo-LocalCoderNormalizedPath $_.Config['RepoRoot']) -eq $r })
            if ($exact.Count -ge 1) { return $exact[0] }
            return $null
        }
    }
    $byPath = @($Candidates | Where-Object { (ConvertTo-LocalCoderNormalizedPath $_.Config['RepoRoot']) -eq $r })
    if ($byPath.Count -ge 1) { return $byPath[0] }
    $null
}

function Get-LocalCoderRepoFacts {
    # Main toplevel and origin for the repo containing $Path (works from inside
    # a linked worktree). Returns $null when $Path is not in a git repo.
    param([string]$Path = (Get-Location).Path)
    $common = Invoke-Git $Path rev-parse --path-format=absolute --git-common-dir
    if ($script:LastGit.ExitCode -ne 0 -or -not $common) { return $null }
    $common = "$($common | Select-Object -First 1)".Trim()
    $root = Split-Path -Parent ([IO.Path]::GetFullPath($common))
    $origin = Invoke-Git $root config --get remote.origin.url
    if ($script:LastGit.ExitCode -ne 0) { $origin = $null }
    [pscustomobject]@{
        RepoRoot = $root
        Origin   = if ($origin) { "$($origin | Select-Object -First 1)".Trim() } else { $null }
    }
}

function Get-LocalCoderRegisteredProjects {
    $qhome = Get-LocalCoderHome
    if (-not (Test-Path $qhome)) { return @() }
    $out = @()
    foreach ($d in Get-ChildItem -Path $qhome -Directory) {
        $cfgPath = Join-Path $d.FullName 'project.psd1'
        if (-not (Test-Path $cfgPath)) { continue }
        try { $raw = Import-PowerShellDataFile -LiteralPath $cfgPath } catch { continue }
        $out += [pscustomobject]@{ Id = $d.Name; Config = $raw; ConfigPath = $cfgPath }
    }
    $out
}

function Resolve-LocalCoderProject {
    # Finds and loads the project for -Project (an id, or a path inside the
    # repo) or the current directory. Returns a project object:
    #   Id, StateDir, ConfigPath, Config, RepoRoot, WorktreeRoot, GitHubRepo
    param([string]$Project)

    $all = @(Get-LocalCoderRegisteredProjects)
    $hit = $null
    $facts = $null

    if ($Project -and -not (Test-Path -LiteralPath $Project)) {
        $hit = $all | Where-Object { $_.Id -eq $Project -or $_.Config['Name'] -eq $Project } | Select-Object -First 1
        if (-not $hit) { throw "No registered project named '$Project'. Registered: $((@($all | ForEach-Object Id)) -join ', ')" }
    } else {
        $where = if ($Project) { $Project } else { (Get-Location).Path }
        $facts = Get-LocalCoderRepoFacts -Path $where
        if (-not $facts) { throw "'$where' is not inside a git repository, and -Project was not given." }
        $hit = Select-LocalCoderProjectMatch -Origin $facts.Origin -RepoRoot $facts.RepoRoot -Candidates $all
        if (-not $hit) { throw "The repo at $($facts.RepoRoot) is not registered. Run Register-LocalCoderProject -RepoRoot '$($facts.RepoRoot)'." }
    }

    $cfg = Read-LocalCoderConfig -Path $hit.ConfigPath
    $repoRoot = $cfg['RepoRoot']
    if ($facts -and ((ConvertTo-LocalCoderNormalizedPath $facts.RepoRoot) -ne (ConvertTo-LocalCoderNormalizedPath $repoRoot))) {
        Write-Warning "Project '$($hit.Id)' is registered at $repoRoot but was found at $($facts.RepoRoot) (same origin). Using $($facts.RepoRoot). Re-run Register-LocalCoderProject there to update the config."
        $repoRoot = $facts.RepoRoot
    }
    $wtRoot = if ($cfg['WorktreeRoot']) { $cfg['WorktreeRoot'] } else { "$repoRoot.worktrees" }

    [pscustomobject]@{
        Id           = $hit.Id
        StateDir     = Split-Path -Parent $hit.ConfigPath
        ConfigPath   = $hit.ConfigPath
        Config       = $cfg
        RepoRoot     = $repoRoot
        WorktreeRoot = $wtRoot
        GitHubRepo   = $cfg['GitHubRepo']
    }
}
