#!/usr/bin/env bash
# Deploy and run the pod security inspector (kagent + Agent Substrate + Agent Gateway).
#
#   ./deploy.sh up            render from config.env + policy.conf + prompt.md and apply
#   ./deploy.sh offender      the harmless demo offender workloads
#   ./deploy.sh scan [TASK]   ask the agent now (default: SCAN_TASK)
#   ./deploy.sh report        show the latest scheduled report (SCAN_MODE=scheduled)
#   ./deploy.sh truth         raw pod fields from kubectl, to check the agent's report
#   ./deploy.sh render [DIR]  write the manifests to DIR (default ./rendered), apply nothing
#   ./deploy.sh config        print the effective options and enabled checks
#   ./deploy.sh down          remove everything this example created
#   ./deploy.sh help          this text
#
# Options, highest precedence first: environment variables; POD_SECURITY_<KEY>=value lines
# in the shared file $AGENTPOC_CONFIG (set by agentpocctl); config.env (CONFIG=other.env
# to use another file). Works with the bash 3.2 that ships with macOS.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"

usage() { sed -n '2,16p' "$HERE/deploy.sh" | sed 's/^# \{0,1\}//'; }

# Example-specific settings: POD_SECURITY_FOO=bar sets FOO. They come from the shared
# agentpocctl file ($AGENTPOC_CONFIG) and then from the environment (env wins), and they
# beat generic variables such as MODEL_CONFIG that agentpocctl exports for every example.
# Plain FOO in the environment still works when no POD_SECURITY_FOO is given.
load_shared_config() {
  local f="${AGENTPOC_CONFIG:-}" key v var
  if [ -n "$f" ] && [ -f "$f" ]; then
    while IFS='=' read -r key v || [ -n "$key" ]; do
      case "$key" in POD_SECURITY_[A-Z]*) ;; *) continue;; esac
      case "$key" in *[!A-Z0-9_]*) continue;; esac
      [ -n "${!key+x}" ] && continue          # POD_SECURITY_FOO in env wins over the file
      v="${v%\"}"; v="${v#\"}"; v="${v%\'}"; v="${v#\'}"
      printf -v "${key#POD_SECURITY_}" '%s' "$v"
    done < "$f"
  fi
  for var in $(compgen -v POD_SECURITY_); do
    printf -v "${var#POD_SECURITY_}" '%s' "${!var}"
  done
}
load_shared_config
# shellcheck source=config.env
. "${CONFIG:-$HERE/config.env}"

DEMO_NS="demo-offender"
INSTANCE="app.kubernetes.io/instance=${AGENT_NAME}"
TOOLS="${AGENT_NAME}-tools"
KCTX=()
[ -n "${KUBE_CONTEXT:-}" ] && KCTX=(--context "$KUBE_CONTEXT")
k() { kubectl ${KCTX[@]+"${KCTX[@]}"} "$@"; }

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m !\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m ✗\033[0m %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 not found${2:+ ($2)}"; }
csv()  { echo "$1" | tr ',' '\n' | sed 's/^ *//;s/ *$//' | grep -v '^$' || true; }
join() { csv "$1" | paste -sd, - | sed 's/,/, /g'; }
sev_rank() { case "$1" in CRITICAL) echo 4;; HIGH) echo 3;; MEDIUM) echo 2;; LOW) echo 1;; *) echo 0;; esac; }
policy_path() { if [ -f "$POLICY_FILE" ]; then echo "$POLICY_FILE"; else echo "$HERE/$POLICY_FILE"; fi; }
model_config_name() { if [ "$MODEL_CONFIG" = "create" ]; then echo "${AGENT_NAME}-model"; else echo "$MODEL_CONFIG"; fi; }

