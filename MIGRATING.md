# Migrating a project off a copied `agent/` folder

The old setup put the loop into each project: an `agent/` folder of scripts, a
generated `agent/config.ps1`, a `CONVENTIONS.md`, and three Aider files in the
project root (`.aider.conf.yml`, `.aider.model.settings.yml`,
`.aider.model.metadata.json`), with `.gitignore` entries to manage them. With
LocalCoder, all of that lives tool-side, so the project ends up with **none of
it** - including the `.gitignore` lines.

Two variants exist in the wild, and the steps cover both:

- **Ignored**: `agent/` and the Aider files are kept out of git by `.gitignore`.
- **Tracked**: they are committed, with `.gitignore` re-including them
  (`!.aider.conf.yml` and so on). `qwen-lab` is this variant.

Check which you have:

```powershell
git -C X:\dev\app ls-files agent .aider.conf.yml .aider.model.settings.yml .aider.model.metadata.json CONVENTIONS.md
```

Anything listed is tracked.

## 1. Finish or park the work in flight

The old scripts used `qwen/task-<n>` branches; LocalCoder defaults to
`localcoder/task-<n>`. Either merge the outstanding tasks with the old
`agent\Merge-Task.ps1` first (simplest), or keep the old prefix for now by
registering with it (step 3) and change it once the queue is drained. Issues
already labelled `agent:*` carry over: the label names are the same.

Stop any running `Watch-Tasks.ps1`.

## 2. Note what the old config said

From `agent\config.ps1` and the root Aider files, write down:

| Old | New (`Register-LocalCoderProject` / `project.psd1`) |
|---|---|
| `RepoRoot`, `WorktreeRoot` | Derived; `WorktreeRoot` defaults to the same `<repo>.worktrees` |
| `GitHubRepo` | Derived from a GitHub origin, or `-GitHubRepo` |
| `ModelId` | `-Model` |
| `LmStudioBase` | `-BaseUrl` (same value, the `/v1` base) |
| `BaseBranch`, `TestCommand`, `PollSeconds` | Same names |
| `WorkerTimeout` | `WorkerTimeoutSeconds` |
| `BranchPrefix` (`qwen/task-`) | `BranchPrefix` (default `localcoder/task-`) |
| `max_input_tokens` in `.aider.model.metadata.json` | `-ContextWindow` |
| `max_output_tokens` | `-MaxOutputTokens` |
| `edit-format`, `map-tokens` in `.aider.conf.yml` | `Aider.EditFormat`, `Aider.MapTokens` |
| `CONVENTIONS.md` | Copy its text into the tool-side `conventions.md` after registering |

New settings the old scripts did not have: `SetupCommand` (runs on a fresh
worktree), `ProtectedPaths`, the timeouts for setup and tests.

## 3. Register with LocalCoder

```powershell
Import-Module X:\dev\LocalCoder\LocalCoder.psd1
Register-LocalCoderProject -RepoRoot X:\dev\app -TestCommand 'python -m pytest -q' -Model 'qwen/qwen3-coder-30b' -ContextWindow 65536
```

Add `-SetupCommand '...'` if the project needs one. To keep the old branch
prefix while old branches are open, edit `BranchPrefix = 'qwen/task-'` in the
generated `project.psd1`.

Copy your conventions:

```powershell
Copy-Item X:\dev\app\CONVENTIONS.md (Join-Path (Get-LocalCoderProject -Project X:\dev\app).StateDir 'conventions.md')
```

The baseline taken now will list `agent/` and the `.aider*` files as **legacy**
(reported, not failed).

## 4. Remove the old files from the project

Delete the old Aider history and cache files, which were never meant to be in
the repo:

```powershell
Remove-Item X:\dev\app\.aider.chat.history.md, X:\dev\app\.aider.input.history -ErrorAction SilentlyContinue
Remove-Item X:\dev\app\.aider.tags.cache.v4 -Recurse -ErrorAction SilentlyContinue
```

**If the files are tracked**, remove them in a commit:

```powershell
git -C X:\dev\app rm -r agent .aider.conf.yml .aider.model.settings.yml .aider.model.metadata.json
git -C X:\dev\app rm CONVENTIONS.md
```

(skip `CONVENTIONS.md` if the project wants to keep it for humans.)

**If they are ignored**, they are not in git; delete them from disk:

```powershell
Remove-Item X:\dev\app\agent -Recurse
Remove-Item X:\dev\app\.aider.conf.yml, X:\dev\app\.aider.model.settings.yml, X:\dev\app\.aider.model.metadata.json
```

## 5. Remove the `.gitignore` entries it no longer needs

LocalCoder never relies on `.gitignore`, so every line that existed for the old
setup goes. Typical lines:

```gitignore
.aider*
!.aider.conf.yml
!.aider.model.settings.yml
!.aider.model.metadata.json
agent/
agent/logs/
agent/config.ps1
CONVENTIONS.md
```

Remove whichever of these the project has; keep everything that is the
project's own (`__pycache__/`, `node_modules/`, ...). Then commit, together with
step 4 if the files were tracked:

```powershell
git -C X:\dev\app add .gitignore
git -C X:\dev\app commit -m "Remove the copied agent loop; LocalCoder runs it tool-side"
```

`.gitignore` is a default protected path, so the worker can never make this
edit; it is yours to make.

**Why `.aider*` can go too:** Aider is passed every config, settings and history
file by absolute path to tool-side storage, and `--no-gitignore` stops it adding
`.aider*` back. The one file it still writes, the repo-map cache
`.aider.tags.cache.v4`, lands only in task worktrees, which the merge gate's
dirty check disregards by name and which are deleted after merging. It never
appears in your main checkout.

## 6. Retake the baseline and verify

The `.gitignore` changed on purpose, so retake the baseline:

```powershell
Register-LocalCoderProject -RepoRoot X:\dev\app -ResetBaseline
Test-LocalCoderProject -Project X:\dev\app
```

Everything should be `OK` (an unloaded model is a `NOTE`). From here on, the
footprint check fails if `.gitignore` changes or a tool file appears.

## 7. Run one task by hand

```powershell
Set-Location X:\dev\app
New-LocalCoderTask -Title 'Trivial change' -Body 'Add a docstring to <function> in <file>.' -Files <file>
Invoke-LocalCoderTask
Merge-LocalCoderTask -Issue <n> -NoMerge     # rebase + retest + push, then review the PR
```

Then `git status` in the main checkout should be clean, with no new untracked
files.

## Going back

`Unregister-LocalCoderProject -Project X:\dev\app` removes the tool-side state
and confirms the repo is untouched. Nothing in the project depended on
LocalCoder, so there is nothing else to undo.
