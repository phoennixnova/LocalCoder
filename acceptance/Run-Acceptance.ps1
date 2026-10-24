<#
.SYNOPSIS
Runs the acceptance table offline against a throwaway repo.

.DESCRIPTION
Builds a scratch repo (trivial Python file and test) with a local bare origin,
registers it, and drives LocalCoder against:
  - fake_server.py: LM Studio status routes + an OpenAI-compatible endpoint
    that returns a canned Aider edit (real Aider runs against it)
  - gh-stub.cmd: an offline GitHub CLI
Nothing here needs a GPU, the network, or GitHub.

With -RealLmStudio it also runs the two readiness checks against the real LM
Studio at localhost:1234, read-only (GET /api/v1/models only), and confirms the
load state is unchanged afterwards.

Exit code = number of failed checks.

.EXAMPLE
pwsh -NoProfile -File .\acceptance\Run-Acceptance.ps1 -Recreate -RealLmStudio
#>
param(
    [string]$Scratch = 'X:\dev\localcoder-scratch',
    [switch]$Recreate,
    [switch]$RealLmStudio,
    [int]$Port = 18234
)
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
Import-Module (Join-Path $here '..\LocalCoder.psd1') -Force
$mod = Get-Module LocalCoder

$work = Join-Path ([IO.Path]::GetTempPath()) ("localcoder-accept-" + [guid]::NewGuid().ToString('n').Substring(0, 8))
New-Item -ItemType Directory -Force $work | Out-Null
$env:LOCALCODER_HOME = Join-Path $work 'home'
$env:LOCALCODER_GH = Join-Path $here 'gh-stub.cmd'
$env:LOCALCODER_GH_STATE = Join-Path $work 'gh.json'
$env:LOCALCODER_GH_ORIGIN = "$Scratch.git"
$reqLog = Join-Path $work 'requests.jsonl'