validate() {
  [ "$(sev_rank "$MIN_SEVERITY")" -gt 0 ] || die "MIN_SEVERITY must be CRITICAL, HIGH, MEDIUM or LOW"
  case "$RBAC_SCOPE" in
    cluster) ;;
    namespaced) [ "$SCAN_NAMESPACES" != "*" ] || die "RBAC_SCOPE=namespaced needs SCAN_NAMESPACES to list namespaces" ;;
    *) die "RBAC_SCOPE must be cluster or namespaced" ;;
  esac
  case "$SCAN_MODE" in ondemand|scheduled) ;; *) die "SCAN_MODE must be ondemand or scheduled";; esac
  case "$TOOLS_HPA" in on|off) ;; *) die "TOOLS_HPA must be on or off";; esac
  case "$TOOLS_REPLICAS" in ''|*[!0-9]*) die "TOOLS_REPLICAS must be a number";; esac
  [ -f "$(policy_path)" ] || die "policy file $POLICY_FILE not found"
}

# ------------------------------------------------------------------ prompt
render_checks() {
  local min sev id s en desc lines n=0
  min="$(sev_rank "$MIN_SEVERITY")"
  for sev in CRITICAL HIGH MEDIUM LOW; do
    [ "$(sev_rank "$sev")" -ge "$min" ] || continue
    lines=""
    while IFS='|' read -r id s en desc; do
      id="$(echo "$id" | tr -d ' ')"; s="$(echo "$s" | tr -d ' ')"; en="$(echo "$en" | tr -d ' ')"
      case "$id" in ''|\#*) continue;; esac
      [ "$s" = "$sev" ] && [ "$en" = "on" ] || continue
      desc="$(echo "$desc" | sed 's/^ *//;s/ *$//')"
      lines="${lines}- [${id}] ${desc}
"
      n=$((n + 1))
    done < "$(policy_path)"
    [ -z "$lines" ] || printf '%s:\n%s' "$sev" "$lines"
  done
  [ "$n" -gt 0 ] || die "no checks enabled at or above $MIN_SEVERITY in $(policy_path)"
}

render_scope() {
  if [ "$SCAN_NAMESPACES" = "*" ]; then
    if [ -n "$EXCLUDE_NAMESPACES" ]; then echo "Inspect pods in all namespaces except: $(join "$EXCLUDE_NAMESPACES")."
    else echo "Inspect pods in all namespaces."; fi
  else
    echo "Inspect pods only in these namespaces: $(join "$SCAN_NAMESPACES")."
  fi
}

render_prompt() {
  local tmp; tmp="$(mktemp -d)"
  render_checks > "$tmp/checks"
  render_scope > "$tmp/scope"
  awk -v checks="$tmp/checks" -v scope="$tmp/scope" -v min="$MIN_SEVERITY" -v infra="$(join "$EXPECTED_INFRA")" '
    function cat(f,  l) { while ((getline l < f) > 0) print l; close(f) }
    /^@CHECKS@$/ { cat(checks); next }
    /^@SCOPE@$/  { cat(scope); next }
    { gsub(/@MIN_SEVERITY@/, min); gsub(/@EXPECTED_INFRA@/, infra); print }
  ' "$HERE/prompt.md"
  rm -rf "$tmp"
}

# ------------------------------------------------------------------ manifests
labels() {  # $1 = indent
  printf '%sapp.kubernetes.io/part-of: pod-security-inspector\n%sapp.kubernetes.io/instance: %s\n' "$1" "$1" "$AGENT_NAME"
}

RULES='- apiGroups: [""]
  resources: [pods, namespaces, serviceaccounts, events]
  verbs: [get, list, watch]
- apiGroups: [apps]
  resources: [deployments, daemonsets, statefulsets, replicasets]
  verbs: [get, list, watch]
- apiGroups: [batch]
  resources: [jobs, cronjobs]
  verbs: [get, list, watch]
- apiGroups: [events.k8s.io]
  resources: [events]
  verbs: [get, list, watch]
- apiGroups: [rbac.authorization.k8s.io]
  resources: [roles, rolebindings]
  verbs: [get, list, watch]
