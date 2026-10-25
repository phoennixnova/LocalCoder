# Pester 3.4 syntax. Aider run streaming: the output parser, provider-error
# classification, the dead-server cut-off, and the runner's chunked reading.
# Aider itself is never run: the fixtures are Aider 0.86.2's real output,
# including its ~80-column wrapping.
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $here '..\LocalCoder.psd1') -Force

InModuleScope LocalCoder {

    $fx = @{
        Auth = @(
            'Aider v0.86.2'
            'Model: openai/qwen/qwen3-coder-30b with whole edit format'
            'Added a.py to the chat.'
            ''
            'litellm.BadRequestError: OpenAIException - Malformed LM Studio API token '
            'provided: bogus. Ensure you are using a valid token. Learn more at: '
            'https://lmstudio.ai/docs/developer/core/authentication.'
        )
        Unreachable = @(
            'Aider v0.86.2'
            'litellm.InternalServerError: InternalServerError: OpenAIException - Connection '
            'error.'
            "The API provider's servers are down or overloaded."
            'Retrying in 1.0 seconds...'
            'litellm.InternalServerError: InternalServerError: OpenAIException - Connection '
            'error.'
            "The API provider's servers are down or overloaded."
            'Retrying in 2.0 seconds...'
        )
        Context = @(
            'litellm.ContextWindowExceededError: litellm.BadRequestError: OpenAIException - '
            'The number of tokens to keep from the initial prompt is greater than the context length.'
        )
        Ok = @(
            'Aider v0.86.2'
            'a.py'
            '```'
            'x = 2'
            '```'
            'Tokens: 2.1k sent, 150 received.'
            'Applied edit to a.py'
            'Commit b065239 fix: update x to 2 in a.py'
        )
        Overloaded = @(
            'litellm.InternalServerError: The model is repeating the same chunk =  filler.'
            "The API provider's servers are down or overloaded."
            'Retrying in 8.0 seconds...'
        )
    }
    function Invoke-Lines { param([string[]]$Lines) $s = New-LocalCoderAiderState; foreach ($l in $Lines) { Update-LocalCoderAiderState -State $s -Line $l }; $s }
    function New-Run { param($ExitCode = 0, [bool]$TimedOut = $false, [bool]$Stalled = $false, [string]$Aborted = '', [string]$StdErr = '')
        [pscustomobject]@{ ExitCode = $ExitCode; TimedOut = $TimedOut; Stalled = $Stalled; Aborted = $Aborted; StdErr = $StdErr } }

    Describe 'Aider streaming config' {
        It 'streams, unpretty' {
            $p = [pscustomobject]@{ Config = 'C'; Settings = 'S'; Metadata = 'M'; EnvFile = 'E'; Ignore = 'I' }
            $cfg = Merge-LocalCoderHashtable $script:ConfigDefaults @{ Provider = @{ Model = 'm' } }
            $t = Get-LocalCoderAiderFileContent -Config $cfg -AiderModel 'openai/m' -Paths $p
            $t.Config | Should Match '(?m)^stream: true$'
            $t.Config | Should Match '(?m)^pretty: false$'
        }
    }

    Describe 'Aider output parser' {
        It 'counts edits, commits and tokens' {
            $s = Invoke-Lines $fx.Ok
            $s.Lines | Should Be 8
            $s.Edits | Should Be 1
            $s.LastEdit | Should Be 'a.py'
            $s.Commits | Should Be 1
            $s.SentTokens | Should Be 2100
            $s.ReceivedTokens | Should Be 150
            $s.LastEventAt | Should Not BeNullOrEmpty
        }
        It 'counts connection retries across wrapped error lines' {
            $s = Invoke-Lines $fx.Unreachable
            $s.Retries | Should Be 2
            $s.ConnectionRetries | Should Be 2
        }
        It 'does not count other retries as connection retries' {
            $s = Invoke-Lines $fx.Overloaded
            $s.Retries | Should Be 1
            $s.ConnectionRetries | Should Be 0
        }
    }

    Describe 'Aider failure categories' {
        It 'refused key (Aider exits 0) -> provider-auth, not no-changes' {
            $c = Get-LocalCoderAiderFailure -State (Invoke-Lines $fx.Auth) -Run (New-Run) -EditFormat 'whole'
            $c.Failure | Should Be $null
            $c.NoChange.Category | Should Be 'provider-auth'
            $c.NoChange.Reason | Should Match 'Malformed LM Studio API token provided'
        }
        It 'context overflow -> context-overflow' {
            (Get-LocalCoderAiderFailure -State (Invoke-Lines $fx.Context) -Run (New-Run) -EditFormat 'diff').NoChange.Category | Should Be 'context-overflow'
        }
        It 'cut-off retry loop -> provider-unreachable' {
            $c = Get-LocalCoderAiderFailure -State (Invoke-Lines $fx.Unreachable) -Run (New-Run -ExitCode $null -Aborted 'refused 4 connections') -EditFormat 'diff'
            $c.Failure.Category | Should Be 'provider-unreachable'
            $c.Failure.Reason | Should Match 'Connection error'
        }
        It 'non-zero exit with a provider error -> that category' {
            (Get-LocalCoderAiderFailure -State (Invoke-Lines $fx.Auth) -Run (New-Run -ExitCode 1) -EditFormat 'diff').Failure.Category | Should Be 'provider-auth'
        }
        It 'non-zero exit otherwise -> worker-crash with the last line' {
            $c = Get-LocalCoderAiderFailure -State (Invoke-Lines @('Aider v0.86.2')) -Run (New-Run -ExitCode 1 -StdErr 'ModuleNotFoundError: No module named tree_sitter') -EditFormat 'diff'
            $c.Failure.Category | Should Be 'worker-crash'
            $c.Failure.Reason | Should Match 'tree_sitter'
        }
        It 'timeout and stall' {
            (Get-LocalCoderAiderFailure -State (Invoke-Lines @()) -Run (New-Run -ExitCode $null -TimedOut $true) -EditFormat 'diff' -TimeoutSeconds 60).Failure.Category | Should Be 'worker-timeout'
            (Get-LocalCoderAiderFailure -State (Invoke-Lines @()) -Run (New-Run -ExitCode $null -Stalled $true) -EditFormat 'diff' -StallSeconds 30).Failure.Category | Should Be 'worker-stalled'
        }
        It 'a clean run that edits nothing -> no-changes with the edit-format reason' {
            $c = Get-LocalCoderAiderFailure -State (Invoke-Lines @('Tokens: 900 sent, 40 received.')) -Run (New-Run) -EditFormat 'diff'
            $c.Failure | Should Be $null
            $c.NoChange.Category | Should Be 'no-changes'
            $c.NoChange.Reason | Should Match "did not follow the 'diff' edit format"
        }
        It 'a good run is not misread when the reply mentions an error string' {
            $c = Get-LocalCoderAiderFailure -State (Invoke-Lines ($fx.Ok + @('# handle Connection refused here'))) -Run (New-Run) -EditFormat 'whole'
            $c.Failure | Should Be $null
        }
    }

    Describe 'Streaming runner: chunks and the abort check (real child process)' {
        $sh = Get-LocalCoderShellExe
        It 'counts a partial line as output, so a model mid-line is not stalled' {
            $r = Invoke-LocalCoderStreamingProcess -FilePath $sh -Arguments @('-NoProfile', '-Command', 'while ($true) { [Console]::Out.Write("x"); [Console]::Out.Flush(); Start-Sleep -Milliseconds 300 }') `
                -WorkingDirectory $TestDrive -TimeoutSeconds 5 -StallSeconds 2
            $r.Stalled | Should Be $false
            $r.TimedOut | Should Be $true
        }
        It 'delivers a final line that has no newline' {
            $got = New-Object System.Collections.Generic.List[string]
            [void](Invoke-LocalCoderStreamingProcess -FilePath $sh -Arguments @('-NoProfile', '-Command', '"first"; [Console]::Out.Write("tail"); [Console]::Out.Flush()') `
                -WorkingDirectory $TestDrive -TimeoutSeconds 60 -StallSeconds 30 -OnLine { param($l) $got.Add($l) })
            ($got -join ',') | Should Be 'first,tail'
        }
        It 'kills the worker when the abort check gives a reason' {
            $script:seen = 0
            $r = Invoke-LocalCoderStreamingProcess -FilePath $sh -Arguments @('-NoProfile', '-Command', 'while ($true) { "retrying"; Start-Sleep -Milliseconds 200 }') `
                -WorkingDirectory $TestDrive -TimeoutSeconds 60 -StallSeconds 30 -LogPath (Join-Path $TestDrive 'ab.log') `
                -OnLine { param($l) $script:seen++ } -ShouldAbort { if ($script:seen -ge 5) { 'too many retries' } }
            $r.Aborted | Should Be 'too many retries'
            $r.ExitCode | Should Be $null
            $r.Seconds -lt 30 | Should Be $true
            Get-Content (Join-Path $TestDrive 'ab.log') -Raw | Should Match '# aborted: too many retries'
        }
    }
}
