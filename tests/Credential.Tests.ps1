# Pester 3.4 syntax. Credential resolution: placeholder, process env, and the
# saved User value a running process has not inherited.
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $here '..\LocalCoder.psd1') -Force

InModuleScope LocalCoder {

    Describe 'Resolve-LocalCoderCredential' {
        $name = 'LOCALCODER_TEST_' + [guid]::NewGuid().ToString('n').Substring(0, 8)

        It 'returns the placeholder for none' {
            Resolve-LocalCoderCredential @{ Source = 'none' } | Should Be 'no-key-required'
        }
        It 'reads the process environment' {
            try {
                [Environment]::SetEnvironmentVariable($name, 'from-process')
                Resolve-LocalCoderCredential @{ Source = 'env'; Name = $name } | Should Be 'from-process'
            } finally { [Environment]::SetEnvironmentVariable($name, [NullString]::Value) }
        }
        It 'falls back to the saved User value when the process has not inherited it' {
            try {
                [Environment]::SetEnvironmentVariable($name, 'from-user', 'User')
                [Environment]::SetEnvironmentVariable($name, [NullString]::Value)
                Resolve-LocalCoderCredential @{ Source = 'env'; Name = $name } | Should Be 'from-user'
            } finally { [Environment]::SetEnvironmentVariable($name, [NullString]::Value, 'User') }
        }
        It 'throws naming the variable, never a value, when it is unset everywhere' {
            { Resolve-LocalCoderCredential @{ Source = 'env'; Name = $name } } | Should Throw $name
        }
    }
}
