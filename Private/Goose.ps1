# The Goose worker (Worker = 'goose' in project.psd1).
#
# Footprint: Goose is driven by environment variables and flags only.
#   GOOSE_PATH_ROOT = <state>\goose   moves Goose's config, sessions db, logs and
#                                     model catalog out of %APPDATA% into
#                                     tool-side state; the user's own Goose
#                                     config is never read or written
#   --no-profile                      ignores extensions from any config
#   --with-builtin <name>             the only tools Goose gets (Goose.Extensions)
#   --no-session                      nothing to resume, nothing kept per task
# Goose writes nothing into the worktree itself. It reads a .goosehints file
# if the project has one; that is the project's file and its decision.
#
# Goose does not commit. LocalCoder commits whatever the worker left in the
# worktree after it exits (Save-LocalCoderWorkerCommit), so rule 6 - judge by
# commits - holds the same way it does for Aider.
#
# --output-format stream-json prints one JSON event per line on stdout:
#   {"type":"message","message":{"role":"assistant"|"user","content":[...]}}
#       content[].type: text | toolRequest | toolResponse | error
#       error carries kind: authentication | contextLengthExceeded | other
#   {"type":"error","error":"<text>"}
#   {"type":"complete","input_tokens":N,"output_tokens":N,...}
# plus a few banner lines that are not JSON, which the parser skips.

function Resolve-LocalCoderGooseExe {
    param([Parameter(Mandatory)]$Project)
    $name = $Project.Config['Goose']['Exe']
    if (-not $name) { $name = 'goose' }
    if ([IO.Path]::IsPathRooted($name)) {
        if (Test-Path -LiteralPath $name) { return $name }
        throw "Goose not found at $name (Goose.Exe in project.psd1)."
    }
    $cmd = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    # The machine-wide path (LOCALCODER_GOOSE_EXE, the plugin's Goose path option).
    $machine = (Get-LocalCoderWorkerPolicy).GooseExe
    if ($machine) {
        if (Test-Path -LiteralPath $machine) { return $machine }
        throw "Goose not found at $machine (LOCALCODER_GOOSE_EXE / the plugin's Goose path option)."
    }
    throw "Goose ('$name') is not on PATH. Install it, set Goose.Exe in project.psd1 to its full path, or set the plugin's Goose path option."
}

function Get-LocalCoderGooseArgs {
    # The full goose command line for one attempt. Pure.
    param(
        [Parameter(Mandatory)][string]$PromptFile,
        [Parameter(Mandatory)][int]$MaxTurns,
        [string[]]$Extensions = @('developer'),
        [string[]]$ExtraArgs = @()
    )
    $a = @('run', '--no-session', '--no-profile')
    foreach ($e in @($Extensions)) { if ($e) { $a += @('--with-builtin', $e) } }
    $a += @('--max-turns', "$MaxTurns", '--output-format', 'stream-json', '--instructions', $PromptFile)
    $a + @($ExtraArgs | Where-Object { $_ })
}

function Get-LocalCoderGooseEnv {
    # Environment for one Goose run: tool-side state root, provider and model,
    # no prompts, no telemetry, no OS keyring. Provider variables come from the
    # provider plug-in's GooseEnv. Pure given its inputs.
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$StateDir, [Parameter(Mandatory)]$ProviderEnv)
    $pc = $Config['Provider']
    $e = [ordered]@{
        GOOSE_PATH_ROOT         = (Join-Path $StateDir 'goose')
        GOOSE_MODEL             = "$($pc['Model'])"
        GOOSE_MODE              = 'auto'
        GOOSE_CONTEXT_LIMIT     = "$($pc['ContextWindow'])"
        GOOSE_MAX_TOKENS        = "$($pc['MaxOutputTokens'])"
        GOOSE_TELEMETRY_ENABLED = 'false'
        GOOSE_DISABLE_KEYRING   = '1'
        NO_COLOR                = '1'
    }
    foreach ($k in $ProviderEnv.Keys) { $e[$k] = $ProviderEnv[$k] }
    $e
}

