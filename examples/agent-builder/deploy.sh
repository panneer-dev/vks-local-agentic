#!/usr/bin/env bash
# kagent Agent Builder walkthrough as code: a weather MCP server, three agents built from
# reusable AgentTemplates (one uses another as a subagent), and an optional second
# Substrate WorkerPool + Harness. Adapted from masterthemesh.com's "kagent Agent Builder"
# lab; its kind-cluster steps are dropped: this runs on whatever agentpocctl installed
# (locally: agentpocctl --profile local-container install --all).
#
#   ./deploy.sh up [AGENTS]     weather MCP server, RemoteMCPServer, templates and Agents
#   ./deploy.sh ask AGENT [TEXT] one A2A message to weather | weekend | commute (or a full name)
#   ./deploy.sh demo            ask each agent the lab's test question
#   ./deploy.sh status          MCP server pod, Agents and their conditions, Substrate actors
#   ./deploy.sh schedules       how to add the lab's schedules in the kagent UI (if it has them)
#   ./deploy.sh render [DIR]    write the manifests to DIR (default ./rendered) without a cluster
#   ./deploy.sh down            delete everything this example created (label agentpoc.dev/demo=agent-builder)
#   ./deploy.sh help            this text
#
# Options (flags win over AGENT_BUILDER_* keys in config.env, which win over agentpocctl's env):
#   --context CTX               kube context
#   --kagent-ns NS              kagent namespace (default kagent)
#   --model-config NAME         ModelConfig for all three agents (default agentgateway-model);
#                               it must point at Agent Gateway or 'up' refuses to run
#   --harness NAME              Harness the agents run on (default kagent-default; --pool on sets lab-pool-harness)
#   --agents LIST               which agents: weather,weekend,commute (default all three)
#   --templates auto|on|off     AgentTemplates + template.ref (on), inline templates (off),
#                               or whatever the cluster's CRDs support (auto, default)
#   --subagents auto|on|off     weekend planner calls weather-agent as a subagent (on), or gets the
#                               weather tools itself (off); auto = if the CRD has subAgent
#   --pool on|off               also create WorkerPool lab-pool + Harness lab-pool-harness, cloned
#                               from kagent-default, and run the agents there (default off)
#   --pool-name NAME            WorkerPool name (default lab-pool; Harness NAME-harness)
#   --pool-replicas N           workers in that pool (default 2)
#   --mcp-ns NS                 namespace of the weather MCP server (default weather-mcp)
#   --mcp-image IMG             container image (default python:3.12-slim; pip installs at start)
#   --mcp-install startup|none  pip install the server at start (default) or use a prebuilt --mcp-image
#   --pip-index-url URL         PyPI mirror for clusters without internet to pypi.org
#   --timeout DURATION          wait for Ready (default 5m) / A2A call seconds (ask, default 300)
#   --kagent-url URL            kagent controller URL instead of a port-forward (ask)
#   --dry-run                   print what would be applied; no cluster calls
#
# Examples
#   agentpocctl example agent-builder up
#   agentpocctl example agent-builder ask weekend "What's the weather in Warlingham on Saturday, and should I plan a walk?"
#   agentpocctl example agent-builder up --pool on --pool-replicas 2
#   ./deploy.sh up --dry-run --agents weather
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
LABEL_KEY="agentpoc.dev/demo"; LABEL_VAL="agent-builder"
API="api.kagent.dev/v1alpha3"

# defaults (example keys; AGENT_BUILDER_<KEY> in config.env or env sets <KEY>)
AGENTS="weather,weekend,commute"; TEMPLATES="auto"; SUBAGENTS="auto"
POOL="off"; POOL_NAME="lab-pool"; POOL_REPLICAS="2"; HARNESS=""
MCP_NS="weather-mcp"; MCP_IMAGE="python:3.12-slim"; MCP_INSTALL="startup"; PIP_INDEX_URL=""
MCP_PACKAGE="mcp_weather_server==0.6.1"; MCP_SDK="mcp>=1.25,<2"; MCP_REPLICAS="1"
TIMEOUT=""; DRY_RUN=false

