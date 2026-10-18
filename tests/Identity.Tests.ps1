$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $here '..\LocalCoder.psd1') -Force

InModuleScope LocalCoder {

    Describe 'ConvertTo-LocalCoderNormalizedOrigin' {
        It 'normalises https with .git' {
            ConvertTo-LocalCoderNormalizedOrigin 'https://github.com/Owner/Repo.git' | Should Be 'github.com/owner/repo'
        }
        It 'normalises scp-style ssh' {
            ConvertTo-LocalCoderNormalizedOrigin 'git@github.com:owner/repo.git' | Should Be 'github.com/owner/repo'
        }
        It 'normalises ssh:// with a port' {
            ConvertTo-LocalCoderNormalizedOrigin 'ssh://git@github.com:22/owner/repo' | Should Be 'github.com/owner/repo'
        }
        It 'drops credentials embedded in an https URL' {
            ConvertTo-LocalCoderNormalizedOrigin 'https://user:tok@github.com/owner/repo' | Should Be 'github.com/owner/repo'
        }
        It 'treats a Windows path remote as a local path, not scp syntax' {
            ConvertTo-LocalCoderNormalizedOrigin 'X:\dev\scratch.git' | Should Be 'file/x:/dev/scratch.git'
        }
        It 'returns null for empty' {
            ConvertTo-LocalCoderNormalizedOrigin '' | Should BeNullOrEmpty
        }
    }

    Describe 'ConvertTo-LocalCoderProjectId' {
        It 'derives the id from origin when present' {
            ConvertTo-LocalCoderProjectId -Origin 'https://github.com/phoennixnova/qwen-lab.git' -RepoRoot 'X:\dev\qwen-lab' |
                Should Be 'github.com-phoennixnova-qwen-lab'
        }
        It 'is the same for https and ssh forms of one origin' {
            (ConvertTo-LocalCoderProjectId -Origin 'git@github.com:phoennixnova/qwen-lab.git') |
                Should Be (ConvertTo-LocalCoderProjectId -Origin 'https://github.com/phoennixnova/qwen-lab')
        }
        It 'falls back to the path when there is no origin' {
            ConvertTo-LocalCoderProjectId -Origin $null -RepoRoot 'X:\dev\Some Repo' | Should Be 'local-x-dev-some-repo'
        }
    }

    Describe 'Select-LocalCoderProjectMatch' {
        $a = [pscustomobject]@{ Id = 'a'; Config = @{ Origin = 'https://github.com/o/a.git'; RepoRoot = 'X:\dev\a' } }
        $b = [pscustomobject]@{ Id = 'b'; Config = @{ Origin = $null; RepoRoot = 'X:\dev\b' } }
        $a2 = [pscustomobject]@{ Id = 'a2'; Config = @{ Origin = 'git@github.com:o/a'; RepoRoot = 'X:\elsewhere\a' } }

        It 'matches by origin even when the checkout moved' {
            (Select-LocalCoderProjectMatch -Origin 'git@github.com:o/a.git' -RepoRoot 'Y:\moved\a' -Candidates @($a, $b)).Id | Should Be 'a'
        }
        It 'origin wins over path' {
            (Select-LocalCoderProjectMatch -Origin 'https://github.com/o/a' -RepoRoot 'X:\dev\b' -Candidates @($a, $b)).Id | Should Be 'a'
        }
        It 'uses the path when the repo has no origin' {
            (Select-LocalCoderProjectMatch -Origin $null -RepoRoot 'x:\DEV\b\' -Candidates @($a, $b)).Id | Should Be 'b'
        }
        It 'breaks an origin tie by path' {
            (Select-LocalCoderProjectMatch -Origin 'https://github.com/o/a' -RepoRoot 'X:\elsewhere\a' -Candidates @($a, $a2)).Id | Should Be 'a2'
        }
        It 'refuses to guess between two registrations of one origin' {
            Select-LocalCoderProjectMatch -Origin 'https://github.com/o/a' -RepoRoot 'Z:\third' -Candidates @($a, $a2) | Should BeNullOrEmpty
        }
        It 'returns nothing for an unregistered repo' {
            Select-LocalCoderProjectMatch -Origin 'https://github.com/o/zzz' -RepoRoot 'X:\dev\zzz' -Candidates @($a, $b) | Should BeNullOrEmpty
        }
    }
}
