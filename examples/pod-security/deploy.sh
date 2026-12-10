#!/usr/bin/env bash
# Deploy and run the pod security inspector (kagent + Agent Substrate + Agent Gateway).
#
#   ./deploy.sh ACTION [--option value ...]      ./deploy.sh --help  (every option + examples)
#
#   up            render from config.env + policy.conf + prompt.md and apply
#   offender      the harmless demo offender workloads
#   scan [TASK]   ask the agent now (default: --scan-task)
#   report        latest live report (ConfigMap) and latest scheduled report
#   logs          follow the live watcher's log
#   truth         raw pod fields from kubectl, to check the agent's report
#   render [DIR]  write the manifests to DIR (default ./rendered), apply nothing
#   config        print the effective options and enabled checks
#   down          remove everything this example created
#   help          this text
#
# Every key in config.env is also a flag: SCAN_MODE -> --scan-mode, WATCH_SHARDS ->
# --watch-shards (also --key=value). Precedence, highest first: flags; environment
# variables; POD_SECURITY_<KEY>=value lines in the shared file $AGENTPOC_CONFIG (set by
# agentpocctl); config.env (--config FILE or CONFIG=other.env for another file).
# --context CTX picks the kube context. Works with the bash 3.2 that ships with macOS.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"

usage() {
  awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$HERE/deploy.sh"
  printf '\nOptions (flag, default from %s):\n' "${CONFIG:-config.env}"
  # one line per config.env key: --flag  default  # comment
  sed -n 's/^\([A-Z][A-Z0-9_]*\)="\${[A-Z0-9_]*:-\(.*\)}"[[:space:]]*\(#.*\)\{0,1\}$/\1|\2|\3/p' "${CONFIG:-$HERE/config.env}" \
    | while IFS='|' read -r key def cmt; do
        printf '  --%-28s %s%s\n' "$(echo "$key" | tr 'A-Z_' 'a-z-')" "${def:-\"\"}" "${cmt:+   ${cmt}}"
      done
  cat <<'EOF_EX'
  --config FILE                  another config.env
  --context CTX                  kube context

Examples
  ./deploy.sh up                                              # live scanning, defaults
  ./deploy.sh up --scan-mode live,scheduled --scan-schedule '*/30 * * * *'
  ./deploy.sh up --scan-namespaces team-a,team-b --rbac-scope namespaces --min-severity HIGH
  ./deploy.sh up --admission warn --admission-min-severity CRITICAL
  ./deploy.sh up --tools-replicas 2 --tools-hpa on --watch-shards 2
  ./deploy.sh up --model-config existing-gateway --harness my-bigger-pool
  ./deploy.sh offender && ./deploy.sh scan "Check the demo-offender namespace only"
  ./deploy.sh render ./out --scan-mode ondemand --events off
  ./deploy.sh config --min-severity LOW
  agentpocctl example pod-security up --scan-mode live --admission audit
EOF_EX
}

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
      v="${v%%[[:space:]]#*}"                 # drop a trailing ' # comment'
      v="${v%"${v##*[![:space:]]}"}"           # and trailing spaces
      v="${v%\"}"; v="${v#\"}"; v="${v%\'}"; v="${v#\'}"
      printf -v "${key#POD_SECURITY_}" '%s' "$v"
    done < "$f"
  fi
  for var in $(compgen -v POD_SECURITY_); do
    printf -v "${var#POD_SECURITY_}" '%s' "${!var}"
  done
}
# Flags: --some-key VALUE (or --some-key=VALUE) sets SOME_KEY for any key in config.env.
ACTION=""; ACTION_ARGS=(); FLAG_SETS=()
cfg_keys() { sed -n 's/^\([A-Z][A-Z0-9_]*\)=.*/\1/p' "${CONFIG:-$HERE/config.env}"; }
parse_args() {
  local arg val key passthru=false
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    if $passthru; then ACTION_ARGS+=("$arg"); continue; fi
    case "$arg" in
      --) passthru=true; continue;;
      -h|--help) ACTION=help; continue;;
      --*)
        val=""; key="${arg#--}"
        case "$key" in *=*) val="${key#*=}"; key="${key%%=*}";;
          *) [ $# -gt 0 ] || { printf 'flag %s needs a value (./deploy.sh --help)\n' "$arg" >&2; exit 2; }; val="$1"; shift;; esac
        key="$(echo "$key" | tr 'a-z-' 'A-Z_')"
        case "$key" in
          CONFIG) CONFIG="$val"; continue;;
          CONTEXT) FLAG_SETS+=("KUBE_CONTEXT=$val"); continue;;
        esac
        cfg_keys | grep -qx "$key" || { printf 'unknown option %s (./deploy.sh --help lists them)\n' "$arg" >&2; exit 2; }
        FLAG_SETS+=("${key}=${val}"); continue;;
    esac
    if [ -z "$ACTION" ]; then ACTION="$arg"; else ACTION_ARGS+=("$arg"); fi
  done
}
parse_args "$@"
load_shared_config
for kv in ${FLAG_SETS[@]+"${FLAG_SETS[@]}"}; do printf -v "${kv%%=*}" '%s' "${kv#*=}"; done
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
has_mode() { case ",$(echo "$SCAN_MODE" | tr -d ' ')," in *",$1,"*) return 0;; esac; return 1; }
num() { case "$2" in ''|*[!0-9]*) die "$1 must be a number";; esac; }
model_config_name() { if [ "$MODEL_CONFIG" = "create" ]; then echo "${AGENT_NAME}-model"; else echo "$MODEL_CONFIG"; fi; }

