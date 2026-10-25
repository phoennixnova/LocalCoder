# Failure categories. Every way a task can end blocked has one name, used in
# the issue comment, the PR body, the status file and the result object, so a
# reader (or Claude) can act on the category without parsing prose.
#
# Retry = whether one more attempt, with the failure fed back to the model,
# has a real chance. Failures of the machine (server down, bad key, setup
# broken) and of the pipeline after the worker (push, PR) do not retry: the
# same attempt would fail the same way. A timeout does not retry either: it has
# already spent the whole budget once.

$script:FailureCategories = [ordered]@{
    'setup'                = @{ Retry = $false; Summary = 'The setup command failed or timed out.' }
    'task-files'           = @{ Retry = $false; Summary = "The issue's Files: line is not usable." }
    'provider-auth'        = @{ Retry = $false; Summary = 'The model server refused the credential.' }
    'provider-unreachable' = @{ Retry = $false; Summary = 'The model server could not be reached.' }
    'context-overflow'     = @{ Retry = $false; Summary = 'The conversation outgrew the loaded context window.' }
    'worker-timeout'       = @{ Retry = $false; Summary = 'The worker ran past WorkerTimeoutSeconds and was killed.' }
    'worker-stalled'       = @{ Retry = $true;  Summary = 'The worker produced no output for WorkerStallSeconds and was killed.' }
    'worker-crash'         = @{ Retry = $true;  Summary = 'The worker exited abnormally.' }
    'turn-limit'           = @{ Retry = $true;  Summary = 'The worker used all its turns without finishing.' }
    'no-changes'           = @{ Retry = $true;  Summary = 'The worker finished without changing any file.' }
    'protected-path'       = @{ Retry = $true;  Summary = "The worker's diff touches a protected path." }
    'tests'                = @{ Retry = $true;  Summary = 'The worker changed files but the tests fail.' }
    'push'                 = @{ Retry = $false; Summary = 'git push failed.' }
    'pull-request'         = @{ Retry = $false; Summary = 'The branch was pushed but no PR could be opened.' }
    'error'                = @{ Retry = $false; Summary = 'LocalCoder itself failed unexpectedly.' }
}

function Test-LocalCoderRetryable {
    # Pure. An unknown category never retries.
    param([AllowEmptyString()][string]$Category)
    [bool]($script:FailureCategories.Contains($Category) -and $script:FailureCategories[$Category].Retry)
}

function New-LocalCoderFailure {
    param([Parameter(Mandatory)][string]$Category, [AllowEmptyString()][string]$Reason)
    if (-not $script:FailureCategories.Contains($Category)) { throw "Unknown failure category '$Category'." }
    [pscustomobject]@{ Category = $Category; Reason = $Reason }
}

function Get-LocalCoderFirstLine {
    # First non-empty line, trimmed to $Max characters. Pure.
    param([AllowEmptyString()][string]$Text, [int]$Max = 160)
    $line = @(($Text -replace "`r", '') -split "`n" | Where-Object { $_.Trim() -and $_ -notmatch '^\s*```' }) | Select-Object -First 1
    $line = "$line".Trim()
    if ($line.Length -gt $Max) { $line = $line.Substring(0, $Max - 3) + '...' }
    $line
}

function Format-LocalCoderAttemptHistory {
    # Markdown list of failed attempts, one line each. Pure.
    param([object[]]$History = @())
    @(@($History) | Where-Object { $_ } | ForEach-Object { "$($_.Attempt). ``$($_.Category)``: $(Get-LocalCoderFirstLine $_.Reason)" }) -join "`n"
}

function Format-LocalCoderBlockedComment {
    # The issue comment for a blocked task. Pure.
    param(
        [Parameter(Mandatory)][string]$Category,
        [AllowEmptyString()][string]$Reason,
        [object[]]$History = @(),
        [int]$MaxAttempts = 1,
        [string]$LogDir = '',
        [string]$Worktree = ''
    )
    $info = $script:FailureCategories[$Category]
    $summary = if ($info) { $info.Summary } else { '' }
    $attempts = @(@($History) | Where-Object { $_ }).Count
    $retryNote = if (-not $info) { '' }
        elseif (-not $info.Retry) { 'not retryable' }
        elseif ($attempts -ge $MaxAttempts) { "retryable; gave up after $attempts attempt(s)" }
        else { 'retryable; retries are off for this project' }
    $lines = @("LocalCoder blocked this task. **Failure category: ``$Category``**" + $(if ($retryNote) { " ($retryNote)" } else { '' }))
    if ($summary) { $lines += ''; $lines += $summary }
    $lines += ''; $lines += $Reason
    if ($attempts -gt 1) { $lines += ''; $lines += 'Attempts:'; $lines += (Format-LocalCoderAttemptHistory $History) }
    $lines += ''
    if ($LogDir) { $lines += "Logs (on the worker machine): ``$LogDir``" }
    if ($Worktree) { $lines += "Worktree left in place: ``$Worktree``" }
    ($lines -join "`n").TrimEnd()
}

function Add-LocalCoderRetryFeedback {
    # The prompt for a retry: the original prompt plus what went wrong. Pure.
    param(
        [Parameter(Mandatory)][string]$Prompt,
        [Parameter(Mandatory)][string]$Category,
        [AllowEmptyString()][string]$Reason,
        [bool]$KeptChanges = $false
    )
    $state = if ($KeptChanges) {
        'Your previous changes are still in the working tree and committed. Fix them; do not start over.'
    } else {
        'The working tree has been reset to the base branch. Start again from scratch.'
    }
    @"
$Prompt

---
PREVIOUS ATTEMPT FAILED ($Category). This is your second and last attempt.

$Reason

$state
"@
}
