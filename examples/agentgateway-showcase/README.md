# Agent Gateway showcase

One script, [`showcase.sh`](showcase.sh), that walks through what Agent Gateway can do for
kagent agents running on Agent Substrate. Each demo:

1. applies its gateway config on **its own route** (`/agw-demo/<demo>`), so it never changes
   the installer's `/v1` model route or other agents;
2. shows the effect with **direct calls to the gateway** (status codes, rate-limit headers,
   bodies), port-forwarded to your Mac;
3. creates a **kagent ModelConfig pointing at that route and an Agent on the
   `kagent-default` harness** (a Substrate sandbox), and sends it a message over A2A;
4. shows what the gateway recorded (access log `gen_ai.*` fields, token metrics, traces).

Agents only ever reach models through Agent Gateway. Hosted provider keys stay in
`agentgateway-system`.

## Run it

```bash
./agentpocctl install                                   # once: kagent + Substrate + Agent Gateway + model
./examples/agentgateway-showcase/showcase.sh            # every demo that can run here
./examples/agentgateway-showcase/showcase.sh list       # demos and what they need

# or through agentpocctl (passes --context, the shared config file, namespaces)
./agentpocctl example agentgateway-showcase run --only guardrails,jwt --pause
```

Useful options (all also settable as `AGW_DEMO_<NAME>` in `config.env` or the environment):

| Option | What it does |
|---|---|
| `--context CTX` | kubecontext to use (default: current context) |
| `--only a,b` / `--skip a,b` | choose demos |
| `--cloud auto\|on\|off` | demos needing a hosted key (Claude/OpenAI). `auto` runs them only if `install --add-provider` set one up |
| `--mode both\|curl\|agent` | `curl` is fast: gateway calls only, no agents/sandboxes |
| `--pause` | wait for Enter between steps, for presenting |
| `--show-yaml` | print each manifest before applying it |
| `--keep` | keep resources at the end (`showcase.sh cleanup` removes them later) |
| `--dry-run` | print manifests and calls only, no cluster needed |
| `--rate-requests N`, `--token-budget N` | limits for the two rate-limit demos |
| `--harness NAME` | kagent Harness for the agents (default `kagent-default`) |

Everything it creates carries the label `agentpoc.dev/demo=agentgateway-showcase` and is
deleted at the end (also on Ctrl-C) unless you pass `--keep`.

## The demos

| Demo | Gateway feature | What you see |
|---|---|---|
| `observe` | AI backend, gen_ai telemetry | agent answer, access log with model and tokens, `agentgateway_gen_ai_client_token_usage` |
| `alias` | `policies.ai.modelAliases` on an `AgentgatewayBackend` | agent asks for `fast`; response names the real model |
| `guardrails` | `promptGuard` regex builtins (request Reject, response Mask) | 422 for SSN / email prompts, `<CREDIT_CARD>` in answers, the agent is refused |
| `ratelimit` | `traffic.rateLimit.local` requests/minute | 200, 200, 200, 429 with `x-ratelimit-*` headers |
| `tokens` | `traffic.rateLimit.local` tokens/minute | 429 once the provider-reported usage passes the budget |
| `failover` | `ai.groups` priority groups + `backend.health` eviction + `traffic.retry` | a dead primary is evicted; agent and calls are served by the fallback |
| `jwt` | `traffic.jwtAuthentication` (inline JWKS) + CEL `authorization` | no token 401, bob 403, alice 200; each agent's identity is its ModelConfig key |
| `mcp` | MCP backend with two targets + `backend.mcp.authorization` | one MCP endpoint, prefixed tools from kagent's tool server and a demo server; destructive tools vanish from `tools/list` and can't be called |
| `a2a` | `a2a` backend + URL rewrite | a Substrate agent published at `/agw-demo/a2a`, its agent card pointing at the gateway |
| `multi-provider` | several backends, header routing | `x-agw-tier: premium` goes to Claude/OpenAI, the rest to the local model; two agents side by side |
| `tracing` | gateway tracing into the OTel Collector + Jaeger | recent traces with kagent and gateway spans |

The JWT demo makes a throwaway RSA key and JWKS with `openssl` at run time; nothing secret is
stored in the repo. The MCP demo runs [`mcp-demo-server.py`](mcp-demo-server.py) (stdlib
Python on `python:3.13-alpine`, `AGW_DEMO_TOOLS_IMAGE` to change) as the second MCP server.

## Tested how

The script was tested in a cloud sandbox **without a cluster**: `--dry-run` (every manifest
parsed as YAML) and a full run against a fake `kubectl` and a fake gateway, which checks the
script's own logic (options, port-forwards, A2A/MCP/JWT calls, result checks, cleanup), not
Agent Gateway's behaviour. The resource fields follow the agentgateway.dev 1.8 docs; these
were not confirmed against a live 1.8.1 API server and are the likeliest to need a tweak:

- `host`/`port`/`path` on providers inside `ai.groups` (failover demo);
- `static.path` on MCP targets (the script retries without it if the API server rejects it);
- whether `mcp.tool.name` in the authorization CEL sees the prefixed or the original tool name
  (the rule is written to work either way);
- kagent's A2A agent-card path behind the controller (`.well-known/agent-card.json`, then `agent.json`).

If a demo fails, run it alone with `--only NAME --show-yaml --keep` and check
`kubectl -n agentgateway-system get agentgatewaypolicies,agentgatewaybackends -l agentpoc.dev/demo=agentgateway-showcase -o yaml`
(their `status` says whether the policy was accepted and attached).

## Sources

- [LLM failover](https://agentgateway.dev/docs/kubernetes/latest/llm/failover/),
  [model aliases](https://agentgateway.dev/docs/kubernetes/latest/documentation/llm/alias/),
  [LLM rate limits](https://agentgateway.dev/docs/kubernetes/latest/llm/rate-limit/),
  [local rate limits](https://agentgateway.dev/docs/kubernetes/latest/security/rate-limit-http/),
  [regex prompt guards](https://agentgateway.dev/docs/kubernetes/main/documentation/llm/guardrails/regex/),
  [LLM observability](https://agentgateway.dev/docs/kubernetes/latest/llm/observability/)
- [MCP multiplexing](https://agentgateway.dev/docs/kubernetes/latest/mcp/virtual/),
  [MCP tool access](https://agentgateway.dev/docs/kubernetes/latest/documentation/mcp/tool-access/),
  [JWT + MCP access](https://agentgateway.dev/docs/kubernetes/latest/mcp/mcp-access/),
  [A2A](https://agentgateway.dev/docs/kubernetes/latest/agent/a2a/),
  [1.8 release notes](https://agentgateway.dev/docs/kubernetes/latest/reference/release-notes/)
