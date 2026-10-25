# Pester 3.4 syntax. The Goose worker, failure categories, the retry loop, the
# heartbeat, and the streaming process runner. Goose itself is never run: its
# stream-json events are fixtures captured from goose 1.56.0.
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $here '..\LocalCoder.psd1') -Force

InModuleScope LocalCoder {

    function New-TestConfig {
        param([hashtable]$Override = @{})
        $base = @{ RepoRoot = 'X:\r'; TestCommand = 'exit 0'; Provider = @{ Kind = 'lmstudio'; Model = 'qwen/qwen3-coder-30b' } }
        foreach ($k in $Override.Keys) { $base[$k] = $Override[$k] }
        Merge-LocalCoderHashtable $script:ConfigDefaults $base
    }

    $ev = @{
        Banner      = '    __( O)>  ● new session · lmstudio qwen/qwen3-coder-30b'
        Text        = '{"type":"message","message":{"role":"assistant","content":[{"type":"text","text":"Done: created hello.py"}]}}'
        ToolReq     = '{"type":"message","message":{"role":"assistant","content":[{"type":"toolRequest","id":"t1","toolCall":{"status":"success","value":{"name":"shell","arguments":{"command":"python hello.py"}}}}]}}'
        ToolOk      = '{"type":"message","message":{"role":"user","content":[{"type":"toolResponse","id":"t1","toolResult":{"status":"success","value":{"content":[{"type":"text","text":"5"}],"isError":false}}}]}}'
        ToolFail    = '{"type":"message","message":{"role":"user","content":[{"type":"toolResponse","id":"t1","toolResult":{"status":"success","value":{"content":[{"type":"text","text":"python: command not found"}],"isError":true}}}]}}'
        AuthMsg     = '{"type":"message","message":{"role":"assistant","content":[{"type":"error","kind":"authentication","message":"Authentication failed. Status: 401 Unauthorized."}]}}'
        AuthTop     = '{"type":"error","error":"Authentication failed. Status: 401 Unauthorized."}'
        CtxMsg      = '{"type":"message","message":{"role":"assistant","content":[{"type":"error","kind":"contextLengthExceeded","message":"Context length exceeded: 70000 > 65536"}]}}'
        NetTop      = '{"type":"error","error":"Network error: Could not connect to localhost:1299"}'
        Complete    = '{"type":"complete","total_tokens":19332,"input_tokens":19172,"output_tokens":160,"cost_usd":0.0}'
    }

    function Invoke-Events { param([string[]]$Lines) $s = New-LocalCoderGooseState; foreach ($l in $Lines) { [void](Update-LocalCoderGooseState -State $s -Line $l) }; $s }
    $okRun = [pscustomobject]@{ ExitCode = 0; TimedOut = $false; Stalled = $false; StdErr = '' }

    Describe 'Worker config' {
        It 'defaults to aider with one retry and a stall watchdog' {
            $c = New-TestConfig
            $c.Worker | Should Be 'aider'
            $c.WorkerRetries | Should Be 1
            $c.WorkerStallSeconds | Should Be 600
            @(Test-LocalCoderConfig -Config $c).Count | Should Be 0
        }
        It 'accepts goose' {
            @(Test-LocalCoderConfig -Config (New-TestConfig @{ Worker = 'goose' })).Count | Should Be 0
        }
        It 'rejects an unknown worker' {
            (Test-LocalCoderConfig -Config (New-TestConfig @{ Worker = 'codex' })) -join ' ' | Should Match "'Worker' 'codex' is not supported"
        }
        It 'allows only 0 or 1 retries' {
            (Test-LocalCoderConfig -Config (New-TestConfig @{ WorkerRetries = 2 })) -join ' ' | Should Match 'WorkerRetries'
            @(Test-LocalCoderConfig -Config (New-TestConfig @{ WorkerRetries = 0 })).Count | Should Be 0
        }
        It 'validates the Goose table' {
            (Test-LocalCoderConfig -Config (New-TestConfig @{ Goose = @{ MaxTurns = 0 } })) -join ' ' | Should Match 'Goose.MaxTurns'
            (Test-LocalCoderConfig -Config (New-TestConfig @{ Goose = @{ Extensions = @('dev; rm') } })) -join ' ' | Should Match 'Goose.Extensions'
        }
    }

    Describe 'Goose command line and environment' {
        It 'builds a headless, profile-free, stream-json run' {
            $a = Get-LocalCoderGooseArgs -PromptFile 'C:\s\p.md' -MaxTurns 30 -Extensions @('developer') -ExtraArgs @('--debug')
            ($a -join ' ') | Should Be 'run --no-session --no-profile --with-builtin developer --max-turns 30 --output-format stream-json --instructions C:\s\p.md --debug'
        }
        It 'keeps Goose state tool-side and merges the provider variables' {
            $e = Get-LocalCoderGooseEnv -Config (New-TestConfig) -StateDir 'X:\state\p' -ProviderEnv @{ GOOSE_PROVIDER = 'lmstudio'; LMSTUDIO_API_KEY = 'k' }
            $e.GOOSE_PATH_ROOT | Should Be 'X:\state\p\goose'
            $e.GOOSE_MODEL | Should Be 'qwen/qwen3-coder-30b'
            $e.GOOSE_MODE | Should Be 'auto'
            $e.GOOSE_CONTEXT_LIMIT | Should Be '65536'
            $e.GOOSE_TELEMETRY_ENABLED | Should Be 'false'
            $e.GOOSE_DISABLE_KEYRING | Should Be '1'
            $e.LMSTUDIO_API_KEY | Should Be 'k'
        }
        It 'maps LM Studio to its host root, without the /v1 shim' {
            $e = & (Get-LocalCoderProvider 'lmstudio').GooseEnv @{ BaseUrl = 'http://localhost:1234/v1' } 'k'
            $e.GOOSE_PROVIDER | Should Be 'lmstudio'
            $e.LMSTUDIO_HOST | Should Be 'http://localhost:1234'
        }
        It 'splits an OpenAI-compatible base URL into host and path' {
            $e = Get-LocalCoderGooseOpenAIEnv -BaseUrl 'https://api.example.com:8443/v1/' -ApiKey 'k'
            $e.GOOSE_PROVIDER | Should Be 'openai'
            $e.OPENAI_HOST | Should Be 'https://api.example.com:8443'
            $e.OPENAI_BASE_PATH | Should Be 'v1/chat/completions'
        }
        It 'tells Goose not to commit and inlines context files' {
            $p = New-LocalCoderGoosePrompt -BasePrompt 'Task #1: x' -TaskFiles @('a.py') -TestCommand 'pytest' -Context @([pscustomobject]@{ Name = 'conventions.md'; Text = 'Use tabs.' })
            $p | Should Match '  - a\.py'
            $p | Should Match 'running the tests: pytest'
            $p | Should Match 'Do not commit'
            $p | Should Match 'Use tabs\.'
        }
    }

    Describe 'Goose stream-json parser' {
        It 'ignores banner lines and counts events' {
            $s = Invoke-Events @($ev.Banner, $ev.Text, $ev.Complete)
            $s.Events | Should Be 2
            $s.Complete | Should Be $true
            $s.InputTokens | Should Be 19172
            $s.Tail | Should Match 'created hello\.py'
        }
        It 'tracks tool calls and pairs responses' {
            $s = Invoke-Events @($ev.ToolReq)
            $s.ToolCalls | Should Be 1
            $s.LastTool | Should Be 'shell'
            $s.Pending.Count | Should Be 1
            [void](Update-LocalCoderGooseState -State $s -Line $ev.ToolOk)
            $s.Pending.Count | Should Be 0
            $s.ToolErrors | Should Be 0
        }
        It 'counts failed tool calls with their message' {
            $s = Invoke-Events @($ev.ToolReq, $ev.ToolFail)
            $s.ToolErrors | Should Be 1
            $s.LastToolError | Should Match 'command not found'
        }
        It 'keeps one copy of an error Goose reports twice' {
            $s = Invoke-Events @($ev.AuthMsg, $ev.AuthTop)
            @($s.Errors).Count | Should Be 1
            $s.Errors[0].Kind | Should Be 'authentication'
        }
    }

    Describe 'Goose failure categories' {
        It 'returns nothing for a clean run' {
            Get-LocalCoderGooseFailure -State (Invoke-Events @($ev.Text, $ev.Complete)) -Run $okRun | Should Be $null
        }
        $cases = @(
            @{ Name = 'timeout';      Lines = @();             Run = @{ ExitCode = $null; TimedOut = $true;  Stalled = $false; StdErr = '' }; Cat = 'worker-timeout' }
            @{ Name = 'stall';        Lines = @($ev.ToolReq);  Run = @{ ExitCode = $null; TimedOut = $false; Stalled = $true;  StdErr = '' }; Cat = 'worker-stalled' }
            @{ Name = 'auth';         Lines = @($ev.AuthMsg, $ev.AuthTop); Run = @{ ExitCode = 1; TimedOut = $false; Stalled = $false; StdErr = '' }; Cat = 'provider-auth' }
            @{ Name = 'context';      Lines = @($ev.CtxMsg);   Run = @{ ExitCode = 1; TimedOut = $false; Stalled = $false; StdErr = '' }; Cat = 'context-overflow' }
            @{ Name = 'network';      Lines = @($ev.NetTop);   Run = @{ ExitCode = 1; TimedOut = $false; Stalled = $false; StdErr = '' }; Cat = 'provider-unreachable' }
            @{ Name = 'crash';        Lines = @();             Run = @{ ExitCode = 3; TimedOut = $false; Stalled = $false; StdErr = 'thread main panicked' }; Cat = 'worker-crash' }
            @{ Name = 'no complete';  Lines = @($ev.Text);     Run = @{ ExitCode = 0; TimedOut = $false; Stalled = $false; StdErr = '' }; Cat = 'worker-crash' }
        )
        foreach ($c in $cases) {
            It "$($c.Name) -> $($c.Cat)" {
                $f = Get-LocalCoderGooseFailure -State (Invoke-Events $c.Lines) -Run ([pscustomobject]$c.Run) -TimeoutSeconds 60 -StallSeconds 10
                $f.Category | Should Be $c.Cat
            }
        }
        It 'turn-limit when a tool call is left pending' {
            (Get-LocalCoderGooseNoChangeFailure -State (Invoke-Events @($ev.ToolReq, $ev.Complete)) -MaxTurns 1).Category | Should Be 'turn-limit'
        }
        It 'no-changes quotes the last tool error and the last words' {
            $f = Get-LocalCoderGooseNoChangeFailure -State (Invoke-Events @($ev.ToolReq, $ev.ToolFail, $ev.Text, $ev.Complete)) -MaxTurns 50
            $f.Category | Should Be 'no-changes'
            $f.Reason | Should Match 'command not found'
            $f.Reason | Should Match 'created hello\.py'
        }
    }

    Describe 'Failure categories and retry feedback' {
        It 'retries model mistakes, not machine failures' {
            foreach ($c in 'tests', 'no-changes', 'turn-limit', 'worker-stalled', 'protected-path', 'worker-crash') { Test-LocalCoderRetryable $c | Should Be $true }
            foreach ($c in 'provider-auth', 'provider-unreachable', 'setup', 'worker-timeout', 'push', 'error', 'nonsense') { Test-LocalCoderRetryable $c | Should Be $false }
        }
        It 'refuses an unknown category' {
            $threw = $false
            try { New-LocalCoderFailure 'bogus' 'x' | Out-Null } catch { $threw = "$_" -match 'Unknown failure category' }
            $threw | Should Be $true
        }
        It 'names the category and lists attempts in the blocked comment' {
            $h = @([pscustomobject]@{ Attempt = 1; Category = 'no-changes'; Reason = 'nothing' }, [pscustomobject]@{ Attempt = 2; Category = 'tests'; Reason = "tests fail`nmore" })
            $c = Format-LocalCoderBlockedComment -Category 'tests' -Reason 'tests fail' -History $h -MaxAttempts 2 -LogDir 'L' -Worktree 'W'
            $c | Should Match 'Failure category: `tests`\*\* \(retryable; gave up after 2 attempt\(s\)\)'
            $c | Should Match '1\. `no-changes`: nothing'
            $c | Should Match '2\. `tests`: tests fail'
            $c | Should Match 'Worktree left in place: `W`'
        }
        It 'marks non-retryable categories' {
            Format-LocalCoderBlockedComment -Category 'provider-auth' -Reason 'r' | Should Match '\(not retryable\)'
        }
        It 'feeds the failure back, saying whether changes were kept' {
            $kept = Add-LocalCoderRetryFeedback -Prompt 'P' -Category 'tests' -Reason 'R' -KeptChanges $true
            $kept | Should Match 'PREVIOUS ATTEMPT FAILED \(tests\)'
            $kept | Should Match 'do not start over'
            Add-LocalCoderRetryFeedback -Prompt 'P' -Category 'no-changes' -Reason 'R' | Should Match 'reset to the base branch'
        }
    }

    Describe 'Status verdict' {
        $now = Get-Date
        It 'finished for terminal phases' {
            Get-LocalCoderStatusVerdict -Status ([pscustomobject]@{ Phase = 'review' }) -Now $now -ProcessAlive $false | Should Be 'finished'
        }
        It 'orphaned when LocalCoder is gone mid-task' {
            Get-LocalCoderStatusVerdict -Status ([pscustomobject]@{ Phase = 'worker' }) -Now $now -ProcessAlive $false | Should Be 'orphaned'
        }
        It 'silent when the worker has been quiet past the stall limit' {
            $s = [pscustomobject]@{ Phase = 'worker'; LastEventAt = $now.AddSeconds(-700).ToString('o') }
            Get-LocalCoderStatusVerdict -Status $s -Now $now -StallSeconds 600 | Should Be 'silent'
            $s.LastEventAt = $now.AddSeconds(-5).ToString('o')
            Get-LocalCoderStatusVerdict -Status $s -Now $now -StallSeconds 600 | Should Be 'running'
        }
        It 'writes the status file atomically and readably' {
            $p = [pscustomobject]@{ StateDir = "$TestDrive"; Config = (New-TestConfig) }
            $s = New-LocalCoderStatus -Project $p -Issue ([pscustomobject]@{ number = 7; title = 't' })
            Set-LocalCoderStatusPhase -Project $p -Status $s -Phase 'worker'
            Set-LocalCoderStatusPhase -Project $p -Status $s -Phase 'tests'
            $r = Get-Content (Join-Path $TestDrive 'status.json') -Raw | ConvertFrom-Json
            $r.Issue | Should Be 7
            $r.Phase | Should Be 'tests'
            $r.MaxAttempts | Should Be 2
            Test-Path (Join-Path $TestDrive 'status.json.tmp') | Should Be $false
        }
    }

    Describe 'Invoke-LocalCoderStreamingProcess (real child process)' {
        $sh = Get-LocalCoderShellExe
        It 'hands each line over as it arrives and reports the exit code' {
            $got = New-Object System.Collections.Generic.List[string]
            $script:startPid = 0
            $r = Invoke-LocalCoderStreamingProcess -FilePath $sh -Arguments @('-NoProfile', '-Command', "'a'; 'b'; [Console]::Error.WriteLine('oops'); exit 4") `
                -WorkingDirectory $TestDrive -TimeoutSeconds 60 -StallSeconds 30 -LogPath (Join-Path $TestDrive 's.log') `
                -OnStart { param($id) $script:startPid = $id } -OnLine { param($l) $got.Add($l) }
            ($got -join ',') | Should Be 'a,b'
            $r.ExitCode | Should Be 4
            $r.StdErr | Should Match 'oops'
            $r.Lines | Should Be 2
            $script:startPid -gt 0 | Should Be $true
            Get-Content (Join-Path $TestDrive 's.log') -Raw | Should Match '# exit 4'
        }
        It 'kills a worker that goes quiet (stall watchdog)' {
            $r = Invoke-LocalCoderStreamingProcess -FilePath $sh -Arguments @('-NoProfile', '-Command', "'started'; Start-Sleep -Seconds 60") `
                -WorkingDirectory $TestDrive -TimeoutSeconds 120 -StallSeconds 3
            $r.Stalled | Should Be $true
            $r.TimedOut | Should Be $false
            $r.ExitCode | Should Be $null
            $r.Seconds -lt 30 | Should Be $true
        }
        It 'kills a chatty worker at the hard timeout' {
            $r = Invoke-LocalCoderStreamingProcess -FilePath $sh -Arguments @('-NoProfile', '-Command', 'while ($true) { "tick"; Start-Sleep -Milliseconds 300 }') `
                -WorkingDirectory $TestDrive -TimeoutSeconds 3 -StallSeconds 60
            $r.TimedOut | Should Be $true
            $r.Stalled | Should Be $false
        }
        It 'calls the heartbeat while waiting' {
            $script:ticks = 0
            [void](Invoke-LocalCoderStreamingProcess -FilePath $sh -Arguments @('-NoProfile', '-Command', 'Start-Sleep -Seconds 3; "done"') `
                -WorkingDirectory $TestDrive -TimeoutSeconds 60 -StallSeconds 30 -OnTick { $script:ticks++ })
            $script:ticks -ge 2 | Should Be $true
        }
    }

    Describe 'Worker commit and reset (real git repo)' {
        $repo = Join-Path $TestDrive 'repo'
        New-Item -ItemType Directory -Path $repo | Out-Null
        Invoke-GitChecked $repo init --quiet -b main | Out-Null
        Invoke-GitChecked $repo config user.name 'Test' | Out-Null
        Invoke-GitChecked $repo config user.email 'test@example.invalid' | Out-Null
        Set-Content -Path (Join-Path $repo 'a.txt') -Value 'one'
        Invoke-GitChecked $repo add -A | Out-Null
        Invoke-GitChecked $repo commit --quiet -m base | Out-Null
        $base = (Invoke-GitChecked $repo rev-parse HEAD) | Select-Object -First 1

        It 'makes no commit for a clean worktree' {
            Save-LocalCoderWorkerCommit -Path $repo -Message 'x' | Should Be $false
        }
        It 'commits everything the worker left, with the message verbatim' {
            Set-Content -Path (Join-Path $repo 'a.txt') -Value 'two'
            Set-Content -Path (Join-Path $repo 'new.txt') -Value 'n'
            Save-LocalCoderWorkerCommit -Path $repo -Message "localcoder: #3 Add `"quoted`" thing`n`nWorker: goose.`n" | Should Be $true
            (Invoke-GitChecked $repo log -1 --format=%s) | Should Be 'localcoder: #3 Add "quoted" thing'
            @(Get-LocalCoderWorktreeDirt -Path $repo).Count | Should Be 0
        }
        It 'resets to the base for a fresh attempt' {
            Set-Content -Path (Join-Path $repo 'stray.txt') -Value 's'
            Reset-LocalCoderTaskWorktree -Path $repo -BaseRef $base
            ((Invoke-GitChecked $repo rev-parse HEAD) | Select-Object -First 1) | Should Be $base
            Test-Path (Join-Path $repo 'new.txt') | Should Be $false
            Test-Path (Join-Path $repo 'stray.txt') | Should Be $false
        }
    }

    Describe 'Retry loop in Invoke-LocalCoderTaskCore (mocked)' {
        $project = [pscustomobject]@{ Name = 'p'; StateDir = "$TestDrive"; RepoRoot = 'X:\r'; Config = (New-TestConfig @{ ContextFiles = @() }) }
        $issue = [pscustomobject]@{ number = 9; title = 'Do it'; body = "Spec.`n`nFiles: a.py" }
        Mock New-LocalCoderTaskWorktree { [pscustomobject]@{ Branch = 'localcoder/task-9'; Path = "$TestDrive"; Fresh = $false } }
        Mock Set-LocalCoderIssueState { $global:lcComments += , "$To|$Comment" }
        Mock Get-LocalCoderNewTaskFiles { }
        Mock Resolve-LocalCoderCredential { 'k' }
        Mock Reset-LocalCoderTaskWorktree { $global:lcResets++ }
        Mock Invoke-Git { $script:LastGit = [pscustomobject]@{ ExitCode = 0; StdErr = '' } }
        Mock Invoke-Gh { '[]' }
        Mock Invoke-LocalCoderGhWithBodyFile { $global:lcPrBody = $args[1]; 'https://github.com/o/r/pull/10' }
        $pass = [pscustomobject]@{ Failure = $null; Commits = 1; Tests = [pscustomobject]@{ Output = 'ok' }; Note = 'n' }

        It 'retries once after failing tests, keeping the changes, then opens the PR' {
            $global:lcCalls = 0; $global:lcResets = 0; $global:lcComments = @(); $global:lcPrBody = ''
            Mock Invoke-LocalCoderAttempt {
                $global:lcCalls++
                if ($global:lcCalls -eq 1) { return [pscustomobject]@{ Failure = (New-LocalCoderFailure 'tests' 'tests fail'); Commits = 1; Tests = $null; Note = '' } }
                [pscustomobject]@{ Failure = $null; Commits = 2; Tests = [pscustomobject]@{ Output = 'ok' }; Note = '' }
            }
            $r = Invoke-LocalCoderTaskCore -Project $project -Issue $issue
            $r.Outcome | Should Be 'review'
            $r.Attempts | Should Be 2
            $global:lcResets | Should Be 0
            $global:lcPrBody | Should Match '1\. `tests`: tests fail'
            (Get-Content (Join-Path $TestDrive 'logs\task-9.a2.prompt.md') -Raw) | Should Match 'PREVIOUS ATTEMPT FAILED \(tests\)'
        }
        It 'resets the worktree before retrying any other category' {
            $global:lcCalls = 0; $global:lcResets = 0; $global:lcComments = @()
            Mock Invoke-LocalCoderAttempt {
                $global:lcCalls++
                if ($global:lcCalls -eq 1) { return [pscustomobject]@{ Failure = (New-LocalCoderFailure 'no-changes' 'nothing'); Commits = 0; Tests = $null; Note = '' } }
                [pscustomobject]@{ Failure = $null; Commits = 1; Tests = [pscustomobject]@{ Output = 'ok' }; Note = '' }
            }
            (Invoke-LocalCoderTaskCore -Project $project -Issue $issue).Outcome | Should Be 'review'
            $global:lcResets | Should Be 1
        }
        It 'blocks after the second failure, naming the category and both attempts' {
            $global:lcCalls = 0; $global:lcComments = @()
            Mock Invoke-LocalCoderAttempt { $global:lcCalls++; [pscustomobject]@{ Failure = (New-LocalCoderFailure 'tests' "tests fail $global:lcCalls"); Commits = 1; Tests = $null; Note = '' } }
            $r = Invoke-LocalCoderTaskCore -Project $project -Issue $issue
            $r.Outcome | Should Be 'blocked'
            $r.Category | Should Be 'tests'
            $global:lcCalls | Should Be 2
            ($global:lcComments | Where-Object { $_ -like 'Blocked|*' }) | Should Match '2\. `tests`: tests fail 2'
            (Get-Content (Join-Path $TestDrive 'status.json') -Raw | ConvertFrom-Json).Category | Should Be 'tests'
        }
        It 'does not retry a machine failure' {
            $global:lcCalls = 0
            Mock Invoke-LocalCoderAttempt { $global:lcCalls++; [pscustomobject]@{ Failure = (New-LocalCoderFailure 'provider-auth' 'refused'); Commits = 0; Tests = $null; Note = '' } }
            (Invoke-LocalCoderTaskCore -Project $project -Issue $issue).Category | Should Be 'provider-auth'
            $global:lcCalls | Should Be 1
        }
        It 'does not retry when WorkerRetries is 0' {
            $global:lcCalls = 0
            $p0 = [pscustomobject]@{ Name = 'p'; StateDir = "$TestDrive"; RepoRoot = 'X:\r'; Config = (New-TestConfig @{ ContextFiles = @(); WorkerRetries = 0 }) }
            Mock Invoke-LocalCoderAttempt { $global:lcCalls++; [pscustomobject]@{ Failure = (New-LocalCoderFailure 'tests' 'x'); Commits = 1; Tests = $null; Note = '' } }
            (Invoke-LocalCoderTaskCore -Project $p0 -Issue $issue).Outcome | Should Be 'blocked'
            $global:lcCalls | Should Be 1
        }
    }
}