load_shared_config() {
  local f="${AGENTPOC_CONFIG:-}" key v var
  if [ -n "$f" ] && [ -f "$f" ]; then
    while IFS='=' read -r key v || [ -n "$key" ]; do
      case "$key" in AGENT_BUILDER_[A-Z]*) ;; *) continue;; esac
      case "$key" in *[!A-Z0-9_]*) continue;; esac
      [ -n "${!key+x}" ] && continue
      v="${v%%[[:space:]]#*}"; v="${v%"${v##*[![:space:]]}"}"
      v="${v%\"}"; v="${v#\"}"; v="${v%\'}"; v="${v#\'}"
      printf -v "${key#AGENT_BUILDER_}" '%s' "$v"
    done < "$f"
  fi
  for var in $(compgen -v AGENT_BUILDER_ || true); do printf -v "${var#AGENT_BUILDER_}" '%s' "${!var}"; done
}
load_shared_config

action=""; rest=()
while [ $# -gt 0 ]; do
  case "$1" in
    --*=*) set -- "${1%%=*}" "${1#*=}" "${@:2}"; continue;;
    --context|--kagent-ns|--model-config|--harness|--agents|--templates|--subagents|--pool|--pool-name|\
    --pool-replicas|--mcp-ns|--mcp-image|--mcp-install|--pip-index-url|--timeout|--kagent-url)
      [ $# -ge 2 ] || { echo "flag $1 needs a value" >&2; exit 2; }
      case "$1" in
        --context) KUBE_CONTEXT="$2";; --kagent-ns) KAGENT_NS="$2";; --model-config) MODEL_CONFIG="$2";;
        --harness) HARNESS="$2";; --agents) AGENTS="$2";; --templates) TEMPLATES="$2";; --subagents) SUBAGENTS="$2";;
        --pool) POOL="$2";; --pool-name) POOL_NAME="$2";; --pool-replicas) POOL_REPLICAS="$2";;
        --mcp-ns) MCP_NS="$2";; --mcp-image) MCP_IMAGE="$2";; --mcp-install) MCP_INSTALL="$2";;
        --pip-index-url) PIP_INDEX_URL="$2";; --timeout) TIMEOUT="$2";; --kagent-url) KAGENT_URL="$2";;
      esac; shift 2;;
    --dry-run) DRY_RUN=true; shift;;
    -h|--help) action=help; shift;;
    --*) echo "unknown option $1 (./deploy.sh help)" >&2; exit 2;;
    *) if [ -z "$action" ]; then action="$1"; else rest+=("$1"); fi; shift;;
  esac
done

NS="${KAGENT_NS:-kagent}"
MC="${MODEL_CONFIG:-agentgateway-model}"
[ "$MC" = "create" ] && MC="agentgateway-model"   # pod-security's value; this example only uses existing ones
POOL_HARNESS="${POOL_NAME}-harness"
if [ -z "$HARNESS" ]; then if [ "$POOL" = "on" ]; then HARNESS="$POOL_HARNESS"; else HARNESS="kagent-default"; fi; fi
case "$TEMPLATES" in auto|on|off) ;; *) echo "--templates: auto, on or off" >&2; exit 2;; esac
case "$SUBAGENTS" in auto|on|off) ;; *) echo "--subagents: auto, on or off" >&2; exit 2;; esac
case "$POOL" in on|off) ;; *) echo "--pool: on or off" >&2; exit 2;; esac
case "$MCP_INSTALL" in startup|none) ;; *) echo "--mcp-install: startup or none" >&2; exit 2;; esac

KCTX=(); [ -n "${KUBE_CONTEXT:-}" ] && KCTX=(--context "$KUBE_CONTEXT")
k() { kubectl ${KCTX[@]+"${KCTX[@]}"} "$@"; }
log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m !\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m ✗\033[0m %s\n' "$*" >&2; exit 1; }
usage() { awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$HERE/deploy.sh"; }
apply() { if $DRY_RUN; then echo "---"; cat; else k apply -f -; fi; }
labels() { echo "{${LABEL_KEY}: ${LABEL_VAL}, app.kubernetes.io/part-of: kagent-local}"; }
indent() { sed "s/^/$(printf '%*s' "$1" '')/"; }
has() { case ",$AGENTS," in *",$1,"*) return 0;; *) return 1;; esac; }

