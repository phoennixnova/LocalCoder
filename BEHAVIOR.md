# LocalCoder — behavior specification

Every rule here was established by running the loop, not by design. Each one has
a failure behind it. Do not "simplify" any of them away.

## What this is

A local model takes mechanical coding tasks from a GitHub Issue queue, works in
a git worktree isolated from the main checkout, runs the project's tests, and
opens a PR. A human (or Claude) is the merge gate. Nothing merges itself.

**This extends the developer's toolchain. It is not part of any project it
works on.** See *Footprint* below, which is a hard requirement, not a
preference.

## Hard constraints of the environment

- **Windows, PowerShell only.** `$env:NAME = 'value'; command`, never
  `NAME=value command`. `;` never `&&` — Windows PowerShell 5.1 has no `&&`.
  `npm.cmd` never `npm`, because the execution policy blocks `npm.ps1`.
- **Default storage is `X:\`.** Applications install to `C:\`; projects,
  worktrees and this tool live on `X:\`.
- **One local GPU means exactly one worker.** Two supervisors serialize behind
  the same inference server and race on the queue. The design assumes one.

---

## Footprint — the tool writes nothing into a project repo

A developer must be able to point this at a repo and, when they remove it, find
the repo exactly as it was. No config, no conventions file, no inference-tool
dotfiles, and **no `.gitignore` entries**. Relying on gitignore is itself a
footprint: someone has to maintain those lines and worry about `git add -A`.

So:

1. **Per-project configuration lives tool-side**, in this tool's own directory,
   keyed to the project — not in the project.
2. **A project is identified by something stable**, so the right config is found
   regardless of which directory a command is run from. The repo's toplevel path
   and its `origin` URL are both candidates; decide and document which wins.
3. **Every file the inference driver needs is passed by absolute path** from
   tool-side storage — its config, model settings, model metadata, and any
   read-only context file. None of them live in the project.
   Goose has no such files to pass: it is driven by environment variables and
   flags, with `GOOSE_PATH_ROOT` pointing its config, sessions and logs at
   tool-side state and `--no-profile` ignoring any Goose config it finds.
4. **The driver must not edit the project's `.gitignore`.** Aider does this by
   default; `--no-gitignore` stops it. Verify this against a scratch repo rather
   than trusting it.
5. **The driver's own cache and history files must not make a worktree dirty**,
   because the merge gate refuses on a dirty worktree. Either keep them outside
   the worktree or have the dirty check disregard them by name. Do not solve this
   by committing an ignore rule.
6. **Removing the tool from a project is one command** that deletes only
   tool-side state, and a verify command that confirms the repo is untouched.

The only thing the tool may leave in a project's *history* is what the worker
itself committed on a `localcoder/task-*` branch, which is the point.

A project may choose to document the workflow in its own instructions file.
That is the project's decision and the tool never writes it.

---

## Provider — the model and its connection are configuration

LM Studio on localhost is one case, not the design. The tool must support
swapping the model and the endpoint without touching anything but configuration.

**Per-project provider settings**: provider kind, base URL, model identifier,
and how credentials are obtained. A project may use a local server; another may
use a remote OpenAI-compatible endpoint; a third may use a different local
runtime.

**Credentials are never stored in either repo.** This tool is itself a git
repository, so a key in its own tree is as bad as a key in a project's.
Configuration stores *where to find* a secret — an environment variable name, a
credential-store entry — never the secret. The module sets what the driver needs
in-process only, for the duration of a run.

**The readiness check is provider-specific, and its guarantee varies.** The
no-load rule below is achievable against a server that reports load state
read-only. Against an endpoint that does not, the honest check is
reachability plus the model being listed, and **the tool must say which guarantee
it is giving** rather than silently weakening it. Never substitute a completion
probe for a missing status endpoint — see rule 1.

Known read-only status routes, for the providers that have them:

- **LM Studio**: `GET /api/v1/models` — each model carries `loaded_instances[]`;
  empty means not loaded, and a loaded instance carries
  `config.context_length`. Fallback `GET /api/v0/models` carries
  `state: loaded | not-loaded`. Both sit at the **host root**, not under `/v1`,
  which is the OpenAI-compatible shim and lists downloaded models regardless of
  residency.
- **Other runtimes**: verify from their own documentation before assuming an
  equivalent exists.

---

## The state machine

State lives in git and GitHub Issue labels. There is no database.

| Stage | Represented by |
|---|---|
| Queued | issue carries `agent:queued` |
| Claimed | branch `localcoder/task-<n>` exists |
| Done (worker side) | that branch has commits AND touches nothing protected AND tests pass |
| Awaiting review | issue carries `agent:review`, PR open |
| Failed worker-side | issue carries `agent:blocked`, with a comment naming the failure category |

Labels: `agent:queued`, `agent:claimed`, `agent:review`, `agent:blocked`.

## Rules that each have a failure behind them

### 1. Check the model before claiming anything — read-only

A claim, a worktree and a setup run are all expensive. Discovering a dead
server after them wastes minutes and parks the issue in `agent:blocked` for a
reason the task did not cause.

**The check must never send an inference request.** A chat completion is a JIT
load trigger: an earlier version "verified" the model by sending a 1-token
completion and thereby loaded it, which is the opposite of reporting on it.

Not loaded means **decline the work**. Never load it.

### 2. The declared context window must match the loaded one

The driver is told a maximum input size. If the loaded instance's context is
smaller, it sends more than the server accepts and the overflow is **silent** —
it looks like the model being stupid rather than misconfigured. Refuse with both
numbers named. Where the provider cannot report the loaded context, say the
check is unavailable rather than passing it.

### 3. Every git call disables automatic maintenance

`git gc --auto` can stall at `Deletion of directory '.git/objects/NN' failed.
Should I try again? (y/n)`. In an unattended loop that is not an error, it is a
silent hang. Route every git call through one wrapper passing
`-c gc.auto=0 -c maintenance.auto=false -c core.editor=true`, with
`GIT_TERMINAL_PROMPT=0` set, so anything else that would prompt fails fast.

### 4. Worktrees live outside the repo

At `<repo>.worktrees\task-<n>`, a sibling of the repo. Two reasons, both
sufficient: a worktree inside the tree nests a full checkout inside itself, and
a test runner discovers a second copy of every spec. A third on some repos: an
importer pointed at the tree puts real data one `git add -A` from a commit.

### 5. A fresh worktree needs a setup run before the worker starts

Git worktrees do not share `node_modules`. Without a setup step the worker
edits code that cannot build or test. The setup command is per-project with its
own timeout, and runs **only** on a freshly created worktree.

### 6. The driver's exit code is not a completion signal

Aider exits 0 on a no-op. Judge by git: `rev-list --count
origin/<base>..HEAD`. Zero commits is a failure regardless of what the process
reported.

The common no-op: a task that creates a file under the `diff` edit format.
Aider creates the file empty, the local model answers with a bare code block
instead of a SEARCH/REPLACE edit, and Aider drops it and exits 0. So a task
whose Files include one not in HEAD runs with `--edit-format whole`, and a
zero-commit run whose model did reply says the reply missed the edit format.

Goose does not commit at all. LocalCoder commits whatever it left in the
worktree, then applies the same count, so "Goose said it was done" is never
taken as done either.

### 7. A hard timeout wraps the worker

Guards the tool-call hang class. A stuck worker is killed and the issue moves to
`agent:blocked` rather than wedging the queue.

Both workers stream their output (Goose its events, Aider its reply), which
adds a stall timeout: no output for `WorkerStallSeconds` and the worker is
killed as `worker-stalled`, without waiting out the full timeout. A hung model
server mid-reply is the common cause. A partial line counts as output.

A dead server is the opposite case: Aider retries it with backoff and keeps
printing, so it never stalls. After four connection retries in a row LocalCoder
stops it as `provider-unreachable` instead of waiting out the timeout.

### 8. Protected paths are checked before tests run

A per-project list. The worker's diff is compared against it and the whole task
is rejected on a hit, so the floor does not depend on the model behaving. Use a
**three-dot** diff (`origin/<base>...HEAD`) so only the worker's own changes are
considered.

### 9. The supervisor waits on the model, it does not drain the queue

When the model is unavailable, claim nothing: print the reason once on the way
down, poll, print once on the way back up. An overnight run with the server
crashed must wake to a full queue, not to fifteen issues blocked for a reason
none of them caused.

### 10. The merge gate rebases inside the worktree

Never in the main checkout. A conflicted rebase leaves that worktree mid-rebase
while the base branch stays pristine, and the error message says to resolve it
there.

### 11. Tests re-run AFTER the rebase, not before

The worker's green run only proved the change worked against the base it started
from. The base moves while a worker grinds. A semantic conflict rebases cleanly
and breaks behavior.

**This gate has already caught a real failure**: a human ran `git add -A` on a
file still holding `<<<<<<<`, git accepted that as a resolution, and the rebase
committed the markers. Without the re-run that would have merged.

### 12. Refuse while conflict markers remain

Because of the above. Check **before** the rebase, using the files git reports
as changed (unmerged, staged, unstaged, and branch-vs-base) rather than walking
the tree — a worktree with `node_modules` has ~100k files, and an unchanged
fixture containing marker syntax is not a conflict.

### 13. Push with `--force-with-lease`, never `--force`

Rebasing rewrites the branch, so a push is mandatory; the lease refuses if
anything else moved it.

### 14. Resolve the PR by head branch

**GitHub uses one number sequence for issues and PRs**, so a task's PR number is
never its issue number. Looking it up by head branch is the only correct way.

### 15. PowerShell traps that have bitten

- `$null -ne ""` is **TRUE**. `git branch --list` returns `$null` when nothing
  matches, so `(git branch --list $b) -ne ""` wrongly reports the branch exists.
  Cast: `[bool](git branch --list $b)`.
- A bare comma list in a **function** call is an array literal, not a string.
  `Invoke-Gh issue list --json number,title,body` passes a nested array that
  splats into three arguments. Quote it.
- `Select-String` has no `-Recurse`. That is `Get-ChildItem`.
- A function with a `param()` block cannot collect dash-prefixed tokens like
  `--label` positionally; a bare `$args` function can.
- `$null` passed to a .NET `string` parameter arrives as `""`, not null:
  `[IO.File]::Replace($a, $b, $null)` throws. Pass `[NullString]::Value`.

### 16. One retry, with the failure fed back, and only when it can help

Worker through tests is one attempt. A failure in a retryable category
(`tests`, `no-changes`, `turn-limit`, `worker-stalled`, `worker-crash`,
`protected-path`) gets at most `WorkerRetries` (0 or 1) more attempts, whose
prompt carries the failure. After `tests` the commits stay and the model is
asked to fix them; after anything else the worktree is reset to
`origin/<base>` first, so a rejected diff never leaks into the retry. Machine
failures (server down, bad key, context overflow, setup) and timeouts do not
retry: the same attempt would fail the same way, or has already spent the whole
budget. Every blocked task names one failure category, in the issue comment and
in `status.json`.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Success |
| 1 | Failed (tests red, push rejected, no PR) |
| 2 | Rebase conflict — worktree left mid-rebase for resolution |
| 3 | Model not ready — nothing claimed |
| 4 | Conflict markers remain — nothing touched |

## What belongs to the merger, not the worker

A project may require that every change also updates some index or log. The
worker cannot do this when that path is protected. **The merger does it, in the
same change as the merge** — never as a follow-up.

## Review discipline

- Diff with **three dots**: `git diff <base>...origin/localcoder/task-<n>`. Two dots
  compares branch tips, conflating the worker's changes with whatever the base
  gained meanwhile, and fabricating phantom deletions.
- **Green tests do not mean the task was done.** The gate proves the suite
  passes; it cannot see that a requested test was never written or that one
  asserts nothing. Check that every file the task named is in the diff and that
  a new test fails if the change is reverted.
- Assume plausible-looking but subtly wrong code. Check error paths
  specifically.

## Known warts, accepted

- Filing an issue and the model gate are separate steps, so a refused run leaves
  an orphan issue on `agent:queued`.
- Aider passes commit messages via `-m`, which does not strip comment lines, so
  a message beginning `#` persists into history.
