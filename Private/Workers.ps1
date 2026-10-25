# Which workers this machine has, and which one a new project gets. Set per
# machine, not per project, because it is about what is installed here:
#
#   LOCALCODER_DEFAULT_WORKER   'aider' | 'goose'   Worker for a newly
#                                                   registered project
#   LOCALCODER_DISABLED_WORKER  '' | 'aider' | 'goose'  not installed here;
#                                                   never run, never checked
#   LOCALCODER_GOOSE_EXE        goose.exe's full path, used when a project's
#                               Goose.Exe is the bare default and goose is not
#                               on PATH
#
# The Claude plugin sets these from its options (Default worker, Disabled
# worker, Goose path) for every command it runs. From a terminal, set them at
# user scope.

function Get-LocalCoderWorkerPolicy {
    # Reads the policy from the environment. Never throws: unusable values are
    # reported in Problems and replaced by the safe reading. Pure apart from
    # reading $env.
    $problems = @()
    $default = "$env:LOCALCODER_DEFAULT_WORKER".Trim().ToLowerInvariant()
    $disabled = "$env:LOCALCODER_DISABLED_WORKER".Trim().ToLowerInvariant()
    if ($disabled -in 'none', 'no', '-') { $disabled = '' }
    if ($disabled -and $script:WorkerKinds -notcontains $disabled) {
        $problems += "LOCALCODER_DISABLED_WORKER '$disabled' is not a worker (use aider or goose, or leave it empty); ignored."
        $disabled = ''
    }
    $enabled = @($script:WorkerKinds | Where-Object { $_ -ne $disabled })
    if (-not $default) { $default = $enabled[0] }
    elseif ($script:WorkerKinds -notcontains $default) {
        $problems += "LOCALCODER_DEFAULT_WORKER '$default' is not a worker (use aider or goose); using $($enabled[0])."
        $default = $enabled[0]
    } elseif ($default -eq $disabled) {
        $problems += "The default worker '$default' is also the disabled one; using $($enabled[0])."
        $default = $enabled[0]
    }
    [pscustomobject]@{
        Default  = $default
        Disabled = $disabled
        Enabled  = $enabled
        GooseExe = "$env:LOCALCODER_GOOSE_EXE".Trim().Trim('"')
        Problems = @($problems)
    }
}

function Assert-LocalCoderWorkerEnabled {
    # Throws when this machine has the worker switched off.
    param([Parameter(Mandatory)][string]$Worker, $Policy = (Get-LocalCoderWorkerPolicy))
    if ($Policy.Disabled -and $Worker -eq $Policy.Disabled) {
        $other = @($Policy.Enabled)[0]
        throw "Worker '$Worker' is disabled on this machine (LOCALCODER_DISABLED_WORKER, the plugin's 'Disabled worker' option). Switch this project with Register-LocalCoderProject -Worker $other, or re-enable $Worker."
    }
}
