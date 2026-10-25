# LM Studio. Guarantee: 'resident'.
#
# Readiness reads LM Studio's native REST API, which sits at the HOST ROOT, not
# under the OpenAI-compatible /v1 shim (that shim lists downloaded models
# regardless of residency, so it cannot answer "is it loaded"):
#
#   GET <root>/api/v1/models   models[].key, loaded_instances[] (empty = not
#                              loaded), loaded_instances[].config.context_length
#   GET <root>/api/v0/models   fallback: data[].id, state loaded|not-loaded,
#                              loaded_context_length
#
# Both are GETs that report state; neither loads anything. If neither answers,
# the check fails - it does not drop to /v1/models, which would silently weaken
# the guarantee to 'listed'.
#
# The driver talks to <BaseUrl> (normally http://localhost:1234/v1) as an
# OpenAI-compatible endpoint.

function Get-LocalCoderLmStudioRoot {
    # Host root from the configured BaseUrl: strips a trailing /v1 (the shim)
    # or /api/v0|/api/v1, and any trailing slash. Pure.
    param([Parameter(Mandatory)][string]$BaseUrl)
    $u = $BaseUrl.Trim().TrimEnd('/')
    $u = $u -replace '/api/v[01]$', ''
    $u = $u -replace '/v1$', ''
    $u.TrimEnd('/')
}

function ConvertFrom-LocalCoderLmStudioModels {
    # Normalises a /api/v1 or /api/v0 models response to
    #   @{ Key; Aliases; Loaded; LoadedContext; Type }
    # Pure. LoadedContext is the SMALLEST context across loaded instances: if
    # LM Studio routes a request to any of them, that one must fit.
    param([Parameter(Mandatory)]$Body, [Parameter(Mandatory)][ValidateSet('v1', 'v0')][string]$Api)
    $out = @()
    if ($Api -eq 'v1') {
        foreach ($m in @($Body.models)) {
            if ($null -eq $m) { continue }
            $inst = @($m.loaded_instances | Where-Object { $null -ne $_ })
            $ctx = $null
            foreach ($i in $inst) {
                $c = $null
                if ($i.config -and $i.config.context_length) { $c = [long]$i.config.context_length }
                if ($null -ne $c -and ($null -eq $ctx -or $c -lt $ctx)) { $ctx = $c }
            }
            $aliases = @($m.key) + @($m.variants) + @($m.selected_variant) + @($inst | ForEach-Object { $_.id })
            $out += [pscustomobject]@{
                Key           = "$($m.key)"
                Aliases       = @($aliases | Where-Object { $_ } | ForEach-Object { "$_" } | Select-Object -Unique)
                Loaded        = ($inst.Count -gt 0)
                LoadedContext = $ctx
                Type          = "$($m.type)"
            }
        }
    } else {
        foreach ($m in @($Body.data)) {
            if ($null -eq $m) { continue }
            $loaded = ("$($m.state)" -eq 'loaded')
            $ctx = $null
            if ($loaded -and $m.loaded_context_length) { $ctx = [long]$m.loaded_context_length }
            $out += [pscustomobject]@{
                Key           = "$($m.id)"
                Aliases       = @("$($m.id)")
                Loaded        = $loaded
                LoadedContext = $ctx
                Type          = "$($m.type)"
            }
        }
    }
    $out
}

function Get-LocalCoderLmStudioVerdict {
    # Decides readiness from normalised models. Pure: no network.
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()]$Models,
        [Parameter(Mandatory)][string]$Model,
        $Declared,
        [string]$Route = ''
    )
    $me = @($Models | Where-Object { $_.Aliases -contains $Model }) | Select-Object -First 1
    $others = @($Models | Where-Object { $_.Loaded -and $_ -ne $me } | ForEach-Object { $_.Key })

    if (-not $me) {
        $known = @($Models | Where-Object { $_.Type -ne 'embedding' } | ForEach-Object { $_.Key })
        return New-LocalCoderReadiness -Ok $false -Guarantee resident -Route $Route -Declared $Declared -OtherModels $others `
            -Reason "'$Model' is not a model LM Studio knows about. It lists: $($known -join ', ')"
    }
    if (-not $me.Loaded) {
        return New-LocalCoderReadiness -Ok $false -Guarantee resident -Route $Route -Declared $Declared -OtherModels $others -NotLoaded $true `
            -Reason "'$Model' is not loaded. Load it in LM Studio; LocalCoder never loads a model."
    }
    $cmp = Compare-LocalCoderContextWindow -Declared $Declared -Loaded $me.LoadedContext -Model "'$Model'"
    $ok = ($cmp.Status -eq 'ok')
    $reason = if ($ok) { '' } else { $cmp.Message }
    New-LocalCoderReadiness -Ok $ok -Guarantee resident -Route $Route -LoadedContext $me.LoadedContext -Declared $Declared `
        -ContextCheck $cmp.Status -OtherModels $others -Reason $reason
}

$lmStudioTest = {
    param($ProviderConfig, $ApiKey)
    $root = Get-LocalCoderLmStudioRoot $ProviderConfig['BaseUrl']
    $headers = Get-LocalCoderAuthHeader $ApiKey
    $tried = @()
    foreach ($api in 'v1', 'v0') {
        $uri = "$root/api/$api/models"
        $r = Invoke-LocalCoderHttpGet -Uri $uri -Headers $headers
        $refusal = Get-LocalCoderAuthRefusal -Status $r.Status -ApiKey $ApiKey
        if ($refusal) {
            # The server is up and guarding its API; the other route would say the same.
            return New-LocalCoderReadiness -Ok $false -Guarantee resident -Route "GET $uri" -Declared $ProviderConfig['ContextWindow'] `
                -Reason "LM Studio refused GET $uri ($refusal)."
        }
        $field = if ($api -eq 'v1') { 'models' } else { 'data' }
        if ($r.Ok -and $r.Body -and ($r.Body.PSObject.Properties.Name -contains $field)) {
            $models = @(ConvertFrom-LocalCoderLmStudioModels -Body $r.Body -Api $api)
            return Get-LocalCoderLmStudioVerdict -Models $models -Model $ProviderConfig['Model'] -Declared $ProviderConfig['ContextWindow'] -Route "GET $uri"
        }
        $why = if ($r.Error) { $r.Error } else { 'unexpected response shape' }
        $tried += "$uri ($why)"
    }
    New-LocalCoderReadiness -Ok $false -Guarantee resident -Declared $ProviderConfig['ContextWindow'] `
        -Reason ("LM Studio's REST API did not answer: " + ($tried -join '; ') + ". Start LM Studio, then Developer -> Start Server.")
}

Register-LocalCoderProvider -Kind 'lmstudio' -Guarantee 'resident' -Test $lmStudioTest `
    -AiderModel { param($ProviderConfig) "openai/$($ProviderConfig['Model'])" } `
    -DriverEnv { param($ProviderConfig, $ApiKey) @{ OPENAI_API_BASE = $ProviderConfig['BaseUrl']; OPENAI_API_KEY = $ApiKey } } `
    -GooseEnv { param($ProviderConfig, $ApiKey) @{ GOOSE_PROVIDER = 'lmstudio'; LMSTUDIO_HOST = (Get-LocalCoderLmStudioRoot $ProviderConfig['BaseUrl']); LMSTUDIO_API_KEY = $ApiKey } } `
    -Description 'LM Studio local server; read-only load state and loaded context via /api/v1/models'