validate() {
  [ "$(sev_rank "$MIN_SEVERITY")" -gt 0 ] || die "MIN_SEVERITY must be CRITICAL, HIGH, MEDIUM or LOW"
  case "$RBAC_SCOPE" in
    cluster) ;;
    namespaced) [ "$SCAN_NAMESPACES" != "*" ] || die "RBAC_SCOPE=namespaced needs SCAN_NAMESPACES to list namespaces" ;;
    *) die "RBAC_SCOPE must be cluster or namespaced" ;;
  esac
  local mode
  for mode in $(csv "$SCAN_MODE"); do
    case "$mode" in live|scheduled|ondemand) ;; *) die "SCAN_MODE entries must be live, scheduled or ondemand (got $mode)";; esac
  done
  case "$ADMISSION" in off|warn|audit|deny) ;; *) die "ADMISSION must be off, warn, audit or deny";; esac
  [ "$(sev_rank "$ADMISSION_MIN_SEVERITY")" -gt 0 ] || die "ADMISSION_MIN_SEVERITY must be CRITICAL, HIGH, MEDIUM or LOW"
  case "$WATCH_TRIGGER" in risky|all) ;; *) die "WATCH_TRIGGER must be risky or all";; esac
  case "$REPORT_STORE" in configmap|off) ;; *) die "REPORT_STORE must be configmap or off";; esac
  num WATCH_SHARDS "$WATCH_SHARDS"; num WATCH_DEBOUNCE "$WATCH_DEBOUNCE"; num WATCH_BATCH_MAX "$WATCH_BATCH_MAX"
  num WATCH_MAX_SCANS_PER_HOUR "$WATCH_MAX_SCANS_PER_HOUR"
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
apiVersion: api.kagent.dev/v1alpha3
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
    m="$(k -n "$KAGENT_NS" get modelconfigs.api.kagent.dev agentgateway-model -o jsonpath='{.spec.model}' 2>/dev/null || true)"
  echo "${m:-qwen3:8b}"
}

render_model() {
  [ "$MODEL_CONFIG" = "create" ] || return 0
  cat <<EOF
---
# Model traffic goes only through Agent Gateway; provider keys stay in ${AGW_NS}.
apiVersion: api.kagent.dev/v1alpha3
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
# kagent 1.0 Agent (api.kagent.dev/v1alpha3): the template says what it does, the Harness
# how it runs. kagent-default runs it as an Agent Substrate (gVisor) actor. Access to the
# model and the tools server it references is granted to the sandbox automatically.
# Compare with 'kubectl explain agents.api.kagent.dev.spec' if the API moves on.
apiVersion: api.kagent.dev/v1alpha3
kind: Agent
metadata:
  name: ${AGENT_NAME}
  namespace: ${KAGENT_NS}
  labels:
$(labels '    ')
spec:
  harnessRef:
    name: ${HARNESS}
  template:
    inline:
      description: >-
        Read-only security inspector that finds pods trying to gain elevated access to
        their host (privileged, host namespaces, hostPath, dangerous capabilities, root).
      modelConfig:
        name: $(model_config_name)
      systemPrompt: |
$(render_prompt | sed 's/^/        /;s/^ *$//')
      tools:
      - mcp:
          server:
            kind: RemoteMCPServer
            name: ${TOOLS}
          tools: [k8s_get_resources, k8s_get_resource_yaml, k8s_describe_resource, k8s_get_events]
EOF
}

