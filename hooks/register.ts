import type { Register } from 'claude-code'

// LocalCoder as Claude tools. Each tool runs one LocalCoder command in a
// fresh Windows PowerShell with the module imported, in the session's
// directory, so nobody imports anything by hand. The module ships beside this
// plugin (LocalCoder.psd1 at the plugin root). Nothing here writes into the
// project: the module keeps all its state tool-side.

type Field = { type: 'string' | 'integer' | 'boolean' | 'array'; description: string }
type Spec = {
  name: string
  command: string
  description: string
  fields?: Record<string, Field>
  required?: string[]
  timeoutMs?: number
  background?: string // label for a run that outlives the call
  exits?: Record<number, string>
}

const PS_IMPORT = `
if (-not $env:LOCALCODER_HOME -and $env:LOCALCODER_INSTALLED_COPY) { $env:LOCALCODER_HOME = Join-Path $env:USERPROFILE '.localcoder' }
try { Import-Module $env:LOCALCODER_MODULE -Force -ErrorAction Stop }
catch { "LocalCoder module could not be loaded from '$env:LOCALCODER_MODULE': $($_.Exception.Message)"; exit 1 }
`

const PS_RUN = PS_IMPORT + `
$p = @{}
if ($env:LOCALCODER_ARGS) { foreach ($x in ($env:LOCALCODER_ARGS | ConvertFrom-Json).PSObject.Properties) { $p[$x.Name] = $x.Value } }
$global:LASTEXITCODE = 0
try { & $env:LOCALCODER_COMMAND @p *>&1 | Out-String -Width 240 }
catch { "ERROR: $($_.Exception.Message)"; exit 1 }
exit $global:LASTEXITCODE
`

// Is LocalCoder on here, and has the user given standing permission to delegate?
const PS_STATE = PS_IMPORT + `
$p = $null
try { $p = Get-LocalCoderProject -Current 6>$null } catch { }
if (-not $p -or -not $p.Config) { '{"on":false,"auto":false}'; exit 0 }
@{ on = $true; auto = ($p.Config['AutoDelegate'] -eq $true) } | ConvertTo-Json -Compress
`

// Delegation, the part that answers at once: model check, then the issue.
// The caller queues the run itself in the background.
const PS_DELEGATE = PS_IMPORT + `
$a = $env:LOCALCODER_ARGS | ConvertFrom-Json
$proj = Get-LocalCoderProject -Current
if (-not $proj) { exit 1 }
$r = Test-LocalCoderModel -PassThru 6>$null
if (-not $r.Ok) { "MODEL NOT READY: $($r.Reason)"; exit 3 }
$t = New-LocalCoderTask -Title $a.Title -Body $a.Body -Files @($a.Files) -PassThru 6>$null
if ($t -and "$($t.Url)" -match '/issues/([0-9]+)') { "ISSUE $($Matches[1]) $($t.Url)"; exit 0 }
'Could not file the task issue.'; exit 1
`

const AUTO_DELEGATE = [
  "LocalCoder auto-delegation is ON for this project: the user gave standing permission for you to hand sub-tasks to the local model, the way you would hand them to a sub-agent.",
  '',
  "When part of your work is a mechanical, well-specified sub-task (a function with a clear contract, a test for existing behaviour, a rename, boilerplate, a small fix you can describe exactly) that touches a few files you can name and that your next step does not wait on, hand it off with mcp__localcoder__delegate instead of writing it yourself. Do not ask first. Write the Body as a precise spec, including the test to add, and list every file the worker may edit. Keep anything that needs design judgement, spans many files, or blocks what you do next.",
  '',
  "If delegate reports the model is not ready, do the work yourself and move on. While a delegated task runs, carry on with the rest. Its result arrives later as a message: review the PR as the localcoder skill says, and tell the user what came back. Merging still needs the user's yes.",
].join('\n')

