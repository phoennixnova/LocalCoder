# Pester 3.4 syntax. Footprint comparison (pure), and register / verify /
# unregister against a throwaway repo with LOCALCODER_HOME in TestDrive.
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $here '..\LocalCoder.psd1') -Force

InModuleScope LocalCoder {

    function New-Fp { param($Hash = 'H', $Untracked = @(), $Ignored = @(), $Tool = @())
        [pscustomobject]@{ Taken = 't'; GitIgnoreSha256 = $Hash; Untracked = @($Untracked); Ignored = @($Ignored); ToolShaped = @($Tool) } }

    Describe 'Compare-LocalCoderFootprint' {
        It 'is clean when nothing changed' { (Compare-LocalCoderFootprint (New-Fp) (New-Fp)).Clean | Should Be $true }
        It 'fails when .gitignore changed' {
            $c = Compare-LocalCoderFootprint (New-Fp -Hash 'A') (New-Fp -Hash 'B')
            $c.Clean | Should Be $false
            $c.Problems[0] | Should Match '\.gitignore changed'
        }
        It 'fails when .gitignore appears or disappears' {
            (Compare-LocalCoderFootprint (New-Fp -Hash 'absent') (New-Fp -Hash 'X')).Clean | Should Be $false
            (Compare-LocalCoderFootprint (New-Fp -Hash 'X') (New-Fp -Hash 'absent')).Clean | Should Be $false
        }
        It 'fails on a new tool-shaped file' {
            $c = Compare-LocalCoderFootprint (New-Fp) (New-Fp -Tool '.aider.conf.yml')
            $c.Clean | Should Be $false
            $c.Problems[0] | Should Match '\.aider\.conf\.yml'
        }
        It 'only notes tool-shaped files that predate registration' {
            $c = Compare-LocalCoderFootprint (New-Fp -Tool 'agent/') (New-Fp -Tool 'agent/')
            $c.Clean | Should Be $true
            $c.Notes[0] | Should Match 'legacy'
        }
        It 'notes, but does not fail, other new untracked or ignored entries' {
            $c = Compare-LocalCoderFootprint (New-Fp -Ignored 'node_modules/') (New-Fp -Ignored 'node_modules/', 'dist/' -Untracked 'scratch.txt')
            $c.Clean | Should Be $true
            $c.Notes[0] | Should Match 'dist/'
            $c.Notes[0] | Should Match 'scratch\.txt'
            $c.Notes[0] | Should Not Match 'node_modules'
        }
    }

    Describe 'ConvertTo-LocalCoderGitHubRepo' {
        It 'derives owner/name from GitHub origins' {
            ConvertTo-LocalCoderGitHubRepo 'https://github.com/phoennixnova/App.git' | Should Be 'phoennixnova/app'
            ConvertTo-LocalCoderGitHubRepo 'git@github.com:o/r.git' | Should Be 'o/r'
        }
        It 'returns nothing for other hosts and local paths' {
            ConvertTo-LocalCoderGitHubRepo 'https://gitlab.com/o/r' | Should Be $null
            ConvertTo-LocalCoderGitHubRepo 'X:\dev\r.git' | Should Be $null
        }
    }

    Describe 'Register, verify, unregister (throwaway repo)' {
        Mock Write-Host { }
        Mock Invoke-Gh { throw 'gh must not be called' }
        $oldHome = $env:LOCALCODER_HOME
        $env:LOCALCODER_HOME = Join-Path $TestDrive 'home'
        $repo = Join-Path $TestDrive 'app'
        Invoke-GitChecked $TestDrive init -q -b main $repo | Out-Null
        Set-Content "$repo\.gitignore" 'build/' -Encoding ascii
        Set-Content "$repo\a.py" 'x = 1' -Encoding ascii
        Invoke-GitChecked $repo add -A | Out-Null
        Invoke-GitChecked $repo -c user.name=t -c user.email=t@example.invalid commit -q -m init | Out-Null
        Invoke-GitChecked $repo remote add origin 'https://github.com/someone/App.git' | Out-Null
        $gitignoreBefore = (Get-FileHash "$repo\.gitignore").Hash
        $rootBefore = @(Get-ChildItem -Force $repo | ForEach-Object Name) -join '|'

        Register-LocalCoderProject -RepoRoot $repo -TestCommand 'python -m pytest -q' -Model 'qwen/test' -ContextWindow 32768 -SkipLabels
        $regCode = $global:LASTEXITCODE
        $id = 'github.com-someone-app'
        $state = Join-Path $env:LOCALCODER_HOME $id

        It 'registers with an id derived from origin' {
            $regCode | Should Be 0
            Test-Path "$state\project.psd1" | Should Be $true
            Test-Path "$state\conventions.md" | Should Be $true
            Test-Path "$state\baseline.json" | Should Be $true
        }
        It 'writes a config that loads, with GitHubRepo derived and no secret' {
            $cfg = Read-LocalCoderConfig -Path "$state\project.psd1"
            $cfg.GitHubRepo | Should Be 'someone/app'
            $cfg.Provider.Credential.Source | Should Be 'none'
            $cfg.TestCommand | Should Be 'python -m pytest -q'
        }
        It 'writes nothing into the repo' {
            (@(Get-ChildItem -Force $repo | ForEach-Object Name) -join '|') | Should Be $rootBefore
            (Get-FileHash "$repo\.gitignore").Hash | Should Be $gitignoreBefore
            @(Invoke-GitChecked $repo status --porcelain --ignored --untracked-files=all).Count | Should Be 0
        }
        It 'resolves from a subdirectory of the repo' {
            New-Item -ItemType Directory "$repo\sub" | Out-Null
            (Resolve-LocalCoderProject -Project "$repo\sub").Id | Should Be $id
            Remove-Item "$repo\sub"
        }
        It 're-registering updates only what is passed and keeps the baseline' {
            $baseBefore = Get-Content "$state\baseline.json" -Raw
            Register-LocalCoderProject -RepoRoot $repo -SetupCommand 'pip install -e .' -CredentialEnv 'MY_TEST_KEY' -SkipLabels
            $cfg = Import-PowerShellDataFile "$state\project.psd1"
            $cfg.SetupCommand | Should Be 'pip install -e .'
            $cfg.TestCommand | Should Be 'python -m pytest -q'
            $cfg.Provider.Credential.Name | Should Be 'MY_TEST_KEY'
            (Get-Content "$state\baseline.json" -Raw) | Should Be $baseBefore
            @(Get-ChildItem $env:LOCALCODER_HOME -Directory).Count | Should Be 1
        }
        It 'verify fails on an unresolvable credential, never printing a value' {
            $r = Test-LocalCoderProject -Project $id -SkipGitHub -SkipModel -PassThru
            $r.Ok | Should Be $false
            ($r.Checks | Where-Object Check -eq 'credential').Level | Should Be 'FAIL'
            Register-LocalCoderProject -RepoRoot $repo -NoCredential -SkipLabels
        }
        It 'verify passes on a clean repo' {
            $r = Test-LocalCoderProject -Project $id -SkipGitHub -SkipModel -PassThru
            ($r.Checks | Where-Object Level -eq 'FAIL' | ForEach-Object { "$($_.Check): $($_.Detail)" }) -join '; ' | Should Be ''
            ($r.Checks | Where-Object Check -eq 'footprint').Level | Should Be 'OK'
        }
        It 'verify fails when .gitignore changes, and passes again when restored' {
            $orig = [IO.File]::ReadAllBytes("$repo\.gitignore")
            try {
                Add-Content "$repo\.gitignore" '.aider*'
                $r = Test-LocalCoderProject -Project $id -SkipGitHub -SkipModel -PassThru
                @($r.Checks | Where-Object { $_.Check -eq 'footprint' -and $_.Level -eq 'FAIL' }).Count | Should Be 1
            } finally { [IO.File]::WriteAllBytes("$repo\.gitignore", $orig) }
            (Test-LocalCoderProject -Project $id -SkipGitHub -SkipModel -PassThru).Ok | Should Be $true
        }
        It 'refuses to register with state inside the repo' {
            $h = $env:LOCALCODER_HOME
            $env:LOCALCODER_HOME = Join-Path $repo '.state'
            Register-LocalCoderProject -RepoRoot $repo -TestCommand 't' -Model 'm' -SkipLabels
            $code = $global:LASTEXITCODE
            $env:LOCALCODER_HOME = $h
            $code | Should Be 1
            Test-Path (Join-Path $repo '.state') | Should Be $false
        }
        It 'unregister refuses while a task worktree exists' {
            Invoke-GitChecked $repo worktree add -q -b localcoder/task-3 (Join-Path $TestDrive 'app.worktrees\task-3') | Out-Null
            Unregister-LocalCoderProject -Project $id
            $global:LASTEXITCODE | Should Be 1
            Test-Path $state | Should Be $true
            Invoke-GitChecked $repo worktree remove --force (Join-Path $TestDrive 'app.worktrees\task-3') | Out-Null
            Invoke-GitChecked $repo branch -D localcoder/task-3 | Out-Null
        }
        It 'unregister removes the state only and confirms the repo is untouched' {
            Unregister-LocalCoderProject -Project $id
            $global:LASTEXITCODE | Should Be 0
            Test-Path $state | Should Be $false
            (@(Get-ChildItem -Force $repo | ForEach-Object Name) -join '|') | Should Be $rootBefore
            (Get-FileHash "$repo\.gitignore").Hash | Should Be $gitignoreBefore
            Assert-MockCalled Write-Host -ParameterFilter { "$Object" -match 'repo untouched' } -Times 1
        }
        $env:LOCALCODER_HOME = $oldHome
    }
}