# Short names -> Agent / AgentTemplate names
agent_name() { case "$1" in weather) echo weather-agent;; weekend) echo weekend-weather-planner;;
  commute) echo commute-weather-assistant;; *) echo "$1";; esac; }
template_name() { case "$1" in weather) echo weather-assistant;; *) agent_name "$1";; esac; }

# ---------------------------------------------------------------- weather MCP server
mcp_manifests() {
  local cmd pip_idx=""
  [ -n "$PIP_INDEX_URL" ] && pip_idx=" --index-url ${PIP_INDEX_URL}"
  if [ "$MCP_INSTALL" = "startup" ]; then
    cmd="pip install --no-cache-dir --disable-pip-version-check --target /tmp/pkgs${pip_idx} '${MCP_PACKAGE}' '${MCP_SDK}' starlette uvicorn && exec python -m mcp_weather_server --mode streamable-http --host 0.0.0.0 --port 8080 --stateless"
  else
    cmd="exec python -m mcp_weather_server --mode streamable-http --host 0.0.0.0 --port 8080 --stateless"
  fi
  cat <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${MCP_NS}
  labels: $(labels)
---
# Open-source weather MCP server (isdaniel/mcp_weather_server, Open-Meteo, no API key).
# It needs internet egress to PyPI (at start, unless --mcp-install none) and api.open-meteo.com.
# The MCP SDK stays below 2.0: the published server fails to import with SDK 2.x.
apiVersion: apps/v1
kind: Deployment
metadata:
  name: weather-mcp
  namespace: ${MCP_NS}
  labels: $(labels)
spec:
  replicas: ${MCP_REPLICAS}
  selector: {matchLabels: {app: weather-mcp}}
  template:
    metadata:
      labels: {app: weather-mcp, ${LABEL_KEY}: ${LABEL_VAL}}
    spec:
      securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
      containers:
      - name: server
        image: ${MCP_IMAGE}
        command: ["sh", "-c"]
        args: ["${cmd}"]
        env:
        - {name: HOME, value: /tmp}
        - {name: PYTHONPATH, value: /tmp/pkgs}
        ports: [{name: http, containerPort: 8080}]
        securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
        startupProbe: {tcpSocket: {port: 8080}, periodSeconds: 5, failureThreshold: 60}
        readinessProbe: {tcpSocket: {port: 8080}, periodSeconds: 10}
        resources:
          requests: {cpu: 50m, memory: 128Mi}
          limits: {memory: 512Mi}
        volumeMounts: [{name: tmp, mountPath: /tmp}]
      volumes: [{name: tmp, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata:
  name: weather-mcp
  namespace: ${MCP_NS}
  labels: $(labels)
spec:
  selector: {app: weather-mcp}
  ports: [{name: http, port: 8080, targetPort: http}]
---
apiVersion: ${API}
kind: RemoteMCPServer
metadata:
  name: weather-mcp
  namespace: ${NS}
  labels: $(labels)
spec:
  description: Open-Meteo weather tools (current weather, forecasts by date range, air quality, time)
  protocol: STREAMABLE_HTTP
  url: http://weather-mcp.${MCP_NS}.svc.cluster.local:8080/mcp
  timeout: 30s
  terminateOnClose: true
EOF
}

# ---------------------------------------------------------------- agent definitions
# Each prints the body of an AgentTemplate spec (== an Agent's spec.template.inline).
WEATHER_TOOLS="[get_current_weather, get_weather_details, get_air_quality, get_current_datetime]"
body_weather() {
  cat <<EOF
description: Weather assistant that answers with live Open-Meteo data
modelConfig:
  name: ${MC}
systemPrompt: |
  You are a weather assistant. Use the weather tools to look up current conditions,
  details and air quality for the place the user names; never guess the weather.
  Give the temperature, conditions, wind and anything notable in a few short lines,
  and say which place the data is for.
tools:
- mcp:
    server: {kind: RemoteMCPServer, name: weather-mcp}
    tools: ${WEATHER_TOOLS}
EOF
}
body_weekend() { # $1 = true: weather-agent as a subagent
  cat <<EOF
description: Plans weekend outings around the forecast
modelConfig:
  name: ${MC}
systemPrompt: |
  You help people plan their weekend around the weather. Work out the dates of the
  coming Saturday and Sunday with the time tool, get the forecast for the place the
  user names, then suggest whether to go ahead, the best time of day, and what to wear.
  Keep it short and practical.
tools:
EOF
  if [ "$1" = true ]; then
    cat <<EOF
- subAgent:
    name: weather-agent
    description: When to use it - any question that needs current weather or a forecast for a place. Pass the place and the date or day.
    templateRef: {name: $(template_name weather)}
EOF
  else
    cat <<EOF
- mcp:
    server: {kind: RemoteMCPServer, name: weather-mcp}
    tools: [get_current_weather, get_weather_byDateTimeRange, get_weather_details]
EOF
  fi
  cat <<EOF
- mcp:
    server: {kind: RemoteMCPServer, name: kagent-tool-server}
    tools: [datetime_get_current_time]
EOF
}
body_commute() {
  cat <<EOF
description: Morning and evening weather for a rail commute from Upper Warlingham to London
modelConfig:
  name: ${MC}
systemPrompt: |
  You help a commuter who takes the train from Upper Warlingham to London Bridge and
  back. For the journey they ask about, check the weather at both ends for the morning
  and the evening, point out rain, wind, cold or heat that would affect the walk to and
  from the station, and say what to wear or carry. Use British English and keep it brief.
tools:
- mcp:
    server: {kind: RemoteMCPServer, name: weather-mcp}
    tools: [get_current_weather, get_weather_byDateTimeRange, get_weather_details]
- mcp:
    server: {kind: RemoteMCPServer, name: kagent-tool-server}
    tools: [datetime_get_current_time]
EOF
}
body_for() { case "$1" in weather) body_weather;; weekend) body_weekend "$SUB_ON";; commute) body_commute;; esac; }