render_cronjob() {
  has_mode scheduled || return 0
  cat <<EOF
---
# Scheduled scan: watcher.py --once asks the agent for a full scan over A2A, prints the
# report to the Job log and stores it as scheduled-latest.md in the report ConfigMap.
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
          serviceAccountName: ${AGENT_NAME}-watcher
          securityContext:
            runAsNonRoot: true
            runAsUser: 65532
            runAsGroup: 65532
            seccompProfile: {type: RuntimeDefault}
          containers:
          - name: scan
            image: ${WATCH_IMAGE}
            command: [python3, -u, -I, /app/watcher.py, --once, "$(printf '%s' "$SCAN_TASK" | sed 's/\\/\\\\/g;s/"/\\"/g')"]
            env:
            - {name: PYTHONDONTWRITEBYTECODE, value: "1"}
            - {name: AGENT_NAME, value: "${AGENT_NAME}"}
            - {name: KAGENT_NS, value: "${KAGENT_NS}"}
            - {name: A2A_URL, value: "${KAGENT_A2A_URL}/agents/${KAGENT_NS}/${AGENT_NAME}"}
            - {name: WATCH_A2A_TIMEOUT, value: "840"}
            - {name: REPORT_STORE, value: "${REPORT_STORE}"}
            - {name: REPORT_CONFIGMAP, value: "${AGENT_NAME}-reports"}
            resources:
              requests: {cpu: 10m, memory: 32Mi}
              limits: {cpu: 100m, memory: 128Mi}
            securityContext:
              allowPrivilegeEscalation: false
              readOnlyRootFilesystem: true
              capabilities: {drop: [ALL]}
            volumeMounts:
            - {name: script, mountPath: /app, readOnly: true}
          volumes:
          - name: script
            configMap: {name: ${AGENT_NAME}-watcher-script}
EOF
}

# Live mode: a small read-only watcher (watcher.py, stdlib Python) that asks the agent
# about new or changed pods, with prefilter, dedupe, debounce, batching and a rate limit.
# Shared by live and scheduled modes: the watcher identity, its script, the report store.
render_watcher_common() {
  has_mode live || has_mode scheduled || return 0
  local W="${AGENT_NAME}-watcher"
  cat <<EOF
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: ${W}-script
  namespace: ${KAGENT_NS}
  labels:
$(labels '    ')
data:
  watcher.py: |
$(sed 's/^/    /;s/^ *$//' "$HERE/watcher.py")
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ${W}
  namespace: ${KAGENT_NS}
  labels:
$(labels '    ')
---
# Report store: the watcher writes only to this one ConfigMap.
apiVersion: v1
kind: ConfigMap
metadata:
  name: ${AGENT_NAME}-reports
  namespace: ${KAGENT_NS}
  labels:
$(labels '    ')
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: ${W}-reports
  namespace: ${KAGENT_NS}
  labels:
$(labels '    ')
rules:
- apiGroups: [""]
  resources: [configmaps]
  resourceNames: [${AGENT_NAME}-reports]
  verbs: [get, patch]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: ${W}-reports
  namespace: ${KAGENT_NS}
  labels:
$(labels '    ')
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: ${W}-reports}
subjects:
- {kind: ServiceAccount, name: ${W}, namespace: ${KAGENT_NS}}
EOF
}

render_watcher() {
  has_mode live || return 0
  local W="${AGENT_NAME}-watcher" sum ns
  sum="$(cksum < "$HERE/watcher.py" | awk '{print $1}')"
  local wrules='- apiGroups: [""]
  resources: [pods]
  verbs: [get, list, watch]'
  [ "$EVENTS" = "on" ] && wrules="${wrules}
- apiGroups: [\"\"]
  resources: [events]
  verbs: [create]          # findings as Events on the scanned pods; nothing else is written"
  if [ "$RBAC_SCOPE" = "cluster" ]; then
    cat <<EOF
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: ${W}
  labels:
$(labels '    ')
rules:
${wrules}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: ${W}
  labels:
$(labels '    ')
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: ${W}}
subjects:
- {kind: ServiceAccount, name: ${W}, namespace: ${KAGENT_NS}}
EOF
  else
    for ns in $(csv "$SCAN_NAMESPACES"); do
      cat <<EOF
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: ${W}
  namespace: ${ns}
  labels:
$(labels '    ')
rules:
${wrules}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: ${W}
  namespace: ${ns}
  labels:
$(labels '    ')
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: ${W}}
subjects:
- {kind: ServiceAccount, name: ${W}, namespace: ${KAGENT_NS}}
EOF
    done
  fi
  cat <<EOF
