# kagent Agent Builder lab, as code

This example turns the [kagent Agent Builder walkthrough](https://www.masterthemesh.com/solo/kagent-agent-builder-kind/)
into one script. The walkthrough builds its agents by clicking through the kagent UI on a
kind cluster. Here the same objects are applied as manifests to the cluster agentpocctl
installed. The kind steps are dropped. On a Mac, that cluster is the Apple `container`
cluster:

```bash
./agentpocctl --profile local-container install --all
./agentpocctl example agent-builder up
./agentpocctl example agent-builder demo
```

The example lives in its own namespace (`weather-mcp`) and its own resource names, and
everything it creates carries the label `agentpoc.dev/demo=agent-builder`. It does not
change the other examples or the shared install. `down` deletes only what has that label.

## What it deploys

| Lab step | Here |
|---|---|
| 1. Weather MCP server | `Deployment`/`Service` `weather-mcp` in namespace `weather-mcp`: `python:3.12-slim` runs `pip install mcp_weather_server==0.6.1 'mcp>=1.25,<2'` at start, then serves streamable HTTP on 8080. Non-root (uid 65532), TCP probes. The server uses Open-Meteo and needs no API key. |
| 2. Register it in the UI | `RemoteMCPServer kagent/weather-mcp` → `http://weather-mcp.weather-mcp.svc.cluster.local:8080/mcp`, `STREAMABLE_HTTP`, 30 s timeout. |
| 3. `weather-agent` | `AgentTemplate weather-assistant` (4 tools: `get_current_weather`, `get_weather_details`, `get_air_quality`, `get_current_datetime`) + `Agent weather-agent` with `template.ref`. |
| 4. `weekend-weather-planner` | Its template has `weather-assistant` as a `subAgent` (with a "when to use it" description) and only `datetime_get_current_time` from `kagent-tool-server`. In the trace, the subagent's span is nested under the planner's. |
| 5. `commute-weather-assistant` | In the lab, the UI's builder assistant drafts this agent. Here it is the template that request describes: Upper Warlingham ↔ London Bridge, British English, weather tools plus the time tool. |
| Second worker pool (optional) | `--pool on`: `WorkerPool lab-pool` (2 workers) + `Harness lab-pool-harness`. Both are cloned from `kagent-default`, so the worker image, sandbox class and snapshot location match your Substrate release. The agents then run there. |
| Schedules | These are not Kubernetes objects: kagent keeps them in its database. `deploy.sh schedules` prints the lab's two schedules (Fridays 07:00 UTC, weekdays 06:30 UTC) to add in the UI. |

## What differs from the lab

- **Models go only through Agent Gateway.** The lab uses `default-model-config`. Here the
  agents use `MODEL_CONFIG` (default `agentgateway-model`), and `up` refuses to run if
  that ModelConfig's base URL is not the gateway.
- **API is `api.kagent.dev/v1alpha3`** (Agent + AgentTemplate + Harness + RemoteMCPServer).
- **Built for the kagent you have.** The lab runs Solo Enterprise for kagent. This repo
  installs OSS kagent 1.0.x, which may not have AgentTemplates or subagents. With the
  default `auto`, `up` reads the CRDs. Without AgentTemplates, the agents get inline
  templates. Without `subAgent`, the planner gets the weather tools itself. Force either
  choice with `--templates on|off` and `--subagents on|off`. The Agent Builder canvas,
  its assistant and schedules are UI features. If your kagent UI lacks them, the agents
  still work, and you chat with them in the UI or with `ask`.
- **No `kagent.dev/agent-builder-publication` annotation.** The UI sets it when it
  publishes. Objects applied with kubectl are not marked as builder-published, so the
  canvas may show them as read-only or not list them.

## Actions and flags

`./deploy.sh help` lists everything. The main ones:

```bash
agentpocctl example agent-builder up                       # all three agents
agentpocctl example agent-builder up --agents weather      # just one
agentpocctl example agent-builder up --pool on --pool-replicas 2
agentpocctl example agent-builder ask weather              # the lab's test question
agentpocctl example agent-builder ask commute "Will I need an umbrella tonight?"
agentpocctl example agent-builder demo                     # ask each agent its lab question
agentpocctl example agent-builder status
agentpocctl example agent-builder render ./out             # manifests only, no cluster
agentpocctl example agent-builder down
```

Settings can also go in `config.env` as `AGENT_BUILDER_<KEY>` (for example
`AGENT_BUILDER_POOL=on`). Flags win over the config file.

## Network needs

- The weather server pod needs internet egress to PyPI at start and to `api.open-meteo.com`.
  The installer's egress lockdown covers only the `kagent` namespace, so `weather-mcp`
  is not restricted by it. On clusters without PyPI access, pass `--pip-index-url` for a
  mirror, or `--mcp-image` with a prebuilt image and `--mcp-install none`.
- The sandboxed agents call the weather server inside the cluster. Substrate's
  `atenet-egress` is default-deny. It allows the gateway (derived from the ModelConfig),
  and it is **not verified** that it also allows a RemoteMCPServer's URL. If tool calls time
  out while `hello` works, check the `atenet-egress` logs, and add an EgressPolicy for
  `weather-mcp.weather-mcp.svc` if needed.

## Tested

Only with `--dry-run`, `render`, and a stub kubectl in a cloud sandbox, which has no cluster.
Run it on the Mac to see it work for real.
