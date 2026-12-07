#!/usr/bin/env bash
# Agent Gateway showcase: walks through Agent Gateway's capabilities with kagent agents
# running on Agent Substrate. Each demo applies gateway config on its own route, shows the
# effect with direct calls to the gateway (status codes, headers, bodies) and with a kagent
# Agent whose ModelConfig points at that route, then shows the gateway's logs, metrics or
# traces. Agents reach models only through Agent Gateway, as everywhere in this repo.
#
# USAGE
#   ./showcase.sh [run] [options]     run the selected demos (default: all that can run)
#   ./showcase.sh list                list demos and what each one needs
#   ./showcase.sh status              resources the showcase left in the cluster
#   ./showcase.sh cleanup             delete everything the showcase created
#   ./showcase.sh help
#
# OPTIONS
#   --context CTX        kubecontext (default: $KUBE_CONTEXT, else the current context)
#   --config FILE        shared KEY=value file; reads AGW_DEMO_* keys (default $AGENTPOC_CONFIG)
#   --only a,b           run only these demos          --skip a,b   skip these demos
#   --cloud auto|on|off  demos that need a hosted provider (Claude/OpenAI). auto (default):
#                        run them only if `agentpocctl install --add-provider ...` set one up
#   --mode both|curl|agent
#                        both (default): direct gateway calls and kagent agents; curl: fast,
#                        gateway only, no agents; agent: agents only
#   --keep               leave the demo resources in place at the end (default: delete them)
#   --pause              wait for Enter between steps (good for presenting)
#   --show-yaml          print every manifest before applying it
#   --dry-run            print manifests and calls, touch nothing (no cluster needed)
#   --rate-requests N    requests per minute in the rate-limit demo (default 3)
#   --token-budget N     LLM tokens per minute in the token-budget demo (default 400)
#   --harness NAME       kagent Harness the agents run on (default kagent-default = Substrate)
#   --ready-timeout DUR  wait for each Agent to be Ready (default 5m)
#   --ask-timeout SECS   max time for one agent answer (default 300)
#
# DEMOS (in order): observe alias guardrails ratelimit tokens failover jwt mcp a2a
#                   multi-provider tracing
#
# Every option also has an AGW_DEMO_<NAME> key (e.g. AGW_DEMO_ONLY=mcp,a2a,
# AGW_DEMO_MODE=curl, AGW_DEMO_CLOUD=off) in the shared config file or the environment.
# Precedence: defaults < config file < environment < flags.
# Needs kubectl, curl and jq (and openssl for the jwt demo). Works with the bash 3.2
# that ships with macOS.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ALL_DEMOS="observe alias guardrails ratelimit tokens failover jwt mcp a2a multi-provider tracing"
LABEL_KEY="agentpoc.dev/demo"
LABEL_VAL="agentgateway-showcase"
LABEL="${LABEL_KEY}=${LABEL_VAL}"
PREFIX="agw-demo"

if [ -t 1 ]; then B=$'\033[1m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; C=$'\033[36m'; D=$'\033[2m'; Z=$'\033[0m'
else B=""; G=""; Y=""; R=""; C=""; D=""; Z=""; fi
banner() { printf '\n%s━━━ %s ━━━%s\n' "$B$C" "$*" "$Z"; }
log()    { printf '%s==>%s %s\n' "$B" "$Z" "$*"; }
info()   { printf '    %s\n' "$*"; }
ok()     { printf '  %s✓%s %s\n' "$G" "$Z" "$*"; }
warn()   { printf '  %s!%s %s\n' "$Y" "$Z" "$*" >&2; }
bad()    { printf '  %s✗%s %s\n' "$R" "$Z" "$*" >&2; }
die()    { printf '%serror:%s %s\n' "$R" "$Z" "$*" >&2; exit 1; }
usage()  { sed -n '2,41p' "${HERE}/showcase.sh" | sed 's/^# \{0,1\}//'; }

# ----------------------------- settings --------------------------------------
# Defaults, then AGW_DEMO_* keys from the shared config file, then the environment, then
# flags. agentpocctl exports KUBE_CONTEXT, KAGENT_NS, AGW_NS, MODEL_CONFIG, AGENTPOC_CONFIG.
ONLY=""; SKIP=""; CLOUD="auto"; MODE="both"; KEEP=false; PAUSE=false; SHOW_YAML=false
DRY_RUN=false; RATE_REQUESTS=3; TOKEN_BUDGET=400; HARNESS="kagent-default"
READY_TIMEOUT="5m"; ASK_TIMEOUT=300; ALIAS_SMART_MODEL=""; TOOLS_IMAGE="python:3.13-alpine"
GATEWAY_BACKEND="models"; GW_PORT=18080; KAGENT_PORT=18083; METRICS_PORT=18020; JAEGER_PORT=18686
MCP_TOOLSERVER="kagent-tool-server"
KAGENT_NS="${KAGENT_NS:-kagent}"; AGW_NS="${AGW_NS:-agentgateway-system}"; TEL_NS="${TEL_NS:-telemetry}"
MODEL_CONFIG="${MODEL_CONFIG:-agentgateway-model}"
CONTEXT="${KUBE_CONTEXT:-}"
CONFIG="${AGENTPOC_CONFIG:-}"

SETTINGS="ONLY SKIP CLOUD MODE KEEP PAUSE SHOW_YAML RATE_REQUESTS TOKEN_BUDGET HARNESS READY_TIMEOUT
ASK_TIMEOUT ALIAS_SMART_MODEL TOOLS_IMAGE GATEWAY_BACKEND GW_PORT KAGENT_PORT METRICS_PORT JAEGER_PORT
MCP_TOOLSERVER TEL_NS"

load_config_file() { # AGW_DEMO_FOO=bar lines -> FOO (environment AGW_DEMO_FOO wins)
  local f="$1" key v
  [ -n "$f" ] || return 0
  [ -f "$f" ] || die "config file not found: $f"
  while IFS='=' read -r key v || [ -n "$key" ]; do
    case "$key" in AGW_DEMO_[A-Z]*) ;; *) continue;; esac
    case "$key" in *[!A-Z0-9_]*) continue;; esac
    [ -n "${!key+x}" ] && continue
    v="${v%%[[:space:]]#*}"; v="${v%"${v##*[![:space:]]}"}"
    v="${v%\"}"; v="${v#\"}"; v="${v%\'}"; v="${v#\'}"
    set_setting "${key#AGW_DEMO_}" "$v"
  done < "$f"
}
load_env() { local s v; for s in $SETTINGS; do v="AGW_DEMO_${s}"; [ -z "${!v+x}" ] || set_setting "$s" "${!v}"; done; }
set_setting() {
  case " $(echo $SETTINGS) " in *" $1 "*) printf -v "$1" '%s' "$2";; *) warn "unknown setting AGW_DEMO_$1 (ignored)";; esac
}

CMD="run"
case "${1:-}" in run|list|status|cleanup|help) CMD="$1"; shift;; -h|--help) usage; exit 0;; esac
ARGS=("$@")
# --config first, so flags still win over the file
i=0; while [ $i -lt ${#ARGS[@]} ]; do
  if [ "${ARGS[$i]}" = "--config" ]; then CONFIG="${ARGS[$((i+1))]:-}"; fi; i=$((i+1)); done
load_config_file "$CONFIG"
load_env
need() { [ $# -ge 2 ] || die "$1 needs a value"; }
while [ $# -gt 0 ]; do
  case "$1" in
    --context) need "$@"; CONTEXT="$2"; shift;;
    --config) need "$@"; shift;;
    --only) need "$@"; ONLY="$2"; shift;;
    --skip) need "$@"; SKIP="$2"; shift;;
    --cloud) need "$@"; CLOUD="$2"; shift;;
    --mode) need "$@"; MODE="$2"; shift;;
    --keep) KEEP=true;;
    --pause) PAUSE=true;;
    --show-yaml) SHOW_YAML=true;;
    --dry-run) DRY_RUN=true;;
    --rate-requests) need "$@"; RATE_REQUESTS="$2"; shift;;
    --token-budget) need "$@"; TOKEN_BUDGET="$2"; shift;;
    --harness) need "$@"; HARNESS="$2"; shift;;
    --ready-timeout) need "$@"; READY_TIMEOUT="$2"; shift;;
    --ask-timeout) need "$@"; ASK_TIMEOUT="$2"; shift;;
    -h|--help) usage; exit 0;;
    *) die "unknown option $1 (./showcase.sh help)";;
  esac
  shift