$results = New-Object System.Collections.Generic.List[object]
function Check([string]$Name, [string]$Expected, [bool]$Pass, [string]$Detail = '') {
    $results.Add([pscustomobject]@{ Result = $(if ($Pass) { 'PASS' } else { 'FAIL' }); Check = $Name; Expected = $Expected; Detail = $Detail })
    Write-Host ("[{0}] {1}  {2}" -f $(if ($Pass) { 'PASS' } else { 'FAIL' }), $Name, $Detail) -ForegroundColor $(if ($Pass) { 'Green' } else { 'Red' })
}
function G {
    # Harness-side git (setting up the scratch repo). Stderr is dropped, not
    # thrown: under 5.1 a native stderr line is an error record.
    $ErrorActionPreference = 'Continue'
    @() | & git -c gc.auto=0 -c maintenance.auto=false @args 2>&1 | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }
}
function Get-Requests { if (Test-Path $reqLog) { @(Get-Content $reqLog | ForEach-Object { $_ | ConvertFrom-Json }) } else { @() } }
function Get-GhCalls { $f = "$($env:LOCALCODER_GH_STATE).calls.jsonl"; if (Test-Path $f) { @(Get-Content $f | ForEach-Object { , @($_ | ConvertFrom-Json) }) } else { @() } }
function Get-GhState { Get-Content $env:LOCALCODER_GH_STATE -Raw | ConvertFrom-Json }
function Get-Snapshot {
    # Main checkout, excluding .git: every path with size and mtime, plus .gitignore bytes.
    $items = Get-ChildItem -LiteralPath $Scratch -Force -Recurse | Where-Object { $_.FullName -notmatch '\\\.git(\\|$)' }
    [pscustomobject]@{
        Tree      = ($items | Sort-Object FullName | ForEach-Object { "$($_.FullName.Substring($Scratch.Length))|$(if ($_.PSIsContainer) { 'd' } else { $_.Length })|$($_.LastWriteTimeUtc.Ticks)" }) -join "`n"
        GitIgnore = (Get-FileHash -LiteralPath "$Scratch\.gitignore" -Algorithm SHA256).Hash
        Status    = (G -C $Scratch status --porcelain --ignored --untracked-files=all) -join "`n"
    }
}
$script:fake = $null
function Start-Fake([string]$State, [string]$Edit = 'normal', [string]$ApiKey = '') {
    Stop-Fake
    if (Test-Path $reqLog) { Remove-Item $reqLog }
    $fakeArgs = @('-I', "`"$here\fake_server.py`"", '--port', $Port, '--model', 'qwen/test', '--state', $State, '--edit', $Edit, '--log', "`"$reqLog`"")
    if ($ApiKey) { $fakeArgs += @('--api-key', $ApiKey) }
    $script:fake = Start-Process python -ArgumentList $fakeArgs -PassThru -WindowStyle Hidden
    $probeHeaders = if ($ApiKey) { @{ Authorization = "Bearer $ApiKey" } } else { @{} }
    for ($i = 0; $i -lt 50; $i++) {
        try { Invoke-WebRequest "http://127.0.0.1:$Port/v1/models" -Headers $probeHeaders -UseBasicParsing -TimeoutSec 2 | Out-Null; break } catch { Start-Sleep -Milliseconds 200 }
    }
    Remove-Item $reqLog -ErrorAction SilentlyContinue   # drop the readiness probe above
}
function Stop-Fake { if ($script:fake -and -not $script:fake.HasExited) { & taskkill.exe /T /F /PID $script:fake.Id 2>&1 | Out-Null } }
function Remove-TaskArtifacts([int]$N) {
    $wt = "$Scratch.worktrees\task-$N"
    if (Test-Path $wt) { G -C $Scratch worktree remove --force $wt | Out-Null }
    G -C $Scratch worktree prune | Out-Null
    G -C $Scratch branch -D "localcoder/task-$N" | Out-Null
    G -C $Scratch push -q origin --delete "localcoder/task-$N" | Out-Null
    if ((Test-Path "$Scratch.worktrees") -and -not (Get-ChildItem "$Scratch.worktrees" -Force)) { Remove-Item "$Scratch.worktrees" }
}
function Capture([scriptblock]$Block) { $o = (& $Block 6>&1 | Out-String); [pscustomobject]@{ Out = $o; Code = $global:LASTEXITCODE } }

try {
    # ---------------------------------------------------------------- scratch repo
    foreach ($p in $Scratch, "$Scratch.git", "$Scratch.worktrees") {
        if (Test-Path $p) {
            if (-not $Recreate) { throw "$p exists. Pass -Recreate to delete and rebuild the scratch repo." }
            Remove-Item -LiteralPath $p -Recurse -Force
        }
    }
    G init -q --bare "$Scratch.git" | Out-Null
    G -C "$Scratch.git" symbolic-ref HEAD refs/heads/main | Out-Null
    G init -q -b main $Scratch | Out-Null
    G -C $Scratch config user.name 'acceptance' | Out-Null
    G -C $Scratch config user.email 'acceptance@example.invalid' | Out-Null
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::WriteAllText("$Scratch\calc.py", "def add(a, b):`n    return a + b`n", $utf8)
    [IO.File]::WriteAllText("$Scratch\test_calc.py", "from calc import add`n`n`ndef test_add():`n    assert add(2, 3) == 5`n", $utf8)
    [IO.File]::WriteAllText("$Scratch\.gitignore", "__pycache__/`n.pytest_cache/`n", $utf8)   # deliberately no .aider*
    G -C $Scratch add -A | Out-Null
    G -C $Scratch commit -q -m 'Initial scratch project' | Out-Null
    G -C $Scratch remote add origin "$Scratch.git" | Out-Null
    G -C $Scratch push -q -u origin main | Out-Null
    $pristine = Get-Snapshot

    Register-LocalCoderProject -RepoRoot $Scratch -TestCommand 'python -m pytest -q' -Model 'qwen/test' `
        -BaseUrl "http://127.0.0.1:$Port/v1" -ContextWindow 32768 -GitHubRepo 'stub/repo' 6>&1 | Out-Null
    $afterRegister = Get-Snapshot
    Check 'register writes nothing into the repo' 'tree, .gitignore, status identical' `
        ($afterRegister.Tree -eq $pristine.Tree -and $afterRegister.GitIgnore -eq $pristine.GitIgnore -and $afterRegister.Status -eq $pristine.Status)
    Set-Location $Scratch
    New-LocalCoderTask -Title 'Add subtract()' -Body 'Add subtract(a, b) to calc.py with a test.' -Files calc.py, test_calc.py 6>&1 | Out-Null

    # ---------------------------------------------------------------- 1. model unloaded
    Start-Fake 'unloaded'
    $ghBefore = @(Get-GhCalls).Count
    $r = Capture { Invoke-LocalCoderTask }
    $edits = @(Get-GhCalls | Select-Object -Skip $ghBefore | Where-Object { $_[0] -eq 'issue' -and $_[1] -ne 'list' -and $_[1] -ne 'view' })
    $posts = @(Get-Requests | Where-Object method -eq 'POST')
    $branch = [bool](G -C $Scratch branch --list 'localcoder/task-1')
    $still = (Invoke-RestMethod "http://127.0.0.1:$Port/api/v1/models").models[0].loaded_instances.Count -eq 0
    Check 'model unloaded, server running' 'exit 3, nothing claimed, still unloaded' `
        ($r.Code -eq 3 -and $edits.Count -eq 0 -and -not $branch -and -not (Test-Path "$Scratch.worktrees") -and $posts.Count -eq 0 -and $still) `
        "exit $($r.Code); issue edits $($edits.Count); branch $branch; POSTs $($posts.Count)"

    # ---------------------------------------------------------------- 2. smaller context
    Start-Fake 'loaded:4096'
    $r = Capture { Test-LocalCoderModel }
    Check 'loaded with a smaller context than declared' 'refuses naming both numbers' `
        ($r.Code -eq 3 -and $r.Out -match '4096' -and $r.Out -match '32768' -and @(Get-Requests | Where-Object method -eq 'POST').Count -eq 0) "exit $($r.Code)"

    # ---------------------------------------------------------------- 3. no status route
    Start-Fake 'none'
    Register-LocalCoderProject -RepoRoot $Scratch -ProviderKind 'openai-compatible' -SkipLabels 6>&1 | Out-Null
    $r = Capture { Test-LocalCoderModel }
    $reqs = @(Get-Requests)
    Check 'provider with no read-only status route' 'states the LISTED guarantee; no completion sent' `
        ($r.Code -eq 0 -and $r.Out -match 'LISTED ONLY' -and $r.Out -match 'UNAVAILABLE' -and @($reqs | Where-Object method -eq 'POST').Count -eq 0) `
        "exit $($r.Code); requests: $(($reqs | ForEach-Object { "$($_.method) $($_.path)" }) -join ', ')"
    Register-LocalCoderProject -RepoRoot $Scratch -ProviderKind 'lmstudio' -SkipLabels 6>&1 | Out-Null
    Remove-Item $reqLog -ErrorAction SilentlyContinue
    $r = Capture { Test-LocalCoderModel }
    $reqs = @(Get-Requests)
    Check 'lmstudio kind against a server without /api routes' 'not ready; no fallback to /v1/models, no completion' `
        ($r.Code -eq 3 -and @($reqs | Where-Object { $_.method -eq 'POST' -or $_.path -eq '/v1/models' }).Count -eq 0) `
        "exit $($r.Code); requests: $(($reqs | ForEach-Object { "$($_.method) $($_.path)" }) -join ', ')"

    # ---------------------------------------------------------------- 5. supervisor, model down
    Start-Fake 'unloaded'
    $ghBefore = @(Get-GhCalls).Count
    $r = Capture { Watch-LocalCoderQueue -MaxPolls 4 -PollSeconds 1 }
    $down = ([regex]::Matches($r.Out, 'waiting on the model')).Count
    $reason = ([regex]::Matches($r.Out, 'is not loaded')).Count
    $ghNew = @(Get-GhCalls | Select-Object -Skip $ghBefore)
    $polls = @(Get-Requests | Where-Object path -eq '/api/v1/models').Count
    Check 'supervisor with the model down' 'claims nothing, reason printed once, keeps polling' `
        ($down -eq 1 -and $reason -eq 1 -and $ghNew.Count -eq 0 -and $polls -eq 4 -and -not [bool](G -C $Scratch branch --list 'localcoder/task-1')) `
        "down-lines $down; reason-lines $reason; gh calls $($ghNew.Count); model polls $polls"

    # ---------------------------------------------------------------- API key required, none configured
    $acceptKey = 'local-accept-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
    Start-Fake 'loaded:65536' -ApiKey $acceptKey
    $r = Capture { Test-LocalCoderModel }
    $reqs = @(Get-Requests)
    Check 'local server requires an API key, credential is none' 'not ready, says a key is required; no completion' `
        ($r.Code -eq 3 -and $r.Out -match 'requires an API key' -and @($reqs | Where-Object method -eq 'POST').Count -eq 0) `
        "exit $($r.Code); requests: $(($reqs | ForEach-Object { "$($_.method) $($_.path) $($_.auth)" }) -join ', ')"

    # ---------------------------------------------------------------- full run (keyed local server)
    $env:LOCALCODER_ACCEPT_KEY = $acceptKey
    Register-LocalCoderProject -RepoRoot $Scratch -CredentialEnv 'LOCALCODER_ACCEPT_KEY' -SkipLabels 6>&1 | Out-Null
    $cfgText = Get-Content -Raw (Join-Path (& $mod { param($r) Resolve-LocalCoderProject -Project $r } $Scratch).StateDir 'project.psd1')
    Check 'register with -CredentialEnv' 'config names the variable, never holds the key' `
        ($cfgText -match 'LOCALCODER_ACCEPT_KEY' -and $cfgText -notmatch [regex]::Escape($acceptKey))
    Start-Fake 'loaded:65536' -ApiKey $acceptKey
    $before = Get-Snapshot
    $r = Capture { Invoke-LocalCoderTask }
    $after = Get-Snapshot
    $reqs = @(Get-Requests)
    $unauth = @($reqs | Where-Object auth -ne 'ok')
    $keyPosts = @($reqs | Where-Object { $_.method -eq 'POST' -and $_.auth -eq 'ok' }).Count
    Check 'keyed local server: every request carries the key' 'checks and Aider completions all authenticated, key never printed' `
        ($reqs.Count -gt 0 -and $unauth.Count -eq 0 -and $keyPosts -gt 0 -and $r.Out -notmatch [regex]::Escape($acceptKey)) `
        "requests $($reqs.Count); unauthenticated $($unauth.Count); authenticated POSTs $keyPosts"
    $wt = "$Scratch.worktrees\task-1"
    $wtDirt = @(& $mod { param($p) Get-LocalCoderWorktreeDirt -Path $p } $wt)
    $wtGi = (G -C $wt diff --name-only origin/main...HEAD) -notcontains '.gitignore'
    $pr = @((Get-GhState).prs.PSObject.Properties.Value | Where-Object head -eq 'localcoder/task-1').Count -eq 1
    Check 'full run against the scratch repo' 'exit 0; repo clean, .gitignore byte-identical, no new untracked file' `
        ($r.Code -eq 0 -and $pr -and $after.Tree -eq $before.Tree -and $after.GitIgnore -eq $before.GitIgnore -and $after.Status -eq $before.Status -and $wtDirt.Count -eq 0 -and $wtGi) `
        "exit $($r.Code); PR $pr; main tree same $($after.Tree -eq $before.Tree); .gitignore same $($after.GitIgnore -eq $before.GitIgnore); status same $($after.Status -eq $before.Status); worktree dirt $($wtDirt.Count)"

    # ---------------------------------------------------------------- 4. conflict markers
    [IO.File]::AppendAllText("$wt\calc.py", "<<<<<<< HEAD`nx = 1`n=======`nx = 2`n>>>>>>> other`n", $utf8)
    G -C $wt commit -q -am 'resolved (not really)' | Out-Null
    $mover = Join-Path $work 'mover'
    G clone -q "$Scratch.git" $mover | Out-Null
    [IO.File]::WriteAllText("$mover\README.txt", "scratch`n", $utf8)
    G -C $mover add -A | Out-Null
    G -C $mover -c user.name=m -c user.email=m@example.invalid commit -q -m 'base moves' | Out-Null
    G -C $mover push -q origin main | Out-Null
    $headBefore = "$(G -C $wt rev-parse HEAD)"; $refBefore = "$(G -C $wt rev-parse origin/main)"
    $r = Capture { Merge-LocalCoderTask -Issue 1 }
    Check 'worktree holding <<<<<<< in a changed file' 'exit 4, nothing fetched or rebased' `
        ($r.Code -eq 4 -and "$(G -C $wt rev-parse HEAD)" -eq $headBefore -and "$(G -C $wt rev-parse origin/main)" -eq $refBefore) `
        "exit $($r.Code); HEAD same; origin/main not fetched"
    Remove-TaskArtifacts 1

    # ---------------------------------------------------------------- 6. protected path
    Start-Fake 'loaded:65536' 'protected'
    New-LocalCoderTask -Title 'Add subtract() (touches .gitignore)' -Body 'Add subtract.' -Files calc.py, test_calc.py, .gitignore 6>&1 | Out-Null
    $n = [int]((Get-GhState).issues.PSObject.Properties.Value | Where-Object { $_.labels -contains 'agent:queued' } | Select-Object -First 1).number
    $giBefore = (Get-FileHash "$Scratch\.gitignore").Hash
    $r = Capture { Invoke-LocalCoderTask -Issue $n }
    $issue = (Get-GhState).issues."$n"
    $testLog = Join-Path (Get-LocalCoderProject -Current).StateDir "logs\task-$n.test.log"
    Check 'a diff touching a protected path' 'rejected before tests run' `
        ($r.Code -eq 1 -and $issue.labels -contains 'agent:blocked' -and (($issue.comments -join "`n") -match 'protected path') -and -not (Test-Path $testLog) -and (Get-FileHash "$Scratch\.gitignore").Hash -eq $giBefore) `
        "exit $($r.Code); labels $($issue.labels -join ','); test log exists $(Test-Path $testLog)"
    Remove-TaskArtifacts $n

    # ---------------------------------------------------------------- 7. branch --list
    $viaModule = & $mod { param($r) Test-LocalCoderGitBranch -Repo $r -Branch 'localcoder/task-999' } $Scratch
    $naive = ((git -C $Scratch branch --list 'localcoder/task-999') -ne "")
    Check 'git branch --list for a branch that does not exist' 'treated as absent' (-not $viaModule) "module: $viaModule (the naive -ne `"`" test says: $naive)"

    # ---------------------------------------------------------------- unregister
    Set-Location $work
    $stateDir = (& $mod { param($r) Resolve-LocalCoderProject -Project $r } $Scratch).StateDir
    $r = Capture { Unregister-LocalCoderProject -Project $Scratch }
    $final = Get-Snapshot
    Check 'unregister' 'tool-side state gone, repo untouched' `
        ($r.Code -eq 0 -and -not (Test-Path $stateDir) -and $final.Tree -eq $pristine.Tree -and $final.GitIgnore -eq $pristine.GitIgnore -and $final.Status -eq $pristine.Status) `
        "exit $($r.Code); state exists $(Test-Path $stateDir); tree/.gitignore/status vs pristine: $($final.Tree -eq $pristine.Tree)/$($final.GitIgnore -eq $pristine.GitIgnore)/$($final.Status -eq $pristine.Status)"

    # ---------------------------------------------------------------- real LM Studio (read-only)
    if ($RealLmStudio) {
        $models = (Invoke-RestMethod 'http://localhost:1234/api/v1/models' -TimeoutSec 8).models | Where-Object type -eq 'llm'
        $state = { ((Invoke-RestMethod 'http://localhost:1234/api/v1/models' -TimeoutSec 8).models | ForEach-Object { "$($_.key)=$(@($_.loaded_instances).Count)" }) -join ';' }
        $unloaded = $models | Where-Object { @($_.loaded_instances).Count -eq 0 } | Select-Object -First 1
        $loaded = $models | Where-Object { @($_.loaded_instances).Count -gt 0 } | Select-Object -First 1
        $mk = { param($m, $ctx) [pscustomobject]@{ Config = @{ Provider = @{ Kind = 'lmstudio'; BaseUrl = 'http://localhost:1234/v1'; Model = $m; ContextWindow = $ctx; Credential = @{ Source = 'none' } } } } }
        if ($unloaded) {
            $s0 = & $state
            $rd = & $mod { param($p) Get-LocalCoderReadiness -Project $p } (& $mk $unloaded.key 32768)
            $s1 = & $state
            Check "REAL LM Studio: unloaded model ($($unloaded.key))" 'not ready, still unloaded afterwards' ((-not $rd.Ok) -and $rd.NotLoaded -and $s0 -eq $s1) $rd.Reason
        } else { Check 'REAL LM Studio: unloaded model' 'needs an unloaded model' $false 'every model is loaded' }
        if ($loaded) {
            $ctx = [long]$loaded.loaded_instances[0].config.context_length
            $s0 = & $state
            $rd = & $mod { param($p) Get-LocalCoderReadiness -Project $p } (& $mk $loaded.key ($ctx * 2))
            $s1 = & $state
            Check "REAL LM Studio: loaded $($loaded.key) at $ctx, declared $($ctx * 2)" 'refuses naming both numbers' ((-not $rd.Ok) -and $rd.Reason -match "$ctx" -and $rd.Reason -match "$($ctx * 2)" -and $s0 -eq $s1) $rd.Reason
        } else { Check 'REAL LM Studio: smaller context' 'needs a loaded model' $false 'no model is loaded' }
    }
} catch {
    Check 'harness' 'runs to completion' $false "$($_.Exception.Message) at $($_.InvocationInfo.PositionMessage)"
} finally {
    Stop-Fake
    Set-Location $here
}

Write-Host ''
$results | Format-Table -AutoSize -Wrap | Out-String -Width 220 | Write-Host
$failed = @($results | Where-Object Result -eq 'FAIL').Count
Write-Host "$($results.Count - $failed)/$($results.Count) passed. Work dir: $work" -ForegroundColor $(if ($failed) { 'Red' } else { 'Green' })
exit $failed