function New-LocalCoderGoosePrompt {
    # Goose gets the worker prompt plus how to work in this pipeline, and the
    # project's context files inline (Aider gets them as --read). Pure.
    param(
        [Parameter(Mandatory)][string]$BasePrompt,
        [string[]]$TaskFiles = @(),
        [string]$TestCommand = '',
        [object[]]$Context = @()   # @{ Name; Text }
    )
    $files = if (@($TaskFiles).Count) { (@($TaskFiles) | ForEach-Object { "  - $_" }) -join "`n" } else { '  (not listed; keep the change small)' }
    $lines = @($BasePrompt.TrimEnd(), '', 'How to work:', "- Edit files in the current directory with your tools. The files this task names:", $files)
    if ($TestCommand) { $lines += "- You may check your work by running the tests: $TestCommand" }
    $lines += '- Do not commit, push, or create branches. LocalCoder commits your changes after you finish.'
    $lines += '- When you are done, reply with a short summary of what you changed.'
    foreach ($c in @($Context)) {
        if (-not $c) { continue }
        $lines += ''; $lines += "Project conventions ($($c.Name)), read-only:"; $lines += "$($c.Text)".TrimEnd()
    }
    $lines -join "`n"
}

function New-LocalCoderGooseState {
    # Running totals the event parser keeps. A hashtable so a scriptblock
    # handler can update it in place.
    @{
        Events = 0; TextChars = 0; ToolCalls = 0; ToolErrors = 0
        LastTool = ''; LastToolError = ''; Pending = @{}
        Errors = @(); Complete = $false; InputTokens = 0; OutputTokens = 0
        Tail = ''; LastEventAt = $null
    }
}

function Update-LocalCoderGooseState {
    # Folds one stdout line into the state. Non-JSON lines (the banner) are
    # ignored. Returns $true when the line was an event.
    param([Parameter(Mandatory)][hashtable]$State, [AllowEmptyString()][string]$Line)
    if (-not $Line -or -not $Line.TrimStart().StartsWith('{')) { return $false }
    try { $e = $Line | ConvertFrom-Json } catch { return $false }
    $State.Events++
    $State.LastEventAt = (Get-Date).ToString('o')
    switch ("$($e.type)") {
        'message' {
            $role = "$($e.message.role)"
            foreach ($c in @($e.message.content)) {
                if ($null -eq $c) { continue }
                switch ("$($c.type)") {
                    'text' {
                        if ($role -eq 'assistant' -and $c.text) {
                            $State.TextChars += "$($c.text)".Length
                            $t = $State.Tail + "$($c.text)"
                            $State.Tail = if ($t.Length -gt 1500) { $t.Substring($t.Length - 1500) } else { $t }
                        }
                    }
                    'toolRequest' {
                        $State.ToolCalls++
                        $name = "$($c.toolCall.value.name)"
                        if ($name) { $State.LastTool = $name }
                        if ("$($c.toolCall.status)" -and "$($c.toolCall.status)" -ne 'success') {
                            # The model emitted a tool call Goose could not parse.
                            $State.ToolErrors++
                            $State.LastToolError = "malformed tool call: $(Get-LocalCoderFirstLine ("$($c.toolCall.error)") 200)"
                        } elseif ($c.id) { $State.Pending["$($c.id)"] = $name }
                    }
                    'toolResponse' {
                        if ($c.id) { $State.Pending.Remove("$($c.id)") }
                        $v = $c.toolResult.value
                        $failed = ("$($c.toolResult.status)" -eq 'error') -or ($v -and $v.isError -eq $true)
                        if ($failed) {
                            $State.ToolErrors++
                            $txt = (@($v.content) | Where-Object { $_.text } | ForEach-Object { "$($_.text)" }) -join ' '
                            if (-not $txt) { $txt = "$($c.toolResult.error)" }
                            $State.LastToolError = Get-LocalCoderFirstLine $txt 200
                        }
                    }
                    'error' {
                        $State.Errors += [pscustomobject]@{ Kind = "$($c.kind)"; Message = "$($c.message)" }
                    }
                }
            }
        }
        'error' {
            # Goose repeats a message-level error as a top-level one; keep one.
            $msg = "$($e.error)"
            if (-not (@($State.Errors) | Where-Object { $_.Message -eq $msg })) {
                $State.Errors += [pscustomobject]@{ Kind = 'other'; Message = $msg }
            }
        }
        'complete' {
            $State.Complete = $true
            if ($e.input_tokens) { $State.InputTokens = [long]$e.input_tokens }
            if ($e.output_tokens) { $State.OutputTokens = [long]$e.output_tokens }
        }
    }
    $true
}