# Deliberately absent: secrets, configmaps, pods/exec, pods/attach, pods/portforward,
# pods/log, and every write verb.'

render_rbac() {
  if [ "$RBAC_SCOPE" = "cluster" ]; then
    cat <<EOF
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: ${AGENT_NAME}-readonly
  labels:
$(labels '    ')
rules:
${RULES}
# Cluster-scoped context, read only.
- apiGroups: [""]
  resources: [nodes]
  verbs: [get, list, watch]
- apiGroups: [rbac.authorization.k8s.io]
  resources: [clusterroles, clusterrolebindings]
  verbs: [get, list, watch]
- apiGroups: [admissionregistration.k8s.io]
  resources: [validatingadmissionpolicies, validatingadmissionpolicybindings]
  verbs: [get, list, watch]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: ${AGENT_NAME}-readonly
  labels:
$(labels '    ')
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: ${AGENT_NAME}-readonly}
subjects:
- {kind: ServiceAccount, name: ${TOOLS}, namespace: ${KAGENT_NS}}
EOF
  else
    local ns
    for ns in $(csv "$SCAN_NAMESPACES"); do
      cat <<EOF
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: ${AGENT_NAME}-readonly
  namespace: ${ns}
  labels:
$(labels '    ')
rules:
${RULES}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: ${AGENT_NAME}-readonly
  namespace: ${ns}
  labels:
$(labels '    ')
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: ${AGENT_NAME}-readonly}
subjects:
- {kind: ServiceAccount, name: ${TOOLS}, namespace: ${KAGENT_NS}}
EOF
    done
  fi
}

render_tools() {
  local runas=""
  [ -z "$TOOLS_RUN_AS_USER" ] || runas="        runAsUser: ${TOOLS_RUN_AS_USER}
        runAsGroup: ${TOOLS_RUN_AS_USER}
"
  cat <<EOF
# Read-only kagent tools MCP server: '--read-only' registers only read tools, and its
# ServiceAccount can only get/list/watch. The agent itself holds no cluster credentials.
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ${TOOLS}
  namespace: ${KAGENT_NS}
  labels:
$(labels '    ')
$(render_rbac)
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${TOOLS}
  namespace: ${KAGENT_NS}
  labels:
$(labels '    ')
    app.kubernetes.io/name: ${TOOLS}
spec:
  replicas: ${TOOLS_REPLICAS}
  selector:
    matchLabels: {app.kubernetes.io/name: ${TOOLS}}
  template:
    metadata:
      labels:
$(labels '        ')
        app.kubernetes.io/name: ${TOOLS}
    spec:
      serviceAccountName: ${TOOLS}
      topologySpreadConstraints:   # spread replicas across nodes when there are several
      - maxSkew: 1
        topologyKey: kubernetes.io/hostname
        whenUnsatisfiable: ScheduleAnyway
        labelSelector:
          matchLabels: {app.kubernetes.io/name: ${TOOLS}}
      securityContext:
        runAsNonRoot: true
${runas}        seccompProfile: {type: RuntimeDefault}
      containers:
      - name: tools
        image: ${TOOLS_IMAGE}
        args: [--port=8084, --tools=k8s, --read-only]
        env:
        - {name: HOME, value: /tmp}      # kubectl's discovery cache needs a writable home
        - {name: LOG_LEVEL, value: info}
        ports:
        - {name: http-mcp, containerPort: 8084}
        readinessProbe:
          tcpSocket: {port: http-mcp}
          periodSeconds: 10
        resources:
          requests: {cpu: ${TOOLS_CPU_REQUEST}, memory: ${TOOLS_MEM_REQUEST}}
          limits: {cpu: ${TOOLS_CPU_LIMIT}, memory: ${TOOLS_MEM_LIMIT}}
        securityContext:
          allowPrivilegeEscalation: false
          readOnlyRootFilesystem: true
          capabilities: {drop: [ALL]}
        volumeMounts:
        - {name: tmp, mountPath: /tmp}
      volumes:
      - {name: tmp, emptyDir: {}}
---
apiVersion: v1
kind: Service
metadata:
  name: ${TOOLS}
  namespace: ${KAGENT_NS}
  labels:
$(labels '    ')
spec:
  selector: {app.kubernetes.io/name: ${TOOLS}}
  ports:
  - {name: http-mcp, port: 8084, targetPort: http-mcp}
---
apiVersion: kagent.dev/v1alpha2
kind: RemoteMCPServer
metadata:
  name: ${TOOLS}
  namespace: ${KAGENT_NS}
  labels:
$(labels '    ')
spec:
  description: Read-only Kubernetes tools (kagent-tools --read-only) for ${AGENT_NAME}
  protocol: STREAMABLE_HTTP
  url: http://${TOOLS}.${KAGENT_NS}.svc.cluster.local:8084/mcp
  timeout: 30s
EOF
  if [ "$TOOLS_HPA" = "on" ]; then
    cat <<EOF
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: ${TOOLS}
  namespace: ${KAGENT_NS}
  labels:
$(labels '    ')
spec:
  scaleTargetRef: {apiVersion: apps/v1, kind: Deployment, name: ${TOOLS}}
  minReplicas: ${TOOLS_REPLICAS}
  maxReplicas: ${TOOLS_HPA_MAX}
  metrics:
  - type: Resource
    resource:
      name: cpu
      target: {type: Utilization, averageUtilization: ${TOOLS_HPA_CPU}}
EOF
  fi
  if [ "$TOOLS_REPLICAS" -gt 1 ] || [ "$TOOLS_HPA" = "on" ]; then
    cat <<EOF
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: ${TOOLS}
  namespace: ${KAGENT_NS}
  labels:
$(labels '    ')
spec:
  maxUnavailable: 1
  selector:
    matchLabels: {app.kubernetes.io/name: ${TOOLS}}
EOF
  fi
}