template_manifest() {
  cat <<EOF
apiVersion: ${API}
kind: AgentTemplate
metadata:
  name: $(template_name "$1")
  namespace: ${NS}
  labels: $(labels)
spec:
EOF
  body_for "$1" | indent 2
}
agent_manifest() {
  cat <<EOF
apiVersion: ${API}
kind: Agent
metadata:
  name: $(agent_name "$1")
  namespace: ${NS}
  labels: $(labels)
spec:
  harnessRef:
    name: ${HARNESS}
  template:
EOF
  if [ "$TPL_ON" = true ]; then
    echo "    ref:"; echo "      name: $(template_name "$1")"
  else
    echo "    inline:"; body_for "$1" | indent 6
  fi
}

# ---------------------------------------------------------------- optional worker pool
pool_manifests() {
  # Clone kagent-default's WorkerPool and Harness (their worker image, sandbox classes and
  # snapshot location differ between Substrate releases), renamed and pointed at each other.
  command -v jq >/dev/null || die "--pool on needs jq"
  k -n "$NS" get workerpools.ate.dev kagent-default -o json | jq --arg n "$POOL_NAME" --arg ns "$NS" \
    --argjson r "$POOL_REPLICAS" --arg lk "$LABEL_KEY" --arg lv "$LABEL_VAL" '
    {apiVersion, kind, spec: (.spec | .replicas = $r),
     metadata: {name: $n, namespace: $ns,
       labels: {($lk): $lv, "app.kubernetes.io/part-of": "kagent-local",
                "kagent.dev/worker-pool-name": $n, "kagent.dev/worker-pool-namespace": $ns}}}'
  echo "---"
  k -n "$NS" get harnesses.api.kagent.dev kagent-default -o json | jq --arg n "$POOL_HARNESS" --arg ns "$NS" \
    --arg p "$POOL_NAME" --arg lk "$LABEL_KEY" --arg lv "$LABEL_VAL" '
    {apiVersion, kind, spec: (.spec | .substrate.workerPoolRef.name = $p),
     metadata: {name: $n, namespace: $ns, labels: {($lk): $lv, "app.kubernetes.io/part-of": "kagent-local"}}}'
}
pool_manifests_dry() {
  cat <<EOF
# --pool on clones kagent-default from the cluster; on a real run this is (roughly):
apiVersion: ate.dev/v1
kind: WorkerPool
metadata:
  name: ${POOL_NAME}
  namespace: ${NS}
  labels: {${LABEL_KEY}: ${LABEL_VAL}, kagent.dev/worker-pool-name: ${POOL_NAME}, kagent.dev/worker-pool-namespace: ${NS}}
spec:
  replicas: ${POOL_REPLICAS}
  # sandboxClasses, workerImage, template: copied from WorkerPool ${NS}/kagent-default
---
apiVersion: ${API}
kind: Harness
metadata:
  name: ${POOL_HARNESS}
  namespace: ${NS}
  labels: $(labels)
spec:
  kagent: {}
  substrate:
    workerPoolRef: {name: ${POOL_NAME}}
    # snapshotPolicy: copied from Harness ${NS}/kagent-default
EOF
}

