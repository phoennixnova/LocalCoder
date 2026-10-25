# LocalCoder

A local model takes mechanical coding tasks from a GitHub Issue queue, works in
a git worktree outside the project, runs the project's tests, and opens a PR.
A human (or Claude) reviews and runs the merge gate. Nothing merges itself.

LocalCoder is a PowerShell module that lives **once**, here, and serves every
project. It writes **nothing into the projects it works on**: no config, no
conventions file, no Aider dotfiles, no `.gitignore` entries. Removing it from a
project is one command, and a verify command confirms the repo is exactly as it
was.

[BEHAVIOR.md](BEHAVIOR.md) is the binding specification. Every rule in it came
from a real failure; read it before changing anything here.

## Quick start: a Claude plugin

LocalCoder is a Claude Code plugin. You install it once per machine, and
everything after that happens by asking Claude. You never import a module or
run LocalCoder commands in a terminal.

```powershell
git clone https://github.com/phoennixnova/LocalCoder.git X:\dev\LocalCoder
```
```powershell
X:\dev\LocalCoder\Install.ps1 -ApiKey
```

`Install.ps1` checks `git`, `gh` (logged in) and `aider`. It then adds the clone
as a Claude plugin marketplace and installs the `localcoder` plugin for your
user. `-ApiKey` asks for your local server's key with the input hidden and saves
it in the plugin's secure settings. Leave it off if the server needs no key.
Restart Claude afterwards.

Then, in any project, ask Claude:

| Ask Claude | What happens |
|---|---|
| "turn LocalCoder on for this project" | Claude reads the project for its test command, asks LM Studio which model is loaded, and registers the project. All state stays outside the repo. Claude also asks whether it may delegate on its own. |
| "let Claude delegate to LocalCoder automatically" | Standing permission for this project. While the model is loaded, Claude hands mechanical sub-tasks to it like a sub-agent, without asking, and reviews each PR when it comes back. "stop delegating to LocalCoder" withdraws the permission. |
| "hand this to the local model: ..." | Claude files a task issue with the exact behaviour and files |
| "run the next LocalCoder task" | The local model works in the background. Its result comes back as a message, and Claude reviews the PR. |
| "merge LocalCoder task 12" | The merge gate: rebase, tests again, squash merge |
| "LocalCoder status" / `/localcoder` | Read-only check of the project, the key and the model |
| "turn LocalCoder off for this project" | Removes the tool-side state and confirms the repo is untouched |

The plugin gives Claude tools (`mcp__localcoder__*`) that run the module behind
the scenes, plus a skill that tells it what to delegate and how to review. The
plugin is read straight from the clone, so `git pull` there updates it. Restart
Claude after pulling.

**API key.** Use either the plugin setting (`Install.ps1 -ApiKey`, or
`/plugin configure localcoder@localcoder`) or a `LOCALCODER_API_KEY` user
environment variable. A newly set variable is picked up without a restart.
Claude never sees the key.

Remove it from Claude with `X:\dev\LocalCoder\Install.ps1 -Uninstall`.

The PowerShell commands below still work on their own, for scripting or for
running `Watch-LocalCoderQueue` in your own terminal.

