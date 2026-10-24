# Credentials. Config stores WHERE a secret is; the module resolves it in
# process for the duration of one driver run and never writes it anywhere.
#
# Supported Provider.Credential sources:
#   @{ Source = 'none' }                          local server that ignores the key
#   @{ Source = 'env';     Name   = 'MY_API_KEY' } read from an environment variable
#   @{ Source = 'wincred'; Target = 'localcoder/remote' } Windows Credential Manager,
#                                                  generic credential, password field

$script:CredentialSources = @('none', 'env', 'wincred')

# A non-secret placeholder for servers that do not check the key. Aider's
# OpenAI client refuses to start without *some* value.
$script:NoKeyPlaceholder = 'no-key-required'

function Test-LocalCoderCredentialSpec {
    # Returns problems; empty means valid. Pure.
    param($Spec)
    if ($null -eq $Spec) { return @("'Provider.Credential' is missing (use @{ Source = 'none' } for a local server)") }
    if (-not ($Spec -is [System.Collections.IDictionary])) { return @("'Provider.Credential' must be a table") }
    $src = "$($Spec['Source'])"
    if ($script:CredentialSources -notcontains $src) {
        return @("'Provider.Credential.Source' '$src' is not supported. Use one of: $($script:CredentialSources -join ', ')")
    }
    switch ($src) {
        'env' {
            if (-not $Spec['Name'] -or $Spec['Name'] -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
                return @("'Provider.Credential.Name' must be an environment variable name")
            }
        }
        'wincred' {
            if (-not $Spec['Target']) { return @("'Provider.Credential.Target' must name a Windows Credential Manager entry") }
        }
    }
    @()
}

function Get-LocalCoderCredentialDescription {
    param($Spec)
    switch ("$($Spec['Source'])") {
        'none'    { 'none (placeholder key)' }
        'env'     { "environment variable `$env:$($Spec['Name'])" }
        'wincred' { "Windows Credential Manager entry '$($Spec['Target'])'" }
        default   { "unknown source '$($Spec['Source'])'" }
    }
}

function Initialize-LocalCoderCredReader {
    if ('LocalCoder.CredRead' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace LocalCoder {
    public static class CredRead {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct CREDENTIAL {
            public int Flags; public int Type; public string TargetName; public string Comment;
            public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
            public int CredentialBlobSize; public IntPtr CredentialBlob; public int Persist;
            public int AttributeCount; public IntPtr Attributes; public string TargetAlias; public string UserName;
        }
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool CredReadW(string target, int type, int flags, out IntPtr cred);
        [DllImport("advapi32.dll")]
        private static extern void CredFree(IntPtr cred);
        public static string Read(string target) {
            IntPtr p;
            if (!CredReadW(target, 1, 0, out p)) return null;
            try {
                CREDENTIAL c = (CREDENTIAL)Marshal.PtrToStructure(p, typeof(CREDENTIAL));
                if (c.CredentialBlobSize == 0) return "";
                return Marshal.PtrToStringUni(c.CredentialBlob, c.CredentialBlobSize / 2);
            } finally { CredFree(p); }
        }
    }
}
'@
}

function Resolve-LocalCoderCredential {
    # Returns the secret string, or throws naming where it looked (never the
    # value). Callers must keep the result in memory only.
    param([Parameter(Mandatory)]$Spec)
    switch ("$($Spec['Source'])") {
        'none' { return $script:NoKeyPlaceholder }
        'env' {
            # Process first, then the saved User and Machine values, so a key set
            # with SetEnvironmentVariable(..., 'User') works without restarting
            # the program that launched this one.
            $v = [Environment]::GetEnvironmentVariable($Spec['Name'])
            if (-not $v) { $v = [Environment]::GetEnvironmentVariable($Spec['Name'], 'User') }
            if (-not $v) { $v = [Environment]::GetEnvironmentVariable($Spec['Name'], 'Machine') }
            if (-not $v) { throw "Credential not found: environment variable '$($Spec['Name'])' is empty or unset." }
            return $v
        }
        'wincred' {
            Initialize-LocalCoderCredReader
            $v = [LocalCoder.CredRead]::Read($Spec['Target'])
            if (-not $v) { throw "Credential not found: Windows Credential Manager has no generic credential '$($Spec['Target'])'." }
            return $v
        }
    }
    throw "Unsupported credential source '$($Spec['Source'])'"
}
