# Pester 3.4 syntax. Provider selection, context-window comparison and the
# provider verdicts. No network: HTTP is mocked, and the mocks record every URI
# so the tests can prove no completion route is ever touched.
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $here '..\LocalCoder.psd1') -Force

InModuleScope LocalCoder {

    function New-V1Body {
        param([object[]]$Models)
        [pscustomobject]@{ models = $Models }
    }
    function New-V1Model {
        param([string]$Key, [object[]]$Contexts = @(), [string]$Type = 'llm')
        $inst = @($Contexts | ForEach-Object { [pscustomobject]@{ id = $Key; config = [pscustomobject]@{ context_length = $_ } } })
        [pscustomobject]@{ type = $Type; key = $Key; loaded_instances = $inst; variants = @("$Key@q4_k_m"); selected_variant = "$Key@q4_k_m" }
    }
    function New-ProviderConfig {
        param([string]$Kind = 'lmstudio', [string]$BaseUrl = 'http://localhost:1234/v1', [int]$Ctx = 32768)
        @{ Kind = $Kind; BaseUrl = $BaseUrl; Model = 'qwen/qwen3.8-27b'; ContextWindow = $Ctx; Credential = @{ Source = 'none' } }
    }

    Describe 'Provider selection' {
        It 'registers lmstudio as resident and openai-compatible as listed' {
            (Get-LocalCoderProvider 'lmstudio').Guarantee | Should Be 'resident'
            (Get-LocalCoderProvider 'openai-compatible').Guarantee | Should Be 'listed'
        }
        It 'throws on an unknown kind instead of falling back' {
            $threw = $false
            try { Get-LocalCoderProvider 'ollama-native' | Out-Null } catch { $threw = $true; $msg = $_.Exception.Message }
            $threw | Should Be $true
            $msg | Should Match 'lmstudio'
        }
        It 'treats an empty kind as unknown' {
            Test-LocalCoderProviderKind '' | Should Be $false
        }
        It 'gives Aider an openai/ model and the env for one run' {
            $pc = New-ProviderConfig
            $prov = Get-LocalCoderProvider 'lmstudio'
            & $prov.AiderModel $pc | Should Be 'openai/qwen/qwen3.8-27b'
            $env = & $prov.DriverEnv $pc 'k'
            $env.OPENAI_API_BASE | Should Be 'http://localhost:1234/v1'
            $env.OPENAI_API_KEY | Should Be 'k'
        }
    }

    Describe 'Compare-LocalCoderContextWindow' {
        It 'passes when loaded >= declared' {
            (Compare-LocalCoderContextWindow -Declared 32768 -Loaded 65536).Status | Should Be 'ok'
            (Compare-LocalCoderContextWindow -Declared 32768 -Loaded 32768).Status | Should Be 'ok'
        }
        It 'refuses when loaded < declared and names both numbers' {
            $c = Compare-LocalCoderContextWindow -Declared 65536 -Loaded 4096
            $c.Status | Should Be 'too-small'
            $c.Message | Should Match '4096'
            $c.Message | Should Match '65536'
        }
        It 'reports unavailable, not ok, when the loaded context is unknown' {
            (Compare-LocalCoderContextWindow -Declared 65536 -Loaded $null).Status | Should Be 'unavailable'
            (Compare-LocalCoderContextWindow -Declared 65536 -Loaded '').Status | Should Be 'unavailable'
        }
        It 'reports unavailable when nothing is declared' {
            (Compare-LocalCoderContextWindow -Declared $null -Loaded 4096).Status | Should Be 'unavailable'
        }
    }

    Describe 'Get-LocalCoderLmStudioRoot' {
        It 'strips the /v1 shim' { Get-LocalCoderLmStudioRoot 'http://localhost:1234/v1' | Should Be 'http://localhost:1234' }
        It 'strips a trailing slash' { Get-LocalCoderLmStudioRoot 'http://localhost:1234/v1/' | Should Be 'http://localhost:1234' }
        It 'strips /api/v0 and /api/v1' {
            Get-LocalCoderLmStudioRoot 'http://h:1234/api/v0' | Should Be 'http://h:1234'
            Get-LocalCoderLmStudioRoot 'http://h:1234/api/v1' | Should Be 'http://h:1234'
        }
        It 'leaves a bare host alone' { Get-LocalCoderLmStudioRoot 'http://h:1234' | Should Be 'http://h:1234' }
    }

    Describe 'LM Studio verdict' {
        It 'unloaded model: not ready, NotLoaded, resident guarantee' {
            $m = ConvertFrom-LocalCoderLmStudioModels -Api v1 -Body (New-V1Body @((New-V1Model 'qwen/qwen3.8-27b')))
            $r = Get-LocalCoderLmStudioVerdict -Models $m -Model 'qwen/qwen3.8-27b' -Declared 32768
            $r.Ok | Should Be $false
            $r.NotLoaded | Should Be $true
            $r.Guarantee | Should Be 'resident'
        }
        It 'loaded with a smaller context: refuses naming both numbers' {
            $m = ConvertFrom-LocalCoderLmStudioModels -Api v1 -Body (New-V1Body @((New-V1Model 'qwen/qwen3.8-27b' -Contexts 4096)))
            $r = Get-LocalCoderLmStudioVerdict -Models $m -Model 'qwen/qwen3.8-27b' -Declared 32768
            $r.Ok | Should Be $false
            $r.ContextCheck | Should Be 'too-small'
            $r.Reason | Should Match '4096'
            $r.Reason | Should Match '32768'
        }
        It 'loaded with enough context: ready' {
            $m = ConvertFrom-LocalCoderLmStudioModels -Api v1 -Body (New-V1Body @((New-V1Model 'qwen/qwen3.8-27b' -Contexts 65536)))
            $r = Get-LocalCoderLmStudioVerdict -Models $m -Model 'qwen/qwen3.8-27b' -Declared 32768
            $r.Ok | Should Be $true
            $r.LoadedContext | Should Be 65536
        }
        It 'several loaded instances: judges by the smallest' {
            $m = ConvertFrom-LocalCoderLmStudioModels -Api v1 -Body (New-V1Body @((New-V1Model 'qwen/qwen3.8-27b' -Contexts 65536, 8192)))
            $m[0].LoadedContext | Should Be 8192
        }
        It 'loaded but context not reported: refuses as unavailable rather than passing' {
            $body = New-V1Body @([pscustomobject]@{ type = 'llm'; key = 'qwen/qwen3.8-27b'; loaded_instances = @([pscustomobject]@{ id = 'x' }) })
            $r = Get-LocalCoderLmStudioVerdict -Models (ConvertFrom-LocalCoderLmStudioModels -Api v1 -Body $body) -Model 'qwen/qwen3.8-27b' -Declared 32768
            $r.Ok | Should Be $false
            $r.ContextCheck | Should Be 'unavailable'
        }
        It 'matches a variant id' {
            $m = ConvertFrom-LocalCoderLmStudioModels -Api v1 -Body (New-V1Body @((New-V1Model 'qwen/qwen3.8-27b' -Contexts 65536)))
            (Get-LocalCoderLmStudioVerdict -Models $m -Model 'qwen/qwen3.8-27b@q4_k_m' -Declared 32768).Ok | Should Be $true
        }
        It 'unknown model: lists what LM Studio has, skipping embeddings' {
            $m = ConvertFrom-LocalCoderLmStudioModels -Api v1 -Body (New-V1Body @((New-V1Model 'google/gemma-4-31b-qat'), (New-V1Model 'nomic-embed' -Type embedding)))
            $r = Get-LocalCoderLmStudioVerdict -Models $m -Model 'qwen/qwen3.8-27b' -Declared 32768
            $r.Ok | Should Be $false
            $r.Reason | Should Match 'gemma-4-31b-qat'
            $r.Reason | Should Not Match 'nomic-embed'
        }
        It 'reports other loaded models' {
            $m = ConvertFrom-LocalCoderLmStudioModels -Api v1 -Body (New-V1Body @((New-V1Model 'qwen/qwen3.8-27b' -Contexts 65536), (New-V1Model 'google/gemma-4-31b-qat' -Contexts 8192)))
            $r = Get-LocalCoderLmStudioVerdict -Models $m -Model 'qwen/qwen3.8-27b' -Declared 32768
            @($r.OtherModels) -join ',' | Should Be 'google/gemma-4-31b-qat'
        }
        It 'parses the v0 fallback shape' {
            $body = [pscustomobject]@{ data = @(
                [pscustomobject]@{ id = 'qwen/qwen3.8-27b'; type = 'llm'; state = 'loaded'; loaded_context_length = 4096 },
                [pscustomobject]@{ id = 'google/gemma-4-31b-qat'; type = 'llm'; state = 'not-loaded' }) }
            $m = @(ConvertFrom-LocalCoderLmStudioModels -Api v0 -Body $body)
            $m[0].Loaded | Should Be $true
            $m[0].LoadedContext | Should Be 4096
            $m[1].Loaded | Should Be $false
        }
    }

    Describe 'LM Studio readiness check (HTTP mocked)' {
        $prov = Get-LocalCoderProvider 'lmstudio'

        Context 'reads /api/v1/models at the host root, GET only' {
            It 'reads /api/v1/models at the host root, GET only' {
                Mock Invoke-LocalCoderHttpGet { [pscustomobject]@{ Ok = $true; Status = 200; Error = ''; Body = (New-V1Body @((New-V1Model 'qwen/qwen3.8-27b'))) } }
                $r = & $prov.Test (New-ProviderConfig) 'no-key-required'
                $r.NotLoaded | Should Be $true
                $r.Route | Should Be 'GET http://localhost:1234/api/v1/models'
                Assert-MockCalled Invoke-LocalCoderHttpGet -Times 1 -Exactly
                Assert-MockCalled Invoke-LocalCoderHttpGet -Times 1 -ParameterFilter { $Uri -eq 'http://localhost:1234/api/v1/models' }
            }
        }
        Context 'falls back to /api/v0/models, never to the /v1 shim or a completion' {
            It 'falls back to /api/v0/models, never to the /v1 shim or a completion' {
                Mock Invoke-LocalCoderHttpGet { [pscustomobject]@{ Ok = $false; Status = 404; Error = 'not found'; Body = $null } }
                Mock Invoke-LocalCoderHttpGet -ParameterFilter { $Uri -like '*/api/v0/models' } {
                    [pscustomobject]@{ Ok = $true; Status = 200; Error = ''; Body = [pscustomobject]@{ data = @([pscustomobject]@{ id = 'qwen/qwen3.8-27b'; state = 'loaded'; loaded_context_length = 65536 }) } }
                }
                $r = & $prov.Test (New-ProviderConfig) 'no-key-required'
                $r.Ok | Should Be $true
                Assert-MockCalled Invoke-LocalCoderHttpGet -Times 2 -Exactly
                Assert-MockCalled Invoke-LocalCoderHttpGet -Times 0 -ParameterFilter { $Uri -match 'completions|chat|:1234/v1/' }
            }
        }
        Context 'server down: not ready, says where it looked' {
            It 'server down: not ready, says where it looked' {
                Mock Invoke-LocalCoderHttpGet { [pscustomobject]@{ Ok = $false; Status = $null; Error = 'connection refused'; Body = $null } }
                $r = & $prov.Test (New-ProviderConfig) 'no-key-required'
                $r.Ok | Should Be $false
                $r.NotLoaded | Should Be $false
                $r.Reason | Should Match 'api/v1/models'
                $r.Reason | Should Match 'api/v0/models'
            }
        }
        Context 'sends no Authorization header for the no-key placeholder, a bearer for a real key' {
            It 'sends no Authorization header for the no-key placeholder, a bearer for a real key' {
                Mock Invoke-LocalCoderHttpGet { [pscustomobject]@{ Ok = $true; Status = 200; Error = ''; Body = (New-V1Body @()) } }
                & $prov.Test (New-ProviderConfig) 'no-key-required' | Out-Null
                Assert-MockCalled Invoke-LocalCoderHttpGet -Times 1 -ParameterFilter { -not $Headers.ContainsKey('Authorization') }
                & $prov.Test (New-ProviderConfig) 'abc' | Out-Null
                Assert-MockCalled Invoke-LocalCoderHttpGet -Times 1 -ParameterFilter { $Headers['Authorization'] -eq 'Bearer abc' }
            }
        }
        Context 'server requires a key and none is configured: says so, stops at the first 401' {
            It 'server requires a key and none is configured: says so, stops at the first 401' {
                Mock Invoke-LocalCoderHttpGet { [pscustomobject]@{ Ok = $false; Status = 401; Error = 'Unauthorized'; Body = $null } }
                $r = & $prov.Test (New-ProviderConfig) 'no-key-required'
                $r.Ok | Should Be $false
                $r.NotLoaded | Should Be $false
                $r.Reason | Should Match 'requires an API key'
                $r.Reason | Should Match '-CredentialEnv'
                $r.Reason | Should Not Match 'Start LM Studio'
                Assert-MockCalled Invoke-LocalCoderHttpGet -Times 1 -Exactly
            }
        }
        Context 'server refuses the configured key: says so without echoing it' {
            It 'server refuses the configured key: says so without echoing it' {
                Mock Invoke-LocalCoderHttpGet { [pscustomobject]@{ Ok = $false; Status = 403; Error = 'Forbidden'; Body = $null } }
                $r = & $prov.Test (New-ProviderConfig) 'secret-value-123'
                $r.Ok | Should Be $false
                $r.Reason | Should Match 'credential was refused'
                $r.Reason | Should Not Match 'secret-value-123'
            }
        }
    }

    Describe 'OpenAI-compatible readiness check (HTTP mocked)' {
        $prov = Get-LocalCoderProvider 'openai-compatible'
        $pc = New-ProviderConfig -Kind 'openai-compatible' -BaseUrl 'https://api.example.test/v1/'

        Context 'listed model: ready with the LISTED guarantee and context check unavailable' {
            It 'listed model: ready with the LISTED guarantee and context check unavailable' {
                Mock Invoke-LocalCoderHttpGet { [pscustomobject]@{ Ok = $true; Status = 200; Error = ''; Body = [pscustomobject]@{ data = @([pscustomobject]@{ id = 'qwen/qwen3.8-27b' }) } } }
                $r = & $prov.Test $pc 'k'
                $r.Ok | Should Be $true
                $r.Guarantee | Should Be 'listed'
                $r.GuaranteeText | Should Match 'LISTED ONLY'
                $r.ContextCheck | Should Be 'unavailable'
                Assert-MockCalled Invoke-LocalCoderHttpGet -Times 1 -Exactly -ParameterFilter { $Uri -eq 'https://api.example.test/v1/models' }
            }
        }
        Context 'model not listed: not ready' {
            It 'model not listed: not ready' {
                Mock Invoke-LocalCoderHttpGet { [pscustomobject]@{ Ok = $true; Status = 200; Error = ''; Body = [pscustomobject]@{ data = @([pscustomobject]@{ id = 'other' }) } } }
                $r = & $prov.Test $pc 'k'
                $r.Ok | Should Be $false
                $r.Reason | Should Match 'other'
            }
        }
        Context 'refused credential: says so without echoing the key' {
            It 'refused credential: says so without echoing the key' {
                Mock Invoke-LocalCoderHttpGet { [pscustomobject]@{ Ok = $false; Status = 401; Error = 'Unauthorized'; Body = $null } }
                $r = & $prov.Test $pc 'secret-value-123'
                $r.Ok | Should Be $false
                $r.Reason | Should Match 'credential was refused'
                $r.Reason | Should Not Match 'secret-value-123'
            }
        }
        Context 'server requires a key and none is configured: says so' {
            It 'server requires a key and none is configured: says so' {
                Mock Invoke-LocalCoderHttpGet { [pscustomobject]@{ Ok = $false; Status = 401; Error = 'Unauthorized'; Body = $null } }
                $r = & $prov.Test $pc 'no-key-required'
                $r.Ok | Should Be $false
                $r.Reason | Should Match 'requires an API key'
            }
        }
        Context 'formats a guarantee line and an UNAVAILABLE context line' {
            It 'formats a guarantee line and an UNAVAILABLE context line' {
                $r = Get-LocalCoderListedVerdict -Ids @('qwen/qwen3.8-27b') -Model 'qwen/qwen3.8-27b' -Declared 32768 -Route 'GET x'
                $text = (Format-LocalCoderReadiness -Readiness $r -Model 'qwen/qwen3.8-27b') -join "`n"
                $text | Should Match 'Guarantee: LISTED ONLY'
                $text | Should Match 'UNAVAILABLE'
                $text | Should Match 'no inference request sent'
            }
        }
    }

    Describe 'Get-LocalCoderReadiness' {
        It 'returns not-ready (does not throw) when the credential cannot be resolved' {
            $p = [pscustomobject]@{ Config = @{ Provider = @{ Kind = 'openai-compatible'; BaseUrl = 'https://x.test/v1'; Model = 'm'; ContextWindow = 1; Credential = @{ Source = 'env'; Name = 'LOCALCODER_TEST_UNSET_VAR_XYZ' } } } }
            Mock Invoke-LocalCoderHttpGet { throw 'must not be called' }
            $r = Get-LocalCoderReadiness -Project $p
            $r.Ok | Should Be $false
            $r.Reason | Should Match 'LOCALCODER_TEST_UNSET_VAR_XYZ'
            Assert-MockCalled Invoke-LocalCoderHttpGet -Times 0
        }
        It 'returns not-ready when a provider check throws' {
            Register-LocalCoderProvider -Kind 'throwing' -Guarantee 'listed' -Test { throw 'boom' } -AiderModel { } -DriverEnv { }
            $p = [pscustomobject]@{ Config = @{ Provider = @{ Kind = 'throwing'; Credential = @{ Source = 'none' } } } }
            $r = Get-LocalCoderReadiness -Project $p
            $r.Ok | Should Be $false
            $r.Reason | Should Match 'boom'
        }
    }
}
