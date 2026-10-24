# Any OpenAI-compatible endpoint (a remote API, vLLM, llama.cpp server, Ollama's
# /v1 shim, ...). Guarantee: 'listed'.
#
# The OpenAI API has no read-only route that reports whether a model is loaded
# or with what context. The honest check is: GET <BaseUrl>/models answers and
# lists the configured model. That is what this does, and the readiness result
# says so. It never sends a completion to find out more (BEHAVIOR.md rule 1),
# and it reports the context-window check as unavailable, not passed (rule 2).
#
# A runtime that DOES expose a read-only status route deserves its own provider
# with Guarantee 'resident' (see PROVIDERS.md); verify the route from that
# runtime's documentation first.

function Get-LocalCoderOpenAIModelIds {
    # data[].id from a /models response. Pure.
    param($Body)
    @(@($Body.data) | Where-Object { $null -ne $_ -and $_.id } | ForEach-Object { "$($_.id)" })
}

function Get-LocalCoderListedVerdict {
    # Pure: no network.
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Ids, [Parameter(Mandatory)][string]$Model, $Declared, [string]$Route = '')
    $cmp = Compare-LocalCoderContextWindow -Declared $Declared -Loaded $null -Model "'$Model'"
    if ($Ids -notcontains $Model) {
        return New-LocalCoderReadiness -Ok $false -Guarantee listed -Route $Route -Declared $Declared -ContextCheck $cmp.Status `
            -Reason "'$Model' is not listed by the endpoint. It lists: $(($Ids | Select-Object -First 20) -join ', ')"
    }
    New-LocalCoderReadiness -Ok $true -Guarantee listed -Route $Route -Declared $Declared -ContextCheck $cmp.Status -Reason ''
}

$openAICompatibleTest = {
    param($ProviderConfig, $ApiKey)
    $base = "$($ProviderConfig['BaseUrl'])".TrimEnd('/')
    $uri = "$base/models"
    $r = Invoke-LocalCoderHttpGet -Uri $uri -Headers (Get-LocalCoderAuthHeader $ApiKey)
    if (-not $r.Ok) {
        $why = Get-LocalCoderAuthRefusal -Status $r.Status -ApiKey $ApiKey
        if (-not $why) { $why = $r.Error }
        return New-LocalCoderReadiness -Ok $false -Guarantee listed -Declared $ProviderConfig['ContextWindow'] `
            -Reason "The endpoint did not answer GET $uri ($why)."
    }
    if (-not ($r.Body -and ($r.Body.PSObject.Properties.Name -contains 'data'))) {
        return New-LocalCoderReadiness -Ok $false -Guarantee listed -Declared $ProviderConfig['ContextWindow'] `
            -Reason "GET $uri answered, but not with an OpenAI-style model list (no 'data')."
    }
    Get-LocalCoderListedVerdict -Ids (Get-LocalCoderOpenAIModelIds $r.Body) -Model $ProviderConfig['Model'] `
        -Declared $ProviderConfig['ContextWindow'] -Route "GET $uri"
}

Register-LocalCoderProvider -Kind 'openai-compatible' -Guarantee 'listed' -Test $openAICompatibleTest `
    -AiderModel { param($ProviderConfig) "openai/$($ProviderConfig['Model'])" } `
    -DriverEnv { param($ProviderConfig, $ApiKey) @{ OPENAI_API_BASE = $ProviderConfig['BaseUrl']; OPENAI_API_KEY = $ApiKey } } `
    -Description 'Any OpenAI-compatible endpoint; reachability and model listing only (GET /models)'
