import { expect, test } from 'claude-code/testing'

type Run = { argv: readonly string[]; env: Record<string, string> }
type Seen = { tools: string[]; runs: Run[] }
type Answer = { exitCode: number; stdout: string }

// Nothing sits beneath the plugin: these hooks stand for the engine. `answer`
// picks what a PowerShell run prints, by the script it was given.
function engine(on: Parameters<Parameters<typeof test>[1]>[1], seen: Seen, answer: (script: string, env: Record<string, string>) => Answer) {
  on('tool.register', (_, e) => {
    seen.tools.push(String((e as { name: string }).name))
    return { value: {} }
  })
  on('command.register', () => ({ value: { command: 'localcoder' } }))
  on('session.start', (_, e) => ({ cwd: e.cwd }))
  on('prompt.compose', () => ({ sections: [{ id: 'intro', text: 'base', scope: 'shared' as const }] }))
  on('process.run', (_, e) => {
    const env = e.init?.env ?? {}
    seen.runs.push({ argv: e.argv, env })
    const a = answer(String(e.argv[e.argv.length - 1]), env)
    return { value: { exitCode: a.exitCode, stdout: a.stdout, stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }
  })
}
const isState = (script: string) => script.includes("AutoDelegate")
const fresh = (): Seen => ({ tools: [], runs: [] })
const START = { cwd: 'X:/app', surface: 'desktop', isInteractive: true } as const

test('registers every LocalCoder tool, eagerly', async ($, on) => {
  const seen = fresh()
  engine(on, seen, () => ({ exitCode: 0, stdout: '{"on":false,"auto":false}' }))
  await $.session.start(START)
  expect(seen.tools.sort()).toEqual(['check_model', 'delegate', 'disable', 'enable', 'merge_task', 'models', 'new_task', 'progress', 'projects', 'run_task', 'status'])
})

test('enable passes only declared settings, never the key in the args', { options: { apiKey: 'sekret-123' } }, async ($, on) => {
  const seen = fresh()
  engine(on, seen, () => ({ exitCode: 0, stdout: 'ok' }))
  await $.session.start(START)
  await $.tool.call({ tool: 'mcp__localcoder__enable', TestCommand: 'npm.cmd test', Model: 'qwen/x', ContextWindow: 65536, AutoDelegate: true, Bogus: 'dropped' } as never)
  const run = seen.runs.find(r => r.env.LOCALCODER_COMMAND === 'Register-LocalCoderProject')
  expect(run?.argv[0]).toBe('powershell.exe')
  expect(run?.env.LOCALCODER_MODULE).toMatch(/[\\/][^\\/]+[\\/]LocalCoder\.psd1$/)
  expect(JSON.parse(run?.env.LOCALCODER_ARGS ?? '{}')).toEqual({ TestCommand: 'npm.cmd test', Model: 'qwen/x', ContextWindow: 65536, AutoDelegate: true })
  expect(run?.env.LOCALCODER_API_KEY).toBe('sekret-123')
  expect(run?.argv.join(' ')).not.toContain('sekret-123')
})

test('the delegation instruction joins the system prompt only with standing permission', async ($, on) => {
  let auto = false
  const seen = fresh()
  engine(on, seen, script => (isState(script) ? { exitCode: 0, stdout: JSON.stringify({ on: true, auto }) } : { exitCode: 0, stdout: 'ok' }))

  await $.session.start(START)
  let composed = await $.prompt.compose({ model: 'm', promptModel: 'm', surfaces: [], tools: [], outputStyle: null, traits: [] } as never)
  expect(composed.sections.map(s => s.id)).toEqual(['intro'])

  auto = true
  await $.tool.call({ tool: 'mcp__localcoder__enable', AutoDelegate: true } as never)
  composed = await $.prompt.compose({ model: 'm', promptModel: 'm', surfaces: [], tools: [], outputStyle: null, traits: [] } as never)
  expect(composed.sections.map(s => s.id)).toEqual(['intro', 'localcoder:delegate'])
  expect(composed.sections[1]?.scope).toBe('session')
})

test('delegate files nothing and says so when the model is not loaded', async ($, on) => {
  const seen = fresh()
  engine(on, seen, script => (isState(script) ? { exitCode: 0, stdout: '{"on":true,"auto":true}' } : { exitCode: 3, stdout: "MODEL NOT READY: 'qwen/x' is not loaded." }))
  await $.session.start(START)
  const r = await $.tool.call({ tool: 'mcp__localcoder__delegate', Title: 't', Body: 'b', Files: ['a.ts'] } as never)
  expect(String((r as { result?: unknown }).result)).toContain('do this sub-task yourself')
})
