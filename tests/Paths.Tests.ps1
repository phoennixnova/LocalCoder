# Pester 3.4 syntax (the version that ships with Windows). Run: .\tests\Run-Tests.ps1
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $here '..\LocalCoder.psd1') -Force

InModuleScope LocalCoder {
    Describe 'Get-LocalCoderHome' {
        It 'returns the path set in $env:LOCALCODER_HOME when it is set' {
            # Save the original value
            $originalEnv = $env:LOCALCODER_HOME
            try {
                # Set to a TestDrive path for testing
                $testPath = Join-Path $TestDrive 'test_home'
                $env:LOCALCODER_HOME = $testPath
                
                # Test that Get-LocalCoderHome returns exactly that path
                Get-LocalCoderHome | Should Be $testPath
            }
            finally {
                # Restore the original value
                $env:LOCALCODER_HOME = $originalEnv
            }
        }
        
        It 'returns a path ending in "projects" when $env:LOCALCODER_HOME is empty' {
            # Save the original value
            $originalEnv = $env:LOCALCODER_HOME
            try {
                # Set to empty string
                $env:LOCALCODER_HOME = ''
                
                # Test that Get-LocalCoderHome returns a path ending in 'projects'
                $homePath = Get-LocalCoderHome
                $homePath | Should BeLike '*projects'
            }
            finally {
                # Restore the original value
                $env:LOCALCODER_HOME = $originalEnv
            }
        }
    }
}