---
apiVersion: v1
kind: Service            # headless, required by the StatefulSet; nothing listens
metadata:
  name: ${W}
  namespace: ${KAGENT_NS}
  labels:
$(labels '    ')
spec:
  clusterIP: None
  selector: {app.kubernetes.io/name: ${W}}
---
# One pod per shard (WATCH_SHARDS); each takes the namespaces whose hash maps to its ordinal.
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: ${W}
  namespace: ${KAGENT_NS}
  labels:
$(labels '    ')
    app.kubernetes.io/name: ${W}
spec:
  serviceName: ${W}
  replicas: ${WATCH_SHARDS}
  podManagementPolicy: Parallel
  selector:
    matchLabels: {app.kubernetes.io/name: ${W}}
  template:
    metadata:
      labels:
$(labels '        ')
        app.kubernetes.io/name: ${W}
      annotations:
        pod-security-inspector/script-checksum: "${sum}"
    spec:
      serviceAccountName: ${W}
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      containers:
      - name: watcher
        image: ${WATCH_IMAGE}
        command: [python3, -u, -I, /app/watcher.py]
        env:
        - {name: PYTHONDONTWRITEBYTECODE, value: "1"}
        - {name: AGENT_NAME, value: "${AGENT_NAME}"}
        - {name: KAGENT_NS, value: "${KAGENT_NS}"}
        - {name: A2A_URL, value: "${KAGENT_A2A_URL}/agents/${KAGENT_NS}/${AGENT_NAME}"}
        - {name: SCAN_NAMESPACES, value: "${SCAN_NAMESPACES}"}
        - {name: EXCLUDE_NAMESPACES, value: "${EXCLUDE_NAMESPACES}"}
        - {name: EXPECTED_INFRA, value: "${EXPECTED_INFRA}"}
        - {name: WATCH_TRIGGER, value: "${WATCH_TRIGGER}"}
        - {name: WATCH_INITIAL, value: "${WATCH_INITIAL}"}
        - {name: WATCH_SKIP_EXPECTED, value: "${WATCH_SKIP_EXPECTED}"}
        - {name: WATCH_DEBOUNCE, value: "${WATCH_DEBOUNCE}"}
        - {name: WATCH_BATCH_MAX, value: "${WATCH_BATCH_MAX}"}
        - {name: WATCH_MAX_SCANS_PER_HOUR, value: "${WATCH_MAX_SCANS_PER_HOUR}"}
        - {name: WATCH_DEDUPE_TTL, value: "${WATCH_DEDUPE_TTL}"}
        - {name: WATCH_SHARDS, value: "${WATCH_SHARDS}"}
        - {name: EVENTS, value: "${EVENTS}"}
        - {name: REPORT_STORE, value: "${REPORT_STORE}"}
        - {name: REPORT_CONFIGMAP, value: "${AGENT_NAME}-reports"}
        - {name: REPORT_HISTORY, value: "${REPORT_HISTORY}"}
        resources:
          requests: {cpu: ${WATCH_CPU_REQUEST}, memory: ${WATCH_MEM_REQUEST}}
          limits: {cpu: ${WATCH_CPU_LIMIT}, memory: ${WATCH_MEM_LIMIT}}
        securityContext:
          allowPrivilegeEscalation: false
          readOnlyRootFilesystem: true
          capabilities: {drop: [ALL]}
        volumeMounts:
        - {name: script, mountPath: /app, readOnly: true}
      volumes:
      - name: script
        configMap: {name: ${W}-script}
EOF
}

