# Rule 3: every git call goes through Invoke-Git, which disables automatic
# maintenance and makes anything that would prompt fail fast instead of hanging.
#
# Rule 15: these are bare-$args functions on purpose. A param() block cannot
# collect dash-prefixed tokens like --name-only positionally.

$script:GitSafetyConfig = [ordered]@{
    'gc.auto'          = '0'
    'maintenance.auto' = 'false'
    'core.editor'      = 'true'
}

# Last call's details, for error messages. Never holds credentials: git does
# not print them and we never pass them on the command line.
$script:LastGit = $null

function Get-LocalCoderGitSafetyArgs {
    $a = @()
    foreach ($k in $script:GitSafetyConfig.Keys) { $a += @('-c', "$k=$($script:GitSafetyConfig[$k])") }
    $a
}

function Get-LocalCoderChildGitEnv {
    # The same settings for git invoked by child processes we do not control
    # (Aider via GitPython, setup and test commands), via GIT_CONFIG_COUNT.
    $envs = [ordered]@{ GIT_TERMINAL_PROMPT = '0'; GIT_CONFIG_COUNT = "$($script:GitSafetyConfig.Count)" }
    $i = 0
    foreach ($k in $script:GitSafetyConfig.Keys) {
        $envs["GIT_CONFIG_KEY_$i"] = $k
        $envs["GIT_CONFIG_VALUE_$i"] = $script:GitSafetyConfig[$k]
        $i++
    }
    $envs
}

function Invoke-Git {
    # Usage: Invoke-Git <repo-path> <git args...>
    # Emits stdout lines; $LASTEXITCODE is git's exit code; stderr is kept in
    # $script:LastGit.StdErr (and shown with -Verbose).
    $repo = $args[0]
    $rest = @()
    if ($args.Count -gt 1) { $rest = @($args[1..($args.Count - 1)]) }
    $full = @(Get-LocalCoderGitSafetyArgs) + @('-C', $repo) + $rest

    $prevPrompt = $env:GIT_TERMINAL_PROMPT
    $prevEap = $ErrorActionPreference
    $env:GIT_TERMINAL_PROMPT = '0'
    $ErrorActionPreference = 'Continue'   # stderr must not become a terminating error (5.1)
    try {
        # Empty pipeline input = git gets a closed stdin. Without it, a git
        # subprocess that reads stdin (seen: `git notes copy --for-rewrite`
        # spawned by `git rebase`) inherits ours and hangs forever.
        $raw = @() | & git @full 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
        $env:GIT_TERMINAL_PROMPT = $prevPrompt
    }

    $stdout = @(); $stderr = @()
    foreach ($line in @($raw)) {
        if ($line -is [System.Management.Automation.ErrorRecord]) { $stderr += "$line" } else { $stdout += "$line" }
    }
    $script:LastGit = [pscustomobject]@{ Args = $rest; ExitCode = $code; StdErr = ($stderr -join "`n") }
    if ($stderr.Count) { Write-Verbose ("git " + ($rest -join ' ') + ": " + ($stderr -join ' | ')) }
    $global:LASTEXITCODE = $code
    $stdout
}

function Invoke-GitChecked {
    # Invoke-Git that throws on a non-zero exit, quoting git's stderr.
    $out = Invoke-Git @args
    if ($script:LastGit.ExitCode -ne 0) {
        $what = ($script:LastGit.Args -join ' ')
        throw "git $what failed ($($script:LastGit.ExitCode)): $($script:LastGit.StdErr)"
    }
    $out
}

function Test-LocalCoderGitBranch {
    # Rule 15: `git branch --list` returns nothing when the branch is absent,
    # and `$null -ne ""` is TRUE, so compare by casting to [bool].
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Branch)
    [bool](Invoke-Git $Repo branch --list $Branch)
}

function Get-LocalCoderGitChangedFile {
    # Files git reports as changed in a worktree: unmerged, unstaged, staged,
    # and branch-vs-base (three dots). Never walks the tree (rule 12).
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$BaseRef)
    $names = @()
    $names += @(Invoke-Git $Path diff --name-only --diff-filter=U)
    $names += @(Invoke-Git $Path diff --name-only)
    $names += @(Invoke-Git $Path diff --name-only --cached)
    $names += @(Invoke-Git $Path diff --name-only "$BaseRef...HEAD")
    @($names | Where-Object { $_ } | Sort-Object -Unique)
}

function Test-LocalCoderRebaseInProgress {
    param([Parameter(Mandatory)][string]$Path)
    foreach ($d in 'rebase-merge', 'rebase-apply') {
        $p = Invoke-Git $Path rev-parse --git-path $d
        if ($p) {
            $full = if ([IO.Path]::IsPathRooted("$p")) { "$p" } else { Join-Path $Path "$p" }
            if (Test-Path -LiteralPath $full) { return $true }
        }
    }
    $false
}

# Driver files that cannot be redirected out of the worktree. Aider writes its
# repo-map cache to <git root>\.aider.tags.cache.v<N> with no option to move it,
# so the dirty check disregards it by name instead of anyone adding an ignore
# rule to the project (Footprint 5).
$script:DriverDebrisPatterns = @(
    '^\.aider\.tags\.cache\.v\d+(/.*)?$'
)

function Select-LocalCoderRealDirt {
    # Filters `git status --porcelain` lines down to ones that matter. Pure.
    param([string[]]$PorcelainLines)
    $out = @()
    foreach ($l in @($PorcelainLines)) {
        if (-not $l) { continue }
        $path = if ($l.Length -gt 3) { $l.Substring(3) } else { $l }
        $path = $path.Trim('"') -replace '\\', '/'
        $debris = $false
        foreach ($p in $script:DriverDebrisPatterns) { if ($path -match $p) { $debris = $true; break } }
        if (-not $debris) { $out += $l }
    }
    @($out)
}

function Get-LocalCoderWorktreeDirt {
    param([Parameter(Mandatory)][string]$Path)
    $lines = @(Invoke-Git $Path status --porcelain --untracked-files=all)
    Select-LocalCoderRealDirt -PorcelainLines $lines
}