current_model() {
  if [ -n "$MODEL" ]; then echo "$MODEL"; return; fi
  local m=""
  command -v kubectl >/dev/null 2>&1 && \
    m="$(k -n "$KAGENT_NS" get modelconfig agentgateway-model -o jsonpath='{.spec.model}' 2>/dev/null || true)"
  echo "${m:-qwen3:8b}"
}

render_model() {
  [ "$MODEL_CONFIG" = "create" ] || return 0
  cat <<EOF
---
# Model traffic goes only through Agent Gateway; provider keys stay in ${AGW_NS}.
apiVersion: kagent.dev/v1alpha2
kind: ModelConfig
metadata:
  name: $(model_config_name)
  namespace: ${KAGENT_NS}
  labels:
$(labels '    ')
spec:
  provider: OpenAI
  model: "$(current_model)"
  apiKeySecret: ${MODEL_KEY_SECRET}
  apiKeySecretKey: API_KEY
  openAI:
    baseUrl: ${AGW_URL}
EOF
}

render_agent() {
  cat <<EOF
---
# Runs inside an Agent Substrate (gVisor) actor. Shape follows kagent 1.0.x
# (kagent.dev/v1alpha2); compare with 'kubectl explain sandboxagent.spec'.
apiVersion: kagent.dev/v1alpha2
kind: SandboxAgent
metadata:
  name: ${AGENT_NAME}
  namespace: ${KAGENT_NS}
  labels:
$(labels '    ')
spec:
  type: Declarative
  description: >-
    Read-only security inspector that finds pods trying to gain elevated access to
    their host (privileged, host namespaces, hostPath, dangerous capabilities, root).
  declarative:
    runtime: go
    modelConfig: $(model_config_name)
    systemMessage: |
$(render_prompt | sed 's/^/      /;s/^ *$//')
    a2aConfig:
      skills:
      - id: inspect-pods-for-host-escape
        name: Inspect pods for host privilege escalation
        description: >-
          Inspects pods in scope for settings that grant elevated host access and
          reports findings by severity with fixes.
        tags: [security, kubernetes, pod-security]
        examples:
        - Inspect all pods in scope for attempts to gain elevated host access.
        - Inspect the demo-offender namespace.
    tools:
    - type: McpServer
      mcpServer:
        name: ${TOOLS}
        kind: RemoteMCPServer
        apiGroup: kagent.dev
        toolNames: [k8s_get_resources, k8s_get_resource_yaml, k8s_describe_resource, k8s_get_events]
  substrate:
    workerPoolRef:
      name: ${WORKER_POOL}
EOF
}

