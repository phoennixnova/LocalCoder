# Runs the unit tests. Pester 3.4 (ships with Windows) or later 3.x/4.x.
# These cover the pure logic only; nothing here needs a GPU, a network, or GitHub.
$ErrorActionPreference = 'Stop'
Import-Module Pester -MaximumVersion 4.99 -ErrorAction Stop
$result = Invoke-Pester -Script $PSScriptRoot -PassThru
exit $result.FailedCount
