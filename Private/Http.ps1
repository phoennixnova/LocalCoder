# Read-only HTTP for readiness checks. GET is the only verb this module ever
# sends to an inference server from a check: a POST to a completion route is a
# JIT load trigger (BEHAVIOR.md rule 1), so there is deliberately no way to pass
# a method or a body here.

function Invoke-LocalCoderHttpGet {
    # Returns @{ Ok; Status; Body (parsed JSON or $null); Error }. Never throws.
    param(
        [Parameter(Mandatory)][string]$Uri,
        [hashtable]$Headers = @{},
        [int]$TimeoutSec = 8
    )
    try {
        $resp = Invoke-WebRequest -Uri $Uri -Method Get -Headers $Headers -TimeoutSec $TimeoutSec -UseBasicParsing -ErrorAction Stop
        $body = $null
        if ($resp.Content) {
            try { $body = $resp.Content | ConvertFrom-Json -ErrorAction Stop }
            catch { return [pscustomobject]@{ Ok = $false; Status = [int]$resp.StatusCode; Body = $null; Error = "response from $Uri is not JSON" } }
        }
        [pscustomobject]@{ Ok = $true; Status = [int]$resp.StatusCode; Body = $body; Error = '' }
    } catch {
        $status = $null
        $r = $_.Exception.Response
        if ($r -and $r.StatusCode) { $status = [int]$r.StatusCode }
        [pscustomobject]@{ Ok = $false; Status = $status; Body = $null; Error = $_.Exception.Message }
    }
}

function Get-LocalCoderAuthHeader {
    # Bearer header for a resolved key; none for the no-key placeholder.
    param([string]$ApiKey)
    if (-not $ApiKey -or $ApiKey -eq $script:NoKeyPlaceholder) { return @{} }
    @{ Authorization = "Bearer $ApiKey" }
}
