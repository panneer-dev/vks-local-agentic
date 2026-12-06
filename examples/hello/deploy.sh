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
# Uses KUBE_CONTEXT, KAGENT_NS and MODEL_CONFIG from agentpocctl when set.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
NS="${KAGENT_NS:-kagent}"
NAME="hello"
KCTX=(); [ -n "${KUBE_CONTEXT:-}" ] && KCTX=(--context "$KUBE_CONTEXT")
k() { kubectl ${KCTX[@]+"${KCTX[@]}"} "$@"; }
log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m !\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m ✗\033[0m %s\n' "$*" >&2; exit 1; }
usage() { sed -n '2,10p' "$HERE/deploy.sh" | sed 's/^# \{0,1\}//'; }

cmd_up() {
  local mc="${MODEL_CONFIG:-agentgateway-model}"
  k -n "$NS" get modelconfigs.api.kagent.dev "$mc" >/dev/null 2>&1 \
    || die "ModelConfig ${NS}/${mc} not found: run 'agentpocctl install' first"
  sed -e "s/namespace: kagent/namespace: ${NS}/" -e "s/name: agentgateway-model/name: ${mc}/" "$HERE/agent.yaml" | k apply -f -
  log "waiting for Agent ${NS}/${NAME} to be Ready (first time pulls the runtime image)"
  if k -n "$NS" wait "agents.api.kagent.dev/${NAME}" --for=condition=Ready --timeout=5m >/dev/null; then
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
  out="$(curl -sS --fail-with-body --max-time 300 -H 'Content-Type: application/json' -H 'A2A-Version: 1.0' \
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

action="${1:-help}"; [ $# -gt 0 ] && shift
case "$action" in
  up) cmd_up;; ask) cmd_ask "$@";; status) cmd_status;; trace) cmd_trace;; down) cmd_down;;
  help|-h|--help) usage;;
  *) usage >&2; exit 2;;
esac
