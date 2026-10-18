# Pester 3.4 syntax. The conflict-marker detector (pure), and the merge gate's
# ordering against real throwaway git repos in TestDrive (GitHub mocked).
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $here '..\LocalCoder.psd1') -Force

InModuleScope LocalCoder {

    Describe 'Find-LocalCoderConflictMarker' {
        It 'finds all three marker kinds with line numbers' {
            $h = @(Find-LocalCoderConflictMarker -Lines @('a', '<<<<<<< HEAD', 'b', '=======', 'c', '>>>>>>> topic', 'd'))
            $h.Count | Should Be 3
            ($h | ForEach-Object Line) -join ',' | Should Be '2,4,6'
        }
        It 'handles CRLF line ends' {
            @(Find-LocalCoderConflictMarker -Lines @("=======`r")).Count | Should Be 1
        }
        It 'ignores look-alikes' {
            @(Find-LocalCoderConflictMarker -Lines @('========', ' =======', '<<<<<<<HEAD', 'x <<<<<<< y', '# =======  heading', '>>>>>>>')).Count | Should Be 0
        }
        It 'handles an empty file' { @(Find-LocalCoderConflictMarker -Lines @()).Count | Should Be 0 }
    }

    # --- fixtures --------------------------------------------------------
    function New-GateFixture {
        param([string]$Name, [string]$TestCommand = 'cmd /c exit 0', [string[]]$Protected = @('.gitignore'))
        $root = Join-Path $TestDrive $Name
        $origin = "$root\origin.git"; $repo = "$root\repo"
        New-Item -ItemType Directory -Force $root | Out-Null
        Invoke-GitChecked $root init -q --bare $origin | Out-Null
        Invoke-GitChecked $origin symbolic-ref HEAD refs/heads/main | Out-Null
        Invoke-GitChecked $root init -q -b main $repo | Out-Null
        Invoke-GitChecked $repo config user.name t | Out-Null
        Invoke-GitChecked $repo config user.email t@example.invalid | Out-Null
        Invoke-GitChecked $repo config core.autocrlf false | Out-Null
        Set-Content "$repo\a.txt" 'line1' -Encoding ascii
        Set-Content "$repo\.gitignore" 'tmp/' -Encoding ascii
        Invoke-GitChecked $repo add -A | Out-Null
        Invoke-GitChecked $repo commit -q -m init | Out-Null
        Invoke-GitChecked $repo remote add origin $origin | Out-Null
        Invoke-GitChecked $repo push -q -u origin main | Out-Null

        $wtRoot = "$repo.worktrees"; $wt = "$wtRoot\task-5"
        Invoke-GitChecked $repo worktree add -q --no-track -b localcoder/task-5 $wt origin/main | Out-Null
        Set-Content "$wt\b.txt" 'worker change' -Encoding ascii
        Invoke-GitChecked $wt add -A | Out-Null
        Invoke-GitChecked $wt commit -q -m 'worker' | Out-Null
        Invoke-GitChecked $wt push -q origin localcoder/task-5 | Out-Null

        $state = "$root\state"; New-Item -ItemType Directory -Force $state | Out-Null
        $cfg = Merge-LocalCoderHashtable $script:ConfigDefaults @{ RepoRoot = $repo; TestCommand = $TestCommand; ProtectedPaths = $Protected; Provider = @{ Model = 'm' } }
        [pscustomobject]@{
            Project = [pscustomobject]@{ Id = $Name; StateDir = $state; Config = $cfg; RepoRoot = $repo; WorktreeRoot = $wtRoot; GitHubRepo = 'x/y' }
            Repo = $repo; Origin = $origin; Worktree = $wt; Root = $root
        }
    }
    function Add-BaseCommit {
        # Moves origin/main from a second clone, so the worktree only sees it after a fetch.
        param($F, [string]$File, [string]$Content)
        $c = Join-Path $F.Root ("clone" + [guid]::NewGuid().ToString('n').Substring(0, 6))
        Invoke-GitChecked $F.Root clone -q $F.Origin $c | Out-Null
        Invoke-GitChecked $c config user.name t | Out-Null
        Invoke-GitChecked $c config user.email t@example.invalid | Out-Null
        Invoke-GitChecked $c config core.autocrlf false | Out-Null
        Set-Content (Join-Path $c $File) $Content -Encoding ascii
        Invoke-GitChecked $c add -A | Out-Null
        Invoke-GitChecked $c commit -q -m "base moves: $File" | Out-Null
        Invoke-GitChecked $c push -q origin main | Out-Null
    }
    function Get-Ref { param($Path, $Ref) "$(Invoke-GitChecked $Path rev-parse $Ref)".Trim() }

    Describe 'Merge gate: conflict markers (exit 4, nothing fetched or rebased)' {
        Mock Write-Host { }
        Mock Invoke-Gh { throw 'gh must not be called' }
        $f = New-GateFixture 'm1'
        Add-BaseCommit $f 'c.txt' 'base change'
        Set-Content "$($f.Worktree)\b.txt" @('<<<<<<< HEAD', 'x', '=======', 'y', '>>>>>>> other') -Encoding ascii
        Invoke-GitChecked $f.Worktree add -A | Out-Null
        Invoke-GitChecked $f.Worktree commit -q -m 'resolved (not really)' | Out-Null
        $headBefore = Get-Ref $f.Worktree HEAD
        $originRefBefore = Get-Ref $f.Worktree origin/main

        $r = Invoke-LocalCoderMergeCore -Project $f.Project -Number 5

        It 'exits 4 naming the file and line' {
            $r.ExitCode | Should Be 4
            $r.Markers[0].File | Should Be 'b.txt'
            $r.Advice | Should Match 'line 1: <<<<<<< HEAD'
        }
        It 'did not fetch' { Get-Ref $f.Worktree origin/main | Should Be $originRefBefore }
        It 'did not rebase' { Get-Ref $f.Worktree HEAD | Should Be $headBefore }
    }

    Describe 'Merge gate: an unchanged fixture holding marker syntax is not a conflict' {
        Mock Write-Host { }
        $f = New-GateFixture 'm2'
        Add-BaseCommit $f 'fixture.txt' "=======`n"
        It 'is not reported (only changed files are checked)' {
            Invoke-GitChecked $f.Worktree fetch -q origin | Out-Null
            @(Get-LocalCoderConflictMarkerHit -Path $f.Worktree -BaseRef 'origin/main').Count | Should Be 0
        }
    }

    Describe 'Merge gate: rebase conflict (exit 2, worktree mid-rebase, main checkout untouched)' {
        Mock Write-Host { }
        Mock Invoke-Gh { throw 'gh must not be called' }
        $f = New-GateFixture 'm3'
        Add-BaseCommit $f 'b.txt' 'base wrote b differently'
        $mainBefore = Get-Ref $f.Repo HEAD
        $r = Invoke-LocalCoderMergeCore -Project $f.Project -Number 5

        It 'exits 2' { $r.ExitCode | Should Be 2 }
        It 'leaves the worktree mid-rebase' { Test-LocalCoderRebaseInProgress -Path $f.Worktree | Should Be $true }
        It 'leaves the main checkout alone' {
            Get-Ref $f.Repo HEAD | Should Be $mainBefore
            Test-LocalCoderRebaseInProgress -Path $f.Repo | Should Be $false
        }
        It 'a re-run refuses at the marker check first (exit 4), then at the rebase check' {
            $r2 = Invoke-LocalCoderMergeCore -Project $f.Project -Number 5
            $r2.ExitCode | Should Be 4
            Set-Content "$($f.Worktree)\b.txt" 'resolved' -Encoding ascii
            $r3 = Invoke-LocalCoderMergeCore -Project $f.Project -Number 5
            $r3.ExitCode | Should Be 2
            $r3.Stage | Should Be 'rebase in progress'
        }
    }

    Describe 'Merge gate: protected path rejected before tests' {
        Mock Write-Host { }
        Mock Set-LocalCoderIssueState { }
        Mock Invoke-Gh { throw 'gh must not be called' }
        $marker = Join-Path $TestDrive 'tests-ran.txt'
        $f = New-GateFixture 'm4' -TestCommand "Set-Content '$marker' ran"
        Add-Content "$($f.Worktree)\.gitignore" 'extra' -Encoding ascii
        Invoke-GitChecked $f.Worktree commit -q -am 'touch gitignore' | Out-Null
        $r = Invoke-LocalCoderMergeCore -Project $f.Project -Number 5

        It 'exits 1 at the protected gate' { $r.ExitCode | Should Be 1; $r.Stage | Should Be 'protected path' }
        It 'never ran the tests' { Test-Path $marker | Should Be $false }
        It 'moved the issue to blocked' { Assert-MockCalled Set-LocalCoderIssueState -Times 1 -ParameterFilter { $To -eq 'Blocked' } }
    }

    Describe 'Merge gate: tests re-run after the rebase' {
        Mock Write-Host { }
        Mock Set-LocalCoderIssueState { }
        Mock Invoke-Gh { throw 'gh must not be called' }
        # The test fails only once the base's new file is present: a semantic
        # conflict that rebases cleanly.
        $f = New-GateFixture 'm5' -TestCommand "if (Test-Path breaks.txt) { cmd /c exit 1 } else { cmd /c exit 0 }"
        Add-BaseCommit $f 'breaks.txt' 'x'
        $r = Invoke-LocalCoderMergeCore -Project $f.Project -Number 5
        It 'exits 1 at the tests gate' { $r.ExitCode | Should Be 1; $r.Stage | Should Be 'tests' }
        It 'did not push the rebased branch' {
            Get-Ref $f.Origin refs/heads/localcoder/task-5 | Should Not Be (Get-Ref $f.Worktree HEAD)
        }
    }

    Describe 'Merge gate: dirty worktree refused, Aider cache disregarded' {
        Mock Write-Host { }
        Mock Invoke-Gh { throw 'gh must not be called' }
        $f = New-GateFixture 'm6'
        New-Item -ItemType Directory -Force "$($f.Worktree)\.aider.tags.cache.v4" | Out-Null
        Set-Content "$($f.Worktree)\.aider.tags.cache.v4\cache.db" 'x'
        Set-Content "$($f.Worktree)\stray.txt" 'x'
        $r = Invoke-LocalCoderMergeCore -Project $f.Project -Number 5
        It 'refuses for the stray file only' {
            $r.ExitCode | Should Be 1
            $r.Stage | Should Be 'dirty worktree'
            $r.Message | Should Match 'stray.txt'
            $r.Message | Should Not Match 'aider'
        }
    }

    Describe 'Merge gate: clean path, PR resolved by head branch' {
        Mock Write-Host { }
        Mock Invoke-Gh -ParameterFilter { $args -contains 'list' } { '[{"number":12,"url":"https://example.test/pull/12"}]' }
        Mock Invoke-Gh -ParameterFilter { $args -contains 'merge' } { '' }
        $f = New-GateFixture 'm7'
        New-Item -ItemType Directory -Force "$($f.Worktree)\.aider.tags.cache.v4" | Out-Null
        Set-Content "$($f.Worktree)\.aider.tags.cache.v4\cache.db" 'x'
        Add-BaseCommit $f 'c.txt' 'unrelated base change'
        $r = Invoke-LocalCoderMergeCore -Project $f.Project -Number 5

        It 'exits 0 and merges PR 12 (not issue 5)' {
            $r.ExitCode | Should Be 0
            Assert-MockCalled Invoke-Gh -Times 1 -ParameterFilter { ($args -contains 'merge') -and ($args -contains 12) -and ($args -contains '--squash') }
            Assert-MockCalled Invoke-Gh -Times 1 -ParameterFilter { ($args -contains 'list') -and ($args -contains 'localcoder/task-5') }
        }
        It 'removed the worktree, the local and the remote branch' {
            Test-Path $f.Worktree | Should Be $false
            Test-LocalCoderGitBranch -Repo $f.Repo -Branch 'localcoder/task-5' | Should Be $false
            [bool](Invoke-Git $f.Origin branch --list 'localcoder/task-5') | Should Be $false
        }
    }

    Describe 'Merge gate: -NoMerge stops after a lease push' {
        Mock Write-Host { }
        Mock Invoke-Gh { throw 'gh must not be called' }
        $f = New-GateFixture 'm8'
        Add-BaseCommit $f 'c.txt' 'base change'
        $r = Invoke-LocalCoderMergeCore -Project $f.Project -Number 5 -NoMerge
        It 'exits 0 with the rebased branch pushed and the worktree kept' {
            $r.ExitCode | Should Be 0
            Get-Ref $f.Origin refs/heads/localcoder/task-5 | Should Be (Get-Ref $f.Worktree HEAD)
            Test-Path $f.Worktree | Should Be $true
        }
    }
}
