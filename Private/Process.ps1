# Child processes (Aider, Goose, setup, tests) with a hard timeout (rule 7).
#
# Environment variables - the git safety settings and the provider credential -
# are set on the child's ProcessStartInfo only. They never touch this
# PowerShell session's environment, so a key cannot outlive the run or leak to
# anything else the user starts from this shell.

function Stop-LocalCoderProcessTree {
    param([Parameter(Mandatory)][int]$ProcessId)
    # Aider is a launcher shim around Python; Kill() alone would orphan the
    # interpreter that holds the HTTP connection. taskkill /T takes the tree.
    & taskkill.exe /T /F /PID $ProcessId 2>&1 | Out-Null
}

function Invoke-LocalCoderProcess {
    # Returns @{ ExitCode; TimedOut; Output; Seconds }. Output (stdout+stderr)
    # is also written to $LogPath. Stdin is closed so nothing can wait on it.
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory)][string]$WorkingDirectory,
        [Parameter(Mandatory)][int]$TimeoutSeconds,
        [string]$LogPath,
        [System.Collections.IDictionary]$Environment = @{}
    )
    $psi = New-LocalCoderStartInfo -FilePath $FilePath -Arguments $Arguments -WorkingDirectory $WorkingDirectory -Environment $Environment
    $utf8 = New-Object System.Text.UTF8Encoding($false)

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $proc = [System.Diagnostics.Process]::Start($psi)
    $proc.StandardInput.Close()
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()

    $timedOut = -not $proc.WaitForExit([int]([Math]::Min([long]$TimeoutSeconds * 1000, [int]::MaxValue)))
    if ($timedOut) {
        Stop-LocalCoderProcessTree -ProcessId $proc.Id
        [void]$proc.WaitForExit(15000)
    } else {
        $proc.WaitForExit()   # flushes the async readers
    }
    [void]$outTask.Wait(15000); [void]$errTask.Wait(15000)
    $out = ''
    if ($outTask.IsCompleted) { $out += $outTask.Result }
    if ($errTask.IsCompleted -and $errTask.Result) { $out += "`n--- stderr ---`n" + $errTask.Result }
    $code = if ($timedOut) { $null } else { $proc.ExitCode }
    $sw.Stop()

    if ($LogPath) {
        $head = "# $FilePath $($psi.Arguments)`n# cwd $WorkingDirectory`n# exit $code timedOut $timedOut after $([int]$sw.Elapsed.TotalSeconds)s`n"
        [IO.File]::WriteAllText($LogPath, $head + $out, $utf8)
    }
    [pscustomobject]@{ ExitCode = $code; TimedOut = $timedOut; Output = $out; Seconds = [int]$sw.Elapsed.TotalSeconds }
}

function New-LocalCoderStartInfo {
    # The ProcessStartInfo both runners use: no window, stdin/stdout/stderr
    # redirected as UTF-8, env vars set on the child only.
    param([string]$FilePath, [string[]]$Arguments, [string]$WorkingDirectory, [System.Collections.IDictionary]$Environment)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = (@($Arguments) | ForEach-Object { ConvertTo-LocalCoderArgument $_ }) -join ' '
    $psi.WorkingDirectory = $WorkingDirectory
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardOutputEncoding = $utf8
    $psi.StandardErrorEncoding = $utf8
    foreach ($k in $Environment.Keys) { $psi.EnvironmentVariables[$k] = [string]$Environment[$k] }
    $psi
}