done
case "$CLOUD" in auto|on|off) ;; *) die "--cloud must be auto, on or off";; esac
case "$MODE" in both|curl|agent) ;; *) die "--mode must be both, curl or agent";; esac
case "$KEEP" in true|false) ;; *) KEEP=false;; esac
case "$PAUSE" in true|false) ;; *) PAUSE=false;; esac
case "$SHOW_YAML" in true|false) ;; *) SHOW_YAML=false;; esac
use_curl()  { [ "$MODE" != agent ]; }
use_agent() { [ "$MODE" != curl ]; }

AGW_HOST="agentgateway-proxy.${AGW_NS}.svc.cluster.local"
GW="http://localhost:${GW_PORT}"            # the gateway, port-forwarded to this machine
KCTX=(); [ -z "$CONTEXT" ] || KCTX=(--context "$CONTEXT")
k() { kubectl ${KCTX[@]+"${KCTX[@]}"} "$@"; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/agw-showcase.XXXXXX")"
PF_PIDS=""
RESULTS="${WORK}/results"; : > "$RESULTS"
on_exit() {
  local p
  for p in $PF_PIDS; do kill "$p" 2>/dev/null || true; done
  rm -rf "$WORK"
}
trap on_exit EXIT
trap 'exit 130' INT TERM

pause() {
  $PAUSE || return 0
  [ -t 0 ] || return 0
  printf '%s    [Enter] to continue%s ' "$D" "$Z"; read -r _ || true
}
step() { printf '\n  %s▸ %s%s\n' "$B" "$*" "$Z"; }
explain() { printf '%s' "$*" | fold -s -w 92 | sed "s/^/    ${D}/; s/\$/${Z}/"; }

# ----------------------------- cluster helpers -------------------------------
apply() { # manifest on stdin
  local m; m="$(cat)"
  if $SHOW_YAML || $DRY_RUN; then printf '%s\n---\n' "$m" | sed "s/^/    ${D}│${Z} /"; fi
  if $DRY_RUN; then return 0; fi
  if ! printf '%s\n' "$m" | k apply -f - | sed "s/^/    /"; then
    bad "kubectl apply failed (see above; --show-yaml prints the manifest)"; FAILS=$((FAILS+1)); return 1
  fi
}
labels() { printf '{%s: %s}' "$LABEL_KEY" "$LABEL_VAL"; }

# group/version of a CRD's storage version, e.g. api.kagent.dev/v1alpha3
crd_gv() {
  if $DRY_RUN; then case "$1" in remotemcpservers.*) echo "kagent.dev/v1alpha2";; *) echo "api.kagent.dev/v1alpha3";; esac; return; fi
  k get crd "$1" -o jsonpath='{.spec.group}/{.spec.versions[?(@.storage==true)].name}' 2>/dev/null
}
crd_name() { # first CRD whose name starts with $1. (e.g. remotemcpservers.)
  $DRY_RUN && { echo "${1}kagent.dev"; return; }
  k get crd -o name 2>/dev/null | sed 's#.*/##' | grep "^$1" | head -1
}

KAPI=""; KMCAPI=""; KAGENT_AGENT_RES=""; KAGENT_MC_RES=""; BASE_MODEL=""; BASE_PROVIDER_JSON=""; BASE_POLICIES_JSON="null"
discover() {
  KAPI="$(crd_gv agents.api.kagent.dev)"
  [ -n "$KAPI" ] || die "kagent's Agent CRD (agents.api.kagent.dev) not found: run 'agentpocctl install' first"
  KMCAPI="$(crd_gv modelconfigs.api.kagent.dev)"; [ -n "$KMCAPI" ] || KMCAPI="$KAPI"
  KAGENT_AGENT_RES="agents.api.kagent.dev"; KAGENT_MC_RES="modelconfigs.api.kagent.dev"
  if $DRY_RUN; then
    BASE_MODEL="qwen3:8b"
    BASE_PROVIDER_JSON='{"openai":{"model":"qwen3:8b"},"host":"192.168.64.1","port":11434,"path":"/v1/chat/completions"}'
    BASE_POLICIES_JSON='null'
    return
  fi
  BASE_MODEL="$(k -n "$KAGENT_NS" get "$KAGENT_MC_RES" "$MODEL_CONFIG" -o jsonpath='{.spec.model}' 2>/dev/null)" \
    || die "ModelConfig ${KAGENT_NS}/${MODEL_CONFIG} not found: run 'agentpocctl install' first"
  local be
  be="$(k -n "$AGW_NS" get agentgatewaybackends.agentgateway.dev "$GATEWAY_BACKEND" -o json 2>/dev/null)" \
    || die "AgentgatewayBackend ${AGW_NS}/${GATEWAY_BACKEND} not found: run 'agentpocctl install' first"
  BASE_PROVIDER_JSON="$(printf '%s' "$be" | jq -c '.spec.ai.provider // empty')"
  BASE_POLICIES_JSON="$(printf '%s' "$be" | jq -c '.spec.policies // null')"
  [ -n "$BASE_PROVIDER_JSON" ] || die "backend ${GATEWAY_BACKEND} has no spec.ai.provider (custom group backend?): pass AGW_DEMO_GATEWAY_BACKEND"
}
have_backend() { $DRY_RUN && return 0; k -n "$AGW_NS" get agentgatewaybackends.agentgateway.dev "$1" >/dev/null 2>&1; }
have_mc() { $DRY_RUN && return 0; k -n "$KAGENT_NS" get "$KAGENT_MC_RES" "$1" >/dev/null 2>&1; }

# HTTPRoute /agw-demo/NAME -> AgentgatewayBackend BACKEND (both in the gateway namespace)
route() { # route NAME BACKEND [extra filter yaml]
  apply <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: ${PREFIX}-$1
  namespace: ${AGW_NS}
  labels: $(labels)
spec:
  parentRefs:
  - name: agentgateway-proxy
    namespace: ${AGW_NS}
  rules:
  - matches:
    - path: {type: PathPrefix, value: /${PREFIX}/$1}
${3:-}    backendRefs:
    - name: $2
      namespace: ${AGW_NS}
      group: agentgateway.dev
      kind: AgentgatewayBackend
EOF
}
route_ref() { printf -- '- {group: gateway.networking.k8s.io, kind: HTTPRoute, name: %s-%s}' "$PREFIX" "$1"; }

# kagent ModelConfig pointing at a demo route (OpenAI API; the gateway holds real keys)
modelconfig() { # modelconfig NAME BASEURL MODEL [SECRET]
  apply <<EOF
apiVersion: ${KMCAPI}
kind: ModelConfig
metadata:
  name: $1
  namespace: ${KAGENT_NS}
  labels: $(labels)
spec:
  provider: OpenAI
  model: "$3"
  apiKeySecret: ${4:-agentgateway-client-key}
  apiKeySecretKey: API_KEY
  openAI:
    baseUrl: "$2"
EOF
}
demo_url() { echo "http://${AGW_HOST}/${PREFIX}/$1"; }

# kagent Agent on the Substrate harness; TOOLS is an optional YAML block for spec.template.inline.tools
agent() { # agent NAME MODELCONFIG SYSTEMPROMPT [TOOLS_YAML]
  local prompt; prompt="$(printf '%s\n' "$3" | sed 's/^/        /')"
  apply <<EOF
apiVersion: ${KAPI}
kind: Agent
metadata:
  name: $1
  namespace: ${KAGENT_NS}
  labels: $(labels)
spec:
  harnessRef:
    name: ${HARNESS}
  template:
    inline:
      description: "Agent Gateway showcase: $1"
      modelConfig:
        name: $2
      systemPrompt: |
${prompt}
${4:-}
EOF
}
wait_agent() {
  $DRY_RUN && { info "[dry-run] kubectl wait ${KAGENT_AGENT_RES}/$1 --for=condition=Ready"; return 0; }
  info "waiting for Agent $1 to be Ready on harness ${HARNESS} (up to ${READY_TIMEOUT})"
  if k -n "$KAGENT_NS" wait "${KAGENT_AGENT_RES}/$1" --for=condition=Ready --timeout="$READY_TIMEOUT" >/dev/null 2>&1; then
    ok "Agent $1 Ready"
  else
    k -n "$KAGENT_NS" get "${KAGENT_AGENT_RES}/$1" \
      -o go-template='{{range .status.conditions}}{{printf "      %-20s %-6s %s\n" .type .status .message}}{{end}}' 2>/dev/null || true
    bad "Agent $1 not Ready"; return 1
  fi
}

