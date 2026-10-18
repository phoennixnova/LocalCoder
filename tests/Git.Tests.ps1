$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $here '..\LocalCoder.psd1') -Force

InModuleScope LocalCoder {

    Describe 'Select-LocalCoderRealDirt' {
        It 'disregards the Aider tags cache by name' {
            @(Select-LocalCoderRealDirt -PorcelainLines @('?? .aider.tags.cache.v4/', '?? .aider.tags.cache.v4/cache.db')).Count | Should Be 0
        }
        It 'keeps every other change, including other .aider files' {
            $r = @(Select-LocalCoderRealDirt -PorcelainLines @(' M src/calc.py', '?? .aider.chat.history.md', '?? .aider.tags.cache.v4/'))
            $r.Count | Should Be 2
            $r[0] | Should Be ' M src/calc.py'
            $r[1] | Should Be '?? .aider.chat.history.md'
        }
        It 'does not disregard a lookalike in a subdirectory' {
            @(Select-LocalCoderRealDirt -PorcelainLines @('?? sub/.aider.tags.cache.v4/')).Count | Should Be 1
        }
        It 'treats empty input as clean' {
            @(Select-LocalCoderRealDirt -PorcelainLines @()).Count | Should Be 0
        }
    }

    Describe 'Git safety settings' {
        It 'passes the three maintenance/prompt settings on every call' {
            $a = Get-LocalCoderGitSafetyArgs
            ($a -join ' ') | Should Be '-c gc.auto=0 -c maintenance.auto=false -c core.editor=true'
        }
        It 'exports the same settings to child processes via GIT_CONFIG_COUNT' {
            $e = Get-LocalCoderChildGitEnv
            $e.GIT_CONFIG_COUNT | Should Be '3'
            $e.GIT_CONFIG_KEY_0 | Should Be 'gc.auto'
            $e.GIT_CONFIG_VALUE_0 | Should Be '0'
            $e.GIT_TERMINAL_PROMPT | Should Be '0'
        }
    }

    Describe 'Invoke-Git against a scratch repo' {
        $repo = Join-Path $TestDrive 'r'
        New-Item -ItemType Directory -Path $repo | Out-Null
        Invoke-Git $repo init -q -b main | Out-Null
        Invoke-Git $repo -c user.email=t@t -c user.name=t commit -q --allow-empty -m init | Out-Null

        It 'gives git a closed stdin (a stdin reader gets EOF instead of hanging)' {
            # e69de29 is the blob hash of empty input.
            "$(Invoke-Git $repo hash-object --stdin)".Trim() | Should Be 'e69de29bb2d1d6434b8b29ae775ad8c2e48c5391'
        }
        It 'treats a branch that does not exist as absent, not present' {
            Test-LocalCoderGitBranch -Repo $repo -Branch 'localcoder/task-999' | Should Be $false
        }
        It 'sees a branch that does exist' {
            Invoke-Git $repo branch 'localcoder/task-1' | Out-Null
            Test-LocalCoderGitBranch -Repo $repo -Branch 'localcoder/task-1' | Should Be $true
        }
        It 'passes dash-prefixed arguments through untouched' {
            $out = Invoke-Git $repo rev-parse --abbrev-ref HEAD
            $out | Should Be 'main'
            $LASTEXITCODE | Should Be 0
        }
        It 'reports failure through LASTEXITCODE and keeps stderr' {
            Invoke-Git $repo rev-parse --verify nope-not-a-ref | Out-Null
            $LASTEXITCODE | Should Not Be 0
            $script:LastGit.StdErr | Should Match 'nope-not-a-ref|Needed a single revision'
        }
        It 'Invoke-GitChecked throws on failure' {
            # try/catch rather than Should Throw: Pester 3.4's Should Throw
            # misreports this case under PowerShell 7.
            $threw = $false
            try { Invoke-GitChecked $repo rev-parse --verify nope-not-a-ref | Out-Null } catch { $threw = $true }
            $threw | Should Be $true
        }
        It 'detects no rebase in progress' {
            Test-LocalCoderRebaseInProgress -Path $repo | Should Be $false
        }
    }
}