const PS_MODELS = `
$root = ("$env:LOCALCODER_BASEURL" -replace '/v1/?$', '').TrimEnd('/')
if (-not $root) { $root = 'http://localhost:1234' }
$key = $env:LOCALCODER_API_KEY
if (-not $key) { $key = [Environment]::GetEnvironmentVariable('LOCALCODER_API_KEY', 'User') }
$h = @{}; if ($key) { $h.Authorization = "Bearer $key" }
try { $r = Invoke-RestMethod "$root/api/v1/models" -Headers $h -TimeoutSec 8 -ErrorAction Stop }
catch {
  $s = $_.Exception.Response.StatusCode.value__
  if ($s -in 401, 403) { "HTTP $s from $root/api/v1/models: the server requires an API key" + $(if ($key) { ' and refused the one configured.' } else { ', and none is configured.' }) }
  else { "No answer from $root/api/v1/models: $($_.Exception.Message)" }
  exit 1
}
"Read-only GET $root/api/v1/models (nothing loaded or sent):"
foreach ($m in $r.models) {
  $ctx = @($m.loaded_instances | ForEach-Object { $_.config.context_length }) -join ','
  "  {0}  type={1}  loaded={2}{3}" -f $m.key, $m.type, ($(if (@($m.loaded_instances).Count) { 'yes' } else { 'no' })), $(if ($ctx) { "  context=$ctx" } else { '' })
}
`

const S = (description: string): Field => ({ type: 'string', description })
const I = (description: string): Field => ({ type: 'integer', description })
const B = (description: string): Field => ({ type: 'boolean', description })

