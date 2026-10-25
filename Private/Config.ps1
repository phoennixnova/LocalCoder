# One config file per project: <state>\project.psd1. It is a PowerShell data
# file, read with Import-PowerShellDataFile, so it can carry comments and can
# never execute code.

$script:ConfigDefaults = [ordered]@{
    SchemaVersion        = 1
    BaseBranch           = 'main'
    BranchPrefix         = 'localcoder/task-'
    SetupCommand         = ''
    SetupTimeoutSeconds  = 900
    TestCommand          = ''
    TestTimeoutSeconds   = 1800
    WorkerTimeoutSeconds = 1800
    WorkerStallSeconds   = 600      # no worker output for this long = stalled, killed
    WorkerRetries        = 1        # extra attempts after a retryable failure (0 or 1)
    Worker               = 'aider'  # 'aider' | 'goose'
    PollSeconds          = 30
    AutoDelegate         = $false   # Claude may hand tasks to the local model unasked
    ProtectedPaths       = @('.gitignore', '.gitattributes')
    ContextFiles         = @('conventions.md')
    Labels               = [ordered]@{
        Queued  = 'agent:queued'
        Claimed = 'agent:claimed'
        Review  = 'agent:review'
        Blocked = 'agent:blocked'
    }
    Provider             = [ordered]@{
        Kind            = 'lmstudio'
        BaseUrl         = 'http://localhost:1234/v1'
        Model           = ''
        ContextWindow   = 65536
        MaxOutputTokens = 8192
        Credential      = [ordered]@{ Source = 'none' }
    }
    Aider                = [ordered]@{
        Exe        = 'aider'
        EditFormat = 'diff'
        MapTokens  = 1024
        ExtraArgs  = @()
    }
    Goose                = [ordered]@{
        Exe        = 'goose'
        MaxTurns   = 50
        Extensions = @('developer')
        ExtraArgs  = @()
    }
}

$script:WorkerKinds = @('aider', 'goose')

$script:RequiredConfigKeys = @('RepoRoot', 'TestCommand', 'Provider')

# Strings that look like a credential. Config stores where a secret is, never
# the secret, and loading refuses a file that appears to hold one.
$script:SecretPatterns = @(
    '^sk-[A-Za-z0-9_\-]{16,}'          # OpenAI-style
    '^sk-ant-'                          # Anthropic
    '^gh[pousr]_[A-Za-z0-9]{20,}'       # GitHub tokens
    '^github_pat_'                      # GitHub fine-grained
    '^AKIA[0-9A-Z]{16}$'                # AWS access key id
    '^xox[abpr]-'                       # Slack
    '^eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.'  # JWT
    '-----BEGIN [A-Z ]*PRIVATE KEY-----'
)
$script:SecretKeyNames = @('ApiKey', 'Key', 'Token', 'Secret', 'Password', 'AccessToken', 'Bearer')

function Merge-LocalCoderHashtable {
    # Deep-merge $Override onto a copy of $Base. Arrays are replaced, not merged.
    param($Base, $Override)
    # Nested tables and arrays are copied, so callers can never mutate $Base
    # (the module defaults) through the result.
    $out = [ordered]@{}
    foreach ($k in $Base.Keys) {
        $v = $Base[$k]
        if ($v -is [System.Collections.IDictionary]) { $out[$k] = Merge-LocalCoderHashtable $v $null }
        elseif ($v -is [array]) { $out[$k] = @($v | ForEach-Object { $_ }) }
        else { $out[$k] = $v }
    }
    if ($null -eq $Override) { return $out }
    foreach ($k in $Override.Keys) {
        $b = $out[$k]; $o = $Override[$k]
        if (($b -is [System.Collections.IDictionary]) -and ($o -is [System.Collections.IDictionary])) {
            $out[$k] = Merge-LocalCoderHashtable $b $o
        } else {
            $out[$k] = $o
        }
    }
    $out
}

