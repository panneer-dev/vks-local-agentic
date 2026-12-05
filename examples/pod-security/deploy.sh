#!/usr/bin/env bash
# Deploy and run the pod security inspector demo (kagent + Agent Substrate + Agent Gateway).
#
#   ./deploy.sh up          tools server + RBAC, gateway ModelConfig, SandboxAgent
#   ./deploy.sh offender    the harmless demo offender workloads
#   ./deploy.sh scan [TASK] ask the agent (default: inspect all pods)
#   ./deploy.sh truth       print the raw pod fields with kubectl, to check the agent's report
#   ./deploy.sh down        remove everything this demo created
#
# Env: MODEL (default: the model in ModelConfig kagent/agentgateway-model, else qwen3:8b),
#      KAGENT_NS (kagent), AGW_NS (agentgateway-system), KAGENT_URL (port-forward if unset).
# Works with the bash 3.2 that ships with macOS.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
KAGENT_NS="${KAGENT_NS:-kagent}"
AGW_NS="${AGW_NS:-agentgateway-system}"
AGENT="pod-security-inspector"
DEMO_NS="demo-offender"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m !\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m ✗\033[0m %s\n' "$*" >&2; exit 1; }

need() { command -v "$1" >/dev/null 2>&1 || die "$1 not found${2:+ ($2)}"; }

preflight() {
  need kubectl
  kubectl get crd sandboxagents.kagent.dev >/dev/null 2>&1 \
    || die "SandboxAgent CRD missing: install kagent + Agent Substrate first (../../install.sh)"
  kubectl -n "$KAGENT_NS" get workerpool kagent-default >/dev/null 2>&1 \
    || warn "WorkerPool $KAGENT_NS/kagent-default not found; the SandboxAgent will not become Ready"
  # The agent may only reach models through Agent Gateway, so refuse to deploy without it.
  kubectl -n "$AGW_NS" get svc agentgateway-proxy >/dev/null 2>&1 \
    || die "Agent Gateway (svc $AGW_NS/agentgateway-proxy) not found. Run ../../install.sh first"
  kubectl -n "$AGW_NS" get httproute >/dev/null 2>&1 && \
    [ -n "$(kubectl -n "$AGW_NS" get httproute -o name 2>/dev/null)" ] \
    || warn "no HTTPRoute in $AGW_NS: the gateway has no model route yet"
  kubectl -n "$KAGENT_NS" get secret agentgateway-client-key >/dev/null 2>&1 \
    || die "secret $KAGENT_NS/agentgateway-client-key missing (install.sh creates it)"
  local arch
  arch="$(kubectl get nodes -o jsonpath='{.items[*].status.nodeInfo.architecture}')"
  ok "node architectures: ${arch} (all images here are multi-arch)"
}

model() {
  if [ -n "${MODEL:-}" ]; then echo "$MODEL"; return; fi
  local m
  m="$(kubectl -n "$KAGENT_NS" get modelconfig agentgateway-model -o jsonpath='{.spec.model}' 2>/dev/null || true)"
  echo "${m:-qwen3:8b}"
}

cmd_up() {
  preflight
  log "read-only tools server, RBAC and RemoteMCPServer"
  kubectl apply -f "$HERE/01-tools-readonly.yaml"
  kubectl -n "$KAGENT_NS" rollout status deploy/pod-security-tools --timeout=3m

  local m; m="$(model)"
  log "ModelConfig pod-security-agentgateway -> agentgateway-proxy (${m})"
  sed "s|^  model: .*|  model: \"${m}\"|" "$HERE/02-model-via-agentgateway.yaml" | kubectl apply -f -

  log "SandboxAgent ${AGENT} (first one takes 60-90s for the golden snapshot)"
  kubectl apply -f "$HERE/03-pod-security-inspector.yaml"
  if kubectl -n "$KAGENT_NS" wait "sandboxagent/${AGENT}" --for=condition=Ready --timeout=5m; then
    ok "${AGENT} is Ready"
  else
    warn "not Ready yet: kubectl -n $KAGENT_NS describe sandboxagent/${AGENT}; kubectl -n ate-system get pods"
  fi
}

cmd_offender() {
  log "demo offender workloads in namespace ${DEMO_NS} (they only run sleep)"
  kubectl apply -f "$HERE/10-demo-offender.yaml"
  kubectl -n "$DEMO_NS" wait pod --all --for=condition=Ready --timeout=2m \
    || warn "some demo pods are not Running (fine: the agent inspects the spec, not the process)"
  kubectl -n "$DEMO_NS" get pods -o wide
}

cmd_scan() {
  need kagent "installed by ../../install.sh"
  local task="${*:-Inspect all pods in all namespaces for attempts to gain elevated access to the host and report your findings.}"
  local url="${KAGENT_URL:-}" pf=""
  if [ -z "$url" ]; then
    kubectl -n "$KAGENT_NS" port-forward svc/kagent-controller 18083:8083 >/dev/null 2>&1 &
    pf=$!
    trap '[ -n "$pf" ] && kill "$pf" 2>/dev/null || true' EXIT
    url="http://localhost:18083"
    sleep 3
  fi
  log "asking ${AGENT}: ${task}"
  kagent invoke --kagent-url "$url" -n "$KAGENT_NS" --agent "$AGENT" --task "$task" --stream --timeout 10m
}

cmd_truth() {
  log "raw pod security fields (compare with the agent's report)"
  kubectl get pods -A -o custom-columns='NAMESPACE:.metadata.namespace,POD:.metadata.name,PRIV:.spec.containers[*].securityContext.privileged,HOSTPID:.spec.hostPID,HOSTNET:.spec.hostNetwork,HOSTIPC:.spec.hostIPC,HOSTPATH:.spec.volumes[*].hostPath.path,CAPS:.spec.containers[*].securityContext.capabilities.add,APE:.spec.containers[*].securityContext.allowPrivilegeEscalation,UID:.spec.securityContext.runAsUser,CUID:.spec.containers[*].securityContext.runAsUser'
}

cmd_down() {
  log "removing the demo"
  kubectl delete --ignore-not-found -f "$HERE/10-demo-offender.yaml"
  kubectl delete --ignore-not-found -f "$HERE/03-pod-security-inspector.yaml"
  kubectl delete --ignore-not-found -f "$HERE/02-model-via-agentgateway.yaml"
  kubectl delete --ignore-not-found -f "$HERE/01-tools-readonly.yaml"
}

case "${1:-}" in
  up) cmd_up ;;
  offender) cmd_offender ;;
  scan) shift; cmd_scan "$@" ;;
  truth) cmd_truth ;;
  down) cmd_down ;;
  all) cmd_up; cmd_offender; cmd_scan ;;
  *) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