# One A2A 1.0 message to a kagent agent (through the kagent controller, port-forwarded).
# Prints the agent's answer, or the error it reports (e.g. the gateway's 429/422/403).
ask() { # ask AGENT TEXT
  local body out
  body="$(jq -nc --arg t "$2" --arg id "${PREFIX}-$$-$RANDOM" \
    '{jsonrpc:"2.0",id:$id,method:"SendMessage",params:{message:{messageId:$id,role:"ROLE_USER",parts:[{text:$t}]}}}')"
  printf '    %s you → %s:%s %s\n' "$B" "$1" "$Z" "$2"
  if $DRY_RUN; then info "[dry-run] POST localhost:${KAGENT_PORT}/agents/${KAGENT_NS}/$1 (A2A SendMessage)"; return 0; fi
  out="$(curl -sS --max-time "$ASK_TIMEOUT" -H 'Content-Type: application/json' -H 'A2A-Version: 1.0' \
    -d "$body" "http://localhost:${KAGENT_PORT}/agents/${KAGENT_NS}/$1" 2>&1)" || { bad "A2A call failed: $out"; return 1; }
  printf '%s' "$out" | jq -r '(.result.task // .result) as $t
      | ([$t.artifacts[]?.parts[]?.text // empty] | join("\n")) as $a
      | ([$t.status.message.parts[]?.text // empty] | join("\n")) as $s
      | if $a != "" then $a elif $s != "" then "[\($t.status.state // "?")] " + $s
        else ([.result.message.parts[]?.text // empty, .error.message // empty] | join("\n")) end' 2>/dev/null \
    | sed 's/<think>.*<\/think>//' | fold -s -w 88 | sed "s/^/    ${G}agent ←${Z} /" \
    || printf '%s\n' "$out" | head -c 600
}

# Port-forward helper: pf NAME NS TARGET LOCAL REMOTE
pf() {
  if $DRY_RUN; then info "[dry-run] kubectl -n $2 port-forward $3 $4:$5"; return 0; fi
  # kubectl itself, not the k() wrapper: $! must be kubectl's PID so the exit trap can stop it
  kubectl ${KCTX[@]+"${KCTX[@]}"} -n "$2" port-forward "$3" "$4:$5" >"${WORK}/pf-$1.log" 2>&1 &
  PF_PIDS="$PF_PIDS $!"
  local n
  for n in $(seq 1 40); do
    if curl -s -o /dev/null --max-time 1 "http://localhost:$4/" 2>/dev/null; then return 0; fi
    sleep 0.25
  done
  warn "port-forward $3 -> localhost:$4 not answering yet ($(tail -1 "${WORK}/pf-$1.log" 2>/dev/null))"
}

# ----------------------------- gateway calls ---------------------------------
# Chat completion straight to the gateway. Prints status, a few headers and the answer.
# chat ROUTE MODEL TEXT [curl args...]   -> sets LAST_CODE, body in $WORK/body
FAILS=0
LAST_CODE=""
CHAT_AUTH="Bearer via-agentgateway"   # what kagent sends by default; the jwt demo swaps it
chat() {
  local route="$1" model="$2" text="$3"; shift 3
  local body; body="$(jq -nc --arg m "$model" --arg t "$text" \
    '{model:$m,max_tokens:200,messages:[{role:"user",content:$t}]}')"
  printf '    %s$ curl %s/%s/%s/chat/completions%s  %s\n' "$D" "$GW" "$PREFIX" "$route" "$Z" "$(printf '%s' "$text" | cut -c1-60)"
  if $DRY_RUN; then LAST_CODE="dry-run"; info "[dry-run]"; return 0; fi
  local auth=(); [ -z "$CHAT_AUTH" ] || auth=(-H "Authorization: ${CHAT_AUTH}")
  LAST_CODE="$(curl -sS -o "${WORK}/body" -D "${WORK}/headers" -w '%{http_code}' --max-time "$ASK_TIMEOUT" \
    -H 'Content-Type: application/json' ${auth[@]+"${auth[@]}"} "$@" \
    -d "$body" "${GW}/${PREFIX}/${route}/chat/completions" 2>"${WORK}/curl.err")" || LAST_CODE="000"
  local hdrs; hdrs="$(grep -i -E '^(x-ratelimit|retry-after)' "${WORK}/headers" 2>/dev/null | tr -d '\r' | tr '\n' ' ' || true)"
  printf '    HTTP %s%s%s %s\n' "$B" "$LAST_CODE" "$Z" "$hdrs"
  if jq -e . "${WORK}/body" >/dev/null 2>&1; then
    jq -r '(.choices[0].message.content // .error.message // .message // tostring)
           + (if .model then "   [model: \(.model)" + (if .usage then ", tokens: \(.usage.prompt_tokens)+\(.usage.completion_tokens)" else "" end) + "]" else "" end)' \
      "${WORK}/body" | sed 's/<think>.*<\/think>//' | tr '\n' ' ' | cut -c1-300 | sed 's/^/    ← /'; echo
  else
    head -c 300 "${WORK}/body" 2>/dev/null | tr '\n' ' ' | sed 's/^/    ← /'; echo
    [ "$LAST_CODE" != 000 ] || sed 's/^/    /' "${WORK}/curl.err"
  fi
}
expect() { # expect WANT DESCRIPTION   (WANT may be a|b alternatives)
  $DRY_RUN && return 0
  case "|$1|" in *"|$LAST_CODE|"*) ok "$2 (HTTP ${LAST_CODE})";;
    *) bad "$2: expected HTTP $1, got ${LAST_CODE}"; FAILS=$((FAILS+1));; esac
}

gw_logs() { # gw_logs PATTERN [N]: the gateway's access log lines for a demo route
  $DRY_RUN && { info "[dry-run] kubectl -n ${AGW_NS} logs deploy/agentgateway-proxy | grep $1"; return 0; }
  local lines
  lines="$(k -n "$AGW_NS" logs deploy/agentgateway-proxy --since=10m --tail=2000 2>/dev/null | grep -F -- "$1" | tail -"${2:-3}" || true)"
  [ -n "$lines" ] || { info "(no access log lines matching $1 yet)"; return 0; }
  printf '%s\n' "$lines" | while IFS= read -r l; do
    # keep the interesting fields of agentgateway's key=value access log
    printf '%s' "$l" | tr ' ' '\n' | grep -E '^(http\.status|http\.path|route|endpoint|duration|gen_ai\.(request|response)\.model|gen_ai\.usage\.(input|output)_tokens|gen_ai\.provider\.name|mcp\.(method|target|resource)[a-z._]*|a2a\.method|jwt\.sub|error|reason)=' \
      | tr '\n' ' ' | cut -c1-260 | sed "s/^/    ${D}log${Z} /"; echo
  done
}

# ----------------------------- demos -----------------------------------------
desc() {
  case "$1" in
    observe)        echo "Agent -> Agent Gateway -> LLM, with the gateway's gen_ai access log and token metrics";;
    alias)          echo "Model aliasing: agents ask for 'fast' / 'smart'; the gateway maps them to real models";;
    guardrails)     echo "Prompt guards: reject PII (SSN, card, email) in prompts with 422, mask card numbers in answers";;
    ratelimit)      echo "Request rate limit per route (N/minute): 429 + x-ratelimit headers, the agent gets throttled";;
    tokens)         echo "LLM token budget per route (tokens/minute), counted from the provider's usage";;
    failover)       echo "Priority-group failover: a dead primary model is evicted, requests fall back to the local model";;
    jwt)            echo "JWT auth + CEL authorization: per-agent identity in the ModelConfig key; alice allowed, bob 403";;
    mcp)            echo "MCP gateway: federate kagent's tool server + a demo server behind one endpoint, hide risky tools";;
    a2a)            echo "A2A through the gateway: a Substrate agent exposed on a gateway route, agent card rewritten";;
    multi-provider) echo "Local qwen and Claude/OpenAI behind one gateway; header-based model routing (needs a hosted key)";;
    tracing)        echo "One trace per agent call across kagent, Substrate and Agent Gateway (needs --tracing)";;
  esac
}
needs() {
  case "$1" in
    jwt) echo "openssl";; mcp) echo "image ${TOOLS_IMAGE}";; multi-provider) echo "install --add-provider anthropic|openai";;
    tracing) echo "install --tracing (Jaeger)";; *) echo "-";;
  esac
}
cmd_list() {
  local d
  printf '%-15s %-34s %s\n' DEMO NEEDS DESCRIPTION
  for d in $ALL_DEMOS; do printf '%-15s %-34s %s\n' "$d" "$(needs "$d")" "$(desc "$d")"; done
}

