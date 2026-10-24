# Pester 3.4 syntax. The Claude Code skill: template fill (pure), install and
# uninstall into a Claude home in TestDrive, and the refusal to write it inside
# a registered project.
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $here '..\LocalCoder.psd1') -Force

InModuleScope LocalCoder {

    Describe 'New-LocalCoderClaudeSkillText' {
        It 'fills the module path and dir, leaving no placeholder' {
            $t = New-LocalCoderClaudeSkillText -Template "a {{MODULE_PATH}} b {{MODULE_DIR}}\BEHAVIOR.md" -ModuleDir 'X:\tools\LocalCoder'
            $t | Should Be 'a X:\tools\LocalCoder\LocalCoder.psd1 b X:\tools\LocalCoder\BEHAVIOR.md'
        }
        It 'the shipped template has frontmatter and only known placeholders' {
            $raw = [IO.File]::ReadAllText((Join-Path $script:ModuleRoot 'templates\claude-skill.md'))
            $raw | Should Match '^---\r?\nname: localcoder\r?\ndescription: '
            $filled = New-LocalCoderClaudeSkillText -Template $raw -ModuleDir 'X:\m'
            $filled | Should Not Match '\{\{'
        }
    }

    Describe 'Get-LocalCoderClaudeHome' {
        It 'honours CLAUDE_CONFIG_DIR, else ~\.claude' {
            $saved = $env:CLAUDE_CONFIG_DIR
            try {
                $env:CLAUDE_CONFIG_DIR = 'X:\elsewhere'
                Get-LocalCoderClaudeHome | Should Be 'X:\elsewhere'
                $env:CLAUDE_CONFIG_DIR = $null
                Get-LocalCoderClaudeHome | Should Be (Join-Path $HOME '.claude')
            } finally { $env:CLAUDE_CONFIG_DIR = $saved }
        }
    }

    Describe 'Install / Uninstall-LocalCoderClaudeSkill' {
        $savedHome = $env:LOCALCODER_HOME
        $env:LOCALCODER_HOME = Join-Path $TestDrive 'lc-home'
        $claude = Join-Path $TestDrive 'claude'

        It 'writes skills\localcoder\SKILL.md with this module''s path' {
            $p = Install-LocalCoderClaudeSkill -ClaudeHome $claude
            $p | Should Be (Join-Path $claude 'skills\localcoder\SKILL.md')
            $text = [IO.File]::ReadAllText($p)
            $text | Should Match ([regex]::Escape((Join-Path $script:ModuleRoot 'LocalCoder.psd1')))
            $text | Should Not Match '\{\{'
        }
        It 'rewrites on a second install' {
            $p = Join-Path $claude 'skills\localcoder\SKILL.md'
            [IO.File]::WriteAllText($p, 'stale')
            Install-LocalCoderClaudeSkill -ClaudeHome $claude | Out-Null
            [IO.File]::ReadAllText($p) | Should Match 'name: localcoder'
        }
        It 'uninstall removes the folder and reports it; a second uninstall is a no-op' {
            Uninstall-LocalCoderClaudeSkill -ClaudeHome $claude | Should Be $true
            Test-Path (Join-Path $claude 'skills\localcoder') | Should Be $false
            Test-Path (Join-Path $claude 'skills') | Should Be $true
            Uninstall-LocalCoderClaudeSkill -ClaudeHome $claude | Should Be $false
        }
        It 'refuses to write inside a registered project' {
            $repo = Join-Path $TestDrive 'repo'
            New-Item -ItemType Directory -Force (Join-Path $env:LOCALCODER_HOME 'p1') | Out-Null
            [IO.File]::WriteAllText((Join-Path $env:LOCALCODER_HOME 'p1\project.psd1'), "@{ RepoRoot = '$repo' }")
            { Install-LocalCoderClaudeSkill -ClaudeHome (Join-Path $repo '.claude') } | Should Throw 'inside the registered project'
            Test-Path (Join-Path $repo '.claude') | Should Be $false
        }

        $env:LOCALCODER_HOME = $savedHome
    }
}