render_cronjob() {
  [ "$SCAN_MODE" = "scheduled" ] || return 0
  local task_json
  task_json="$(printf '%s' "$SCAN_TASK" | sed 's/\\/\\\\/g;s/"/\\"/g')"
  # it sits inside sh single quotes below: close, escape and reopen any single quote
  task_json="$(printf '%s' "$task_json" | sed "s/'/'\\\\''/g")"
  cat <<EOF
---
# Scheduled scan: asks the agent over A2A (JSON-RPC message/send) and writes the
# answer to the Job log. Read it with ./deploy.sh report.
apiVersion: batch/v1
kind: CronJob
metadata:
  name: ${AGENT_NAME}-scan
  namespace: ${KAGENT_NS}
  labels:
$(labels '    ')
spec:
  schedule: "${SCAN_SCHEDULE}"
  concurrencyPolicy: Forbid
  successfulJobsHistoryLimit: ${SCAN_HISTORY}
  failedJobsHistoryLimit: 2
  jobTemplate:
    metadata:
      labels:
$(labels '        ')
    spec:
      backoffLimit: 1
      activeDeadlineSeconds: 900
      template:
        metadata:
          labels:
$(labels '            ')
            app.kubernetes.io/name: ${AGENT_NAME}-scan
        spec:
          restartPolicy: Never
          automountServiceAccountToken: false
          securityContext:
            runAsNonRoot: true
            runAsUser: 65532
            seccompProfile: {type: RuntimeDefault}
          containers:
          - name: scan
            image: ${SCAN_IMAGE}
            command: [sh, -c]
            args:
            - |
              id="scan-\$(date +%s)"
              body='{"jsonrpc":"2.0","id":"'\$id'","method":"message/send","params":{"message":{"role":"user","messageId":"'\$id'","parts":[{"kind":"text","text":"${task_json}"}]}}}'
              echo "== ${AGENT_NAME} scheduled scan \$(date -u +%Y-%m-%dT%H:%M:%SZ)"
              curl -sS --fail-with-body --max-time 840 -H 'Content-Type: application/json' \\
                -d "\$body" "${KAGENT_A2A_URL}/${KAGENT_NS}/${AGENT_NAME}/"
            resources:
              requests: {cpu: 10m, memory: 16Mi}
              limits: {cpu: 100m, memory: 64Mi}
            securityContext:
              allowPrivilegeEscalation: false
              readOnlyRootFilesystem: true
              capabilities: {drop: [ALL]}
EOF
}

render_all() { render_tools; render_model; render_agent; render_cronjob; }