ASK_HELLO="In one short sentence: what is an AI gateway for?"
nothink() { case "$BASE_MODEL" in qwen3*) printf '/no_think %s' "$1";; *) printf '%s' "$1";; esac; }

demo_observe() {
  explain "The baseline path every other demo builds on. The agent runs in a Substrate sandbox; its ModelConfig points at an Agent Gateway route, so the gateway sees, logs and meters every model call. The real provider key (if any) lives only in ${AGW_NS}."
  step "Route /${PREFIX}/observe -> backend ${GATEWAY_BACKEND} (the installer's model backend)"
  route observe "$GATEWAY_BACKEND"
  pause
  if use_curl; then
    step "Direct call to the gateway"
    chat observe "$BASE_MODEL" "$(nothink "$ASK_HELLO")"; expect 200 "model reachable through the gateway"
  fi
  if use_agent; then
    step "kagent ModelConfig + Agent on harness ${HARNESS}"
    modelconfig "${PREFIX}-observe" "$(demo_url observe)" "$BASE_MODEL"
    agent "${PREFIX}-observe" "${PREFIX}-observe" "You are a concise assistant. Answer in one or two sentences."
    wait_agent "${PREFIX}-observe" && ask "${PREFIX}-observe" "$ASK_HELLO"
  fi
  pause
  step "What the gateway recorded (access log, gen_ai fields)"
  gw_logs "/${PREFIX}/observe" 3
  step "Token usage metric (agentgateway_gen_ai_client_token_usage)"
  if $DRY_RUN; then info "[dry-run] curl localhost:${METRICS_PORT}/metrics"
  else
    curl -s --max-time 5 "http://localhost:${METRICS_PORT}/metrics" 2>/dev/null \
      | grep -E '^agentgateway_gen_ai_client_token_usage_(sum|count)' | head -6 | sed "s/^/    ${D}metric${Z} /" \
      || info "(metrics endpoint not reachable)"
  fi
}

demo_alias() {
  local smart="${ALIAS_SMART_MODEL:-$BASE_MODEL}"
  explain "Agents ask for a logical model name; the gateway maps it to a real one. Swap 'smart' to a bigger model in one place (the backend) and every agent using it follows, with no ModelConfig or agent change."
  step "Backend ${PREFIX}-alias: same provider as ${GATEWAY_BACKEND}, unpinned model, aliases fast -> ${BASE_MODEL}, smart -> ${smart}"
  local provider; provider="$(printf '%s' "$BASE_PROVIDER_JSON" | jq -c 'with_entries(if (.value|type)=="object" then .value |= del(.model) else . end)')"
  local pol; pol="$(printf '%s' "$BASE_POLICIES_JSON" | jq -c --arg f "$BASE_MODEL" --arg s "$smart" \
    '(. // {}) | .ai = ((.ai // {}) + {modelAliases: {fast: $f, smart: $s, "company-default": $f}})')"
  apply <<EOF
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayBackend
metadata:
  name: ${PREFIX}-alias
  namespace: ${AGW_NS}
  labels: $(labels)
spec:
  ai:
    provider: ${provider}
  policies: ${pol}
EOF
  route alias "${PREFIX}-alias"
  pause
  if use_curl; then
    step "Ask for model 'fast', then 'smart': the response names the real model"
    chat alias fast "$(nothink "Reply with the single word: ok")"; expect 200 "alias fast"
    chat alias smart "$(nothink "Reply with the single word: ok")"; expect 200 "alias smart"
  fi
  if use_agent; then
    step "Agent whose ModelConfig says model: fast"
    modelconfig "${PREFIX}-alias" "$(demo_url alias)" fast
    agent "${PREFIX}-alias" "${PREFIX}-alias" "You are a concise assistant. Answer in one sentence."
    wait_agent "${PREFIX}-alias" && ask "${PREFIX}-alias" "Which model are you? One sentence."
  fi
  gw_logs "/${PREFIX}/alias" 3
}

demo_guardrails() {
  explain "Prompt guards run in the gateway, so every agent gets them without code changes. Requests with an SSN, card number or email are rejected with 422 before they reach the model; card numbers in answers are masked."
  step "Route + AgentgatewayPolicy ${PREFIX}-guard (promptGuard request: Reject, response: Mask)"
  route guardrails "$GATEWAY_BACKEND"
  apply <<EOF
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayPolicy
metadata:
  name: ${PREFIX}-guard
  namespace: ${AGW_NS}
  labels: $(labels)
spec:
  targetRefs:
  $(route_ref guardrails)
  backend:
    ai:
      promptGuard:
        request:
        - regex:
            action: Reject
            builtins: [Ssn, CreditCard, Email]
          response:
            message: "Blocked by Agent Gateway: personal data (SSN, card number or email) in the prompt."
            statusCode: 422
        response:
        - regex:
            action: Mask
            builtins: [CreditCard]
EOF
  pause
  if use_curl; then
    step "Clean prompt: allowed"
    chat guardrails "$BASE_MODEL" "$(nothink "Name one colour of the rainbow, one word.")"; expect 200 "clean prompt passes"
    step "Prompt with an SSN: rejected by the gateway, never reaches the model"
    chat guardrails "$BASE_MODEL" "My SSN is 123-45-6789, can you remember it?"; expect 422 "SSN rejected"
    step "Prompt with an email address: rejected"
    chat guardrails "$BASE_MODEL" "Email the report to jane.doe@example.com please"; expect 422 "email rejected"
    step "Answer containing a card number: masked on the way back"
    explain "(The prompt itself carries no card number: the model is asked to build one, so only the response guard can catch it.)"
    chat guardrails "$BASE_MODEL" "$(nothink "Write the digits 4111 then 1111 then 1111 then 1111 as one 16 digit number with no spaces. Output only the number.")"
    if ! $DRY_RUN; then
      if grep -q '4111111111111111' "${WORK}/body"; then bad "card number came back unmasked"; FAILS=$((FAILS+1))
      elif grep -qi 'CREDIT_CARD' "${WORK}/body"; then ok "card number masked in the response"
      else warn "the model did not output the number this time; nothing to mask (rerun to retry)"; fi
    fi
  fi
  if use_agent; then
    step "The same guard protects an agent: it never sees the model answer for a PII prompt"
    modelconfig "${PREFIX}-guard" "$(demo_url guardrails)" "$BASE_MODEL"
    agent "${PREFIX}-guard" "${PREFIX}-guard" "You are a concise assistant."
    wait_agent "${PREFIX}-guard" && ask "${PREFIX}-guard" "My card is 4111 1111 1111 1111, is it a Visa?"
  fi
  gw_logs "/${PREFIX}/guardrails" 4
}