# ---------------------------------------------------------------- capability checks
crd_has() { k get crd "$1" -o json 2>/dev/null | grep -q "\"$2\""; }
decide_features() {
  if $DRY_RUN; then
    TPL_ON=true; SUB_ON=true
    [ "$TEMPLATES" = "off" ] && TPL_ON=false
    [ "$SUBAGENTS" = "off" ] && SUB_ON=false
    return 0
  fi
  local have_tpl=false have_sub=false
  k get crd agenttemplates.api.kagent.dev >/dev/null 2>&1 && have_tpl=true
  if $have_tpl; then crd_has agenttemplates.api.kagent.dev subAgent && have_sub=true
  else crd_has agents.api.kagent.dev subAgent && have_sub=true; fi
  case "$TEMPLATES" in
    on) $have_tpl || die "--templates on: this kagent has no AgentTemplate CRD (use auto or off)"; TPL_ON=true;;
    off) TPL_ON=false;;
    auto) TPL_ON=$have_tpl; $have_tpl || warn "no AgentTemplate CRD in this kagent: agents get inline templates";;
  esac
  case "$SUBAGENTS" in
    on) $have_sub || die "--subagents on: this kagent's CRDs have no subAgent tool (use auto or off)"; SUB_ON=true;;
    off) SUB_ON=false;;
    auto) SUB_ON=$have_sub; $have_sub || warn "no subAgent tool in this kagent: weekend-weather-planner gets the weather tools directly";;
  esac
  # a subagent's templateRef needs the weather template even if weather-agent itself isn't deployed
  if $SUB_ON && has weekend && ! $TPL_ON; then
    warn "subagents need AgentTemplates; the planner gets the weather tools directly"; SUB_ON=false
  fi
}

preflight() {
  $DRY_RUN && return 0
  k get crd agents.api.kagent.dev >/dev/null 2>&1 \
    || die "kagent 1.0 CRDs (agents.api.kagent.dev) missing: run 'agentpocctl install' first"
  k get crd remotemcpservers.api.kagent.dev >/dev/null 2>&1 || die "no RemoteMCPServer CRD in this kagent"
  local url
  url="$(k -n "$NS" get modelconfigs.api.kagent.dev "$MC" \
    -o jsonpath='{.spec.openAI.baseUrl}{.spec.anthropic.baseUrl}' 2>/dev/null)" \
    || die "ModelConfig ${NS}/${MC} not found: run 'agentpocctl install' first"
  case "$url" in
    *agentgateway*) ok "ModelConfig ${MC} goes through Agent Gateway (${url})";;
    *) die "ModelConfig ${MC} baseUrl '${url:-unset}' is not Agent Gateway; in-cluster agents reach models only through the gateway";;
  esac
  if [ "$POOL" = "off" ]; then
    k -n "$NS" get harnesses.api.kagent.dev "$HARNESS" >/dev/null 2>&1 \
      || warn "Harness ${NS}/${HARNESS} not found; the Agents will not become Ready"
  fi
}

# ---------------------------------------------------------------- actions
render_all() { # everything 'up' applies, in order, on stdout
  local a
  mcp_manifests
  if [ "$POOL" = "on" ]; then echo "---"; if $DRY_RUN; then pool_manifests_dry; else pool_manifests; fi; fi
  if $TPL_ON; then
    # the weather template is the weekend planner's subagent, so it goes first
    if has weather || { has weekend && $SUB_ON; }; then echo "---"; template_manifest weather; fi
    for a in weekend commute; do has "$a" && { echo "---"; template_manifest "$a"; }; done
  fi
  for a in weather weekend commute; do has "$a" && { echo "---"; agent_manifest "$a"; }; done
  return 0
}