function Get-LocalCoderGooseFailure {
    # Classifies a Goose run that did not end cleanly. $null = the process
    # side is fine; whether it changed anything is judged by git afterwards.
    # Pure.
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)]$Run, [int]$TimeoutSeconds = 0, [int]$StallSeconds = 0)
    if ($Run.TimedOut) { return New-LocalCoderFailure 'worker-timeout' "Goose exceeded $($TimeoutSeconds)s and was killed after $($State.Events) event(s) and $($State.ToolCalls) tool call(s)." }
    if ($Run.Stalled) {
        $last = if ($State.LastTool) { " The last tool it called was '$($State.LastTool)'." } else { '' }
        return New-LocalCoderFailure 'worker-stalled' "Goose printed nothing for $($StallSeconds)s and was killed.$last The model server may have hung mid-reply."
    }
    $all = (@(@($State.Errors) | ForEach-Object { "[$($_.Kind)] $($_.Message)" }) + @("$($Run.StdErr)")) -join "`n"
    $first = @($State.Errors) | Select-Object -First 1
    $detail = if ($first) { Get-LocalCoderFirstLine $first.Message 400 } else { Get-LocalCoderFirstLine "$($Run.StdErr)" 400 }
    if ((@($State.Errors) | Where-Object { $_.Kind -eq 'authentication' }) -or $all -match '401 Unauthorized|403 Forbidden|Authentication (error|failed)') {
        return New-LocalCoderFailure 'provider-auth' "The model server refused the credential: $detail"
    }
    if ((@($State.Errors) | Where-Object { $_.Kind -eq 'contextLengthExceeded' }) -or $all -match 'Context length exceeded|context_length_exceeded') {
        return New-LocalCoderFailure 'context-overflow' "The conversation outgrew the model's context window ($detail). Load the model with a larger context, or split the task."
    }
    if ($all -match 'Network error|Could not connect|connection refused|error sending request') {
        return New-LocalCoderFailure 'provider-unreachable' "Goose could not reach the model server: $detail"
    }
    if ($Run.ExitCode -ne 0) {
        $why = if ($detail) { $detail } else { 'no error message' }
        return New-LocalCoderFailure 'worker-crash' "Goose exited $($Run.ExitCode): $why"
    }
    if (-not $State.Complete) {
        return New-LocalCoderFailure 'worker-crash' "Goose exited 0 without a completion event after $($State.Events) event(s)."
    }
    $null
}

function Get-LocalCoderGooseNoChangeFailure {
    # Why a clean Goose run changed nothing. Pure.
    param([Parameter(Mandatory)][hashtable]$State, [int]$MaxTurns = 0)
    if ($State.Pending.Count -gt 0 -or $State.Tail -match 'max turns reached') {
        return New-LocalCoderFailure 'turn-limit' "Goose stopped at its turn limit ($MaxTurns) with a tool call still pending ('$($State.LastTool)'), before changing any file. Raise Goose.MaxTurns or narrow the task."
    }
    $parts = @("Goose finished after $($State.ToolCalls) tool call(s) without changing any file.")
    if ($State.ToolErrors) { $parts += "$($State.ToolErrors) tool call(s) failed; the last: $($State.LastToolError)" }
    $said = Get-LocalCoderFirstLine $State.Tail 300
    if ($said) { $parts += "Its last words: $said" }
    New-LocalCoderFailure 'no-changes' ($parts -join ' ')
}

function Save-LocalCoderWorkerCommit {
    # Commits everything the worker left in the worktree (it may also have
    # committed some itself). Returns $true when it made a commit. The message
    # goes through a file so no quoting of the title reaches the command line.
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Message)
    if (-not @(Get-LocalCoderWorktreeDirt -Path $Path).Count) { return $false }
    Invoke-GitChecked $Path add -A | Out-Null
    $tmp = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllText($tmp, $Message, (New-Object System.Text.UTF8Encoding($false)))
        Invoke-GitChecked $Path commit --quiet --cleanup=verbatim -F $tmp | Out-Null
    } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    $true
}
