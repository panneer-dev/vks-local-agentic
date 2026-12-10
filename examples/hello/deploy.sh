#!/usr/bin/env bash
# Minimal end-to-end test agent.
#
#   ./deploy.sh up            apply the Agent and wait until it is Ready
#   ./deploy.sh ask [TEXT]    send one message over A2A and print the answer
#   ./deploy.sh status        Agent conditions and its Substrate actors
#   ./deploy.sh trace         how to see the trace (Jaeger or Grafana/Tempo)
#   ./deploy.sh down          delete the Agent
#   ./deploy.sh help          this text
#
# Options (flags win over KUBE_CONTEXT, KAGENT_NS, MODEL_CONFIG from agentpocctl/env):
#   --context CTX             kube context
#   --kagent-ns NS            namespace of kagent (default kagent)
#   --model-config NAME       ModelConfig the agent uses (default agentgateway-model)
#   --claude                  the hello-claude variant (agent-claude.yaml, ModelConfig anthropic;
#                             needs: agentpocctl install --add-provider anthropic)
#   --harness NAME            kagent Harness (default kagent-default)
#   --timeout DURATION        wait for Ready (up, default 5m) / A2A call seconds (ask, default 300)
#   --kagent-url URL          kagent controller URL instead of a port-forward (ask)
#
# Examples
#   ./deploy.sh up && ./deploy.sh ask "Which namespaces have pods that are not Running?"
#   ./deploy.sh up --claude && ./deploy.sh ask --claude "Say hello"
#   ./deploy.sh up --model-config default-model-config --context kind-kagent
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
AGENT_FILE="agent.yaml"; NAME="hello"; HARNESS="kagent-default"; TIMEOUT=""; MC_FLAG=""; CLAUDE=false
action=""; rest=()
while [ $# -gt 0 ]; do
  case "$1" in
    --context|--kagent-ns|--model-config|--harness|--timeout|--kagent-url)
      [ $# -ge 2 ] || { echo "flag $1 needs a value" >&2; exit 2; }
      case "$1" in --context) KUBE_CONTEXT="$2";; --kagent-ns) KAGENT_NS="$2";; --model-config) MC_FLAG="$2";;
        --harness) HARNESS="$2";; --timeout) TIMEOUT="$2";; --kagent-url) KAGENT_URL="$2";; esac
      shift 2;;
    --*=*) set -- "${1%%=*}" "${1#*=}" "${@:2}";;
    --claude) AGENT_FILE="agent-claude.yaml"; NAME="hello-claude"; CLAUDE=true; shift;;
    -h|--help) action=help; shift;;
    --*) echo "unknown option $1 (./deploy.sh help)" >&2; exit 2;;
    *) if [ -z "$action" ]; then action="$1"; else rest+=("$1"); fi; shift;;
  esac
done
if [ -n "$MC_FLAG" ]; then MODEL_CONFIG="$MC_FLAG"; elif $CLAUDE; then MODEL_CONFIG=anthropic; fi
NS="${KAGENT_NS:-kagent}"
KCTX=(); [ -n "${KUBE_CONTEXT:-}" ] && KCTX=(--context "$KUBE_CONTEXT")
k() { kubectl ${KCTX[@]+"${KCTX[@]}"} "$@"; }
log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m !\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m ✗\033[0m %s\n' "$*" >&2; exit 1; }
usage() { awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$HERE/deploy.sh"; }

cmd_up() {
  local mc="${MODEL_CONFIG:-agentgateway-model}"
  k -n "$NS" get modelconfigs.api.kagent.dev "$mc" >/dev/null 2>&1 \
    || die "ModelConfig ${NS}/${mc} not found: run 'agentpocctl install' first"
  sed -e "s/namespace: kagent/namespace: ${NS}/" -e "s/name: agentgateway-model/name: ${mc}/" -e "s/name: anthropic\$/name: ${mc}/" \
      -e "s/name: kagent-default/name: ${HARNESS}/" "$HERE/${AGENT_FILE}" | k apply -f -
  log "waiting for Agent ${NS}/${NAME} to be Ready (first time pulls the runtime image)"
  if k -n "$NS" wait "agents.api.kagent.dev/${NAME}" --for=condition=Ready --timeout="${TIMEOUT:-5m}" >/dev/null; then
    ok "Agent ${NAME} Ready. Next: agentpocctl example hello ask"
  else
    cmd_status; die "Agent not Ready after 5 minutes (see conditions above)"
  fi
}

cmd_ask() {
  command -v curl >/dev/null || die "curl not found"
  local text="${*:-Say hello and name the model you are running on.}" url="${KAGENT_URL:-}" pf="" body out
  if [ -z "$url" ]; then
    k -n "$NS" port-forward svc/kagent-controller 18083:8083 >/dev/null 2>&1 &
    pf=$!; trap '[ -n "$pf" ] && kill "$pf" 2>/dev/null || true' EXIT
    url="http://localhost:18083"; sleep 3
  fi
  text="$(printf '%s' "$text" | sed 's/\\/\\\\/g;s/"/\\"/g')"
  body="{\"jsonrpc\":\"2.0\",\"id\":\"hello-$$\",\"method\":\"SendMessage\",\"params\":{\"message\":{\"messageId\":\"hello-$$-$(date +%s)\",\"role\":\"ROLE_USER\",\"parts\":[{\"text\":\"${text}\"}]}}}"
  log "POST ${url}/agents/${NS}/${NAME} (A2A 1.0 SendMessage; the first call also starts the sandbox)"
  out="$(curl -sS --fail-with-body --max-time "${TIMEOUT:-300}" -H 'Content-Type: application/json' -H 'A2A-Version: 1.0' \
    -d "$body" "${url}/agents/${NS}/${NAME}")" || die "A2A call failed: ${out:-no response}"
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$out" | jq -r '(.result.task // .result) as $t
      | ([$t.artifacts[]?.parts[]?.text // empty] | join("\n")) as $a
      | if $a != "" then $a else ([.result.message.parts[]?.text // empty, .error.message // empty] | join("\n")) end'
  else
    printf '%s\n' "$out"; warn "install jq to print only the agent's answer"
  fi
}

cmd_status() {
  k -n "$NS" get "agents.api.kagent.dev/${NAME}" \
    -o go-template='{{range .status.conditions}}{{printf "  %-24s %-6s %s\n" .type .status .message}}{{end}}' 2>/dev/null \
    || warn "Agent ${NAME} not found (agentpocctl example hello up)"
  k get actors.ate.dev -A 2>/dev/null | grep -i "$NAME" || true
}

cmd_trace() {
  if k -n telemetry get svc jaeger >/dev/null 2>&1; then
    echo "kubectl -n telemetry port-forward svc/jaeger 16686   ->  http://localhost:16686"
    echo "Pick service agentgateway (or the agent's service) and open the latest trace: it should show"
    echo "the agent's invoke_agent / chat spans with Agent Gateway's request and LLM call as children."
  elif k -n telemetry get svc grafana >/dev/null 2>&1; then
    echo "kubectl -n telemetry port-forward svc/grafana 3000:80   ->  http://localhost:3000  (Explore -> Tempo)"
  else
    warn "tracing isn't installed: agentpocctl install --tracing"
  fi
}

cmd_down() { k -n "$NS" delete "agents.api.kagent.dev/${NAME}" --ignore-not-found; }

set -- ${rest[@]+"${rest[@]}"}
case "${action:-help}" in
  up) cmd_up;; ask) cmd_ask "$@";; status) cmd_status;; trace) cmd_trace;; down) cmd_down;;
  help) usage;;
  *) usage >&2; exit 2;;
esac
