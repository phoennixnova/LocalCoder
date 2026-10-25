# Providers

A provider connects LocalCoder to an inference server. It does three things:

1. **Readiness check**: say, read-only, whether the configured model can take
   work right now.
2. **Aider model name**: what to pass to Aider as `--model`.
3. **Driver environment**: the environment variables Aider needs (base URL,
   key). They go to the Aider child process only.

Which provider a project uses is the `Provider.Kind` in its `project.psd1`.
Switching providers is a config change and nothing else.

## The rule every provider must follow

**A readiness check never sends an inference request.** A chat or completion
request is a just-in-time load trigger: an earlier version "verified" the model
with a 1-token completion and thereby loaded it, the opposite of reporting on
it (BEHAVIOR.md rule 1). A check may only read state. If a server cannot report
what you want to know read-only, the check reports less, and says that it is
reporting less. It does not find out by asking the model.

The readiness module only exposes an HTTP GET helper
(`Invoke-LocalCoderHttpGet`), which takes no method or body.

## Guarantees

Every readiness result carries one of two guarantees, printed every time it is
reported:

| Guarantee | What the check proved | What it cannot rule out |
|---|---|---|
| `resident` | The server said, read-only, that the model is loaded and with what context. "Not loaded" declines the work (exit 3, nothing claimed). A loaded context smaller than `ContextWindow` is refused, naming both numbers (rule 2). | That the server crashes or unloads the model after the check. |
| `listed` | The endpoint answered and lists the model. | Whether the model is loaded (the first request may trigger a load, or queue behind one), and its context. The context check is reported as **unavailable** - not passed. Overflow beyond the real context is silent, so set `ContextWindow` conservatively. |

### What each built-in provider can and cannot guarantee

**`lmstudio` - resident.** Reads LM Studio's native REST API at the **host
root** (the configured `BaseUrl` minus `/v1`):

- `GET /api/v1/models`: `models[]` with `key`, `loaded_instances[]` (empty means
  not loaded) and `loaded_instances[].config.context_length`.
- Fallback `GET /api/v0/models`: `data[]` with `id`, `state: loaded|not-loaded`
  and `loaded_context_length`.

If neither answers, the model is not ready. It does **not** fall back to
`GET /v1/models`: that OpenAI-compatible shim lists downloaded models whether
or not they are loaded, so falling back would quietly weaken the guarantee to
`listed`. With several loaded instances of the same model, the smallest
context is the one compared, because a request may be routed to any of them.
Other loaded models are reported, since they share VRAM. The model may be
named by its key or by a variant (`qwen/qwen3-coder-30b@q4_k_m`).

Cannot guarantee: that LM Studio's JIT loading or idle auto-unload (TTL) settings
will not unload the model between the check and the run. If you rely on TTL,
the supervisor will see it as down and wait.

**`openai-compatible` - listed.** For a remote API or any runtime that speaks
the OpenAI API (vLLM, llama.cpp's server, Ollama's `/v1`, OpenRouter, ...).
`GET <BaseUrl>/models` with the credential as a bearer token; ready if the
model's id is listed.

Both kinds send the key as `Authorization: Bearer <key>` on the readiness check
and hand it to Aider as `OPENAI_API_KEY`, so a local server with authentication
turned on works the same as a hosted API. A 401/403 is never reported as "server
down": with `Source = 'none'` it says the server requires a key; with a key it
says the credential was refused. The key is never echoed.

Cannot guarantee: load state or context, as above. A hosted API that is
always-on makes `listed` a reasonable guarantee in practice; a local runtime
with lazy loading makes it a weak one. If that runtime has a real status route,
write a `resident` provider for it.

## Adding a provider

A provider is one file in `Providers\` that calls `Register-LocalCoderProvider`
when the module loads. Nothing else in the module changes: config validation
accepts any registered kind, and the commands call the provider through the
registry.

```powershell
Register-LocalCoderProvider -Kind 'myruntime' -Guarantee 'resident' `
    -Test       { param($ProviderConfig, $ApiKey) ... }   # -> New-LocalCoderReadiness
    -AiderModel { param($ProviderConfig) "openai/$($ProviderConfig['Model'])" } `
    -DriverEnv  { param($ProviderConfig, $ApiKey) @{ OPENAI_API_BASE = $ProviderConfig['BaseUrl']; OPENAI_API_KEY = $ApiKey } } `
    -Description 'one line for humans'
```

- `-Guarantee` is what the check can prove: `resident` only if a read-only route
  reports both load state and loaded context; otherwise `listed`.