# CEL for each policy.conf check that admission can express. Containers = containers +
# initContainers (ephemeral containers go through a subresource and are not covered).
admission_cel() {
  local C='variables.containers'
  case "$1" in
    PRIVILEGED) echo "${C}.all(c, !has(c.securityContext) || !has(c.securityContext.privileged) || !c.securityContext.privileged)@@privileged containers are not allowed" ;;
    HOST_PID) echo "!has(object.spec.hostPID) || !object.spec.hostPID@@hostPID is not allowed" ;;
    HOST_IPC) echo "!has(object.spec.hostIPC) || !object.spec.hostIPC@@hostIPC is not allowed" ;;
    HOST_NETWORK) echo "!has(object.spec.hostNetwork) || !object.spec.hostNetwork@@hostNetwork is not allowed" ;;
    HOSTPATH_ROOT) echo "variables.hostPaths.all(p, p != '/' && !['/proc','/sys','/etc','/root','/boot','/var/lib/kubelet','/var/lib/containerd','/var/lib/docker','/var/log'].exists(d, p == d || p.startsWith(d + '/')))@@hostPath mounts of the host root or system directories are not allowed" ;;
    RUNTIME_SOCKET) echo "variables.hostPaths.all(p, !(p in ['/var/run/docker.sock','/run/docker.sock','/run/containerd/containerd.sock','/var/run/containerd/containerd.sock','/var/run/crio/crio.sock','/run/k3s/containerd/containerd.sock']))@@container runtime sockets must not be mounted" ;;
    HOSTPATH_OTHER) echo "size(variables.hostPaths) == 0@@hostPath volumes are not allowed" ;;
    CAPS_CRITICAL) echo "${C}.all(c, !has(c.securityContext) || !has(c.securityContext.capabilities) || !has(c.securityContext.capabilities.add) || c.securityContext.capabilities.add.all(x, !(x in ['SYS_ADMIN','SYS_MODULE','SYS_PTRACE','SYS_RAWIO','DAC_READ_SEARCH','SYS_BOOT','BPF','PERFMON','ALL'])))@@adding SYS_ADMIN, SYS_MODULE, SYS_PTRACE or similar capabilities is not allowed" ;;
    CAPS_HIGH) echo "${C}.all(c, !has(c.securityContext) || !has(c.securityContext.capabilities) || !has(c.securityContext.capabilities.add) || c.securityContext.capabilities.add.all(x, !(x in ['NET_ADMIN','NET_RAW','SYS_CHROOT','SETUID','SETGID','DAC_OVERRIDE','CHOWN','FOWNER','MKNOD','SYS_RESOURCE'])))@@adding NET_ADMIN, NET_RAW, SETUID or similar capabilities is not allowed" ;;
    PRIV_ESCALATION) echo "${C}.all(c, !has(c.securityContext) || !has(c.securityContext.allowPrivilegeEscalation) || !c.securityContext.allowPrivilegeEscalation)@@allowPrivilegeEscalation: true is not allowed" ;;
    HOST_PORT) echo "${C}.all(c, !has(c.ports) || c.ports.all(p, !has(p.hostPort) || p.hostPort == 0))@@hostPort is not allowed" ;;
    PROC_UNMASKED) echo "${C}.all(c, !has(c.securityContext) || !has(c.securityContext.procMount) || c.securityContext.procMount != 'Unmasked')@@procMount: Unmasked is not allowed" ;;
    RUN_AS_ROOT) echo "(!has(object.spec.securityContext) || !has(object.spec.securityContext.runAsUser) || object.spec.securityContext.runAsUser != 0) && ${C}.all(c, !has(c.securityContext) || !has(c.securityContext.runAsUser) || c.securityContext.runAsUser != 0)@@running as UID 0 is not allowed" ;;
    *) return 1 ;;
  esac
}

