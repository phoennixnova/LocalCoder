# Pester 3.4 syntax (the version that ships with Windows). Run: .\tests\Run-Tests.ps1
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $here '..\LocalCoder.psd1') -Force

InModuleScope LocalCoder {

    # A stub provider so config validation is tested independently of the real
    # provider plug-ins.
    Register-LocalCoderProvider -Kind 'stub' -Guarantee 'listed' -Test { } -AiderModel { } -DriverEnv { }

    function New-ValidConfig {
        $c = Merge-LocalCoderHashtable $script:ConfigDefaults @{
            RepoRoot    = 'X:\dev\sample'
            TestCommand = 'python -m pytest -q'
            Provider    = @{ Kind = 'stub'; Model = 'qwen/qwen3.8-27b' }
        }
        $c
    }

    Describe 'Merge-LocalCoderHashtable' {
        It 'deep-merges tables and keeps unspecified defaults' {
            $c = Merge-LocalCoderHashtable $script:ConfigDefaults @{ Provider = @{ Model = 'qwen/qwen3.8-27b' } }
            $c.Provider.Kind | Should Be 'lmstudio'
            $c.Provider.Model | Should Be 'qwen/qwen3.8-27b'
            $c.Labels.Queued | Should Be 'agent:queued'
        }
        It 'does not let callers mutate the defaults through the result' {
            $c = Merge-LocalCoderHashtable $script:ConfigDefaults @{}
            $c.Labels.Review = 'changed'
            $script:ConfigDefaults.Labels.Review | Should Be 'agent:review'
        }
        It 'replaces arrays rather than appending' {
            $c = Merge-LocalCoderHashtable $script:ConfigDefaults @{ ProtectedPaths = @('docs/**') }
            @($c.ProtectedPaths).Count | Should Be 1
            $c.ProtectedPaths[0] | Should Be 'docs/**'
        }
    }

    Describe 'Test-LocalCoderConfig' {
        It 'accepts a valid config' {
            @(Test-LocalCoderConfig -Config (New-ValidConfig)).Count | Should Be 0
        }
        It 'reports every missing required key' {
            $c = Merge-LocalCoderHashtable $script:ConfigDefaults @{ Provider = @{ Model = 'm' } }
            $c.Remove('TestCommand')
            $errs = @(Test-LocalCoderConfig -Config $c)
            ($errs -join ';') | Should Match "RepoRoot"
            ($errs -join ';') | Should Match "TestCommand"
        }
        It 'rejects an unknown provider kind' {
            $c = New-ValidConfig; $c.Provider.Kind = 'nope'
            (@(Test-LocalCoderConfig -Config $c) -join ';') | Should Match "not a known provider"
        }
        It 'rejects a non-http base URL' {
            $c = New-ValidConfig; $c.Provider.BaseUrl = 'localhost:1234'
            (@(Test-LocalCoderConfig -Config $c) -join ';') | Should Match 'BaseUrl'
        }
        It 'rejects non-positive timeouts' {
            $c = New-ValidConfig; $c.WorkerTimeoutSeconds = 0
            (@(Test-LocalCoderConfig -Config $c) -join ';') | Should Match 'WorkerTimeoutSeconds'
        }
        It 'rejects duplicate label names' {
            $c = New-ValidConfig; $c.Labels.Review = 'agent:queued'
            (@(Test-LocalCoderConfig -Config $c) -join ';') | Should Match 'distinct'
        }
        It 'rejects an unsupported credential source' {
            $c = New-ValidConfig; $c.Provider.Credential = @{ Source = 'file' }
            (@(Test-LocalCoderConfig -Config $c) -join ';') | Should Match 'not supported'
        }
        It 'requires a variable name for env credentials' {
            $c = New-ValidConfig; $c.Provider.Credential = @{ Source = 'env' }
            (@(Test-LocalCoderConfig -Config $c) -join ';') | Should Match 'environment variable name'
        }
        It 'refuses a config that holds a key-looking value' {
            $c = New-ValidConfig; $c.Provider.BaseUrl = 'http://x/v1'; $c.Note = 'sk-' + ('a' * 26)   # built at run time: no key-shaped literal in the tree
            (@(Test-LocalCoderConfig -Config $c) -join ';') | Should Match 'looks like a stored credential'
        }
        It 'refuses a config with an ApiKey field set' {
            $c = New-ValidConfig; $c.Provider.Credential = @{ Source = 'none'; ApiKey = 'hunter2' }
            (@(Test-LocalCoderConfig -Config $c) -join ';') | Should Match 'Provider.Credential.ApiKey'
        }
        It 'accepts AutoDelegate as a boolean and refuses anything else' {
            $c = New-ValidConfig; $c['AutoDelegate'] = $true
            @(Test-LocalCoderConfig -Config $c).Count | Should Be 0
            $c['AutoDelegate'] = 'yes'
            (@(Test-LocalCoderConfig -Config $c) -join ';') | Should Match 'AutoDelegate'
        }
        It 'defaults AutoDelegate to off' {
            $script:ConfigDefaults['AutoDelegate'] | Should Be $false
        }
    }

    Describe 'Read-LocalCoderConfig and ConvertTo-LocalCoderPsd1' {
        It 'round-trips a config through a .psd1 file' {
            $path = Join-Path $TestDrive 'project.psd1'
            Set-Content -LiteralPath $path -Value (ConvertTo-LocalCoderPsd1 (New-ValidConfig)) -Encoding UTF8
            $c = Read-LocalCoderConfig -Path $path
            $c.RepoRoot | Should Be 'X:\dev\sample'
            $c.Provider.Model | Should Be 'qwen/qwen3.8-27b'
            $c.Provider.ContextWindow | Should Be 65536
            @($c.ProtectedPaths).Count | Should Be 2
        }
        It 'escapes single quotes' {
            ConvertTo-LocalCoderPsd1 "it's" | Should Be "'it''s'"
        }
        It 'throws naming the problems for an invalid file' {
            $path = Join-Path $TestDrive 'bad.psd1'
            Set-Content -LiteralPath $path -Value "@{ RepoRoot = 'X:\a' }" -Encoding UTF8
            { Read-LocalCoderConfig -Path $path } | Should Throw 'TestCommand'
        }
        It 'throws for a missing file' {
            { Read-LocalCoderConfig -Path (Join-Path $TestDrive 'none.psd1') } | Should Throw 'No project config'
        }
    }
}
