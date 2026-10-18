# GitHub CLI wrapper.
#
# Bare $args on purpose (rule 15): a param() block cannot take --label etc.
# Callers must QUOTE comma lists: --json 'number,title,body'. A bare
# number,title,body in a function call is an array that splats to three args.
#
# The first argument is the project object (for --repo); the rest go to gh.
# $env:LOCALCODER_GH overrides the executable (used by the offline acceptance
# harness to stand in for GitHub).

function Invoke-Gh {
    $project = $args[0]
    $rest = @()
    if ($args.Count -gt 1) { $rest = @($args[1..($args.Count - 1)]) }
    if ($project -and $project.GitHubRepo) { $rest += @('--repo', $project.GitHubRepo) }

    $exe = if ($env:LOCALCODER_GH) { $env:LOCALCODER_GH } else { 'gh' }
    $prevEap = $ErrorActionPreference
    $prevPrompt = $env:GH_PROMPT_DISABLED
    $ErrorActionPreference = 'Continue'
    $env:GH_PROMPT_DISABLED = '1'
    try {
        $raw = @() | & $exe @rest 2>&1   # closed stdin: nothing can wait on it
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
        $env:GH_PROMPT_DISABLED = $prevPrompt
    }
    $out = @(); $err = @()
    foreach ($l in @($raw)) { if ($l -is [System.Management.Automation.ErrorRecord]) { $err += "$l" } else { $out += "$l" } }
    if ($code -ne 0) { throw "gh $($rest -join ' ') failed ($code): $($err -join ' ') $($out -join ' ')" }
    $out
}