cmd_up() {
  [ -n "${rest[0]:-}" ] && AGENTS="${rest[0]}"
  local a; for a in $(echo "$AGENTS" | tr ',' ' '); do
    case "$a" in weather|weekend|commute) ;; *) die "unknown agent '$a' (weather, weekend, commute)";; esac
  done
  preflight; decide_features
  log "weather MCP server in ${MCP_NS}, RemoteMCPServer ${NS}/weather-mcp, agents [${AGENTS}] on Harness ${HARNESS} (templates: ${TPL_ON}, subagent: ${SUB_ON})"
  if $DRY_RUN; then render_all; return 0; fi
  TMPF="$(mktemp)"; trap 'rm -f "${TMPF:-}"' EXIT
  render_all > "$TMPF"
  k apply -f "$TMPF"
  log "waiting for the weather MCP server (first start pip-installs it; needs PyPI access)"
  k -n "$MCP_NS" rollout status deploy/weather-mcp --timeout="${TIMEOUT:-5m}" >/dev/null \
    && ok "weather-mcp ready" || warn "weather-mcp not ready: kubectl -n ${MCP_NS} logs deploy/weather-mcp"
  for a in weather weekend commute; do
    has "$a" || continue
    if k -n "$NS" wait "agents.api.kagent.dev/$(agent_name "$a")" --for=condition=Ready --timeout="${TIMEOUT:-5m}" >/dev/null; then
      ok "Agent $(agent_name "$a") Ready"
    else warn "Agent $(agent_name "$a") not Ready (./deploy.sh status)"; fi
  done
  ok "Next: agentpocctl example agent-builder demo   (or open the kagent UI and chat with them)"
}

cmd_render() {
  local dir="${rest[0]:-$HERE/rendered}"
  DRY_RUN=true; decide_features; mkdir -p "$dir"
  render_all | sed '1{/^---$/d;}' > "$dir/agent-builder.yaml"
  ok "wrote $dir/agent-builder.yaml"
}