# ------------------------------------------------------------------ commands
preflight() {
  need kubectl
  k get crd sandboxagents.kagent.dev >/dev/null 2>&1 \
    || die "SandboxAgent CRD missing: install kagent + Agent Substrate first (../../install.sh)"
  k -n "$KAGENT_NS" get workerpool "$WORKER_POOL" >/dev/null 2>&1 \
    || warn "WorkerPool $KAGENT_NS/$WORKER_POOL not found; the SandboxAgent will not become Ready"
  k -n "$AGW_NS" get svc agentgateway-proxy >/dev/null 2>&1 \
    || die "Agent Gateway (svc $AGW_NS/agentgateway-proxy) not found. Run ../../install.sh first"
  if [ "$MODEL_CONFIG" = "create" ]; then
    k -n "$KAGENT_NS" get secret "$MODEL_KEY_SECRET" >/dev/null 2>&1 \
      || die "secret $KAGENT_NS/$MODEL_KEY_SECRET missing (install.sh creates it)"
  else
    local url
    url="$(k -n "$KAGENT_NS" get modelconfig "$MODEL_CONFIG" -o jsonpath='{.spec.openAI.baseUrl}' 2>/dev/null || true)"
    case "$url" in
      *agentgateway*) ok "ModelConfig $MODEL_CONFIG goes through Agent Gateway ($url)" ;;
      *) die "ModelConfig $MODEL_CONFIG baseUrl '${url:-unset}' is not Agent Gateway; models must go through the gateway" ;;
    esac
  fi
  if [ "$RBAC_SCOPE" = "namespaced" ]; then
    local ns
    for ns in $(csv "$SCAN_NAMESPACES"); do
      k get ns "$ns" >/dev/null 2>&1 || warn "namespace $ns does not exist yet; its Role will fail to apply"
    done
  fi
  if [ "$TOOLS_HPA" = "on" ] && ! k get apiservice v1beta1.metrics.k8s.io >/dev/null 2>&1; then
    warn "TOOLS_HPA=on but metrics-server is not installed; the HPA will not scale"
  fi
  ok "node architectures: $(k get nodes -o jsonpath='{.items[*].status.nodeInfo.architecture}') (all images are multi-arch)"
}

cmd_render() {
  local dir="${1:-$HERE/rendered}"
  validate
  mkdir -p "$dir"
  render_all > "$dir/${AGENT_NAME}.yaml"
  ok "wrote $dir/${AGENT_NAME}.yaml"
}

cmd_up() {
  validate
  preflight
  local tmp; tmp="$(mktemp)"
  render_all > "$tmp"
  log "applying ${AGENT_NAME} (scope: ${SCAN_NAMESPACES}, rbac: ${RBAC_SCOPE}, mode: ${SCAN_MODE}, model: $(model_config_name))"
  k apply -f "$tmp"
  rm -f "$tmp"
  # Remove add-ons that the current options turned off.
  [ "$SCAN_MODE" = "scheduled" ] || k -n "$KAGENT_NS" delete cronjob "${AGENT_NAME}-scan" --ignore-not-found >/dev/null
  [ "$TOOLS_HPA" = "on" ] || k -n "$KAGENT_NS" delete hpa "$TOOLS" --ignore-not-found >/dev/null
  if [ "$TOOLS_REPLICAS" -le 1 ] && [ "$TOOLS_HPA" != "on" ]; then
    k -n "$KAGENT_NS" delete pdb "$TOOLS" --ignore-not-found >/dev/null
  fi
  if [ "$RBAC_SCOPE" = "namespaced" ]; then
    k delete clusterrolebinding,clusterrole "${AGENT_NAME}-readonly" --ignore-not-found >/dev/null
  else
    k delete rolebinding,role -A -l "$INSTANCE" --ignore-not-found >/dev/null
  fi
  k -n "$KAGENT_NS" rollout status "deploy/${TOOLS}" --timeout=3m
  log "waiting for SandboxAgent ${AGENT_NAME} (the first one takes 60-90s for the golden snapshot)"
  if k -n "$KAGENT_NS" wait "sandboxagent/${AGENT_NAME}" --for=condition=Ready --timeout=5m; then
    ok "${AGENT_NAME} is Ready"
  else
    die "not Ready yet: kubectl -n $KAGENT_NS describe sandboxagent/${AGENT_NAME}; kubectl -n ate-system get pods"
  fi
}