function Invoke-LocalCoderStreamingProcess {
    # For a worker whose stdout shows progress as it works (Goose's events,
    # Aider's streamed reply). Output is read in chunks, so a partial line -
    # a model mid-sentence - counts as activity; complete lines go to $OnLine
    # as they arrive, on this thread, and everything is appended to $LogPath
    # as it arrives, so the log is readable mid-run. Watchdogs:
    #   hard timeout (rule 7)  $TimeoutSeconds in total
    #   stall                  no stdout for $StallSeconds: the worker is wedged
    #   abort                  $ShouldAbort returns a reason: the worker is
    #                          busy but going nowhere (a retry loop against a
    #                          server that is down)
    # $OnStart gets the child's process id; $OnTick and $ShouldAbort run about
    # once a second.
    # Returns @{ ExitCode; TimedOut; Stalled; Aborted (reason or ''); StdErr; Lines; Seconds }.
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory)][string]$WorkingDirectory,
        [Parameter(Mandatory)][int]$TimeoutSeconds,
        [Parameter(Mandatory)][int]$StallSeconds,
        [string]$LogPath,
        [System.Collections.IDictionary]$Environment = @{},
        [scriptblock]$OnStart,
        [scriptblock]$OnLine,
        [scriptblock]$OnTick,
        [scriptblock]$ShouldAbort
    )
    $psi = New-LocalCoderStartInfo -FilePath $FilePath -Arguments $Arguments -WorkingDirectory $WorkingDirectory -Environment $Environment
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $log = $null
    if ($LogPath) {
        $log = New-Object System.IO.StreamWriter($LogPath, $false, $utf8)
        $log.WriteLine("# $FilePath $($psi.Arguments)"); $log.WriteLine("# cwd $WorkingDirectory"); $log.Flush()
    }
    $emit = {
        param([string]$Text)
        foreach ($l in ($Text -split "`n")) {
            $lines++
            if ($OnLine) {
                try { & $OnLine $l.TrimEnd("`r") } catch { Write-Host "  warning: output handler failed: $($_.Exception.Message)" -ForegroundColor Yellow }
            }
        }
    }

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $timedOut = $false; $stalled = $false; $aborted = ''; $lines = 0
    $proc = [System.Diagnostics.Process]::Start($psi)
    try {
        $proc.StandardInput.Close()
        if ($OnStart) { & $OnStart $proc.Id }
        $errTask = $proc.StandardError.ReadToEndAsync()
        $buf = New-Object char[] 8192
        $partial = ''
        $pending = $proc.StandardOutput.ReadAsync($buf, 0, $buf.Length)
        $lastOutput = 0.0; $lastTick = 0.0
        while ($true) {
            if ($pending.Wait(1000)) {
                $n = $pending.Result
                if ($n -le 0) { break }
                $lastOutput = $sw.Elapsed.TotalSeconds
                $text = New-Object string($buf, 0, $n)
                if ($log) { $log.Write($text); $log.Flush() }
                $partial += $text
                $cut = $partial.LastIndexOf("`n")
                if ($cut -ge 0) {
                    $complete = $partial.Substring(0, $cut)
                    $partial = $partial.Substring($cut + 1)
                    . $emit $complete
                }
                $pending = $proc.StandardOutput.ReadAsync($buf, 0, $buf.Length)
            }
            $now = $sw.Elapsed.TotalSeconds
            if (($now - $lastTick) -ge 1) {
                $lastTick = $now
                if ($OnTick) {
                    try { & $OnTick } catch { Write-Host "  warning: heartbeat failed: $($_.Exception.Message)" -ForegroundColor Yellow }
                }
                if ($ShouldAbort) {
                    try { $aborted = "$(& $ShouldAbort)" } catch { Write-Host "  warning: abort check failed: $($_.Exception.Message)" -ForegroundColor Yellow }
                }
            }
            if ($now -ge $TimeoutSeconds) { $timedOut = $true }
            elseif (($now - $lastOutput) -ge $StallSeconds) { $stalled = $true }
            if ($timedOut -or $stalled -or $aborted) {
                Stop-LocalCoderProcessTree -ProcessId $proc.Id
                [void]$proc.WaitForExit(15000)
                break
            }
        }
        if ($partial) { . $emit $partial }
        $killed = $timedOut -or $stalled -or [bool]$aborted
        if (-not $killed) { $proc.WaitForExit() }
        [void]$errTask.Wait(15000)
        $stderr = if ($errTask.IsCompleted) { "$($errTask.Result)" } else { '' }
        $code = if ($killed) { $null } else { $proc.ExitCode }
        $sw.Stop()
        if ($log) {
            $log.WriteLine()
            if ($stderr) { $log.WriteLine('--- stderr ---'); $log.WriteLine($stderr) }
            if ($aborted) { $log.WriteLine("# aborted: $aborted") }
            $log.WriteLine("# exit $code timedOut $timedOut stalled $stalled after $([int]$sw.Elapsed.TotalSeconds)s")
        }
        [pscustomobject]@{ ExitCode = $code; TimedOut = $timedOut; Stalled = $stalled; Aborted = $aborted; StdErr = $stderr; Lines = $lines; Seconds = [int]$sw.Elapsed.TotalSeconds }
    } finally {
        if ($log) { $log.Dispose() }
        if (-not $proc.HasExited) { Stop-LocalCoderProcessTree -ProcessId $proc.Id }
    }
}

function ConvertTo-LocalCoderArgument {
    # Quotes one argument for the Windows command line (CommandLineToArgvW
    # rules). Pure.
    param([AllowEmptyString()][string]$Value)
    if ($Value -ne '' -and $Value -notmatch '[\s"]') { return $Value }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $bs = 0
    foreach ($ch in $Value.ToCharArray()) {
        if ($ch -eq '\') { $bs++; continue }
        if ($ch -eq '"') { [void]$sb.Append('\' * ($bs * 2 + 1)); [void]$sb.Append('"'); $bs = 0; continue }
        if ($bs) { [void]$sb.Append('\' * $bs); $bs = 0 }
        [void]$sb.Append($ch)
    }
    if ($bs) { [void]$sb.Append('\' * ($bs * 2)) }
    [void]$sb.Append('"')
    $sb.ToString()
}

function Get-LocalCoderShellExe {
    # The PowerShell that is running us: setup and test commands run under the
    # same edition the user chose, as a child process so the timeout can kill it.
    (Get-Process -Id $PID).Path
}

function Invoke-LocalCoderShellCommand {
    # Runs a project's setup or test command (a PowerShell command line) in
    # $Path. The exit status is the last command's: a native command's exit
    # code, or 1 if a PowerShell command failed.
    param(
        [Parameter(Mandatory)][string]$Command,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][int]$TimeoutSeconds,
        [string]$LogPath
    )
    $script = "`$ErrorActionPreference = 'Continue'`n$Command`n`$__ok = `$?; `$__c = `$LASTEXITCODE`nif (-not `$__ok) { if (`$__c) { exit `$__c } else { exit 1 } }`nexit 0"
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
    Invoke-LocalCoderProcess -FilePath (Get-LocalCoderShellExe) -Arguments @('-NoProfile', '-NonInteractive', '-EncodedCommand', $enc) `
        -WorkingDirectory $Path -TimeoutSeconds $TimeoutSeconds -LogPath $LogPath -Environment (Get-LocalCoderChildGitEnv)
}