const SPECS: Spec[] = [
  {
    name: 'status',
    command: 'Test-LocalCoderProject',
    description:
      'Read-only check of LocalCoder for the current project: whether it is turned on (registered), config, credential, the worker (Aider or Goose), GitHub labels, model readiness, and that the repo is untouched. Also says whether a task run or merge is in progress.',
    timeoutMs: 120_000,
  },
  {
    name: 'progress',
    command: 'Get-LocalCoderStatus',
    description:
      "Live progress of the running LocalCoder task, or how the last one ended, from the worker's heartbeat file: phase, attempt, seconds since the worker's last event, tool calls, tokens, and the failure category if it ended blocked. Verdict 'silent' or 'orphaned' (exit 2) means the worker or LocalCoder itself has stopped responding. Read-only; safe while a run is in progress.",
    timeoutMs: 30_000,
    exits: { 0: 'running or finished', 1: 'no task has run yet', 2: 'silent or orphaned worker' },
  },
  {
    name: 'projects',
    command: 'Get-LocalCoderProject',
    description: 'Lists every project LocalCoder is turned on for.',
  },
  {
    name: 'models',
    command: '',
    description:
      "Read-only list of the models the local LM Studio server knows, which are loaded and at what context length. Use it to pick Model and ContextWindow before enabling. Never loads a model.",
    fields: { BaseUrl: S("Server base URL; default http://localhost:1234/v1") },
  },
  {
    name: 'enable',
    command: 'Register-LocalCoderProject',
    description:
      "Turns LocalCoder on for the current project, or updates its settings (pass only what changes). All state is kept outside the repo. Work out TestCommand from the project (package.json, pyproject, ...); use npm.cmd, never npm. Pick Model and ContextWindow from the models tool (a loaded model, its loaded context). If the server requires an API key pass CredentialEnv 'LOCALCODER_API_KEY'; never ask for or handle the key itself.",
    fields: {
      TestCommand: S('PowerShell command that runs the tests, e.g. npm.cmd test'),
      SetupCommand: S('Command a fresh worktree needs first, e.g. npm.cmd ci'),
      Model: S('Model id as the server lists it'),
      ContextWindow: I('Context length the model is loaded with'),
      MaxOutputTokens: I('Max tokens per reply'),
      BaseUrl: S('OpenAI-compatible base URL; default http://localhost:1234/v1'),
      ProviderKind: S("'lmstudio' (default) or 'openai-compatible'"),
      CredentialEnv: S('Name of the environment variable holding the API key (LOCALCODER_API_KEY)'),
      NoCredential: B('The server needs no key'),
      GitHubRepo: S('owner/name, when origin is not on github.com'),
      BaseBranch: S('Branch tasks start from and merge into'),
      SkipLabels: B('Do not create the GitHub state labels'),
      Worker: S("Coding agent: 'aider' or 'goose'. Omit to use the plugin's Default worker option; a worker disabled in the plugin options is refused"),
      GooseExe: S('Full path to goose.exe when it is not on PATH'),
      AutoDelegate: B('Standing permission for you to hand sub-tasks to the local model without asking each time. Set it only when the user says so; false withdraws it'),
    },
    timeoutMs: 180_000,
  },
  {
    name: 'disable',
    command: 'Unregister-LocalCoderProject',
    description:
      'Turns LocalCoder off for the current project: deletes its tool-side state and confirms the repo is untouched. Refuses while task worktrees hold unmerged work; Force only with the user\'s say-so.',
    fields: { Force: B('Remove the state even though task worktrees exist (they are left in place)') },
  },
  {
    name: 'check_model',
    command: 'Test-LocalCoderModel',
    description:
      'Read-only readiness check of the configured model (loaded, context matches). Never sends an inference request and never loads a model.',
    timeoutMs: 60_000,
    exits: { 0: 'ready', 3: 'not ready' },
  },
  {
    name: 'new_task',
    command: 'New-LocalCoderTask',
    description:
      'Queues a task for the local model as a GitHub issue. Only for mechanical, well-specified work: name the exact behaviour and the test to add, and list in Files every file the worker may edit.',
    fields: {
      Title: S('Issue title'),
      Body: S('Exact behaviour, constraints, and the test to add'),
      Files: { type: 'array', description: 'Repo-relative paths the worker may edit' },
    },
    required: ['Title', 'Body', 'Files'],
    timeoutMs: 60_000,
  },
  {
    name: 'delegate',
    command: '',
    description:
      'Hands one mechanical, well-specified sub-task to the local model, like a sub-agent: checks the model is loaded (if not, files nothing and says so: do the work yourself), files the task issue, and queues the run in the background. Returns at once; the result arrives later as a message. Use it unasked only when auto-delegation is on for the project.',
    fields: {
      Title: S('Short task title'),
      Body: S('Precise spec: exact behaviour, constraints, and the test to add'),
      Files: { type: 'array', description: 'Repo-relative paths the worker may edit' },
    },
    required: ['Title', 'Body', 'Files'],
    timeoutMs: 90_000,
  },
  {
    name: 'run_task',
    command: 'Invoke-LocalCoderTask',
    description:
      'Starts the local model on the oldest queued task (or Issue) in the background and returns at once. Checks the model first and claims nothing if it is not ready. When it finishes, its result arrives as a new message: then review the PR.',
    fields: { Issue: I('Issue number; default the oldest queued') },
    background: 'task run',
    exits: { 0: 'PR opened for review (or nothing queued)', 1: 'blocked; the issue has a comment naming the failure category', 3: 'model not ready; nothing claimed' },
  },
  {
    name: 'merge_task',
    command: 'Merge-LocalCoderTask',
    description:
      "The merge gate for a reviewed task PR, in the background: refuses on conflict markers, rebases inside the worktree, re-runs tests, pushes with --force-with-lease, squash merges. Merging is the user's decision: ask first unless they told you to merge this one.",
    fields: { Issue: I('Issue number'), NoMerge: B('Stop after the push') },
    required: ['Issue'],
    background: 'merge',
    exits: { 0: 'merged', 1: 'failed', 2: 'rebase conflict; worktree left mid-rebase', 4: 'conflict markers remain; nothing touched' },
  },
]

const TOOL = (s: Spec) => `mcp__localcoder__${s.name}`

type Job = { label: string; started: number }
type Work = { spec: Spec; env: Record<string, string>; label: string }