cmd_offender() {
  log "demo offender workloads in namespace ${DEMO_NS} (they only run sleep)"
  k apply -f "$HERE/10-demo-offender.yaml"
  k -n "$DEMO_NS" wait pod --all --for=condition=Ready --timeout=2m \
    || warn "some demo pods are not Running (fine: the agent inspects the spec, not the process)"
  k -n "$DEMO_NS" get pods -o wide
}

cmd_scan() {
  need kagent "installed by ../../install.sh"
  local task="${*:-$SCAN_TASK}" url="${KAGENT_URL:-}" pf=""
  if [ -z "$url" ]; then
    k -n "$KAGENT_NS" port-forward svc/kagent-controller 18083:8083 >/dev/null 2>&1 &
    pf=$!
    trap '[ -n "$pf" ] && kill "$pf" 2>/dev/null || true' EXIT
    url="http://localhost:18083"
    sleep 3
  fi
  log "asking ${AGENT_NAME}: ${task}"
  kagent invoke --kagent-url "$url" -n "$KAGENT_NS" --agent "$AGENT_NAME" --task "$task" --stream --timeout 15m
}

cmd_report() {
  local job
  job="$(k -n "$KAGENT_NS" get jobs -l "$INSTANCE" --sort-by=.metadata.creationTimestamp -o name 2>/dev/null | tail -1)"
  [ -n "$job" ] || die "no scheduled scan has run yet. Set SCAN_MODE=scheduled, or run one now: kubectl -n $KAGENT_NS create job --from=cronjob/${AGENT_NAME}-scan ${AGENT_NAME}-manual"
  k -n "$KAGENT_NS" logs "$job"
}

cmd_truth() {
  log "raw pod security fields (compare with the agent's report)"
  k get pods -A -o custom-columns='NAMESPACE:.metadata.namespace,POD:.metadata.name,PRIV:.spec.containers[*].securityContext.privileged,HOSTPID:.spec.hostPID,HOSTNET:.spec.hostNetwork,HOSTIPC:.spec.hostIPC,HOSTPATH:.spec.volumes[*].hostPath.path,CAPS:.spec.containers[*].securityContext.capabilities.add,APE:.spec.containers[*].securityContext.allowPrivilegeEscalation,UID:.spec.securityContext.runAsUser,CUID:.spec.containers[*].securityContext.runAsUser'
}

cmd_config() {
  local v
  for v in AGENT_NAME KAGENT_NS AGW_NS POLICY_FILE MIN_SEVERITY EXPECTED_INFRA SCAN_NAMESPACES \
           EXCLUDE_NAMESPACES RBAC_SCOPE MODEL_CONFIG MODEL AGW_URL WORKER_POOL TOOLS_IMAGE \
           TOOLS_REPLICAS TOOLS_HPA TOOLS_HPA_MAX SCAN_MODE SCAN_SCHEDULE SCAN_TASK; do
    printf '%-20s %s\n' "$v" "${!v}"
  done
  printf '\nEnabled checks:\n'; render_checks
}

cmd_down() {
  log "removing ${AGENT_NAME} and the demo offender"
  k delete --ignore-not-found -f "$HERE/10-demo-offender.yaml"
  k -n "$KAGENT_NS" delete sandboxagent,remotemcpserver,modelconfig,cronjob,job,hpa,pdb,service,deployment,serviceaccount \
    -l "$INSTANCE" --ignore-not-found
  k delete clusterrolebinding,clusterrole -l "$INSTANCE" --ignore-not-found
  k delete rolebinding,role -A -l "$INSTANCE" --ignore-not-found
}

case "${1:-help}" in
  up) cmd_up ;;
  offender) cmd_offender ;;
  scan) shift; cmd_scan "$@" ;;
  report) cmd_report ;;
  truth) cmd_truth ;;
  render) shift; cmd_render "${1:-}" ;;
  config) validate; cmd_config ;;
  down) cmd_down ;;
  help|-h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
