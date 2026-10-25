# Provider registry. A provider is a plug-in under .\Providers that calls
# Register-LocalCoderProvider with:
#
#   Kind        config value, e.g. 'lmstudio'
#   Guarantee   what its readiness check can prove (see PROVIDERS.md):
#                 'resident' - read-only route reports load state and the
#                              loaded context; the no-load rule is enforceable
#                 'listed'   - only reachability and the model being listed;
#                              load state and context are unknown
#   Test        scriptblock param($ProviderConfig, $ApiKey) -> readiness object
#               (build it with New-LocalCoderReadiness). MUST be read-only: no
#               completion, no load request, nothing that can trigger a JIT load.
#   AiderModel  scriptblock param($ProviderConfig) -> model name for Aider
#   DriverEnv   scriptblock param($ProviderConfig, $ApiKey) -> hashtable of env
#               vars the driver needs, set in process for one run only
#   GooseEnv    optional scriptblock param($ProviderConfig, $ApiKey) -> hashtable
#               of env vars selecting and authenticating Goose's provider
#               (GOOSE_PROVIDER plus that provider's host/key variables). A
#               provider without one cannot run Worker = 'goose'.

$script:Providers = [ordered]@{}

function Register-LocalCoderProvider {
    param(
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][ValidateSet('resident', 'listed')][string]$Guarantee,
        [Parameter(Mandatory)][scriptblock]$Test,
        [Parameter(Mandatory)][scriptblock]$AiderModel,
        [Parameter(Mandatory)][scriptblock]$DriverEnv,
        [scriptblock]$GooseEnv,
        [string]$Description = ''
    )
    $script:Providers[$Kind] = [pscustomobject]@{
        Kind = $Kind; Guarantee = $Guarantee; Test = $Test
        AiderModel = $AiderModel; DriverEnv = $DriverEnv; GooseEnv = $GooseEnv; Description = $Description
    }
}

function Get-LocalCoderProviderKinds { @($script:Providers.Keys) }

function Test-LocalCoderProviderKind { param([string]$Kind) [bool]($Kind -and $script:Providers.Contains($Kind)) }

function Get-LocalCoderProvider {
    # Provider selection. Throws on an unknown kind rather than falling back to
    # anything, because a fallback would silently change the guarantee.
    param([Parameter(Mandatory)][string]$Kind)
    if (-not (Test-LocalCoderProviderKind $Kind)) {
        throw "Unknown provider kind '$Kind'. Known: $((Get-LocalCoderProviderKinds) -join ', ')"
    }
    $script:Providers[$Kind]
}

$script:GuaranteeText = @{
    resident = 'RESIDENT: load state and loaded context are read from the server itself, read-only; the no-load rule and the context check are both enforced.'
    listed   = 'LISTED ONLY: the endpoint answered and lists the model. Whether it is loaded, and with what context, is unknown; the first request may trigger a load, and context overflow cannot be ruled out.'
}

function New-LocalCoderReadiness {
    param(
        [Parameter(Mandatory)][bool]$Ok,
        [Parameter(Mandatory)][ValidateSet('resident', 'listed')][string]$Guarantee,
        [string]$Reason = '',
        [string]$Route = '',
        $LoadedContext = $null,
        $Declared = $null,
        [string]$ContextCheck = 'unavailable',
        [string[]]$OtherModels = @(),
        [bool]$NotLoaded = $false
    )
    [pscustomobject]@{
        Ok            = $Ok
        Guarantee     = $Guarantee
        GuaranteeText = $script:GuaranteeText[$Guarantee]
        Reason        = $Reason
        Route         = $Route
        LoadedContext = $LoadedContext
        Declared      = $Declared
        ContextCheck  = $ContextCheck
        OtherModels   = $OtherModels
        NotLoaded     = $NotLoaded
    }
}

function Compare-LocalCoderContextWindow {
    # Rule 2. The declared window is what the driver is told it may send; the
    # loaded window is what the server will accept. Pure.
    # Returns Status: 'ok' | 'too-small' | 'unavailable', and a Message that
    # names both numbers when it refuses.
    param($Declared, $Loaded, [string]$Model = 'the model')
    if ($null -eq $Loaded -or "$Loaded" -eq '') {
        return [pscustomobject]@{ Status = 'unavailable'; Message = "Loaded context for $Model could not be read; the context-window check is unavailable, not passed." }
    }
    if ($null -eq $Declared -or "$Declared" -eq '') {
        return [pscustomobject]@{ Status = 'unavailable'; Message = "No declared context window for $Model; nothing to compare the loaded $Loaded against." }
    }
    $d = [long]$Declared; $l = [long]$Loaded
    if ($l -lt $d) {
        return [pscustomobject]@{
            Status  = 'too-small'
            Message = "$Model is loaded with a context of $l tokens, but the config declares $d. The driver would send more than the server accepts and the overflow is silent. Reload the model with at least $d, or lower Provider.ContextWindow to $l."
        }
    }
    [pscustomobject]@{ Status = 'ok'; Message = "loaded context $l >= declared $d" }
}

function Get-LocalCoderReadiness {
    # Runs the provider's read-only check for a project. Never throws for a
    # down server: returns Ok=$false with the reason.
    param([Parameter(Mandatory)]$Project)
    $pc = $Project.Config['Provider']
    $prov = Get-LocalCoderProvider $pc['Kind']
    try { $key = Resolve-LocalCoderCredential $pc['Credential'] }
    catch { return New-LocalCoderReadiness -Ok $false -Guarantee $prov.Guarantee -Reason "$($_.Exception.Message)" }
    try { $r = & $prov.Test $pc $key }
    catch { return New-LocalCoderReadiness -Ok $false -Guarantee $prov.Guarantee -Reason "Readiness check for '$($pc['Kind'])' failed: $($_.Exception.Message)" }
    if ($null -eq $r) { return New-LocalCoderReadiness -Ok $false -Guarantee $prov.Guarantee -Reason "Readiness check for '$($pc['Kind'])' returned nothing." }
    $r
}

function Format-LocalCoderReadiness {
    # Human-readable lines for a readiness result. The guarantee line is always
    # present: a weaker check must say it is weaker.
    param([Parameter(Mandatory)]$Readiness, [string]$Model = '')
    $lines = @()
    if ($Readiness.Ok) { $lines += "READY: $Model" } else { $lines += "NOT READY: $($Readiness.Reason)" }
    $lines += "Guarantee: $($Readiness.GuaranteeText)"
    if ($Readiness.Route) { $lines += "Checked:   $($Readiness.Route) (read-only; no inference request sent)" }
    switch ($Readiness.ContextCheck) {
        'ok'          { $lines += "Context:   loaded $($Readiness.LoadedContext) >= declared $($Readiness.Declared)" }
        'too-small'   { $lines += "Context:   loaded $($Readiness.LoadedContext) < declared $($Readiness.Declared)" }
        'unavailable' { if ($Readiness.Ok -or $Readiness.Guarantee -eq 'listed') { $lines += "Context:   check UNAVAILABLE for this provider (declared $($Readiness.Declared)); not passed, not refused" } }
    }
    if (@($Readiness.OtherModels).Count -gt 0) { $lines += "Also loaded (sharing VRAM): $(@($Readiness.OtherModels) -join ', ')" }
    $lines
}