function Find-LocalCoderSecretInConfig {
    # Walks a config tree and returns the dotted paths of values that look like
    # a stored credential. Pure.
    param($Node, [string]$Path = '')
    $hits = @()
    if ($Node -is [System.Collections.IDictionary]) {
        foreach ($k in $Node.Keys) {
            $p = if ($Path) { "$Path.$k" } else { "$k" }
            $v = $Node[$k]
            if (($script:SecretKeyNames -contains "$k") -and ($v -is [string]) -and $v) {
                $hits += $p
                continue
            }
            $hits += @(Find-LocalCoderSecretInConfig -Node $v -Path $p)
        }
    } elseif (($Node -is [array]) -or ($Node -is [System.Collections.IList])) {
        $i = 0
        foreach ($v in $Node) { $hits += @(Find-LocalCoderSecretInConfig -Node $v -Path "$Path[$i]"); $i++ }
    } elseif ($Node -is [string]) {
        foreach ($pat in $script:SecretPatterns) {
            if ($Node -match $pat) { $hits += $Path; break }
        }
    }
    @($hits)
}

function Test-LocalCoderConfig {
    # Returns a list of human-readable problems; empty means valid. Pure: does
    # not touch the filesystem or network.
    param([Parameter(Mandatory)]$Config)
    $errs = New-Object System.Collections.Generic.List[string]

    foreach ($k in $script:RequiredConfigKeys) {
        if (-not $Config.Contains($k) -or ($null -eq $Config[$k]) -or ("$($Config[$k])" -eq '')) {
            $errs.Add("missing required setting '$k'")
        }
    }

    if ($Config.Contains('AutoDelegate') -and -not ($Config['AutoDelegate'] -is [bool])) {
        $errs.Add("'AutoDelegate' must be `$true or `$false")
    }

    foreach ($k in 'SetupTimeoutSeconds', 'TestTimeoutSeconds', 'WorkerTimeoutSeconds', 'WorkerStallSeconds', 'PollSeconds') {
        $v = $Config[$k]
        if (-not ($v -is [int] -or $v -is [long]) -or $v -le 0) { $errs.Add("'$k' must be a positive integer (got '$v')") }
    }
    $wr = $Config['WorkerRetries']
    if (-not ($wr -is [int] -or $wr -is [long]) -or $wr -lt 0 -or $wr -gt 1) { $errs.Add("'WorkerRetries' must be 0 or 1 (got '$wr')") }
    if ($script:WorkerKinds -notcontains "$($Config['Worker'])") {
        $errs.Add("'Worker' '$($Config['Worker'])' is not supported. Use one of: $($script:WorkerKinds -join ', ')")
    }
    $g = $Config['Goose']
    if ($g -is [System.Collections.IDictionary]) {
        $mt = $g['MaxTurns']
        if (-not ($mt -is [int] -or $mt -is [long]) -or $mt -le 0) { $errs.Add("'Goose.MaxTurns' must be a positive integer (got '$mt')") }
        if (-not $g['Exe']) { $errs.Add("'Goose.Exe' must name the goose executable") }
        foreach ($e in @($g['Extensions'])) {
            if (-not ($e -is [string]) -or $e -notmatch '^[A-Za-z0-9_\-]+$') { $errs.Add("'Goose.Extensions' entries must be builtin extension names (got '$e')"); break }
        }
    } elseif ($Config.Contains('Goose')) {
        $errs.Add("'Goose' must be a table")
    }

    foreach ($k in 'BaseBranch', 'BranchPrefix') {
        if (-not ($Config[$k] -is [string]) -or -not $Config[$k]) { $errs.Add("'$k' must be a non-empty string") }
    }
    if ($Config['BranchPrefix'] -and $Config['BranchPrefix'] -match '\s') { $errs.Add("'BranchPrefix' must not contain whitespace") }

    foreach ($k in 'ProtectedPaths', 'ContextFiles') {
        foreach ($v in @($Config[$k])) {
            if ($null -ne $v -and -not ($v -is [string])) { $errs.Add("'$k' entries must be strings") ; break }
        }
    }

    $labels = $Config['Labels']
    if (-not ($labels -is [System.Collections.IDictionary])) {
        $errs.Add("'Labels' must be a table with Queued, Claimed, Review, Blocked")
    } else {
        foreach ($k in 'Queued', 'Claimed', 'Review', 'Blocked') {
            if (-not $labels[$k]) { $errs.Add("'Labels.$k' is missing") }
        }
        $vals = @($labels.Values)
        if (@($vals | Sort-Object -Unique).Count -ne $vals.Count) { $errs.Add("'Labels' values must be distinct") }
    }

    $p = $Config['Provider']
    if ($p -is [System.Collections.IDictionary]) {
        if (-not $p['Kind']) { $errs.Add("'Provider.Kind' is missing") }
        elseif (-not (Test-LocalCoderProviderKind $p['Kind'])) {
            $errs.Add("'Provider.Kind' '$($p['Kind'])' is not a known provider. Known: $((Get-LocalCoderProviderKinds) -join ', ')")
        }
        if (-not $p['BaseUrl'] -or ($p['BaseUrl'] -notmatch '^https?://')) { $errs.Add("'Provider.BaseUrl' must be an http(s) URL") }
        if (-not $p['Model']) { $errs.Add("'Provider.Model' is missing") }
        $cw = $p['ContextWindow']
        if (-not ($cw -is [int] -or $cw -is [long]) -or $cw -le 0) { $errs.Add("'Provider.ContextWindow' must be a positive integer") }
        foreach ($e in @(Test-LocalCoderCredentialSpec $p['Credential'])) { $errs.Add($e) }
    } elseif ($Config.Contains('Provider')) {
        $errs.Add("'Provider' must be a table")
    }

    foreach ($hit in @(Find-LocalCoderSecretInConfig -Node $Config)) {
        $errs.Add("'$hit' looks like a stored credential. Config holds where a secret is (an env var name or credential-store target), never the secret.")
    }

    @($errs)
}