cmd_ask() {
  command -v curl >/dev/null || die "curl not found"
  local who="${rest[0]:-}"; [ -n "$who" ] || die "usage: ./deploy.sh ask weather|weekend|commute [TEXT]"
  local name; name="$(agent_name "$who")"
  local text="${rest[*]:1}"
  if [ -z "$text" ]; then text="$(default_question "$who")"; fi
  a2a "$name" "$text"
}
default_question() {
  case "$1" in
    weather|weather-agent) echo "What's the weather in Warlingham, Surrey right now?";;
    weekend|weekend-weather-planner) echo "What's the weather in Warlingham on Saturday, and should I plan a walk?";;
    commute|commute-weather-assistant) echo "I'm taking the train from Upper Warlingham to London Bridge tomorrow morning and coming back in the evening. What will the weather be and what should I wear?";;
    *) echo "Hello";;
  esac
}
a2a() {
  local name="$1" text="$2" url="${KAGENT_URL:-}" body out
  if $DRY_RUN; then echo "[dry-run] POST \${KAGENT_URL:-port-forward svc/kagent-controller}/agents/${NS}/${name}: ${text}"; return 0; fi
  if [ -z "$url" ]; then
    k -n "$NS" port-forward svc/kagent-controller 18084:8083 >/dev/null 2>&1 &
    PF=$!; trap '[ -n "${PF:-}" ] && kill "$PF" 2>/dev/null || true' EXIT
    url="http://localhost:18084"; sleep 3
  fi
  text="$(printf '%s' "$text" | sed 's/\\/\\\\/g;s/"/\\"/g')"
  body="{\"jsonrpc\":\"2.0\",\"id\":\"ab-$$\",\"method\":\"SendMessage\",\"params\":{\"message\":{\"messageId\":\"ab-$$-$(date +%s)\",\"role\":\"ROLE_USER\",\"parts\":[{\"text\":\"${text}\"}]}}}"
  log "${name}: ${2}"
  out="$(curl -sS --fail-with-body --max-time "${TIMEOUT:-300}" -H 'Content-Type: application/json' -H 'A2A-Version: 1.0' \
    -d "$body" "${url}/agents/${NS}/${name}")" || { warn "A2A call failed: ${out:-no response}"; return 1; }
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$out" | jq -r '(.result.task // .result) as $t
      | ([$t.artifacts[]?.parts[]?.text // empty] | join("\n")) as $a
      | if $a != "" then $a else ([.result.message.parts[]?.text // empty, .error.message // empty] | join("\n")) end'
  else printf '%s\n' "$out"; fi
}
cmd_demo() {
  local a rc=0
  for a in weather weekend commute; do
    has "$a" || continue
    a2a "$(agent_name "$a")" "$(default_question "$a")" || rc=1; echo
  done
  [ -n "${PF:-}" ] && kill "$PF" 2>/dev/null || true
  echo "Traces: agentpocctl example hello trace (the planner's trace shows weather-agent as a nested subagent span)"
  return $rc
}

cmd_status() {
  k -n "$MCP_NS" get deploy,pods -l "${LABEL_KEY}=${LABEL_VAL}" 2>/dev/null || warn "no weather MCP server (./deploy.sh up)"
  k -n "$NS" get remotemcpservers.api.kagent.dev,agenttemplates.api.kagent.dev -l "${LABEL_KEY}=${LABEL_VAL}" 2>/dev/null || true
  local a n
  for a in weather weekend commute; do
    n="$(agent_name "$a")"
    k -n "$NS" get "agents.api.kagent.dev/$n" >/dev/null 2>&1 || continue
    echo "Agent $n"
    k -n "$NS" get "agents.api.kagent.dev/$n" \
      -o go-template='{{range .status.conditions}}{{printf "  %-24s %-6s %s\n" .type .status .message}}{{end}}' || true
  done
  k -n "$NS" get workerpools.ate.dev,harnesses.api.kagent.dev -l "${LABEL_KEY}=${LABEL_VAL}" 2>/dev/null || true
  k get actors.ate.dev -A 2>/dev/null | grep -E 'weather|commute' || true
}

cmd_schedules() {
  cat <<EOF
The lab's schedules are not Kubernetes objects: kagent keeps them in its own database
and you add them in the UI (Agents -> the agent -> Schedules), where the UI offers it.
If your kagent UI has no Schedules tab, that feature isn't in this kagent build.

  weekend-weather-planner    Weekly, Friday 07:00 UTC   (cron 0 7 * * 5)
      prompt: What's the weather in Warlingham this weekend, and which day is better for a walk?
  commute-weather-assistant  Weekdays 06:30 UTC         (cron 30 6 * * 1-5)
      prompt: What is the weather for my commute from Upper Warlingham to London Bridge this morning and this evening?

The kagent UI:  kubectl -n ${NS} port-forward svc/kagent-ui 8080:8080  ->  http://localhost:8080
EOF
}

cmd_down() {
  local sel="${LABEL_KEY}=${LABEL_VAL}"
  if $DRY_RUN; then
    echo "[dry-run] kubectl -n ${NS} delete agents,agenttemplates,remotemcpservers,harnesses,workerpools -l ${sel}"
    echo "[dry-run] kubectl delete namespace ${MCP_NS} (only if labelled ${sel})"; return 0
  fi
  k -n "$NS" delete agents.api.kagent.dev -l "$sel" --ignore-not-found
  k -n "$NS" delete agenttemplates.api.kagent.dev -l "$sel" --ignore-not-found 2>/dev/null || true
  k -n "$NS" delete remotemcpservers.api.kagent.dev -l "$sel" --ignore-not-found
  k -n "$NS" delete harnesses.api.kagent.dev -l "$sel" --ignore-not-found 2>/dev/null || true
  k -n "$NS" delete workerpools.ate.dev -l "$sel" --ignore-not-found 2>/dev/null || true
  if [ "$(k get ns "$MCP_NS" -o jsonpath="{.metadata.labels.agentpoc\.dev/demo}" 2>/dev/null)" = "$LABEL_VAL" ]; then
    k delete ns "$MCP_NS" --wait=false
  else
    k -n "$MCP_NS" delete deploy,svc -l "$sel" --ignore-not-found 2>/dev/null || true
  fi
  ok "agent-builder example removed"
}

case "${action:-help}" in
  up) cmd_up;; ask) cmd_ask;; demo) cmd_demo;; status) cmd_status;; schedules) cmd_schedules;;
  render) cmd_render;; down) cmd_down;; help) usage;;
  *) usage >&2; exit 2;;
esac