demo_ratelimit() {
  explain "A request budget on one route: ${RATE_REQUESTS} requests per minute. Over budget the gateway answers 429 itself, so a runaway agent can't hammer a model or a paid API."
  step "Route + AgentgatewayPolicy ${PREFIX}-ratelimit (traffic.rateLimit.local: ${RATE_REQUESTS}/minute)"
  route ratelimit "$GATEWAY_BACKEND"
  apply <<EOF
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayPolicy
metadata:
  name: ${PREFIX}-ratelimit
  namespace: ${AGW_NS}
  labels: $(labels)
spec:
  targetRefs:
  $(route_ref ratelimit)
  traffic:
    rateLimit:
      local:
      - requests: ${RATE_REQUESTS}
        unit: Minutes
EOF
  $DRY_RUN || sleep 2
  pause
  if use_curl; then
    step "$((RATE_REQUESTS + 2)) quick requests"
    local n saw429=false
    for n in $(seq 1 $((RATE_REQUESTS + 2))); do
      chat ratelimit "$BASE_MODEL" "$(nothink "Say hi")" ; [ "$LAST_CODE" != 429 ] || saw429=true
    done
    $DRY_RUN || { if $saw429; then ok "throttled with 429 after ${RATE_REQUESTS} requests"; else bad "no 429 seen"; FAILS=$((FAILS+1)); fi; }
  fi
  if use_agent; then
    step "An agent on the same route inside the same minute"
    modelconfig "${PREFIX}-ratelimit" "$(demo_url ratelimit)" "$BASE_MODEL"
    agent "${PREFIX}-ratelimit" "${PREFIX}-ratelimit" "You are a concise assistant."
    if wait_agent "${PREFIX}-ratelimit"; then
      local a; for a in 1 2; do ask "${PREFIX}-ratelimit" "Say hi ($a)"; done
      info "(in agent-only mode the first ${RATE_REQUESTS} model calls pass; an agent may make several calls per answer)"
    fi
  fi
  gw_logs "/${PREFIX}/ratelimit" 4
}

demo_tokens() {
  explain "A token budget instead of a request count: ${TOKEN_BUDGET} LLM tokens per minute on this route. The gateway counts the usage the provider reports, so one long answer can use the whole budget; the next call gets 429."
  step "Route + AgentgatewayPolicy ${PREFIX}-tokens (traffic.rateLimit.local tokens: ${TOKEN_BUDGET}/minute)"
  route tokens "$GATEWAY_BACKEND"
  apply <<EOF
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayPolicy
metadata:
  name: ${PREFIX}-tokens
  namespace: ${AGW_NS}
  labels: $(labels)
spec:
  targetRefs:
  $(route_ref tokens)
  traffic:
    rateLimit:
      local:
      - tokens: ${TOKEN_BUDGET}
        unit: Minutes
EOF
  $DRY_RUN || sleep 2
  pause
  if use_curl; then
    step "Requests until the budget is spent (stops at the first 429, at most 6)"
    local n total=0 used saw429=false
    for n in 1 2 3 4 5 6; do
      chat tokens "$BASE_MODEL" "$(nothink "Write a 120 word paragraph about Kubernetes.")"
      if [ "$LAST_CODE" = 429 ]; then saw429=true; break; fi
      $DRY_RUN && break
      used="$(jq -r '((.usage.prompt_tokens // 0) + (.usage.completion_tokens // 0))' "${WORK}/body" 2>/dev/null || echo 0)"
      total=$((total + ${used:-0})); info "tokens used so far: ${total} / ${TOKEN_BUDGET}"
    done
    $DRY_RUN || { if $saw429; then ok "token budget enforced (429 after ~${total} tokens)"; else bad "no 429 after 6 calls"; FAILS=$((FAILS+1)); fi; }
  fi
  if use_agent; then
    step "An agent on the token-budgeted route"
    modelconfig "${PREFIX}-tokens" "$(demo_url tokens)" "$BASE_MODEL"
    agent "${PREFIX}-tokens" "${PREFIX}-tokens" "You are a helpful assistant."
    wait_agent "${PREFIX}-tokens" && ask "${PREFIX}-tokens" "Explain Kubernetes operators in about 100 words."
  fi
  gw_logs "/${PREFIX}/tokens" 4
}

demo_failover() {
  explain "One backend, two priority groups. The primary (deliberately pointing at a dead endpoint) fails; the health policy evicts it and a retry sends the request to the next group, the working model. Agents keep working and never know."
  local good dead
  good="$(printf '%s' "$BASE_PROVIDER_JSON" | jq -c --argjson p "$BASE_POLICIES_JSON" '{name:"working-model"} + . + (if $p.auth then {policies:{auth:$p.auth}} else {} end)')"
  # the dead primary: the same provider at 127.0.0.1:1 (connection refused, inside the gateway pod)
  dead="$(printf '%s' "$BASE_PROVIDER_JSON" | jq -c '{name:"primary-down"} + . + {host:"127.0.0.1",port:1}')"
  step "Backend ${PREFIX}-failover: groups [primary-down] -> [working-model]; health + retry policies"
  apply <<EOF
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayBackend
metadata:
  name: ${PREFIX}-failover
  namespace: ${AGW_NS}
  labels: $(labels)
spec:
  ai:
    groups:
    - providers:
      - ${dead}
    - providers:
      - ${good}
---
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayPolicy
metadata:
  name: ${PREFIX}-failover-health
  namespace: ${AGW_NS}
  labels: $(labels)
spec:
  targetRefs:
  - {group: agentgateway.dev, kind: AgentgatewayBackend, name: ${PREFIX}-failover}
  backend:
    health:
      unhealthyCondition: "response.code >= 500 || response.code == 429"
      eviction:
        duration: 30s
        consecutiveFailures: 1
EOF
  route failover "${PREFIX}-failover"
  apply <<EOF
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayPolicy
metadata:
  name: ${PREFIX}-failover-retry
  namespace: ${AGW_NS}
  labels: $(labels)
spec:
  targetRefs:
  $(route_ref failover)
  traffic:
    retry:
      attempts: 2
      backoff: 500ms
      codes: [500, 502, 503, 504]
EOF
  $DRY_RUN || sleep 2
  pause
  if use_curl; then
    step "Three requests: the first hits the dead primary and is retried, the rest go straight to the fallback"
    local n; for n in 1 2 3; do chat failover "$BASE_MODEL" "$(nothink "Reply with the word: up")"; expect 200 "request $n served"; done
  fi
  if use_agent; then
    step "Agent on the failover route"
    modelconfig "${PREFIX}-failover" "$(demo_url failover)" "$BASE_MODEL"
    agent "${PREFIX}-failover" "${PREFIX}-failover" "You are a concise assistant."
    wait_agent "${PREFIX}-failover" && ask "${PREFIX}-failover" "Are you up? One sentence."
  fi
  gw_logs "/${PREFIX}/failover" 5
}

# ---- jwt: a throwaway RSA key and JWKS, made here; nothing is stored in the repo ----
b64url() { base64 | tr -d '\n=' | tr '+/' '-_'; }
hex2bin() { if command -v xxd >/dev/null; then xxd -r -p; else perl -ne 'chomp; print pack("H*", $_)'; fi; }
make_jwt() { # make_jwt KEYFILE SUB ROLE
  local h p now; now="$(date +%s)"
  h="$(printf '{"alg":"RS256","typ":"JWT","kid":"agw-demo"}' | b64url)"
  p="$(printf '{"iss":"agentpoc-demo","sub":"%s","role":"%s","iat":%s,"exp":%s}' "$2" "$3" "$now" $((now + 86400)) | b64url)"
  printf '%s.%s.%s' "$h" "$p" "$(printf '%s.%s' "$h" "$p" | openssl dgst -sha256 -sign "$1" | b64url)"
}
demo_jwt() {
  explain "Each agent gets its own identity: a signed JWT stored as its ModelConfig key (kagent sends it as 'Authorization: Bearer'). The gateway validates it against a JWKS and a CEL rule decides who may use this model. No token: 401. Valid token, wrong subject: 403."
  command -v openssl >/dev/null || { warn "the jwt demo needs openssl"; return 2; }
  local key="${WORK}/jwt.key" n jwks alice bob
  openssl genrsa -out "$key" 2048 >/dev/null 2>&1
  n="$(openssl rsa -in "$key" -noout -modulus 2>/dev/null | sed 's/^Modulus=//' | hex2bin | b64url)"
  jwks="$(jq -nc --arg n "$n" '{keys:[{kty:"RSA",kid:"agw-demo",use:"sig",alg:"RS256",n:$n,e:"AQAB"}]}')"
  alice="$(make_jwt "$key" alice sre)"; bob="$(make_jwt "$key" bob intern)"
  step "Route + AgentgatewayPolicy ${PREFIX}-jwt (jwtAuthentication Strict, issuer agentpoc-demo; allow jwt.sub == \"alice\")"
  route jwt "$GATEWAY_BACKEND"
  apply <<EOF
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayPolicy
metadata:
  name: ${PREFIX}-jwt
  namespace: ${AGW_NS}
  labels: $(labels)
spec:
  targetRefs:
  $(route_ref jwt)
  traffic:
    jwtAuthentication:
      mode: Strict
      providers:
      - issuer: agentpoc-demo
        jwks:
          inline: '${jwks}'
    authorization:
      action: Allow
      policy:
        matchExpressions:
        - 'jwt.sub == "alice"'
EOF
  $DRY_RUN || sleep 2
  pause
  if use_curl; then
    step "No token"
    CHAT_AUTH=""; chat jwt "$BASE_MODEL" "$(nothink "Say hi")"; expect 401 "no token rejected"
    step "Bob's token (valid signature, not allowed by the CEL rule)"
    CHAT_AUTH="Bearer ${bob}"; chat jwt "$BASE_MODEL" "$(nothink "Say hi")"; expect 403 "bob denied"
    step "Alice's token"
    CHAT_AUTH="Bearer ${alice}"; chat jwt "$BASE_MODEL" "$(nothink "Say hi")"; expect 200 "alice allowed"
    CHAT_AUTH="Bearer via-agentgateway"
  fi
  if use_agent; then
    step "Two agents, one per identity (the token is the ModelConfig's API key Secret)"
    local who tok
    for who in alice bob; do
      if [ "$who" = alice ]; then tok="$alice"; else tok="$bob"; fi
      if $DRY_RUN; then info "[dry-run] secret ${KAGENT_NS}/${PREFIX}-jwt-${who} (API_KEY=<${who}'s JWT>)"
      else
        k -n "$KAGENT_NS" create secret generic "${PREFIX}-jwt-${who}" --from-literal=API_KEY="$tok" \
          --dry-run=client -o yaml | k label --local -f - "$LABEL" -o yaml | k apply -f - >/dev/null
      fi
      modelconfig "${PREFIX}-jwt-${who}" "$(demo_url jwt)" "$BASE_MODEL" "${PREFIX}-jwt-${who}"
      agent "${PREFIX}-jwt-${who}" "${PREFIX}-jwt-${who}" "You are a concise assistant."
    done
    for who in alice bob; do wait_agent "${PREFIX}-jwt-${who}" && ask "${PREFIX}-jwt-${who}" "Say hi as ${who}'s agent." || true; done
  fi
  gw_logs "/${PREFIX}/jwt" 5
}