function Read-LocalCoderConfig {
    # Loads a project.psd1, merges defaults, validates. Throws listing every
    # problem at once.
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { throw "No project config at $Path" }
    $raw = Import-PowerShellDataFile -LiteralPath $Path
    $cfg = Merge-LocalCoderHashtable $script:ConfigDefaults $raw
    $errs = @(Test-LocalCoderConfig -Config $cfg)
    if ($errs.Count -gt 0) {
        throw ("Invalid project config $Path`n  - " + ($errs -join "`n  - "))
    }
    $cfg
}

function ConvertTo-LocalCoderPsd1 {
    # Serialises a config tree to PowerShell data-file text. Supports the value
    # types config uses: tables, arrays, strings, integers, booleans.
    param($Value, [int]$Indent = 0)
    $pad = ' ' * $Indent
    if ($null -eq $Value) { return '$null' }
    if ($Value -is [bool]) { if ($Value) { return '$true' } else { return '$false' } }
    if ($Value -is [int] -or $Value -is [long]) { return "$Value" }
    if ($Value -is [string]) { return "'" + ($Value -replace "'", "''") + "'" }
    if ($Value -is [System.Collections.IDictionary]) {
        $lines = @('@{')
        foreach ($k in $Value.Keys) {
            $lines += "$pad    $k = " + (ConvertTo-LocalCoderPsd1 -Value $Value[$k] -Indent ($Indent + 4))
        }
        $lines += "$pad}"
        return ($lines -join "`r`n")
    }
    if ($Value -is [array] -or $Value -is [System.Collections.IList]) {
        $items = @($Value | ForEach-Object { ConvertTo-LocalCoderPsd1 -Value $_ -Indent ($Indent + 4) })
        return '@(' + ($items -join ', ') + ')'
    }
    throw "ConvertTo-LocalCoderPsd1: unsupported value type $($Value.GetType().FullName)"
}
