# Pester 3.4 syntax. The machine-wide worker policy (plugin options Default
# worker, Disabled worker, Goose path, passed as LOCALCODER_* env vars).
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $here '..\LocalCoder.psd1') -Force

InModuleScope LocalCoder {

    function Use-Policy {
        param([string]$Default = '', [string]$Disabled = '', [string]$GooseExe = '')
        $env:LOCALCODER_DEFAULT_WORKER = $Default
        $env:LOCALCODER_DISABLED_WORKER = $Disabled
        $env:LOCALCODER_GOOSE_EXE = $GooseExe
    }
    $saved = @{ D = $env:LOCALCODER_DEFAULT_WORKER; X = $env:LOCALCODER_DISABLED_WORKER; G = $env:LOCALCODER_GOOSE_EXE }

    Describe 'Get-LocalCoderWorkerPolicy' {
        It 'defaults to aider with both enabled' {
            Use-Policy
            $p = Get-LocalCoderWorkerPolicy
            $p.Default | Should Be 'aider'
            $p.Disabled | Should Be ''
            ($p.Enabled -join ',') | Should Be 'aider,goose'
            $p.Problems.Count | Should Be 0
        }
        It 'takes the default from the option, case-insensitively' {
            Use-Policy -Default 'Goose'
            (Get-LocalCoderWorkerPolicy).Default | Should Be 'goose'
        }
        It 'disabling aider makes goose the default' {
            Use-Policy -Disabled 'aider'
            $p = Get-LocalCoderWorkerPolicy
            $p.Default | Should Be 'goose'
            ($p.Enabled -join ',') | Should Be 'goose'
            $p.Problems.Count | Should Be 0
        }
        It 'reports a default that is also disabled, and uses the other' {
            Use-Policy -Default 'goose' -Disabled 'goose'
            $p = Get-LocalCoderWorkerPolicy
            $p.Default | Should Be 'aider'
            $p.Problems -join ' ' | Should Match 'also the disabled one'
        }
        It 'reports unknown values and ignores them' {
            Use-Policy -Default 'codex' -Disabled 'cline'
            $p = Get-LocalCoderWorkerPolicy
            $p.Default | Should Be 'aider'
            $p.Disabled | Should Be ''
            $p.Problems.Count | Should Be 2
        }
        It 'treats none as nothing disabled' {
            Use-Policy -Disabled 'none'
            (Get-LocalCoderWorkerPolicy).Disabled | Should Be ''
        }
    }

    Describe 'Assert-LocalCoderWorkerEnabled' {
        It 'refuses the disabled worker, naming the way out' {
            Use-Policy -Disabled 'goose'
            $msg = ''
            try { Assert-LocalCoderWorkerEnabled -Worker 'goose' } catch { $msg = "$_" }
            $msg | Should Match "Worker 'goose' is disabled"
            $msg | Should Match '-Worker aider'
        }
        It 'allows an enabled worker' {
            Use-Policy -Disabled 'goose'
            { Assert-LocalCoderWorkerEnabled -Worker 'aider' } | Should Not Throw
        }
    }

    Describe 'Goose path option' {
        $project = [pscustomobject]@{ Config = @{ Goose = @{ Exe = 'goose-not-on-path-xyz' } } }
        It 'falls back to LOCALCODER_GOOSE_EXE when goose is not on PATH' {
            $fake = Join-Path $TestDrive 'goose.exe'; Set-Content $fake 'x'
            Use-Policy -GooseExe $fake
            Resolve-LocalCoderGooseExe $project | Should Be $fake
        }
        It 'says where it looked when that path is wrong' {
            Use-Policy -GooseExe (Join-Path $TestDrive 'missing\goose.exe')
            $msg = ''; try { Resolve-LocalCoderGooseExe $project } catch { $msg = "$_" }
            $msg | Should Match 'LOCALCODER_GOOSE_EXE'
        }
        It 'a project path wins over the option' {
            $own = Join-Path $TestDrive 'own-goose.exe'; Set-Content $own 'x'
            Use-Policy -GooseExe (Join-Path $TestDrive 'goose.exe')
            Resolve-LocalCoderGooseExe ([pscustomobject]@{ Config = @{ Goose = @{ Exe = $own } } }) | Should Be $own
        }
    }

    Describe 'Prerequisites honour the policy' {
        Mock Get-Command { $null } -ParameterFilter { $Name -eq 'goose' }
        It 'a disabled worker is not required' {
            Use-Policy -Disabled 'goose'
            $row = Get-LocalCoderPrerequisites | Where-Object Name -eq 'goose'
            $row.Ok | Should Be $true
            $row.Detail | Should Match 'disabled'
        }
        It 'the non-default worker is optional' {
            Use-Policy
            $row = Get-LocalCoderPrerequisites | Where-Object Name -eq 'goose'
            $row.Ok | Should Be $true
            $row.Detail | Should Match 'optional'
        }
        It 'the default worker is required' {
            Use-Policy -Default 'goose'
            (Get-LocalCoderPrerequisites | Where-Object Name -eq 'goose').Ok | Should Be $false
        }
    }

    Describe 'A task for a disabled worker is never claimed' {
        It 'throws before the worktree or any label change' {
            Use-Policy -Disabled 'aider'
            Mock New-LocalCoderTaskWorktree { throw 'should not be reached' }
            Mock Set-LocalCoderIssueState { throw 'should not be reached' }
            $cfg = Merge-LocalCoderHashtable $script:ConfigDefaults @{ RepoRoot = 'X:\r'; TestCommand = 'x'; Provider = @{ Model = 'm' } }
            $p = [pscustomobject]@{ Name = 'p'; StateDir = "$TestDrive"; RepoRoot = 'X:\r'; Config = $cfg }
            $msg = ''
            try { Invoke-LocalCoderTaskCore -Project $p -Issue ([pscustomobject]@{ number = 1; title = 't'; body = '' }) } catch { $msg = "$_" }
            $msg | Should Match "Worker 'aider' is disabled"
            Assert-MockCalled New-LocalCoderTaskWorktree -Times 0
            Assert-MockCalled Set-LocalCoderIssueState -Times 0
        }
    }

    $env:LOCALCODER_DEFAULT_WORKER = $saved.D; $env:LOCALCODER_DISABLED_WORKER = $saved.X; $env:LOCALCODER_GOOSE_EXE = $saved.G
}