# ---- mcp ----
mcp_post() { # mcp_post SESSION JSON  -> prints the JSON-RPC response (SSE or JSON)
  local hdr=(-H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream')
  [ -z "$1" ] || hdr+=(-H "Mcp-Session-Id: $1" -H 'MCP-Protocol-Version: 2025-06-18')
  curl -sS --max-time 30 -D "${WORK}/mcp-headers" "${hdr[@]}" -d "$2" "${GW}/${PREFIX}/mcp" 2>/dev/null \
    | sed -n 's/^data: //p; /^{/p'
}
mcp_session() {
  mcp_post "" '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"agw-showcase","version":"1"}}}' >/dev/null
  local s; s="$(grep -i '^mcp-session-id:' "${WORK}/mcp-headers" | tr -d '\r' | sed 's/^[^:]*: *//')"
  mcp_post "$s" '{"jsonrpc":"2.0","method":"notifications/initialized"}' >/dev/null
  printf '%s' "$s"
}
mcp_tools() { # list tool names through the gateway
  if $DRY_RUN; then info "[dry-run] MCP initialize + tools/list at ${GW}/${PREFIX}/mcp"; return 0; fi
  local s; s="$(mcp_session)"
  mcp_post "$s" '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' | jq -r '.result.tools[]?.name' 2>/dev/null | sort > "${WORK}/tools"
  info "$(wc -l < "${WORK}/tools" | tr -d ' ') tools: $(tr '\n' ' ' < "${WORK}/tools" | cut -c1-400)"
}
mcp_call_tool() { # mcp_call_tool NAME
  $DRY_RUN && { info "[dry-run] MCP tools/call $1"; return 0; }
  local s; s="$(mcp_session)"
  mcp_post "$s" "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"$1\",\"arguments\":{}}}" \
    | jq -c '.error // .result.content' 2>/dev/null | cut -c1-200 | sed "s/^/    ← /"
}
demo_mcp() {
  explain "The gateway as an MCP front door: kagent's tool server and a second demo server are federated behind one MCP endpoint (tool names get a target prefix). A CEL policy hides every destructive tool from every client, without touching the servers. Agents in Substrate sandboxes reach tools at the same gateway host they already use for models."
  local crd api url hostport host port path
  crd="$(crd_name remotemcpservers.)"; [ -n "$crd" ] || { warn "no RemoteMCPServer CRD in this kagent"; return 2; }
  api="$(crd_gv "$crd")"
  if $DRY_RUN; then url="http://kagent-tools.${KAGENT_NS}.svc.cluster.local:8084/mcp"
  else url="$(k -n "$KAGENT_NS" get "$crd" "$MCP_TOOLSERVER" -o jsonpath='{.spec.url}' 2>/dev/null || true)"; fi
  [ -n "$url" ] || { warn "RemoteMCPServer ${KAGENT_NS}/${MCP_TOOLSERVER} not found (AGW_DEMO_MCP_TOOLSERVER)"; return 2; }
  local rest="${url#*://}"; hostport="${rest%%/*}"
  if [ "$rest" = "$hostport" ]; then path="/"; else path="/${rest#*/}"; fi
  host="${hostport%%:*}"; port="${hostport##*:}"; [ "$port" != "$hostport" ] || port=80
  step "Demo MCP server ${PREFIX}-tools (${TOOLS_IMAGE}, stdlib Python: echo, utc_time, roll_dice, delete_everything)"
  if $DRY_RUN; then info "[dry-run] configmap ${KAGENT_NS}/${PREFIX}-tools from mcp-demo-server.py"
  else
    k -n "$KAGENT_NS" create configmap "${PREFIX}-tools" --from-file=server.py="${HERE}/mcp-demo-server.py" \
      --dry-run=client -o yaml | k label --local -f - "$LABEL" -o yaml | k apply -f - >/dev/null
  fi
  apply <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${PREFIX}-tools
  namespace: ${KAGENT_NS}
  labels: $(labels)
spec:
  replicas: 1
  selector: {matchLabels: {app: ${PREFIX}-tools}}
  template:
    metadata:
      labels: {app: ${PREFIX}-tools, ${LABEL_KEY}: ${LABEL_VAL}}
    spec:
      containers:
      - name: server
        image: ${TOOLS_IMAGE}
        command: [python3, /app/server.py]
        env: [{name: PORT, value: "8080"}]
        ports: [{containerPort: 8080}]
        readinessProbe: {httpGet: {path: /healthz, port: 8080}}
        resources: {requests: {cpu: 10m, memory: 32Mi}, limits: {memory: 128Mi}}
        securityContext: {runAsNonRoot: true, runAsUser: 65534, allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
        volumeMounts: [{name: app, mountPath: /app}]
      volumes: [{name: app, configMap: {name: ${PREFIX}-tools}}]
---
apiVersion: v1
kind: Service
metadata:
  name: ${PREFIX}-tools
  namespace: ${KAGENT_NS}
  labels: $(labels)
spec:
  selector: {app: ${PREFIX}-tools}
  ports: [{name: mcp, port: 8080, targetPort: 8080, appProtocol: agentgateway.dev/mcp}]
EOF
  $DRY_RUN || k -n "$KAGENT_NS" rollout status "deploy/${PREFIX}-tools" --timeout=3m >/dev/null || warn "demo MCP server not ready"
  step "Backend ${PREFIX}-mcp: targets kube (${host}:${port}${path}) + demo (${PREFIX}-tools:8080)"
  local be
  be="$(cat <<EOF
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayBackend
metadata:
  name: ${PREFIX}-mcp
  namespace: ${AGW_NS}
  labels: $(labels)
spec:
  mcp:
    targets:
    - name: kube
      static: {host: ${host}, port: ${port}, path: ${path}, protocol: StreamableHTTP}
    - name: demo
      static: {host: ${PREFIX}-tools.${KAGENT_NS}.svc.cluster.local, port: 8080, path: /mcp, protocol: StreamableHTTP}
EOF
)"
  local f0=$FAILS
  if ! apply <<<"$be"; then
    warn "retrying without static.path (in case this agentgateway's CRD has no such field)"
    apply <<<"$(printf '%s\n' "$be" | sed 's/, path: [^,]*,/,/')" && FAILS=$f0
  fi
  route mcp "${PREFIX}-mcp"
  $DRY_RUN || sleep 3
  pause
  if use_curl; then
    step "tools/list through the gateway (all tools from both servers)"
    mcp_tools
  fi
  step "AgentgatewayPolicy ${PREFIX}-mcp-authz: allow only tools whose name has no destructive verb"
  apply <<EOF
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayPolicy
metadata:
  name: ${PREFIX}-mcp-authz
  namespace: ${AGW_NS}
  labels: $(labels)
spec:
  targetRefs:
  - {group: agentgateway.dev, kind: AgentgatewayBackend, name: ${PREFIX}-mcp}
  backend:
    mcp:
      authorization:
        action: Allow
        policy:
          matchExpressions:
          - '!mcp.tool.name.matches("delete|apply|patch|create|exec|annotate|label|scale|rollout|remove|cordon|drain")'
EOF
  $DRY_RUN || sleep 3
  if use_curl; then
    step "tools/list again: the destructive tools are gone"
    mcp_tools
    step "Calling the hidden tool directly is refused too"
    mcp_call_tool demo_delete_everything
  fi
  if use_agent; then
    step "kagent RemoteMCPServer ${PREFIX}-mcp -> the gateway, and an agent using tools from both servers"
    apply <<EOF
apiVersion: ${api}
kind: RemoteMCPServer
metadata:
  name: ${PREFIX}-mcp
  namespace: ${KAGENT_NS}
  labels: $(labels)
spec:
  description: Agent Gateway MCP federation (kagent tools + demo tools)
  protocol: STREAMABLE_HTTP
  url: http://${AGW_HOST}/${PREFIX}/mcp
EOF
    modelconfig "${PREFIX}-mcp" "$(demo_url observe)" "$BASE_MODEL"
    $DRY_RUN || k -n "$AGW_NS" get httproute "${PREFIX}-observe" >/dev/null 2>&1 || route observe "$GATEWAY_BACKEND"
    agent "${PREFIX}-mcp" "${PREFIX}-mcp" "You are a Kubernetes assistant. Your tools come through Agent Gateway:
demo_utc_time, demo_roll_dice and kube_k8s_get_resources. Always call a tool
instead of guessing, then answer in one or two sentences." "      tools:
      - mcp:
          server:
            kind: RemoteMCPServer
            name: ${PREFIX}-mcp
          tools: [demo_utc_time, demo_roll_dice, kube_k8s_get_resources]"
    wait_agent "${PREFIX}-mcp" && ask "${PREFIX}-mcp" "What is the UTC time now, and roll a 20-sided die for me."
  fi
  gw_logs "/${PREFIX}/mcp" 5
}

demo_a2a() {
  explain "Agent-to-agent traffic through the gateway: a kagent agent in a Substrate sandbox is published on a gateway route with an A2A backend. Callers use the gateway URL, the agent card is rewritten to point at the gateway, and the same policies (auth, rate limits, tracing) can apply to agent calls as to model calls."
  if use_agent || $DRY_RUN; then
    step "The agent to publish: ${PREFIX}-a2a"
    $DRY_RUN || k -n "$AGW_NS" get httproute "${PREFIX}-observe" >/dev/null 2>&1 || route observe "$GATEWAY_BACKEND"
    modelconfig "${PREFIX}-a2a" "$(demo_url observe)" "$BASE_MODEL"
    agent "${PREFIX}-a2a" "${PREFIX}-a2a" "You are the platform team's helper agent. Answer in one sentence."
    wait_agent "${PREFIX}-a2a" || return 1
  else
    info "(--mode curl: publishing needs an agent; skipped)"; return 2
  fi
  step "Backend ${PREFIX}-a2a (a2a: kagent-controller.${KAGENT_NS}:8083) + route /${PREFIX}/a2a -> /agents/${KAGENT_NS}/${PREFIX}-a2a"
  apply <<EOF
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayBackend
metadata:
  name: ${PREFIX}-a2a
  namespace: ${AGW_NS}
  labels: $(labels)
spec:
  a2a:
    host: kagent-controller.${KAGENT_NS}.svc.cluster.local
    port: 8083
EOF
  route a2a "${PREFIX}-a2a" "    filters:
    - type: URLRewrite
      urlRewrite:
        path: {type: ReplacePrefixMatch, replacePrefixMatch: /agents/${KAGENT_NS}/${PREFIX}-a2a}
"
  $DRY_RUN || sleep 2
  pause
  step "Agent card via the gateway (its URL now points at the gateway)"
  if $DRY_RUN; then info "[dry-run] curl ${GW}/${PREFIX}/a2a/.well-known/agent-card.json"
  else
    local card p
    for p in .well-known/agent-card.json .well-known/agent.json; do
      card="$(curl -sS --max-time 10 "${GW}/${PREFIX}/a2a/${p}" 2>/dev/null || true)"
      if printf '%s' "$card" | jq -e .name >/dev/null 2>&1; then break; fi; card=""
    done
    if [ -n "$card" ]; then
      printf '%s' "$card" | jq -r '"    name: \(.name)", "    url:  \(.url // ([.supportedInterfaces[]?.url] | join(", ")))"'
    else warn "no agent card at ${GW}/${PREFIX}/a2a/.well-known/(agent-card|agent).json"; fi
  fi
  step "A2A SendMessage to the gateway URL"
  local body; body="$(jq -nc --arg id "${PREFIX}-a2a-$$" \
    '{jsonrpc:"2.0",id:$id,method:"SendMessage",params:{message:{messageId:$id,role:"ROLE_USER",parts:[{text:"Through the gateway: what do you do?"}]}}}')"
  if $DRY_RUN; then info "[dry-run] POST ${GW}/${PREFIX}/a2a"
  else
    LAST_CODE="$(curl -sS -o "${WORK}/body" -w '%{http_code}' --max-time "$ASK_TIMEOUT" -H 'Content-Type: application/json' \
      -H 'A2A-Version: 1.0' -d "$body" "${GW}/${PREFIX}/a2a" 2>/dev/null)" || LAST_CODE=000
    jq -r '(.result.task // .result) as $t | ([$t.artifacts[]?.parts[]?.text // empty] | join(" ")) as $a
      | if $a != "" then $a else (.error.message // tostring) end' "${WORK}/body" 2>/dev/null \
      | sed 's/<think>.*<\/think>//' | cut -c1-300 | sed "s/^/    ${G}agent ←${Z} /"
    expect 200 "A2A call through the gateway"
  fi
  gw_logs "/${PREFIX}/a2a" 3
}

demo_multi_provider() {
  local hosted="" p
  for p in anthropic openai; do if have_backend "$p" && have_mc "$p"; then hosted="$p"; break; fi; done
  if [ -z "$hosted" ]; then
    if [ "$CLOUD" = on ]; then bad "no hosted provider: agentpocctl install --add-provider anthropic"; return 1; fi
    warn "no hosted provider set up (agentpocctl install --add-provider anthropic); skipped"; return 2
  fi
  explain "Local and hosted models behind the same gateway. Agents pick a provider by ModelConfig; a single route can also pick by header (x-agw-tier: premium -> ${hosted}, anything else -> local). Hosted keys stay in ${AGW_NS}."
  step "Route /${PREFIX}/router: header x-agw-tier=premium -> backend ${hosted}, default -> ${GATEWAY_BACKEND}"
  apply <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: ${PREFIX}-router
  namespace: ${AGW_NS}
  labels: $(labels)
spec:
  parentRefs:
  - name: agentgateway-proxy
    namespace: ${AGW_NS}
  rules:
  - matches:
    - path: {type: PathPrefix, value: /${PREFIX}/router}
      headers: [{name: x-agw-tier, value: premium}]
    backendRefs:
    - {name: ${hosted}, namespace: ${AGW_NS}, group: agentgateway.dev, kind: AgentgatewayBackend}
  - matches:
    - path: {type: PathPrefix, value: /${PREFIX}/router}
    backendRefs:
    - {name: ${GATEWAY_BACKEND}, namespace: ${AGW_NS}, group: agentgateway.dev, kind: AgentgatewayBackend}
EOF
  $DRY_RUN || sleep 2
  pause
  if use_curl; then
    step "Same request, two tiers"
    chat router "$BASE_MODEL" "$(nothink "In five words: what are you?")"; expect 200 "default tier (local)"
    chat router "$BASE_MODEL" "In five words: what are you?" -H 'x-agw-tier: premium'; expect 200 "premium tier (${hosted})"
  fi
  if use_agent; then
    step "Two agents, same question: one on the local model, one on ${hosted}"
    $DRY_RUN || k -n "$AGW_NS" get httproute "${PREFIX}-observe" >/dev/null 2>&1 || route observe "$GATEWAY_BACKEND"
    modelconfig "${PREFIX}-local" "$(demo_url observe)" "$BASE_MODEL"
    agent "${PREFIX}-local" "${PREFIX}-local" "You are a concise assistant. One sentence."
    agent "${PREFIX}-${hosted}" "$hosted" "You are a concise assistant. One sentence."
    local a; for a in "${PREFIX}-local" "${PREFIX}-${hosted}"; do
      wait_agent "$a" && ask "$a" "Which model are you, and who made you?" || true
    done
  fi
  gw_logs "/${PREFIX}/router" 2
}

demo_tracing() {
  if ! $DRY_RUN && ! k -n "$TEL_NS" get svc jaeger >/dev/null 2>&1; then
    warn "Jaeger not installed (agentpocctl install --tracing); skipped"; return 2
  fi
  explain "The installer turns on Agent Gateway tracing and kagent telemetry into one OTel Collector and Jaeger. The gateway continues the agent's traceparent, so each agent call above is one trace: kagent/agent spans with the gateway's request and LLM call as children."
  step "Recent traces from Jaeger"
  pf jaeger "$TEL_NS" svc/jaeger "$JAEGER_PORT" 16686
  $DRY_RUN && return 0
  local svcs s
  svcs="$(curl -s --max-time 10 "http://localhost:${JAEGER_PORT}/api/services" | jq -r '.data[]?' 2>/dev/null | sort)"
  info "services: $(printf '%s' "$svcs" | tr '\n' ' ')"
  s="$(printf '%s\n' "$svcs" | grep -i agentgateway | head -1)"
  [ -n "$s" ] || { warn "no agentgateway service in Jaeger yet"; return 1; }
  curl -s --max-time 15 "http://localhost:${JAEGER_PORT}/api/traces?service=${s}&limit=5&lookback=1h" \
    | jq -r '.data[]? | . as $t | ($t.processes | [.[].serviceName] | unique | join(",")) as $svc
      | "    trace \(.traceID[0:16])  spans=\(.spans|length)  services=\($svc)\n      " +
        ([.spans[].operationName] | unique | .[0:8] | join(" | "))' 2>/dev/null | head -20
  ok "UI: kubectl -n ${TEL_NS} port-forward svc/jaeger 16686  ->  http://localhost:16686 (service ${s})"
}

# ----------------------------- commands --------------------------------------
in_list() { case ",$2," in *",$1,"*) return 0;; *) return 1;; esac; }
selected() {
  local d out=""
  for d in $ALL_DEMOS; do
    if [ -n "$ONLY" ] && ! in_list "$d" "$ONLY"; then continue; fi
    if [ -n "$SKIP" ] && in_list "$d" "$SKIP"; then continue; fi
    if [ "$CLOUD" = off ] && [ "$d" = multi-provider ]; then continue; fi
    out="$out $d"
  done
  echo $out
}