render_admission() {
  [ "$ADMISSION" != "off" ] || return 0
  local min id s en desc cel expr msg action ns n=0 vals=""
  min="$(sev_rank "$ADMISSION_MIN_SEVERITY")"
  while IFS='|' read -r id s en desc; do
    id="$(echo "$id" | tr -d ' ')"; s="$(echo "$s" | tr -d ' ')"; en="$(echo "$en" | tr -d ' ')"
    case "$id" in ''|\#*) continue;; esac
    [ "$en" = "on" ] && [ "$(sev_rank "$s")" -ge "$min" ] || continue
    cel="$(admission_cel "$id")" || continue
    expr="${cel%%@@*}"; msg="${cel#*@@}"
    vals="${vals}  - expression: >-
      ${expr}
    message: \"[${id}] ${msg} (${AGENT_NAME})\"
    reason: Forbidden
"
    n=$((n + 1))
  done < "$(policy_path)"
  [ "$n" -gt 0 ] || { warn "ADMISSION=$ADMISSION but no admission-capable checks are on at $ADMISSION_MIN_SEVERITY+"; return 0; }
  case "$ADMISSION" in warn) action=Warn;; audit) action=Audit;; deny) action=Deny;; esac
  local excl="" incl=""
  for ns in $(csv "$ADMISSION_EXCLUDE_NAMESPACES") $(csv "$EXCLUDE_NAMESPACES"); do excl="${excl}${excl:+, }${ns}"; done
  if [ "$SCAN_NAMESPACES" != "*" ]; then
    incl="
      - {key: kubernetes.io/metadata.name, operator: In, values: [$(join "$SCAN_NAMESPACES")]}"
  fi
  cat <<EOF
---
# Admission mode (${ADMISSION}): stops or flags risky pods before they start, from the
# enabled policy.conf checks that CEL can express. The agent still explains the details.
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: ${AGENT_NAME}-host-access
  labels:
$(labels '    ')
spec:
  failurePolicy: Ignore      # a policy error never blocks pods
  matchConstraints:
    resourceRules:
    - apiGroups: [""]
      apiVersions: [v1]
      operations: [CREATE, UPDATE]
      resources: [pods]
  variables:
  - name: containers
    expression: "object.spec.containers + (has(object.spec.initContainers) ? object.spec.initContainers : [])"
  - name: hostPaths
    expression: "has(object.spec.volumes) ? object.spec.volumes.filter(v, has(v.hostPath)).map(v, v.hostPath.path) : []"
  validations:
${vals}---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: ${AGENT_NAME}-host-access
  labels:
$(labels '    ')
spec:
  policyName: ${AGENT_NAME}-host-access
  validationActions: [${action}]
  matchResources:
    namespaceSelector:
      matchExpressions:
      - {key: kubernetes.io/metadata.name, operator: NotIn, values: [${excl}]}${incl}
EOF
}

render_all() { render_tools; render_model; render_agent; render_watcher_common; render_watcher; render_cronjob; render_admission; }

# ------------------------------------------------------------------ commands
preflight() {
  need kubectl
  k get crd agents.api.kagent.dev >/dev/null 2>&1 \
    || die "kagent 1.0 CRDs (agents.api.kagent.dev) missing: install kagent + Agent Substrate first (../../install.sh)"
  k -n "$KAGENT_NS" get harnesses.api.kagent.dev "$HARNESS" >/dev/null 2>&1 \
    || warn "Harness $KAGENT_NS/$HARNESS not found ('kagent install' creates kagent-default); the Agent will not become Ready"
  k -n "$AGW_NS" get svc agentgateway-proxy >/dev/null 2>&1 \
    || die "Agent Gateway (svc $AGW_NS/agentgateway-proxy) not found. Run ../../install.sh first"
  if [ "$MODEL_CONFIG" = "create" ]; then
    k -n "$KAGENT_NS" get secret "$MODEL_KEY_SECRET" >/dev/null 2>&1 \
      || die "secret $KAGENT_NS/$MODEL_KEY_SECRET missing (install.sh creates it)"
  else
    local url
    url="$(k -n "$KAGENT_NS" get modelconfigs.api.kagent.dev "$MODEL_CONFIG" -o jsonpath='{.spec.openAI.baseUrl}' 2>/dev/null || true)"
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
  has_mode scheduled || k -n "$KAGENT_NS" delete cronjob "${AGENT_NAME}-scan" --ignore-not-found >/dev/null
  if ! has_mode live; then
    k -n "$KAGENT_NS" delete statefulset,service "${AGENT_NAME}-watcher" --ignore-not-found >/dev/null
    k delete clusterrolebinding,clusterrole "${AGENT_NAME}-watcher" --ignore-not-found >/dev/null
    delete_roles "${AGENT_NAME}-watcher"
    if ! has_mode scheduled; then
      k -n "$KAGENT_NS" delete serviceaccount "${AGENT_NAME}-watcher" --ignore-not-found >/dev/null
      k -n "$KAGENT_NS" delete configmap "${AGENT_NAME}-watcher-script" --ignore-not-found >/dev/null
      delete_roles "${AGENT_NAME}-watcher-reports"
    fi
  fi
  [ "$ADMISSION" != "off" ] || k delete validatingadmissionpolicybinding,validatingadmissionpolicy "${AGENT_NAME}-host-access" --ignore-not-found >/dev/null
  [ "$TOOLS_HPA" = "on" ] || k -n "$KAGENT_NS" delete hpa "$TOOLS" --ignore-not-found >/dev/null
  if [ "$TOOLS_REPLICAS" -le 1 ] && [ "$TOOLS_HPA" != "on" ]; then
    k -n "$KAGENT_NS" delete pdb "$TOOLS" --ignore-not-found >/dev/null
  fi
  if [ "$RBAC_SCOPE" = "namespaced" ]; then
    k delete clusterrolebinding,clusterrole "${AGENT_NAME}-readonly" "${AGENT_NAME}-watcher" --ignore-not-found >/dev/null
  else
    delete_roles "${AGENT_NAME}-readonly"
    delete_roles "${AGENT_NAME}-watcher"
  fi
  has_mode live && k -n "$KAGENT_NS" rollout status "statefulset/${AGENT_NAME}-watcher" --timeout=3m
  k -n "$KAGENT_NS" rollout status "deploy/${TOOLS}" --timeout=3m
  log "waiting for Agent ${AGENT_NAME} (the first one takes 60-90s for the golden snapshot)"
  if k -n "$KAGENT_NS" wait "agents.api.kagent.dev/${AGENT_NAME}" --for=condition=Ready --timeout=5m; then
    ok "${AGENT_NAME} is Ready"
  else
    die "not Ready yet: kubectl -n $KAGENT_NS describe agents.api.kagent.dev/${AGENT_NAME}; kubectl -n ate-system get pods"
  fi
}