- `-Test` gets the `Provider` table from `project.psd1` and the resolved key
  (`no-key-required` when there is none). It returns
  `New-LocalCoderReadiness -Ok <bool> -Guarantee <same> -Reason <why not> -Route 'GET <url>' ...`.
  It must not throw for a down server; return `Ok = $false` with the reason.
  Use `Invoke-LocalCoderHttpGet` and `Get-LocalCoderAuthHeader`. For `resident`,
  pass the loaded context through `Compare-LocalCoderContextWindow`; if the
  context cannot be read, refuse with `ContextCheck = 'unavailable'` rather than
  passing.
- `-AiderModel` and `-DriverEnv` say how Aider reaches the model. `openai/<model>`
  with `OPENAI_API_BASE`/`OPENAI_API_KEY` works for any OpenAI-compatible
  server; another LiteLLM prefix works too, with the env vars that prefix reads.
- `-GooseEnv` (optional) says how Goose reaches the model: `GOOSE_PROVIDER` and
  that Goose provider's host and key variables (`lmstudio`: `LMSTUDIO_HOST`,
  `LMSTUDIO_API_KEY`; `openai`: `OPENAI_HOST`, `OPENAI_BASE_PATH`,
  `OPENAI_API_KEY`). Without it the provider works with Aider only, and
  `Worker = 'goose'` is refused at run time and by `Test-LocalCoderProject`.

Before writing a `resident` provider, **verify the status route from that
runtime's own documentation**, and check that it does not load anything as a
side effect.

Keep the verdict a pure function of the parsed response (as
`Get-LocalCoderLmStudioVerdict` is), so it can be unit tested without a server,
and add Pester tests to `tests\Provider.Tests.ps1`: the verdicts from canned
responses, and, with `Invoke-LocalCoderHttpGet` mocked, which URIs the check
requests (proving no completion route is touched).

## Worked example: LM Studio

`Providers\LmStudio.ps1`, in outline:

```powershell
function Get-LocalCoderLmStudioRoot { ... }          # 'http://host:1234/v1' -> 'http://host:1234'
function ConvertFrom-LocalCoderLmStudioModels { ... } # v1 or v0 body -> Key, Aliases, Loaded, LoadedContext
function Get-LocalCoderLmStudioVerdict { ... }        # pure: unknown / not loaded / context / ready

$lmStudioTest = {
    param($ProviderConfig, $ApiKey)
    $root = Get-LocalCoderLmStudioRoot $ProviderConfig['BaseUrl']
    foreach ($api in 'v1', 'v0') {
        $uri = "$root/api/$api/models"
        $r = Invoke-LocalCoderHttpGet -Uri $uri -Headers (Get-LocalCoderAuthHeader $ApiKey)
        if (<response has the expected shape>) {
            $models = ConvertFrom-LocalCoderLmStudioModels -Body $r.Body -Api $api
            return Get-LocalCoderLmStudioVerdict -Models $models -Model $ProviderConfig['Model'] `
                -Declared $ProviderConfig['ContextWindow'] -Route "GET $uri"
        }
    }
    New-LocalCoderReadiness -Ok $false -Guarantee resident -Reason "LM Studio's REST API did not answer ..."
}

Register-LocalCoderProvider -Kind 'lmstudio' -Guarantee 'resident' -Test $lmStudioTest `
    -AiderModel { param($ProviderConfig) "openai/$($ProviderConfig['Model'])" } `
    -DriverEnv  { param($ProviderConfig, $ApiKey) @{ OPENAI_API_BASE = $ProviderConfig['BaseUrl']; OPENAI_API_KEY = $ApiKey } }
```

The verdict, in order:

1. Model not in the list: not ready; name what the server does list.
2. Listed but `loaded_instances` empty (v1) or `state` not `loaded` (v0): not
   ready, `NotLoaded`; LocalCoder never loads it.
3. Loaded: compare the smallest loaded context with `ContextWindow`. Smaller:
   refuse naming both numbers. Unreadable: refuse as unavailable.
4. Otherwise ready, with the loaded context and any other loaded models.

A project switches to a remote endpoint by changing only its `Provider` block:

```powershell
Provider = @{
    Kind = 'openai-compatible'; BaseUrl = 'https://openrouter.ai/api/v1'
    Model = 'qwen/qwen3-coder'; ContextWindow = 65536; MaxOutputTokens = 8192
    Credential = @{ Source = 'env'; Name = 'OPENROUTER_API_KEY' }
}
```