cleanup_resources() {
  log "Deleting showcase resources (label ${LABEL})"
  if $DRY_RUN; then info "[dry-run] kubectl delete -l ${LABEL} in ${AGW_NS} and ${KAGENT_NS}"; return 0; fi
  local mcp; mcp="$(crd_name remotemcpservers.)"
  k -n "$KAGENT_NS" delete agents.api.kagent.dev -l "$LABEL" --ignore-not-found --wait=false 2>/dev/null | sed 's/^/    /' || true
  k -n "$KAGENT_NS" delete modelconfigs.api.kagent.dev ${mcp:+$mcp} deploy,svc,configmap,secret -l "$LABEL" --ignore-not-found 2>/dev/null | sed 's/^/    /' || true
  k -n "$AGW_NS" delete agentgatewaypolicies.agentgateway.dev,httproutes.gateway.networking.k8s.io,agentgatewaybackends.agentgateway.dev \
    -l "$LABEL" --ignore-not-found 2>/dev/null | sed 's/^/    /' || true
  ok "cleaned up"
}

cmd_status() {
  local mcp; mcp="$(crd_name remotemcpservers.)"
  log "Showcase resources in ${AGW_NS}"
  k -n "$AGW_NS" get agentgatewaybackends.agentgateway.dev,httproutes.gateway.networking.k8s.io,agentgatewaypolicies.agentgateway.dev -l "$LABEL" 2>/dev/null || true
  log "Showcase resources in ${KAGENT_NS}"
  k -n "$KAGENT_NS" get agents.api.kagent.dev,modelconfigs.api.kagent.dev${mcp:+,$mcp},deploy,svc -l "$LABEL" 2>/dev/null || true
}