- [Requirements](#requirements)
- [Install and import](#install-and-import)
- [Register, update, remove a project](#register-update-remove-a-project)
- [Daily use](#daily-use)
- [Configuration](#configuration)
- [Providers and credentials](#providers-and-credentials)
- [Footprint: what touches the repo, and what does not](#footprint-what-touches-the-repo-and-what-does-not)
- [Tests and acceptance](#tests-and-acceptance)

## Requirements

- Windows, PowerShell 7 (`pwsh`) or Windows PowerShell 5.1.
- `git`, the GitHub CLI `gh` (logged in), and a worker: [Aider](https://aider.chat)
  (the default) or [Goose](https://github.com/aaif-goose/goose) 1.56 or later,
  on `PATH` or named by `Aider.Exe` / `Goose.Exe` in the project config.
- An inference server: LM Studio locally, or any OpenAI-compatible endpoint.

**Execution policy.** Importing a module runs its `.psm1`, which an execution
policy of `Restricted` (the Windows PowerShell 5.1 default) blocks. PowerShell 7
defaults to `RemoteSigned` and works as is. On 5.1, either use `pwsh`, or allow
local scripts for your user yourself:

```powershell
Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
```

LocalCoder never changes this for you.

## Install and import

Clone this repo to `X:\` (projects, worktrees and this tool live on `X:\`):

```powershell
git clone https://github.com/phoennixnova/LocalCoder.git X:\dev\LocalCoder
Import-Module X:\dev\LocalCoder\LocalCoder.psd1
```

To have the commands in every session, add that `Import-Module` line to your
`$PROFILE` yourself; nothing here edits your profile. Updating the tool is
`git -C X:\dev\LocalCoder pull` - every project picks it up, because nothing was
copied anywhere.

## Register, update, remove a project

**Register** (from anywhere; `-RepoRoot` defaults to the current directory):

```powershell
Register-LocalCoderProject -RepoRoot X:\dev\app -TestCommand 'npm.cmd test' -SetupCommand 'npm.cmd ci' -Model 'qwen/qwen3-coder-30b' -ContextWindow 65536
```

With the plugin installed, asking Claude to turn LocalCoder on does this for you.

Registering creates tool-side state in `<home>\<project-id>\`, where `<home>`
is `$env:LOCALCODER_HOME` or, by default, `projects\` under this module (which
this repo's `.gitignore` excludes):

| File | What it is |
|---|---|
| `project.psd1` | The one config file for the project. Edit it freely. |
| `conventions.md` | Read-only context for the worker (from `templates\`). Edit it. |
| `baseline.json` | Footprint snapshot taken at first registration. |
| `aider\` | Aider's config, model settings and metadata - regenerated every run. |
| `goose\` | Goose's config, sessions db, logs and model catalog (`GOOSE_PATH_ROOT`), when `Worker = 'goose'`. |
| `logs\` | Per task and attempt (`task-<n>.a<k>.*`): prompts, worker output (Goose's stream-json events), setup and test logs. |
| `status.json` | The heartbeat: what the current or last task is doing. See `Get-LocalCoderStatus`. |

It also creates the four state labels on GitHub (`-SkipLabels` to skip). The
GitHub repo is derived from a `github.com` origin, or pass `-GitHubRepo owner/name`.

**How a project is identified.** The normalised `origin` URL wins; the repo's
main toplevel path is the fallback for a repo with no origin and the
tie-breaker if two registrations share an origin. Origin survives moving or
re-cloning the checkout. The main toplevel is found with `--git-common-dir`, so
every command resolves the same project from the main checkout, any
subdirectory, or a task worktree. Every command also takes `-Project` (an id, a
name, or a path inside the repo).

**Verify** (read-only; run it any time):

```powershell
Test-LocalCoderProject
```

It reports config, that state and worktrees are outside the repo, origin, base
branch, that the credential resolves (never printing it), Aider, context files,
GitHub labels, the model's readiness with its guarantee, and the footprint
against the baseline. Exit 0 means no failures.

**Update**: edit `project.psd1`, or re-run `Register-LocalCoderProject` with
just the settings to change (`-SetupCommand ...`, `-Model ...`). The baseline is
kept unless you pass `-ResetBaseline`.

**Remove**:

```powershell
Unregister-LocalCoderProject -Project X:\dev\app
```

It deletes the tool-side state only, after comparing the repo against the
baseline, and says whether the repo is untouched. It refuses while task
worktrees exist (they hold unmerged work); `-Force` removes the state anyway and
leaves them. GitHub labels stay, since the issue history uses them.

`Get-LocalCoderProject` lists registered projects.

## Daily use

```powershell
New-LocalCoderTask -Title 'Add subtract()' -Body 'Add subtract(a, b) to calc.py with a test.' -Files src/calc.py, tests/test_calc.py
Test-LocalCoderModel                 # read-only readiness check
Invoke-LocalCoderTask                # run the oldest queued task (or -Issue 12)
Watch-LocalCoderQueue                # supervisor: run tasks as they arrive
Merge-LocalCoderTask -Issue 12       # the merge gate, after you review the PR
Get-LocalCoderStatus                 # live progress of the running task, or how the last one ended
```

| Command | What it does | Exit codes |
|---|---|---|
| `New-LocalCoderTask` | Files an issue labelled `agent:queued`. `-Files` become a `Files:` line passed to Aider as `--file`. | 0, 1 |
| `Test-LocalCoderModel` | Provider's read-only readiness check, with the guarantee it can give. Never sends an inference request. | 0 ready, 3 not |
| `Invoke-LocalCoderTask` | Model check first; then claim, worktree at `<repo>.worktrees\task-<n>`, setup on a fresh worktree, then one attempt: the worker (Aider or Goose) with a hard timeout, judge by commits, protected paths, tests. A retryable failure gets one more attempt with the failure fed back. Then push, PR, `agent:review`. A failure after the claim moves the issue to `agent:blocked` with a comment naming its failure category. | 0 review/empty, 1 blocked, 3 model not ready |
| `Get-LocalCoderStatus` | Reads the heartbeat: phase, attempt, the worker's last event, tool calls, tokens, failure category. Verdict `running`, `silent`, `orphaned` or `finished`. | 0, 1 no status yet, 2 silent/orphaned |
| `Watch-LocalCoderQueue` | Polls; while the model is down it claims nothing, prints the reason once, and prints once when it is back. `-MaxPolls`, `-MaxTasks`, `-PollSeconds`. | 0 |
| `Merge-LocalCoderTask` | Conflict markers, rebase in progress, dirty worktree, fetch, rebase **in the worktree**, protected paths, tests on the rebased result, `push --force-with-lease`, PR by head branch, squash merge, cleanup. `-NoMerge` stops after the push. | 0, 1, 2 rebase conflict, 4 markers |

Exit codes land in `$LASTEXITCODE`; the commands never call `exit`, so they
cannot close your shell. `-PassThru` returns a result object.

One GPU means one worker: `Invoke-LocalCoderTask` and `Watch-LocalCoderQueue`
hold an exclusive lock (`<home>\worker.lock`) and a second one refuses. The OS
releases it if the process dies.

Supervisors are meant to run in your own terminal, where they survive any
editor or assistant session closing.

## Configuration

`project.psd1` is a PowerShell data file (comments allowed, never executed).
Registration writes every key with its default; the ones you will touch:

| Key | Default | Meaning |
|---|---|---|
| `BaseBranch` | origin's HEAD, else `main` | Branch tasks start from and merge into |
| `BranchPrefix` | `localcoder/task-` | Task branches are `<prefix><issue>` |
| `SetupCommand`, `SetupTimeoutSeconds` | `''`, 900 | Runs only on a freshly created worktree |
| `TestCommand`, `TestTimeoutSeconds` | required, 1800 | Run by the worker and again by the merge gate |
| `Worker` | `aider` | The coding agent: `aider` or `goose` |
| `WorkerTimeoutSeconds` | 1800 | Hard timeout around the worker; the process tree is killed |
| `WorkerStallSeconds` | 600 | No worker output for this long and the worker is killed as stalled |
| `WorkerRetries` | 1 | One more attempt after a retryable failure (0 turns retries off) |
| `PollSeconds` | 30 | Supervisor poll interval |
| `ProtectedPaths` | `.gitignore`, `.gitattributes` | A diff touching any of these rejects the task |
| `ContextFiles` | `conventions.md` | Read-only context; relative to the state dir, or absolute |
| `WorktreeRoot` | `<repo>.worktrees` | Must be outside the repo |
| `Labels` | `agent:queued/claimed/review/blocked` | State labels |
| `Provider` | LM Studio | See below |
| `Aider` | `Exe`, `EditFormat`, `MapTokens`, `ExtraArgs` | Aider options |
| `Goose` | `Exe`, `MaxTurns` (50), `Extensions` (`developer`), `ExtraArgs` | Goose options |

Setup and test commands are PowerShell command lines, run as a child of the
PowerShell you are using, in the worktree, with the same git safety settings as
every other git call. Use `npm.cmd`, not `npm`. The exit status is the last
command's.

**Protected path patterns** are repo-relative and case-insensitive: `*` and `?`
within a segment, `**` across segments, `dir/` for everything under a
directory. As in `.gitignore`, a pattern with no slash except a trailing one
matches at any depth (`.gitignore` also protects nested ones; `docs/` protects
every `docs` directory); a slash elsewhere anchors it at the repo root
(`src/db/`).

## Workers, retries and failure categories

**Which workers this machine has** is set once per machine, not per project.
In the Claude plugin's options (Customize > Plugins > localcoder):

| Plugin option | Environment variable | Meaning |
|---|---|---|
| Default worker | `LOCALCODER_DEFAULT_WORKER` | `aider` or `goose`: what a newly enabled project uses |
| Disabled worker | `LOCALCODER_DISABLED_WORKER` | `aider` or `goose` when it is not installed: never run or checked, and refused for a project |
| Goose path | `LOCALCODER_GOOSE_EXE` | goose.exe's full path when it is not on `PATH` (a project's `Goose.Exe` wins) |

From a terminal, set the environment variables at user scope instead, e.g.:

```powershell
[Environment]::SetEnvironmentVariable('LOCALCODER_DEFAULT_WORKER', 'goose', 'User'); [Environment]::SetEnvironmentVariable('LOCALCODER_GOOSE_EXE', 'D:\aitools\goose\goose-package\goose.exe', 'User')
```

A task whose project uses a disabled worker is refused before anything is
claimed. `Install.ps1` requires only the default worker; the other is optional.

`Worker = 'goose'` runs Goose headless (`goose run --output-format stream-json`)
instead of Aider. Goose edits files through its own tools and can run the test
command itself; LocalCoder then commits what it left.

Both workers are run streaming, which gives:

- **Heartbeat.** `status.json` is rewritten about once a second with the time of
  the worker's last output and its progress: Goose's events, tool calls and
  failed tool calls; Aider's output lines and applied edits; tokens for both.
  `Get-LocalCoderStatus` (or the plugin's `progress` tool) reads it.
- **Stall watchdog.** No output for `WorkerStallSeconds` and the worker is
  killed as `worker-stalled`, without waiting out `WorkerTimeoutSeconds`.
- **Dead-server cut-off.** Aider retries an unreachable server with backoff for
  minutes; after four connection retries LocalCoder stops it as
  `provider-unreachable`.
- **Specific errors.** Goose reports authentication, context overflow and
  connection failures as typed events; for Aider they are read from its
  `litellm` error lines. Either way they become `provider-auth`,
  `context-overflow` or `provider-unreachable`, not `no-changes`.

Goose's system prompt and tool definitions take 4,000-20,000 tokens of context
before any file is read, so load the model with a generous context.

Every way a task ends blocked has a **failure category**, named in the issue
comment, the status file and the `-PassThru` result:

| Category | Retried | Meaning |
|---|---|---|
| `setup` | no | Setup command failed or timed out |
| `task-files` | no | The issue's `Files:` line is unusable |
| `provider-auth` | no | The model server refused the credential |
| `provider-unreachable` | no | The model server could not be reached |
| `context-overflow` | no | The conversation outgrew the loaded context |
| `worker-timeout` | no | Ran past `WorkerTimeoutSeconds` |
| `worker-stalled` | yes | No output for `WorkerStallSeconds` |
| `worker-crash` | yes | The worker exited abnormally |
| `turn-limit` | yes | Used all `Goose.MaxTurns` without changing anything |
| `no-changes` | yes | Finished without changing a file |
| `protected-path` | yes | The diff touches a protected path |
| `tests` | yes | Changed files, tests fail |
| `push`, `pull-request`, `error` | no | After the worker: git push, gh, or LocalCoder itself |

A retry gets the original prompt plus the failure. After `tests` it keeps the
first attempt's commits and asks for a fix; after anything else the worktree is
reset to the base branch first. The PR body lists any failed attempt.

**Watching from outside.** `Get-LocalCoderStatus` sets exit code 2 when the
worker has gone silent or the LocalCoder process itself is gone (`orphaned`:
killed, crashed, machine slept), so a scheduled check can act on the code alone:

```powershell
Import-Module X:\dev\qwen-worker\LocalCoder.psd1; Get-LocalCoderStatus -Project X:\App-Projects\MyApp; if ($LASTEXITCODE -eq 2) { Write-Warning 'LocalCoder needs attention' }
```

## Providers and credentials

The model and its connection are configuration. Switching from LM Studio to
another runtime or a remote endpoint means editing the `Provider` block:

```powershell
Provider = @{
    Kind            = 'lmstudio'                    # or 'openai-compatible'
    BaseUrl         = 'http://localhost:1234/v1'    # the OpenAI-compatible base
    Model           = 'qwen/qwen3-coder-30b'
    ContextWindow   = 65536                         # what Aider is told it may send
    MaxOutputTokens = 8192
    Credential      = @{ Source = 'none' }
}
```

| Kind | Readiness check | Guarantee |
|---|---|---|
| `lmstudio` | `GET <host>/api/v1/models` (fallback `/api/v0/models`) | **resident**: load state and loaded context come from the server, so "not loaded" declines the work and a smaller loaded context is refused with both numbers |
| `openai-compatible` | `GET <BaseUrl>/models` | **listed**: reachable and the model is listed; load state and context are unknown, and the check says so every time |

No check ever sends a completion. See [PROVIDERS.md](PROVIDERS.md) for what
each guarantee does and does not cover, and how to add a provider.

**Credentials are never stored** in this repo or a project. The config says
where the key is; the module reads it at run time and hands it only to the
Aider child process's environment, never to your session:

| `Credential` | Where the key comes from |
|---|---|
| `@{ Source = 'none' }` | No key (a local server with authentication off). A placeholder is sent to Aider; no `Authorization` header on checks. |
| `@{ Source = 'env'; Name = 'OPENROUTER_API_KEY' }` | An environment variable you set yourself, e.g. in your profile or user environment |
| `@{ Source = 'wincred'; Target = 'localcoder/openrouter' }` | A Windows Credential Manager *generic* credential; the password field is the key |

To store a key in Credential Manager: Control Panel > Credential Manager >
Windows Credentials > Add a generic credential (internet or network address =
the `Target`), or `cmdkey /generic:localcoder/openrouter /user:api /pass` (it
prompts for the password). Register with `-CredentialEnv NAME` or
`-CredentialTarget TARGET`.

**A local server that requires an API key** (LM Studio with authentication
on, llama.cpp `--api-key`, vLLM `--api-key`, ...) uses the same two sources.
The key goes as `Authorization: Bearer <key>` on every readiness check and as
`OPENAI_API_KEY` to Aider:

The recommended setup, and the one to share with others, is an environment
variable with the conventional name `LOCALCODER_API_KEY`. Each person sets the
variable once on their own machine; the project config only names it:

```powershell
[Environment]::SetEnvironmentVariable('LOCALCODER_API_KEY', 'paste-the-server-key-here', 'User')
$env:LOCALCODER_API_KEY = [Environment]::GetEnvironmentVariable('LOCALCODER_API_KEY', 'User')
Register-LocalCoderProject -CredentialEnv LOCALCODER_API_KEY
Test-LocalCoderModel
```

The first line persists it for future sessions; the second loads it into the
current one. To keep the key out of the environment instead, use Credential
Manager: `cmdkey /generic:localcoder/local /user:api /pass` then
`Register-LocalCoderProject -CredentialTarget 'localcoder/local'`.

If the server answers 401/403, `Test-LocalCoderModel` says so instead of
reporting the server as down: "requires an API key" when the credential is
`none`, "credential was refused" when the key is wrong.

Loading a config refuses any value that looks like a key (`sk-...`, `ghp_...`,
JWTs, private keys, ...) or a key-named setting holding a string.

## Footprint: what touches the repo, and what does not

| Thing | Where it lives |
|---|---|
| Config, conventions, baseline, logs | Tool-side state dir |
| Claude plugin | Installed for your user from this clone; it keeps nothing in projects |
| Aider config, model settings, model metadata | Tool-side, passed with `--config`, `--model-settings-file`, `--model-metadata-file` |
| Aider `.env`, `.aiderignore` | Empty tool-side files passed with `--env-file`, `--aiderignore`, so the repo's are never read |
| Aider chat/input/LLM history | Tool-side `logs\`, via `--chat-history-file`, `--input-history-file`, `--llm-history-file` |
| `.gitignore` | Never edited: `--no-gitignore` (verified: Aider's defaults add `.aider*` to it) |
| Worktrees | `<repo>.worktrees\`, a sibling of the repo |
| Aider's repo-map cache `.aider.tags.cache.v<N>` | Written into the **worktree**; Aider has no option to move it. The merge gate's dirty check disregards it by name. It is never in the main checkout and disappears with the worktree. |
| Goose config, sessions, logs | Tool-side `goose\` via `GOOSE_PATH_ROOT`; `--no-profile` ignores any Goose config; your own `%APPDATA%\Block\goose` is never read |
| Goose in the worktree | Nothing. It reads a project's `.goosehints` if there is one (the project's file). LocalCoder commits Goose's edits; Goose never commits |
| Branches, commits, PRs | `localcoder/task-*` branches - the point of the tool |

Two limits worth knowing:

- Aider also *merges* any `.aider.model.settings.yml` or
  `.aider.model.metadata.json` it finds in the git root, the working directory
  or your home directory. LocalCoder writes none of them; if a project or your
  home already has them, Aider will merge them with the tool-side files.
- A task worktree is registered in the repo's `.git\worktrees`, which is how git
  worktrees work. It goes away when the merge gate removes the worktree.

## Tests and acceptance

```powershell
pwsh -NoProfile -File X:\dev\LocalCoder\tests\Run-Tests.ps1
pwsh -NoProfile -File X:\dev\LocalCoder\acceptance\Run-Acceptance.ps1 -Recreate -RealLmStudio
```

The unit tests (Pester 3.4, which ships with Windows) cover the pure logic -
protected-path matching, conflict-marker detection, context-window
comparison, config validation, project identification, provider selection -
plus the merge gate's ordering against throwaway repos.

The acceptance harness builds a throwaway repo at `X:\dev\localcoder-scratch`
and runs the acceptance table offline, with real Aider against a fake inference
server (`acceptance\fake_server.py`) and a GitHub CLI stub (`acceptance\gh_stub.py`).
`-RealLmStudio` adds read-only checks against LM Studio on `localhost:1234`. It
needs Python 3 for the fakes (standard library only).