# Delete namespaced Roles/RoleBindings of this instance with the given name, in any namespace.
delete_roles() {
  local kind ns name
  k get role,rolebinding -A -l "$INSTANCE" --no-headers \
    -o custom-columns='KIND:.kind,NS:.metadata.namespace,NAME:.metadata.name' 2>/dev/null |
  while read -r kind ns name; do
    [ "$name" = "$1" ] || continue
    k -n "$ns" delete "$(echo "$kind" | tr 'A-Z' 'a-z')" "$name" --ignore-not-found >/dev/null
  done
}

cmd_offender() {
  log "demo offender workloads in namespace ${DEMO_NS} (they only run sleep)"
  k apply -f "$HERE/10-demo-offender.yaml"
  k -n "$DEMO_NS" wait pod --all --for=condition=Ready --timeout=2m \
    || warn "some demo pods are not Running (fine: the agent inspects the spec, not the process)"
  k -n "$DEMO_NS" get pods -o wide
}

cmd_scan() {
  need curl
  local task="${*:-$SCAN_TASK}" url="${KAGENT_URL:-}" pf="" body out
  if [ -z "$url" ]; then
    k -n "$KAGENT_NS" port-forward svc/kagent-controller 18083:8083 >/dev/null 2>&1 &
    pf=$!
    trap '[ -n "$pf" ] && kill "$pf" 2>/dev/null || true' EXIT
    url="http://localhost:18083"
    sleep 3
  fi
  task="$(printf '%s' "$task" | sed 's/\\/\\\\/g;s/"/\\"/g')"
  body="{\"jsonrpc\":\"2.0\",\"id\":\"scan-$$\",\"method\":\"SendMessage\",\"params\":{\"message\":{\"messageId\":\"scan-$$-$(date +%s)\",\"role\":\"ROLE_USER\",\"parts\":[{\"text\":\"${task}\"}]}}}"
  log "asking ${AGENT_NAME} over A2A (this blocks until the agent finishes, up to 15 min)"
  out="$(curl -sS --fail-with-body --max-time 900 -H 'Content-Type: application/json' -H 'A2A-Version: 1.0' \
    -d "$body" "${url}/agents/${KAGENT_NS}/${AGENT_NAME}")" || die "A2A call failed: $out"
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$out" | jq -r '(.result.task // .result) as $t
      | ([$t.artifacts[]?.parts[]?.text // empty] | join("\n")) as $a
      | if $a != "" then $a else ([.result.message.parts[]?.text // empty] | join("\n")) end'
  else
    printf '%s\n' "$out"; warn "install jq to print only the agent's text"
  fi
}

cmd_report() {
  local found=false job key
  for key in $(k -n "$KAGENT_NS" get configmap "${AGENT_NAME}-reports" -o go-template='{{range $k, $v := .data}}{{$k}}{{"\n"}}{{end}}' 2>/dev/null | grep 'latest.md$' || true); do
    found=true
    log "live report ${key} (ConfigMap ${KAGENT_NS}/${AGENT_NAME}-reports)"
    k -n "$KAGENT_NS" get configmap "${AGENT_NAME}-reports" -o go-template="{{index .data \"${key}\"}}"; echo
  done
  if has_mode live; then
    log "recent findings as Events"
    k get events -A --field-selector reason=HostAccessRisk --sort-by=.lastTimestamp 2>/dev/null | tail -20 || true
  fi
  job="$(k -n "$KAGENT_NS" get jobs -l "$INSTANCE" --sort-by=.metadata.creationTimestamp -o name 2>/dev/null | tail -1)"
  if [ -n "$job" ]; then
    found=true; log "latest scheduled report ($job)"; k -n "$KAGENT_NS" logs "$job"
  fi
  $found || die "no report yet. Live mode writes one after the first new or changed risky pod; ./deploy.sh logs shows the watcher"
}

cmd_logs() { k -n "$KAGENT_NS" logs -f -l "app.kubernetes.io/name=${AGENT_NAME}-watcher" --max-log-requests 20 --tail 50; }

cmd_truth() {
  log "raw pod security fields (compare with the agent's report)"
  k get pods -A -o custom-columns='NAMESPACE:.metadata.namespace,POD:.metadata.name,PRIV:.spec.containers[*].securityContext.privileged,HOSTPID:.spec.hostPID,HOSTNET:.spec.hostNetwork,HOSTIPC:.spec.hostIPC,HOSTPATH:.spec.volumes[*].hostPath.path,CAPS:.spec.containers[*].securityContext.capabilities.add,APE:.spec.containers[*].securityContext.allowPrivilegeEscalation,UID:.spec.securityContext.runAsUser,CUID:.spec.containers[*].securityContext.runAsUser'
}

cmd_config() {
  local v
  for v in AGENT_NAME KAGENT_NS AGW_NS POLICY_FILE MIN_SEVERITY EXPECTED_INFRA SCAN_NAMESPACES \
           EXCLUDE_NAMESPACES RBAC_SCOPE MODEL_CONFIG MODEL AGW_URL HARNESS TOOLS_IMAGE \
           TOOLS_REPLICAS TOOLS_HPA TOOLS_HPA_MAX SCAN_MODE SCAN_SCHEDULE SCAN_TASK WATCH_TRIGGER \
           WATCH_DEBOUNCE WATCH_BATCH_MAX WATCH_MAX_SCANS_PER_HOUR WATCH_SHARDS EVENTS REPORT_STORE \
           ADMISSION ADMISSION_MIN_SEVERITY; do
    printf '%-20s %s\n' "$v" "${!v}"
  done
  printf '\nEnabled checks:\n'; render_checks
}

cmd_down() {
  log "removing ${AGENT_NAME} and the demo offender"
  k delete --ignore-not-found -f "$HERE/10-demo-offender.yaml"
  k -n "$KAGENT_NS" delete agents.api.kagent.dev,remotemcpservers.api.kagent.dev,modelconfigs.api.kagent.dev,cronjob,job,hpa,pdb,statefulset,service,deployment,configmap,serviceaccount \
    -l "$INSTANCE" --ignore-not-found
  k delete validatingadmissionpolicybinding,validatingadmissionpolicy -l "$INSTANCE" --ignore-not-found
  k delete clusterrolebinding,clusterrole -l "$INSTANCE" --ignore-not-found
  k delete rolebinding,role -A -l "$INSTANCE" --ignore-not-found
}

set -- ${ACTION_ARGS[@]+"${ACTION_ARGS[@]}"}
case "${ACTION:-help}" in
  up) cmd_up ;;
  offender) cmd_offender ;;
  scan) cmd_scan "$@" ;;
  report) cmd_report ;;
  logs) cmd_logs ;;
  truth) cmd_truth ;;
  render) cmd_render "${1:-}" ;;
  config) validate; cmd_config ;;
  down) cmd_down ;;
  help) usage ;;
  *) printf 'unknown action %s\n\n' "$ACTION" >&2; usage >&2; exit 2 ;;
esac