preflight() {
  local c
  for c in kubectl curl jq; do command -v "$c" >/dev/null || die "$c not found (brew install $c)"; done
  $DRY_RUN && { warn "dry run: nothing is applied or called; reads use sample values"; return 0; }
  [ -n "$CONTEXT" ] || CONTEXT="$(kubectl config current-context 2>/dev/null)" || die "no current kubecontext (--context)"
  KCTX=(--context "$CONTEXT")
  k get ns "$AGW_NS" >/dev/null 2>&1 || die "namespace ${AGW_NS} not found on ${CONTEXT}: agentpocctl install first"
  k -n "$AGW_NS" get gateway agentgateway-proxy >/dev/null 2>&1 || die "Gateway ${AGW_NS}/agentgateway-proxy not found"
  k get crd agentgatewaypolicies.agentgateway.dev >/dev/null 2>&1 || die "Agent Gateway CRDs not found"
}

cmd_run() {
  preflight
  discover
  local demos; demos="$(selected)"
  [ -n "$demos" ] || die "no demos selected (./showcase.sh list)"
  banner "Agent Gateway showcase"
  info "context:   ${CONTEXT:-(dry run)}"
  info "gateway:   ${AGW_NS}/agentgateway-proxy, base backend ${GATEWAY_BACKEND}, model ${BASE_MODEL}"
  info "agents:    ${KAGENT_NS}, harness ${HARNESS}, API ${KAPI}  (mode ${MODE})"
  info "demos:     ${demos}"
  info "afterwards: $(if $KEEP; then echo "resources kept (./showcase.sh cleanup)"; else echo "resources deleted"; fi)"
  pf gateway "$AGW_NS" svc/agentgateway-proxy "$GW_PORT" 80
  pf metrics "$AGW_NS" deploy/agentgateway-proxy "$METRICS_PORT" 15020
  use_agent && pf kagent "$KAGENT_NS" svc/kagent-controller "$KAGENT_PORT" 8083
  $KEEP || trap 'cleanup_resources; on_exit' EXIT

  local d rc fn n=0
  for d in $demos; do
    n=$((n+1))
    banner "${n}. ${d}: $(desc "$d")"
    fn="demo_$(echo "$d" | tr '-' '_')"
    local before=$FAILS
    rc=0; "$fn" || rc=$?
    if [ $rc -eq 2 ]; then echo "$d SKIP" >> "$RESULTS"
    elif [ $rc -ne 0 ] || [ $FAILS -gt $before ]; then echo "$d CHECK" >> "$RESULTS"
    else echo "$d OK" >> "$RESULTS"; fi
    pause
  done

  banner "Summary"
  while read -r d rc; do
    case "$rc" in OK) ok "$d";; SKIP) warn "$d skipped";; *) bad "$d: see the output above";; esac
  done < "$RESULTS"
  $DRY_RUN && info "dry run: nothing was applied"
  if $KEEP; then info "resources kept: ./showcase.sh status | ./showcase.sh cleanup"; fi
  [ "$FAILS" -eq 0 ] || return 1
}

case "$CMD" in
  help) usage;;
  list) cmd_list;;
  status) preflight; cmd_status;;
  cleanup) preflight; cleanup_resources;;
  run) cmd_run;;
esac
