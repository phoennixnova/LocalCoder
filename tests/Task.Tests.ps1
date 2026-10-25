# Pester 3.4 syntax. Protected-path matcher, Aider command line and files,
# task helpers, the process runner, and the supervisor's wait-on-the-model
# behavior (with GitHub and the provider mocked).
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $here '..\LocalCoder.psd1') -Force

InModuleScope LocalCoder {

    Describe 'Protected-path matcher' {
        $cases = @(
            @{ P = '.gitignore';        F = '.gitignore';               Hit = $true }
            @{ P = '.gitignore';        F = 'sub/dir/.gitignore';       Hit = $true }
            @{ P = '.gitignore';        F = '.gitignore.bak';           Hit = $false }
            @{ P = '.gitignore';        F = 'x.gitignore';              Hit = $false }
            @{ P = 'docs/';             F = 'docs/a/b.md';              Hit = $true }
            @{ P = 'docs/';             F = 'src/docs/a.md';            Hit = $true }
            @{ P = 'docs/';             F = 'docsx/a.md';               Hit = $false }
            @{ P = 'src/db/';           F = 'src/db/schema.sql';        Hit = $true }
            @{ P = 'src/db/';           F = 'lib/src/db/schema.sql';    Hit = $false }
            @{ P = 'migrations/*.sql';  F = 'migrations/001.sql';       Hit = $true }
            @{ P = 'migrations/*.sql';  F = 'migrations/a/001.sql';     Hit = $false }
            @{ P = 'migrations/**';     F = 'migrations/a/001.sql';     Hit = $true }
            @{ P = '**/secrets.*';      F = 'secrets.json';             Hit = $true }
            @{ P = '**/secrets.*';      F = 'a/b/secrets.yml';          Hit = $true }
            @{ P = 'v?.txt';            F = 'v1.txt';                   Hit = $true }
            @{ P = 'v?.txt';            F = 'v12.txt';                  Hit = $false }
            @{ P = 'CHANGELOG.md';      F = 'changelog.md';             Hit = $true }
            @{ P = 'src\Config\';       F = 'src/config/app.json';      Hit = $true }
            @{ P = 'src/config';        F = 'src\config\app.json';      Hit = $true }
            @{ P = './package.json';    F = 'package.json';             Hit = $true }
            @{ P = 'a.b';               F = 'aXb';                      Hit = $false }
            @{ P = 'docs';              F = 'docs/x.md';                Hit = $true }
        )
        foreach ($c in $cases) {
            It "'$($c.P)' vs '$($c.F)' -> $($c.Hit)" {
                [bool](Test-LocalCoderProtectedPath -Path $c.F -Patterns @($c.P)) | Should Be $c.Hit
            }
        }
        It 'returns the matching pattern' {
            Test-LocalCoderProtectedPath -Path 'docs/x.md' -Patterns @('src/', 'docs/') | Should Be 'docs/'
        }
        It 'ignores empty patterns and an empty list' {
            Test-LocalCoderProtectedPath -Path 'a.txt' -Patterns @('', '  ') | Should Be $null
            Test-LocalCoderProtectedPath -Path 'a.txt' -Patterns @() | Should Be $null
        }
        It 'Find-LocalCoderProtectedHit lists every hit' {
            $hits = @(Find-LocalCoderProtectedHit -Files @('src/a.py', '.gitignore', 'docs/x.md') -Patterns @('.gitignore', 'docs/'))
            $hits.Count | Should Be 2
            $hits[0].File | Should Be '.gitignore'
        }
    }

    Describe 'Get-LocalCoderTaskFiles' {
        It 'parses a Files: line with commas and spaces' {
            $r = Get-LocalCoderTaskFiles -Body "Do it.`n`nFiles: src/calc.py, tests/test_calc.py"
            ($r.Files -join '|') | Should Be 'src/calc.py|tests/test_calc.py'
            $r.Problems.Count | Should Be 0
        }
        It 'normalises backslashes and strips backticks' {
            (Get-LocalCoderTaskFiles -Body 'Files: `src\calc.py`').Files[0] | Should Be 'src/calc.py'
        }
        It 'rejects absolute and parent paths' {
            $r = Get-LocalCoderTaskFiles -Body 'Files: C:\x.py, ../y.py, /etc/z, ok.py'
            $r.Problems.Count | Should Be 3
            ($r.Files -join '|') | Should Be 'ok.py'
        }
        It 'no Files: line means no files' {
            (Get-LocalCoderTaskFiles -Body 'just text').Files.Count | Should Be 0
        }
    }

    Describe 'Aider command line and generated files' {
        $paths = [pscustomobject]@{ Dir = 'X:\s\p\aider'; Config = 'X:\s\p\aider\aider.conf.yml'; Settings = 'X:\s\p\aider\model.settings.yml'
                                     Metadata = 'X:\s\p\aider\model.metadata.json'; EnvFile = 'X:\s\p\aider\empty.env'; Ignore = 'X:\s\p\aider\aiderignore' }
        $a = Get-LocalCoderAiderArgs -Paths $paths -MessageFile 'X:\s\p\logs\task-7.prompt.md' -HistoryPrefix 'X:\s\p\logs\task-7' `
            -ContextFiles @('X:\s\p\conventions.md') -TaskFiles @('src/calc.py') -ExtraArgs @('--verbose')

        It 'passes --no-gitignore' { $a -contains '--no-gitignore' | Should Be $true }
        It 'passes every driver file by absolute path' {
            foreach ($opt in '--config', '--model-settings-file', '--model-metadata-file', '--env-file', '--aiderignore', '--input-history-file', '--chat-history-file', '--llm-history-file', '--message-file', '--read') {
                $i = [array]::IndexOf($a, $opt)
                $i | Should Not Be -1
                [IO.Path]::IsPathRooted($a[$i + 1]) | Should Be $true
            }
        }
        It 'keeps history files tool-side' {
            $a[[array]::IndexOf($a, '--chat-history-file') + 1] | Should Be 'X:\s\p\logs\task-7.chat.history.md'
        }
        It 'passes task files as --file and extra args last' {
            $a[[array]::IndexOf($a, '--file') + 1] | Should Be 'src/calc.py'
            $a[-1] | Should Be '--verbose'
        }
        It 'writes the declared context window into the metadata' {
            $cfg = Merge-LocalCoderHashtable $script:ConfigDefaults @{ Provider = @{ Model = 'm'; ContextWindow = 32768; MaxOutputTokens = 4096 } }
            $t = Get-LocalCoderAiderFileContent -Config $cfg -AiderModel 'openai/m' -Paths $paths
            $j = $t.Metadata | ConvertFrom-Json
            $j.'openai/m'.max_input_tokens | Should Be 32768
            $j.'openai/m'.max_output_tokens | Should Be 4096
            $t.Config | Should Match "(?m)^gitignore: false$"
            $t.Config | Should Match ([regex]::Escape("env-file: 'X:\s\p\aider\empty.env'"))
            $t.Settings | Should Match "name: 'openai/m'"
        }
        It 'quotes YAML strings safely' { ConvertTo-LocalCoderYamlString "it's" | Should Be "'it''s'" }
        It 'passes --edit-format before extra args when given' {
            $e = Get-LocalCoderAiderArgs -Paths $paths -MessageFile 'm' -HistoryPrefix 'h' -TaskFiles @('a.cs') -EditFormat 'whole' -ExtraArgs @('--verbose')
            $e[[array]::IndexOf($e, '--edit-format') + 1] | Should Be 'whole'
            $e[-1] | Should Be '--verbose'
        }
        It 'omits --edit-format when not given' { $a -contains '--edit-format' | Should Be $false }
    }

    Describe 'Edit format selection' {
        It 'switches to whole when the task creates a file' { Select-LocalCoderEditFormat -Configured 'diff' -NewFiles @('src/New.cs') | Should Be 'whole' }
        It 'keeps the configured format for edits to existing files' { Select-LocalCoderEditFormat -Configured 'diff' -NewFiles @() | Should Be 'diff' }
        It 'keeps whole as whole' { Select-LocalCoderEditFormat -Configured 'whole' -NewFiles @('a.cs') | Should Be 'whole' }
    }

    Describe 'Get-LocalCoderNewTaskFiles' {
        $repo = Join-Path ([IO.Path]::GetTempPath()) ("lc-new-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $repo | Out-Null
        & git -C $repo init -q 2>&1 | Out-Null
        Set-Content -LiteralPath (Join-Path $repo 'old.cs') -Value 'x'
        & git -C $repo add old.cs 2>&1 | Out-Null
        & git -C $repo -c user.name=t -c user.email=t@t commit -q -m init 2>&1 | Out-Null
        New-Item -ItemType File -Path (Join-Path $repo 'empty.cs') | Out-Null   # what Aider leaves behind
        $r = @(Get-LocalCoderNewTaskFiles -Path $repo -Files @('old.cs', 'empty.cs', 'sub/missing.cs'))
        Remove-Item -LiteralPath $repo -Recurse -Force -ErrorAction SilentlyContinue

        It 'reports files not in HEAD, including empty untracked ones' { ($r -join '|') | Should Be 'empty.cs|sub/missing.cs' }
    }

    Describe 'Get-LocalCoderNoCommitReason' {
        It 'names the edit format when the model replied but nothing applied' {
            $t = Get-LocalCoderNoCommitReason -Output "Creating empty file x.cs`n``````csharp`nclass X {}`n```````nTokens: 8.2k sent, 922 received." -EditFormat 'diff' -ExitCode 0
            $t | Should Match "did not follow the 'diff' edit format"
        }
        It 'says when edits applied without a commit' {
            Get-LocalCoderNoCommitReason -Output "Applied edit to x.cs`nTokens: 1k sent, 9 received." -EditFormat 'diff' -ExitCode 0 | Should Match 'committed none'
        }
        It 'falls back to the plain message' {
            Get-LocalCoderNoCommitReason -Output 'boom' -EditFormat 'diff' -ExitCode 1 | Should Be 'The worker produced no commits (aider exited 1). Zero commits is a failure whatever the driver reported.'
        }
    }

    Describe 'Worker prompt' {
        It 'lists the protected paths' {
            $t = New-LocalCoderWorkerPrompt -Issue ([pscustomobject]@{ number = 3; title = 'T'; body = 'B' }) -ProtectedPaths @('.gitignore', 'docs/')
            $t | Should Match 'Task #3: T'
            $t | Should Match '  - \.gitignore'
            $t | Should Match '  - docs/'
        }
    }

    Describe 'ConvertTo-LocalCoderArgument' {
        It 'leaves plain args alone' { ConvertTo-LocalCoderArgument 'abc' | Should Be 'abc' }
        It 'quotes spaces' { ConvertTo-LocalCoderArgument 'a b' | Should Be '"a b"' }
        It 'quotes empty' { ConvertTo-LocalCoderArgument '' | Should Be '""' }
        It 'escapes quotes' { ConvertTo-LocalCoderArgument 'a"b' | Should Be '"a\"b"' }
        It 'doubles trailing backslashes inside quotes' { ConvertTo-LocalCoderArgument 'C:\a b\' | Should Be '"C:\a b\\"' }
    }

    Describe 'Get-LocalCoderOutputTail' {
        It 'returns the last lines' { Get-LocalCoderOutputTail "1`n2`n3`n4" 2 | Should Be "3`n4" }
        It 'returns everything when short' { Get-LocalCoderOutputTail "1`r`n2" 5 | Should Be "1`n2" }
    }

    Describe 'Invoke-LocalCoderShellCommand (real child process)' {
        It 'passes a native exit code through' {
            (Invoke-LocalCoderShellCommand -Command 'cmd /c exit 7' -Path $TestDrive -TimeoutSeconds 60).ExitCode | Should Be 7
        }
        It 'reports 0 for success and captures output' {
            $r = Invoke-LocalCoderShellCommand -Command "Write-Output 'hello'; cmd /c exit 0" -Path $TestDrive -TimeoutSeconds 60
            $r.ExitCode | Should Be 0
            $r.Output | Should Match 'hello'
        }
        It 'reports 1 when a PowerShell command fails' {
            (Invoke-LocalCoderShellCommand -Command 'Get-Item X:\no\such\path\here' -Path $TestDrive -TimeoutSeconds 60).ExitCode | Should Be 1
        }
        It 'gives children the git safety environment' {
            $r = Invoke-LocalCoderShellCommand -Command 'Write-Output "P=$env:GIT_TERMINAL_PROMPT K=$env:GIT_CONFIG_KEY_0"' -Path $TestDrive -TimeoutSeconds 60
            $r.Output | Should Match 'P=0 K=gc.auto'
        }
        It 'kills on timeout' {
            $r = Invoke-LocalCoderShellCommand -Command 'Start-Sleep -Seconds 60' -Path $TestDrive -TimeoutSeconds 2 -LogPath (Join-Path $TestDrive 'to.log')
            $r.TimedOut | Should Be $true
            $r.Seconds -lt 30 | Should Be $true
            Get-Content (Join-Path $TestDrive 'to.log') -Raw | Should Match 'timedOut True'
        }
        It 'does not leak child environment into this session' {
            $before = $env:OPENAI_API_KEY
            Invoke-LocalCoderProcess -FilePath (Get-LocalCoderShellExe) -Arguments @('-NoProfile', '-Command', 'exit 0') -WorkingDirectory $TestDrive -TimeoutSeconds 60 -Environment @{ OPENAI_API_KEY = 'child-only' } | Out-Null
            $env:OPENAI_API_KEY | Should Be $before
        }
    }

    Describe 'Worktree root (rule 4)' {
        It 'refuses a worktree root inside the repo' {
            $threw = $false
            try { Assert-LocalCoderWorktreeRoot ([pscustomobject]@{ RepoRoot = 'X:\dev\app'; WorktreeRoot = 'X:\dev\app\.worktrees' }) } catch { $threw = $true }
            $threw | Should Be $true
        }
        It 'accepts the sibling default' {
            Assert-LocalCoderWorktreeRoot ([pscustomobject]@{ RepoRoot = 'X:\dev\app'; WorktreeRoot = 'X:\dev\app.worktrees' })
        }
    }

    Describe 'Worker lock' {
        It 'refuses a second holder and frees on exit' {
            $old = $env:LOCALCODER_HOME
            $env:LOCALCODER_HOME = Join-Path $TestDrive 'home'
            try {
                $a = Enter-LocalCoderWorkerLock
                $threw = $false
                try { $b = Enter-LocalCoderWorkerLock } catch { $threw = $true }
                $threw | Should Be $true
                Exit-LocalCoderWorkerLock $a
                $c = Enter-LocalCoderWorkerLock
                Exit-LocalCoderWorkerLock $c
            } finally { $env:LOCALCODER_HOME = $old }
        }
    }

    Describe 'Supervisor waits on the model (rule 9)' {
        $fakeProject = [pscustomobject]@{ Id = 'p'; Config = @{ PollSeconds = 30; Labels = @{ Queued = 'agent:queued' }; Provider = @{ Model = 'm' } } }

        Context 'model down for every poll' {
            $old = $env:LOCALCODER_HOME; $env:LOCALCODER_HOME = Join-Path $TestDrive 'h1'
            Mock Resolve-LocalCoderProject { $fakeProject }
            Mock Start-Sleep { }
            Mock Write-Host { }
            Mock Get-LocalCoderReadiness { New-LocalCoderReadiness -Ok $false -Guarantee resident -Reason 'not loaded' -NotLoaded $true }
            Mock Get-LocalCoderNextQueuedIssue { throw 'must not poll the queue' }
            Mock Invoke-LocalCoderTaskCore { throw 'must not claim' }
            Watch-LocalCoderQueue -MaxPolls 5
            $env:LOCALCODER_HOME = $old

            It 'claims nothing and never reads the queue' {
                Assert-MockCalled Get-LocalCoderNextQueuedIssue -Times 0 -Exactly
                Assert-MockCalled Invoke-LocalCoderTaskCore -Times 0 -Exactly
            }
            It 'keeps polling the model' { Assert-MockCalled Get-LocalCoderReadiness -Times 5 -Exactly }
            It 'prints the reason once' {
                Assert-MockCalled Write-Host -Times 1 -Exactly -ParameterFilter { "$Object" -match 'waiting on the model' }
                Assert-MockCalled Write-Host -Times 1 -Exactly -ParameterFilter { "$Object" -match 'not loaded' }
            }
        }

        Context 'model comes back up' {
            $old = $env:LOCALCODER_HOME; $env:LOCALCODER_HOME = Join-Path $TestDrive 'h2'
            $script:polls = 0
            Mock Resolve-LocalCoderProject { $fakeProject }
            Mock Start-Sleep { }
            Mock Write-Host { }
            Mock Get-LocalCoderReadiness {
                $script:polls++
                if ($script:polls -le 2) { New-LocalCoderReadiness -Ok $false -Guarantee resident -Reason 'down' }
                else { New-LocalCoderReadiness -Ok $true -Guarantee resident -LoadedContext 65536 -Declared 32768 -ContextCheck ok }
            }
            Mock Get-LocalCoderNextQueuedIssue { [pscustomobject]@{ number = 9; title = 't'; body = 'b' } }
            Mock Invoke-LocalCoderTaskCore { [pscustomobject]@{ Outcome = 'review' } }
            Watch-LocalCoderQueue -MaxPolls 10 -MaxTasks 1
            $env:LOCALCODER_HOME = $old

            It 'prints once down and once up' {
                Assert-MockCalled Write-Host -Times 1 -Exactly -ParameterFilter { "$Object" -match 'waiting on the model' }
                Assert-MockCalled Write-Host -Times 1 -Exactly -ParameterFilter { "$Object" -match 'resuming' }
            }
            It 'runs the task once the model is ready' { Assert-MockCalled Invoke-LocalCoderTaskCore -Times 1 -Exactly }
        }
    }

    Describe 'Invoke-LocalCoderTask with the model down' {
        $old = $env:LOCALCODER_HOME; $env:LOCALCODER_HOME = Join-Path $TestDrive 'h3'
        Mock Resolve-LocalCoderProject { [pscustomobject]@{ Id = 'p'; Config = @{ Provider = @{ Model = 'm' } } } }
        Mock Write-Host { }
        Mock Get-LocalCoderReadiness { New-LocalCoderReadiness -Ok $false -Guarantee resident -Reason 'not loaded' -NotLoaded $true }
        Mock Get-LocalCoderNextQueuedIssue { throw 'must not poll' }
        Mock New-LocalCoderTaskWorktree { throw 'must not create a worktree' }
        Mock Set-LocalCoderIssueState { throw 'must not claim' }
        $r = Invoke-LocalCoderTask -PassThru
        $code = $global:LASTEXITCODE
        $env:LOCALCODER_HOME = $old

        It 'exits 3 and claims nothing' {
            $code | Should Be 3
            $r.Outcome | Should Be 'model-not-ready'
            Assert-MockCalled Get-LocalCoderNextQueuedIssue -Times 0 -Exactly
            Assert-MockCalled New-LocalCoderTaskWorktree -Times 0 -Exactly
            Assert-MockCalled Set-LocalCoderIssueState -Times 0 -Exactly
        }
    }
}
