---
name: localcoder
description: Hand mechanical coding tasks to the local model through LocalCoder (GitHub issue queue, isolated worktree, tests, PR), review its PRs, and run the merge gate. Use when the user asks to hand work to the local model / LocalCoder / Qwen, to queue, run, review or merge a LocalCoder task, to turn LocalCoder on or off for a project, or when a "LocalCoder ... finished" message arrives.
---

# LocalCoder

LocalCoder lets a local model (LM Studio, or any OpenAI-compatible server) take
small, well-specified coding tasks from a GitHub issue queue. It works in a git
worktree outside the repo, runs the project's tests, and opens a PR. You and the
user review the PR and decide whether to merge.

Use the `mcp__localcoder__*` tools for everything. They run LocalCoder for the
current project. Never tell the user to import a module or run LocalCoder in a
terminal. The only exception is `Watch-LocalCoderQueue`, which they may choose
to run themselves.

**LocalCoder is not part of the project.** Never write any LocalCoder file into
the repo: no config, no notes, no `.gitignore` lines, no CLAUDE.md entries. Its
state lives outside the repo.

## Is it on?

A project is on once it is registered. `status` says whether it is (read-only).
If it is off, offer to turn it on. Do not queue tasks for a project that is off.

## Turning it on

1. Work out the test command from the project (`package.json` scripts,
   `pyproject.toml`, `*.sln`, ...). Also work out a setup command if a fresh
   checkout needs one (`npm.cmd ci`, `pip install -e .`). Use `npm.cmd`, never
   `npm`. Tests are the gate, so get the test command right, and ask the user
   when it is unclear.
2. Call `models` and pick the loaded coding model. Its loaded context is the
   `ContextWindow`. If several are loaded, or none is, ask the user.
3. If `models` reports that the server requires an API key, pass
   `CredentialEnv: 'LOCALCODER_API_KEY'`. The key itself is set by the user, in
   the plugin's settings or as a Windows environment variable. Never ask for the
   key, read it, or put it in a command.
4. Ask whether you may hand sub-tasks to the local model on your own from now
   on, without asking each time. If yes, include `AutoDelegate: true`.
5. Leave out `Worker` unless the user names one: the plugin's Default worker
   option decides. If `enable` says the worker is disabled, tell the user it is
   switched off in the plugin options (it is not installed on this machine).
6. Call `enable`, then `status`, and report what still needs attention.

## Auto-delegation (standing permission)

`AutoDelegate` is the user's one-time permission for this project. While it is
on, a "LocalCoder auto-delegation is ON" note joins your instructions, and you
treat the local model like a sub-agent. Hand off mechanical, well-specified
sub-tasks with `delegate` as you come across them, without asking, as long as
your next step does not wait on them. `delegate` checks the model first: if the
model is not loaded it files nothing, and you do the work yourself. Several
delegated tasks queue behind each other, because one local worker runs at a
time. If the user withdraws the permission ("stop delegating to LocalCoder"),
call `enable` with `AutoDelegate: false`.

Without the permission, use `delegate` or `new_task` only when the user asks.

`enable` with only the changed fields updates the settings. `disable` turns the
project off and confirms the repo is untouched. It refuses while task worktrees
hold unmerged work, so pass `Force` only with the user's say-so.

## What to delegate

The local model is good at mechanical, well-specified work: a function with a
clear contract, a test for existing behaviour, a rename, a small fix you can
describe exactly, or boilerplate. Keep anything that needs design judgement,
spans many files, or has requirements you cannot state precisely.

`delegate` and `new_task` take a Title, a Body and Files. The Body names the
exact behaviour and the test to add. Files lists every file the worker may edit.
`delegate` files the issue and starts the run in one step. `new_task` only
queues the task, for the user to run later.

## Running

`check_model` is read-only and never loads a model. If it reports not ready,
tell the user to load the model in LM Studio, because LocalCoder never loads
one. `run_task` checks the model again, then starts the worker in the
background and returns at once. Do not poll it. Its result arrives later as a
"LocalCoder task run finished" message. Exit 1 means blocked: the issue has a
comment naming the failure category, so report that. If the user asks how a
run is going, call `progress` (read-only): it shows the phase, the attempt, how
long since the worker's last event, and tool calls. Verdict `silent` or
`orphaned` means the worker or LocalCoder itself stopped; say so.

A run makes at most two attempts: a retryable failure (`tests`, `no-changes`,
`turn-limit`, `worker-stalled`, `worker-crash`, `protected-path`) is retried
once with the failure fed back. A PR that needed the retry says so in its body;
review it with that in mind.

## When a run is blocked

Do not do the worker's job yourself. Never write the task's code on the
`localcoder/task-<n>` branch or in its worktree to get past a failed gate: that
hides the failure, and the PR then claims work the local model did not do.
Report the failure category and the reason, then offer one of:

- Re-run with `run_task` after fixing the cause: a clearer issue body, the
  right Files line, or `enable` with a changed setting (for repeated edit-format
  failures, `Aider.EditFormat` set to `whole` in the project's config). The
  category points at the fix: `provider-auth` / `provider-unreachable` is the
  server or key, `context-overflow` needs a larger loaded context or a smaller
  task, `turn-limit` a narrower task, `tests` / `no-changes` a clearer spec.
- Hand the task back: if the user wants it done now, do it on your own branch
  as ordinary work, with their go-ahead, and close the issue saying so.

## Reviewing (after a run finishes with a PR)

The PR head is `localcoder/task-<issue>`. Review it as code from someone you do
not trust yet:

- Diff with three dots: `git diff origin/<base>...origin/localcoder/task-<issue>`.
  Two dots fabricates phantom deletions.
- Green tests do not mean the task was done. Check that every file the task
  named is in the diff, that the requested test exists and asserts something
  real, and that it would fail if the change were reverted.
- Expect plausible-looking but subtly wrong code. Check error paths.
- Report what you found. If it is wrong, fix it on the branch or comment on the
  PR. Never merge a wrong PR intending to fix it later.

## Merging

Merging is the user's decision. Ask first unless they told you to merge this
one. `merge_task` runs the gate in the background:

1. It refuses if conflict markers remain (exit 4).
2. It rebases inside the worktree and re-runs the tests.
3. It pushes with `--force-with-lease` and squash merges.

Exit 2 means a rebase conflict. The worktree is left mid-rebase at
`<repo>.worktrees\task-<n>`: resolve it there, run `git rebase --continue`, then
call `merge_task` again. If the project requires an index or log update with
every change, make it in the same change as the merge.