export const register: Register = (on, options) => {
  const apiKey = String(options.apiKey ?? '')
  const stateDir = String(options.stateDir ?? '')
  const defaultWorker = String(options.defaultWorker ?? '').trim()
  const disabledWorker = String(options.disabledWorker ?? '').trim()
  const gooseExe = String(options.gooseExe ?? '').trim()
  const jobs: Job[] = [] // the one running, then those waiting
  const queue: Work[] = []
  let project = { on: false, auto: false }
  let wake: (() => void) | undefined

  let root = ''
  const baseEnv = (): Record<string, string> => {
    const env: Record<string, string> = { LOCALCODER_MODULE: `${root}\\LocalCoder.psd1` }
    if (apiKey) env.LOCALCODER_API_KEY = apiKey
    if (stateDir) env.LOCALCODER_HOME = stateDir
    if (defaultWorker) env.LOCALCODER_DEFAULT_WORKER = defaultWorker
    if (disabledWorker) env.LOCALCODER_DISABLED_WORKER = disabledWorker
    if (gooseExe) env.LOCALCODER_GOOSE_EXE = gooseExe
    // A copy Claude installed from GitHub is replaced on update: keep state elsewhere.
    else if (/[\\/]plugins[\\/]cache[\\/]/i.test(root)) env.LOCALCODER_INSTALLED_COPY = '1'
    return env
  }
  const argvFor = (script: string) => ['powershell.exe', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-Command', script]
  const pick = (spec: Spec, e: Record<string, unknown>) => {
    const args: Record<string, unknown> = {}
    for (const k of Object.keys(spec.fields ?? {})) if (e[k] !== undefined && e[k] !== null && e[k] !== '') args[k] = e[k]
    return args
  }
  const meaning = (spec: Spec, code: number) => spec.exits?.[code] ?? (code === 0 ? 'ok' : 'failed')
  const enqueue = (spec: Spec, env: Record<string, string>, label: string) => {
    const ahead = jobs.length
    jobs.push({ label, started: Date.now() })
    queue.push({ spec, env, label })
    wake?.()
    return ahead === 0
      ? `Started LocalCoder ${label} in the background (it can take 30+ minutes). Its result will arrive as a new message; nothing to poll.`
      : `Queued LocalCoder ${label} behind ${ahead} other job(s); one local worker runs at a time. Its result will arrive as a new message.`
  }
  const parseState = (stdout: string) => {
    try {
      const v = JSON.parse(stdout.trim().split(/\r?\n/).pop() ?? '') as { on?: boolean; auto?: boolean }
      return { on: v.on === true, auto: v.auto === true }
    } catch {
      return { on: false, auto: false }
    }
  }

  on('session.start', async ($, e, next) => {
    root = $.plugin.root.replace(/[\\/]+$/, '')
    // Runs and merges outlive the tool call that starts them, so they run in
    // this loop, which lives as long as the session (or until a reload).
    void (async () => {
      for (;;) {
        while (queue.length === 0) await new Promise<void>(resolve => { wake = resolve })
        const work = queue.shift() as Work
        let out = ''
        let code = 1
        try {
          const child = $.process.spawn({ argv: argvFor(PS_RUN), env: work.env })[Symbol.asyncIterator]()
          for (;;) {
            const piece = await child.next()
            if (piece.done) { code = piece.value.code ?? 1; break }
            out = (out + piece.value.text).slice(-12_000)
          }
        } catch (err) {
          out += '\n' + String(err)
        }
        jobs.shift()
        const what = meaning(work.spec, code)
        void $.ui.notify(`${work.label}: ${what}`, { title: 'LocalCoder' })
        await $.prompt.submit({
          text: `LocalCoder ${work.label} finished: exit ${code} (${what}).

Output (tail):
\`\`\`
${out.trim().slice(-6_000)}
\`\`\`

Follow the localcoder skill for what comes next (review the PR, or report what blocked it).`,
        })
      }
    })()
    for (const spec of SPECS) {
      const properties: Record<string, unknown> = {}
      for (const [k, f] of Object.entries(spec.fields ?? {})) {
        properties[k] = f.type === 'array' ? { type: 'array', items: { type: 'string' }, description: f.description } : { type: f.type, description: f.description }
      }
      await $.tool.register({
        name: spec.name,
        description: spec.description,
        inputSchema: { type: 'object', properties, required: spec.required ?? [] },
        isDeferred: false,
      })
    }
    await $.command.register({ name: 'localcoder', description: 'LocalCoder: is it on for this project, and what to ask Claude' })
    const state = await $.process.run(argvFor(PS_STATE), { env: baseEnv(), timeoutMs: 20_000 }).catch(() => undefined)
    project = parseState(state?.stdout ?? '')
    return next(e)
  })

  // With standing permission, the local model is offered to Claude like a sub-agent.
  on('prompt.compose', async ($, e, next) => {
    const composed = await next(e)
    if (!(project.on && project.auto)) return composed
    return { sections: [...composed.sections, { id: 'localcoder:delegate', text: AUTO_DELEGATE, scope: 'session' as const }] }
  })

  on('tool.call', { tool: /^mcp__localcoder__/ }, async ($, e, next) => {
    const spec = SPECS.find(s => TOOL(s) === String(e.tool))
    if (!spec) return next(e)
    {
      const input = e as unknown as Record<string, unknown>

      if (spec.name === 'models') {
        const env = { ...baseEnv(), LOCALCODER_BASEURL: String(input.BaseUrl ?? '') }
        const r = await $.process.run(argvFor(PS_MODELS), { env, timeoutMs: 30_000 })
        return { result: (r.stdout + r.stderr).trim() }
      }

      const env = { ...baseEnv(), LOCALCODER_COMMAND: spec.command, LOCALCODER_ARGS: JSON.stringify(pick(spec, input)) }

      if (spec.name === 'delegate') {
        const r = await $.process.run(argvFor(PS_DELEGATE), { env, timeoutMs: spec.timeoutMs })
        const out = (r.stdout + r.stderr).trim()
        const filed = /^ISSUE (\d+) (\S+)/m.exec(out)
        if (r.exitCode !== 0 || !filed) return { result: `${out || 'Delegation failed.'}\n\nNothing was delegated: do this sub-task yourself.` }
        const runSpec = SPECS.find(x => x.name === 'run_task') as Spec
        const runEnv = { ...baseEnv(), LOCALCODER_COMMAND: runSpec.command, LOCALCODER_ARGS: JSON.stringify({ Issue: Number(filed[1]) }) }
        return { result: `Delegated as issue #${filed[1]} (${filed[2]}). ${enqueue(runSpec, runEnv, `delegated task #${filed[1]}`)}` }
      }

      if (spec.background) {
        const label = spec.background + (input.Issue ? ` for issue #${input.Issue}` : '')
        return { result: enqueue(spec, env, label) }
      }

      const r = await $.process.run(argvFor(PS_RUN), { env, timeoutMs: spec.timeoutMs ?? 30_000 })
      if (spec.name === 'enable' || spec.name === 'disable') {
        const state = await $.process.run(argvFor(PS_STATE), { env: baseEnv(), timeoutMs: 20_000 }).catch(() => undefined)
        project = parseState(state?.stdout ?? '')
      }
      let text = (r.stdout + r.stderr).trim() || '(no output)'
      if (spec.exits || r.exitCode !== 0) text += `\n\nexit ${r.exitCode} (${meaning(spec, r.exitCode)})`
      if (spec.name === 'status') {
        text += `\n\nAuto-delegation: ${project.auto ? 'ON (standing permission)' : 'off'}.`
        text += `\nWorkers (plugin options): default ${defaultWorker || 'aider'}${disabledWorker ? `, ${disabledWorker} disabled` : ''}.`
        if (jobs.length) text += `\nIn progress: ${jobs.map(j => j.label).join('; ')}.`
      }
      return { result: text }
    }
  }).catch(($, e, next) => (next.called ? next(e) : { deny: `LocalCoder could not run ${String(e.tool).replace('mcp__localcoder__', '')}; is Windows PowerShell available?` }))

  on('command.run', { command: 'localcoder' }, async $ => {
    const env = { ...baseEnv(), LOCALCODER_COMMAND: 'Get-LocalCoderProject', LOCALCODER_ARGS: JSON.stringify({ Current: true }) }
    const r = await $.process.run(argvFor(PS_RUN), { env, timeoutMs: 30_000 })
    const isOn = r.exitCode === 0 && !/not registered|ERROR/i.test(r.stdout)
    const lines = [
      isOn ? 'LocalCoder is ON for this project.' : 'LocalCoder is OFF for this project.',
      isOn ? `Auto-delegation: ${project.auto ? 'ON, Claude hands sub-tasks to the local model when it is loaded' : 'off (say "let Claude delegate to LocalCoder automatically")'}.` : '',
      jobs.length ? `In progress: ${jobs.map(j => j.label).join('; ')}.` : '',
      '',
      'Ask Claude, for example:',
      isOn ? '  "hand this to the local model: ..."   "run the next LocalCoder task"   "review LocalCoder PR #12"   "LocalCoder status"' : '  "turn LocalCoder on for this project"',
      apiKey ? '' : 'API key: none set in the plugin; LOCALCODER_API_KEY from your environment is used if the project asks for it.',
    ]
    return { text: lines.filter((l, i) => l !== '' || i === 2).join('\n') }
  })
}
