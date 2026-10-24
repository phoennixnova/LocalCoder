---
name: localcoder
description: Delegate mechanical coding tasks to the local model through LocalCoder (GitHub issue queue, isolated worktree, tests, PR), review its PRs, and run the merge gate. Use when the user asks to hand work to the local model / LocalCoder / Qwen, to queue, run, review or merge a LocalCoder task, or to turn LocalCoder on or off for a project. Arguments - status | enable | disable | task <description> | run | review <issue> | merge <issue>.
---

# LocalCoder

LocalCoder is a PowerShell module installed once, outside every project, at:

    {{MODULE_PATH}}

It lets a local model (LM Studio or any OpenAI-compatible server) take small,
well-specified coding tasks from a GitHub issue queue. It works in a git
worktree outside the repo, runs the project's tests, and opens a PR. You (Claude)
and the user are the reviewers and the merge gate.

**LocalCoder is not part of the project.** Never write any LocalCoder file into
the repo: no config, no notes, no `.gitignore` lines, no CLAUDE.md entries. All
of its state lives tool-side. Its specification is
`{{MODULE_DIR}}\BEHAVIOR.md`; read it before doing anything unusual.

## Running commands

Every PowerShell call is a fresh process, so import the module in the same
command each time. Run it from the project's directory:

```powershell
Import-Module '{{MODULE_PATH}}'; Get-LocalCoderProject -Current
```

The commands set `$LASTEXITCODE` and never call `exit`. Commands you give the
user to paste must be PowerShell: `;` not `&&`, `$env:NAME = 'v'; cmd`, and
`npm.cmd`, not `npm`.

## Is it on for this project?

A project is **on** when it is registered. Check with
`Get-LocalCoderProject -Current`. It returns the project, or prints an error and
sets `$LASTEXITCODE` to 1 when the repo is not registered. If it is off, tell the
user and offer to turn it on. Do not queue tasks for a project that is off.

`/localcoder status`: run `Test-LocalCoderProject` (read-only). It checks the
config, the credential, Aider, GitHub labels, the model and the footprint. Then
summarise the result.

## Turning it on: `/localcoder enable`

1. Work out the test command from the project (`package.json` scripts,
   `pyproject.toml`, `*.sln`, `Makefile`, ...) and a setup command if a fresh
   checkout needs one (`npm.cmd ci`, `pip install -e .`, ...). Ask the user if
   either is unclear. Tests are the gate, so the test command must be right.
2. Ask which model and context window the server has loaded, unless the user
   already said. The defaults are LM Studio at `http://localhost:1234/v1`.
3. If the server requires an API key, the key goes in an environment variable
   the user sets themselves (convention: `LOCALCODER_API_KEY`). Never ask for
   the key, read it, or put it in a command.
4. Register it:

```powershell
Import-Module '{{MODULE_PATH}}'; Register-LocalCoderProject -TestCommand 'npm.cmd test' -SetupCommand 'npm.cmd ci' -Model 'qwen/qwen3-coder-30b' -ContextWindow 65536 -CredentialEnv LOCALCODER_API_KEY
```

   Leave out `-CredentialEnv` when the server has no key, and `-SetupCommand`
   when none is needed. Re-running with only the settings that changed updates
   the registration.
5. Run `Test-LocalCoderProject` and report what it found.

`/localcoder disable`: `Unregister-LocalCoderProject`. It deletes the tool-side
state only and confirms the repo is untouched. It refuses while task worktrees
exist, because they hold unmerged work. Do not pass `-Force` without the user's
say-so.

## What to delegate

The local model is good at **mechanical, well-specified** work: a function with
a clear contract, a test for existing behaviour, a rename, a small bug with a
known fix, boilerplate. It is a poor fit for anything that needs design
judgement, touches many files, or has requirements you cannot state precisely.
Keep those yourself.

A good task names its files and the exact behaviour, including the test to add:

```powershell
Import-Module '{{MODULE_PATH}}'; New-LocalCoderTask -Title 'Add subtract()' -Body 'Add subtract(a, b) to src/calc.py returning a - b. Add test_subtract in tests/test_calc.py asserting subtract(5, 3) == 2.' -Files src/calc.py, tests/test_calc.py
```

`-Files` must list every file the worker may edit. Files that are not listed are
read-only context at most.

## Running a task: `/localcoder run`

1. `Test-LocalCoderModel` is read-only and never loads a model. Exit 3 means
   not ready. Report the reason and stop: LocalCoder never loads a model, so the
   user loads it in LM Studio.
2. `Invoke-LocalCoderTask` (or `-Issue <n>`) runs the oldest queued task. It can
   take up to the worker timeout plus the tests (30 minutes or more by default),
   so run it in the background. Exit 0 means a PR is in review, 1 blocked (the
   issue has a comment naming the gate that failed), 3 model not ready.
3. `Watch-LocalCoderQueue`, the supervisor, belongs in the user's own terminal.
   Do not start it yourself. One GPU means one worker, and the second one
   refuses.

## Reviewing: `/localcoder review <issue>`

The PR head is `localcoder/task-<issue>`. Review it as code from someone you do
not trust yet:

- Diff with **three dots**: `git diff origin/<base>...origin/localcoder/task-<issue>`.
  Two dots fabricates phantom deletions.
- **Green tests do not mean the task was done.** Check that every file the task
  named is in the diff, that the requested test exists and asserts something
  real, and that it would fail if the change were reverted.
- Expect plausible-looking but subtly wrong code. Check error paths.
- If it is wrong, say what and either fix it on the branch yourself or comment
  on the PR. Do not merge a wrong PR to fix it later.

## Merging: `/localcoder merge <issue>`

Merging is the user's decision. Ask before running it unless they already told
you to merge this one.

```powershell
Import-Module '{{MODULE_PATH}}'; Merge-LocalCoderTask -Issue 12
```

It refuses on conflict markers (exit 4). It rebases inside the worktree, re-runs
the tests on the rebased result, pushes with `--force-with-lease` and squash
merges. Exit 2 means a rebase conflict, with the worktree left mid-rebase at
`<repo>.worktrees\task-<n>`. Resolve it there, `git rebase --continue`, and run
the merge again. `-NoMerge` stops after the push.

If the project requires an index or log update with every change, make it in
the same change as the merge, never as a follow-up.
