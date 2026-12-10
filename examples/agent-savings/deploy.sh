#!/usr/bin/env bash
# Resource savings of Agent Substrate vs one Deployment per agent: same agents, both ways,
# measured by Prometheus and OpenCost, shown in Grafana, priced by cost_model.py.
# Run ./deploy.sh --help for actions, flags and examples. Works with macOS bash 3.2.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
usage() { cat <<'EOF_USAGE'
Agent savings: the same agents as one Deployment each vs on Agent Substrate.

Usage: deploy.sh ACTION [flags]        (agentpocctl example agent-savings ACTION [flags])

Actions
  monitoring            install Prometheus (+ kube-state-metrics), OpenCost and Grafana with both dashboards
  up                    deploy N agents as Deployments + the same N as kagent Agents on Substrate
  run                   benchmark: idle, load on each mode, cool-down, cold-start test, then report
  load pods|substrate|both [MINUTES]   one load phase (log in results/adhoc/)
  wake [pods|substrate|both]           cold-start test only: wake every agent, then call it warm
  nodes                 nodes each mode needs: for the agents running now and projected to --fleet
  report [RUN_DIR]      rebuild a run's report (default: latest run); --now: report on the last
                        --now-minutes of the cluster without a run
  model                 cost projection only, no cluster
  assess -n NS|-l SEL   YOUR running agent pods: cost today vs on Substrate (assess.py flags pass through)
  dashboard             port-forward Grafana and print the login
  opencost              (re)install OpenCost only, with the current prices
  status | config | render [DIR] | down [--all] | help

Fleet and agents
  --preset NAME         small (10) | fleet50 (50) | fleet100 (100); flags you give still win
  --agents N            agents per mode (1-999)
  --pod-cpu Q           CPU request per baseline agent pod (e.g. 100m); set to your real agents'
  --pod-memory Q        memory request per baseline pod (e.g. 256Mi)   --pod-memory-limit Q
  --ballast-mb N        extra resident memory per baseline pod (heavier framework)
  --harness NAME        kagent Harness for the Substrate agents (default kagent-default)
  --bench-namespace NS  namespace for the baseline pods, exporter and load jobs (default agent-savings)
  --image REF           Python image for agent/exporter/load generator
  --worker-pod-selector SEL   label selector of Substrate worker pods if not auto-detected

Load and phases
  --phases LIST         run only these, in order: idle,load,cooldown,wake (default all);
                        also load-pods, load-substrate, wake-pods, wake-substrate
  --idle-minutes N  --load-minutes N  --cooldown-minutes N   phase lengths (default 5 each)
  --minutes N           same as --load-minutes (for 'load')
  --active N            agents called per round (default 2)    --interval S  seconds between rounds (30)
  --wait MINUTES        'wake': idle this long first so Substrate suspends the actors (default 0)
  --no-wake             skip the cold-start test at the end of 'run'
  --seed N  --prompt TEXT  --load-prompt TEXT

Prices and nodes
  --price-preset P      gke-autopilot (default) | custom
  --price-cpu \$         per vCPU-hour     --price-mem \$  per GiB-hour     --price-storage \$  per GB-month
  --node-cpu N  --node-memory-gib N  --node-pods N  --node-packable F    node shape for "nodes needed"
  --fleet LIST          projection fleet sizes (default 10,50,100,1000,10000)
  --duty LIST           share of agents busy at once (default 0.01,0.05,0.2)
  --now / --now-minutes N   'report'/'nodes': use the last N minutes of the cluster (default 10)

Monitoring
  --monitoring-ns NS    --prometheus install|URL    --prometheus-local-url URL
  --grafana install|none  (--no-grafana)    --opencost install|none  (--no-opencost)
  --opencost-ns NS      --opencost-local-url URL     --port N   local Grafana port (default 3001)
  --prometheus-values F  --grafana-values F  --*-chart-version V (prometheus, grafana, opencost)

General
  --context CTX         kube context       --kagent-ns NS      --model-config NAME
  --results-dir DIR     --dry-run          --all ('down': monitoring and OpenCost too)   -h, --help

Precedence: defaults < --preset < AGENT_SAVINGS_<KEY> in config.env / environment < flags.
./deploy.sh config --agents 50 shows the effective values.

Examples
  ./deploy.sh monitoring                                  # everything, OpenCost included
  ./deploy.sh monitoring --no-grafana --prometheus http://prometheus.obs.svc:9090 --prometheus-local-url http://localhost:9090
  ./deploy.sh up --preset fleet50                         # 50 Deployments + 50 Substrate agents
  ./deploy.sh up --agents 75 --pod-cpu 50m --pod-memory 128Mi
  ./deploy.sh run --preset fleet50 --load-minutes 10 --active 8 --interval 15
  ./deploy.sh run --phases idle,load --price-cpu 0.031 --price-mem 0.004
  ./deploy.sh load substrate 3 --active 10
  ./deploy.sh wake both --wait 15                         # cold start after 15 idle minutes
  ./deploy.sh nodes --node-cpu 8 --node-memory-gib 32 --fleet 50,500
  ./deploy.sh report --now --now-minutes 30
  ./deploy.sh model --fleet 50,100,1000 --duty 0.02,0.1 --price-preset custom --price-cpu 0.03 --price-mem 0.004
  ./deploy.sh assess -n team-a-agents --price-cpu 0.03 -- --window 14d --busy-cpu 0.1
  ./deploy.sh dashboard --port 3005
  ./deploy.sh down --all
EOF_USAGE
}

# ------------------------------------------------------------------ settings ----
AGENTS=10                      # agents per mode
NS="agent-savings"             # namespace of the baseline Deployments, exporter and load jobs
IMAGE="docker.io/library/python:3.13-alpine"   # runs mini_agent.py / exporter / loadgen (multi-arch)
POD_CPU="100m"                 # CPU request per baseline agent pod: set to what your real agent pods request
POD_MEMORY="256Mi"             # memory request per baseline agent pod
POD_MEMORY_LIMIT="512Mi"
BALLAST_MB=0                   # extra resident MB per baseline pod, to emulate a heavier framework
HARNESS="kagent-default"       # kagent Harness for the Substrate agents (WorkerPool kagent-default)
SUBSTRATE_NS="ate-system"      # Substrate control-plane namespace (counted as Substrate overhead)
WORKER_POD_SELECTOR=""         # label selector for WorkerPool worker pods if auto-detection misses them
PROMPT="You are a helpful assistant for a platform team. Answer in one or two short sentences."
LOAD_PROMPT="Reply with one short sentence: what is a Kubernetes Pod?"
IDLE_MINUTES=5                 # run: no traffic (idle footprint; unit costs come from here)
LOAD_MINUTES=5                 # run: per mode
COOLDOWN_MINUTES=5             # run: no traffic again (watch Substrate suspend actors)
INTERVAL=30                    # load: seconds between rounds
ACTIVE=2                       # load: agents called per round (bursty, most agents stay idle)
SEED=42
PRICE_PRESET="gke-autopilot"   # cost_model.py preset: gke-autopilot | custom
PRICE_CPU=""                   # $/vCPU-hour   (empty = preset)
PRICE_MEM=""                   # $/GiB-hour    (empty = preset)
PRICE_STORAGE=""               # $/GB-month    (empty = preset)
FLEET="10,50,100,1000,10000"   # report: fleet sizes to project to
DUTY="0.01,0.05,0.2"           # report: fraction of agents active at the same moment
WAKE_PROBE="on"                # run: after the cool-down, wake every agent once then call it warm (time to first response)
NODE_CPU=4                     # node shape for "nodes needed" (ASSUMED): vCPU
NODE_MEMORY_GIB=16             #   memory GiB
NODE_PODS=110                  #   max pods per node
NODE_PACKABLE=0.85             #   share of a node that pods can request
ASSESS_NAMESPACES=""           # assess: namespaces of your agent pods (comma-separated)
ASSESS_SELECTOR=""             # assess: label selector of your agent pods
ASSESS_WINDOW="7d"             # assess: Prometheus history window for usage and peak busy pods
MONITORING_NS="monitoring"
PROMETHEUS="install"           # install | in-cluster URL of your own Prometheus (load monitoring/recording-rules.yaml there)
PROMETHEUS_LOCAL_URL=""        # how this Mac reaches that Prometheus (empty = port-forward svc/prometheus-server)
GRAFANA="install"              # install | none (import monitoring/dashboard.json yourself)
OPENCOST="install"             # install | none: OpenCost prices CPU and memory per pod (same prices) for the dashboard and report
OPENCOST_NS="opencost"
OPENCOST_LOCAL_URL=""          # how this Mac reaches OpenCost's API (empty = port-forward svc/opencost 9003)
PRESET=""                      # small | fleet50 | fleet100 (presets/NAME.env); your own keys still win
PROMETHEUS_CHART_VERSION=""    # prometheus-community/prometheus; empty = latest
GRAFANA_CHART_VERSION=""       # grafana/grafana; empty = latest
OPENCOST_CHART_VERSION=""      # opencost/opencost; empty = latest
PROMETHEUS_VALUES=""           # extra values file, applied last
GRAFANA_VALUES=""
RESULTS_DIR="$HERE/results"
RUN_PHASES="idle,load,cooldown,wake"   # run: which phases, in order
WAKE_WAIT=0                    # wake: minutes without traffic before the cold-start test
NOW_MINUTES=10                 # report --now / nodes: window of "now"
REPORT_NOW=false
GRAFANA_PORT=3001
DOWN_ALL=false
SETTINGS="PRESET AGENTS NS IMAGE POD_CPU POD_MEMORY POD_MEMORY_LIMIT BALLAST_MB HARNESS SUBSTRATE_NS WORKER_POD_SELECTOR
PROMPT LOAD_PROMPT IDLE_MINUTES LOAD_MINUTES COOLDOWN_MINUTES INTERVAL ACTIVE SEED PRICE_PRESET PRICE_CPU PRICE_MEM
PRICE_STORAGE FLEET DUTY WAKE_PROBE NODE_CPU NODE_MEMORY_GIB NODE_PODS NODE_PACKABLE ASSESS_NAMESPACES ASSESS_SELECTOR ASSESS_WINDOW MONITORING_NS PROMETHEUS PROMETHEUS_LOCAL_URL GRAFANA PROMETHEUS_CHART_VERSION
GRAFANA_CHART_VERSION OPENCOST OPENCOST_NS OPENCOST_LOCAL_URL OPENCOST_CHART_VERSION PROMETHEUS_VALUES GRAFANA_VALUES RESULTS_DIR
RUN_PHASES WAKE_WAIT NOW_MINUTES GRAFANA_PORT"

load_settings() {
  local f="${AGENTPOC_CONFIG:-}" key v var
  if [ -n "$f" ] && [ -f "$f" ]; then
    while IFS='=' read -r key v || [ -n "$key" ]; do
      case "$key" in AGENT_SAVINGS_[A-Z]*) ;; *) continue;; esac
      case "$key" in *[!A-Z0-9_]*) continue;; esac
      [ -n "${!key+x}" ] && continue           # AGENT_SAVINGS_FOO in the environment wins
      v="${v%%[[:space:]]#*}"; v="${v%"${v##*[![:space:]]}"}"
      v="${v%\"}"; v="${v#\"}"; v="${v%\'}"; v="${v#\'}"
      printf -v "${key#AGENT_SAVINGS_}" '%s' "$v"
    done < "$f"
  fi
  for var in $(compgen -v AGENT_SAVINGS_); do printf -v "${var#AGENT_SAVINGS_}" '%s' "${!var}"; done
}
# ------------------------------------------------------------------- flags ----
# Flags win over everything; they're collected first and applied after the preset.
FLAG_SETS=(); ACTION=""; ACTION_ARGS=()
flag_var() { # --flag -> VAR for flags that take a value
  case "$1" in
    --preset) echo PRESET;; --agents) echo AGENTS;; --bench-namespace) echo NS;; --image) echo IMAGE;;
    --pod-cpu) echo POD_CPU;; --pod-memory) echo POD_MEMORY;; --pod-memory-limit) echo POD_MEMORY_LIMIT;;
    --ballast-mb) echo BALLAST_MB;; --harness) echo HARNESS;; --substrate-ns) echo SUBSTRATE_NS;;
    --worker-pod-selector) echo WORKER_POD_SELECTOR;; --prompt) echo PROMPT;; --load-prompt) echo LOAD_PROMPT;;
    --idle-minutes) echo IDLE_MINUTES;; --load-minutes|--minutes) echo LOAD_MINUTES;;
    --cooldown-minutes) echo COOLDOWN_MINUTES;; --interval) echo INTERVAL;; --active) echo ACTIVE;;
    --seed) echo SEED;; --phases) echo RUN_PHASES;; --wait) echo WAKE_WAIT;;
    --price-preset) echo PRICE_PRESET;; --price-cpu) echo PRICE_CPU;; --price-mem) echo PRICE_MEM;;
    --price-storage) echo PRICE_STORAGE;; --fleet) echo FLEET;; --duty) echo DUTY;;
    --node-cpu) echo NODE_CPU;; --node-memory-gib) echo NODE_MEMORY_GIB;; --node-pods) echo NODE_PODS;;
    --node-packable) echo NODE_PACKABLE;; --now-minutes) echo NOW_MINUTES;;
    --monitoring-ns) echo MONITORING_NS;; --prometheus) echo PROMETHEUS;;
    --prometheus-local-url) echo PROMETHEUS_LOCAL_URL;; --grafana) echo GRAFANA;; --opencost) echo OPENCOST;;
    --opencost-ns) echo OPENCOST_NS;; --opencost-local-url) echo OPENCOST_LOCAL_URL;; --port) echo GRAFANA_PORT;;
    --prometheus-values) echo PROMETHEUS_VALUES;; --grafana-values) echo GRAFANA_VALUES;;
    --prometheus-chart-version) echo PROMETHEUS_CHART_VERSION;; --grafana-chart-version) echo GRAFANA_CHART_VERSION;;
    --opencost-chart-version) echo OPENCOST_CHART_VERSION;; --results-dir) echo RESULTS_DIR;;
    --context) echo KUBE_CONTEXT;; --kagent-ns) echo KAGENT_NS;; --model-config) echo MODEL_CONFIG;;
    --assess-window) echo ASSESS_WINDOW;;
    *) # any other setting: --some-key -> SOME_KEY
       local v; v="$(printf '%s' "${1#--}" | tr 'a-z-' 'A-Z_')"
       case " $(echo $SETTINGS) " in *" $v "*) echo "$v";; *) return 1;; esac;;
  esac
}
parse_args() {
  local arg var val passthru=false
  while [ $# -gt 0 ]; do
    arg="$1"; shift
    if $passthru; then ACTION_ARGS+=("$arg"); continue; fi
    case "$arg" in
      --) passthru=true; continue;;
      -h|--help) ACTION_ARGS+=(); ACTION="${ACTION:-help}"; [ "$ACTION" = help ] || FLAG_SETS+=("SHOW_HELP=true"); continue;;
      --dry-run) FLAG_SETS+=("DRY_RUN=true"); continue;;
      --no-wake) FLAG_SETS+=("WAKE_PROBE=off"); continue;;
      --wake) FLAG_SETS+=("WAKE_PROBE=on"); continue;;
      --no-opencost) FLAG_SETS+=("OPENCOST=none"); continue;;
      --no-grafana) FLAG_SETS+=("GRAFANA=none"); continue;;
      --now) FLAG_SETS+=("REPORT_NOW=true"); continue;;
      --all) FLAG_SETS+=("DOWN_ALL=true"); continue;;
      --*=*) val="${arg#*=}"; arg="${arg%%=*}"
             if var="$(flag_var "$arg")"; then FLAG_SETS+=("${var}=${val}"); else ACTION_ARGS+=("${arg}=${val}"); fi
             continue;;
      --*) if var="$(flag_var "$arg")"; then
             [ $# -gt 0 ] || { printf 'flag %s needs a value (deploy.sh --help)\n' "$arg" >&2; exit 2; }
             FLAG_SETS+=("${var}=$1"); shift; continue
           fi;;
    esac
    if [ -z "$ACTION" ]; then ACTION="$arg"; else ACTION_ARGS+=("$arg"); fi
  done
}
apply_flags() {
  local kv
  for kv in ${FLAG_SETS[@]+"${FLAG_SETS[@]}"}; do printf -v "${kv%%=*}" '%s' "${kv#*=}"; done
}
SHOW_HELP=false
parse_args "$@"

load_settings
apply_flags
# Preset: sets defaults, then config/environment and flags are applied again so they win.
if [ -n "$PRESET" ]; then
  case "$PRESET" in */*|*..*) printf 'bad PRESET %s\n' "$PRESET" >&2; exit 1;; esac
  [ -f "$HERE/presets/${PRESET}.env" ] || { printf 'no preset %s (presets: %s)\n' "$PRESET" "$(ls "$HERE/presets" | sed 's/\.env$//' | tr '\n' ' ')" >&2; exit 1; }
  # shellcheck disable=SC1090
  . "$HERE/presets/${PRESET}.env"
  load_settings
  apply_flags
fi

KAGENT_NS="${KAGENT_NS:-kagent}"
AGW_NS="${AGW_NS:-agentgateway-system}"
AGW_URL="${AGW_URL:-http://agentgateway-proxy.${AGW_NS}.svc.cluster.local/v1}"
MODEL_CONFIG="${MODEL_CONFIG:-agentgateway-model}"
DRY_RUN="${DRY_RUN:-false}"; case "$DRY_RUN" in 1|true|yes) DRY_RUN=true;; *) DRY_RUN=false;; esac
KCTX=(); [ -n "${KUBE_CONTEXT:-}" ] && KCTX=(--context "$KUBE_CONTEXT")
k() { kubectl ${KCTX[@]+"${KCTX[@]}"} "$@"; }
h() { helm ${KUBE_CONTEXT:+--kube-context "$KUBE_CONTEXT"} "$@"; }
log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m !\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m ✗\033[0m %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 not found${2:+ ($2)}"; }
kapply() { if $DRY_RUN; then cat; else k apply -f - >/dev/null; fi; }
TMPDIRS=""
cleanup() { stop_pf; [ -z "$TMPDIRS" ] || rm -rf $TMPDIRS; }
trap cleanup EXIT

validate() {
  case "$AGENTS" in ''|*[!0-9]*) die "AGENTS must be a number";; esac
  [ "$AGENTS" -ge 1 ] && [ "$AGENTS" -le 999 ] || die "AGENTS must be 1..999"
  case "$ACTIVE$INTERVAL$IDLE_MINUTES$LOAD_MINUTES$COOLDOWN_MINUTES$SEED$BALLAST_MB" in *[!0-9]*) die "ACTIVE, INTERVAL, *_MINUTES, SEED and BALLAST_MB must be whole numbers";; esac
  case "$PROMETHEUS" in install|http://*|https://*) ;; *) die "PROMETHEUS must be 'install' or a URL";; esac
  case "$GRAFANA" in install|none) ;; *) die "GRAFANA must be install or none";; esac
  case "$OPENCOST" in install|none) ;; *) die "OPENCOST must be install or none";; esac
  case "$WAKE_PROBE" in on|off) ;; *) die "WAKE_PROBE must be on or off";; esac
  case "$WAKE_WAIT$NOW_MINUTES$GRAFANA_PORT" in *[!0-9]*) die "--wait, --now-minutes and --port must be whole numbers";; esac
}

# sed replacement-safe value (escapes \ | &)
sq() { printf '%s' "$1" | sed -e 's/[\\|&]/\\&/g'; }
name_of() { printf 'savings-%s-%03d' "$1" "$2"; }     # savings-pod-001 / savings-sub-001

model_name() {
  local m=""
  $DRY_RUN || m="$(k -n "$KAGENT_NS" get modelconfigs.api.kagent.dev "$MODEL_CONFIG" -o jsonpath='{.spec.model}' 2>/dev/null || true)"
  printf '%s' "${m:-${MODEL:-model-from-${MODEL_CONFIG}}}"
}

# --------------------------------------------------------------- manifests ----
TMP_WORK="$(mktemp -d)"; TMPDIRS="$TMPDIRS $TMP_WORK"
TMP_PROMPT="$TMP_WORK/prompt"; TMP_TARGETS="$TMP_WORK/targets"
# configmap NAME KEY=FILE...: ConfigMap YAML without needing kubectl (render works offline)
configmap() {
  local name="$1" kv; shift
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: %s\n  namespace: %s\n  labels: {agentpoc.dev/demo: agent-savings}\ndata:\n' "$name" "$NS"
  for kv in "$@"; do
    printf '  %s: |\n' "${kv%%=*}"
    sed 's/^/    /' "${kv#*=}"
  done
}
render_shared() {
  local model="$1"
  cat <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${NS}
  labels: {agentpoc.dev/demo: agent-savings}
---
EOF
  configmap agent-savings-runtime mini_agent.py="$HERE/runtime/mini_agent.py" \
    loadgen.py="$HERE/runtime/loadgen.py" savings_exporter.py="$HERE/runtime/savings_exporter.py"
  echo "---"
  printf '%s\n' "$PROMPT" > "$TMP_PROMPT"
  configmap agent-savings-prompt prompt="$TMP_PROMPT"
  echo "---"
  # Targets for the load generator: index-aligned so both modes get the same pattern.
  local i
  for i in $(seq 1 "$AGENTS"); do
    echo "pods $(name_of pod "$i") http://$(name_of pod "$i").${NS}.svc.cluster.local:8080/"
    echo "substrate $(name_of sub "$i") http://kagent-controller.${KAGENT_NS}.svc.cluster.local:8083/agents/${KAGENT_NS}/$(name_of sub "$i")"
  done > "$TMP_TARGETS"
  configmap agent-savings-targets targets.txt="$TMP_TARGETS"
  echo "---"
  sed -e "s|__NS__|$(sq "$NS")|g" -e "s|__AGW_NS__|$(sq "$AGW_NS")|g" "$HERE/manifests/baseline-egress.yaml"
  echo "---"
  sed -e "s|__NS__|$(sq "$NS")|g" -e "s|__IMAGE__|$(sq "$IMAGE")|g" -e "s|__KAGENT_NS__|$(sq "$KAGENT_NS")|g" \
      -e "s|__SUBSTRATE_NS__|$(sq "$SUBSTRATE_NS")|g" -e "s|__WORKER_POD_SELECTOR__|$(sq "$WORKER_POD_SELECTOR")|g" \
      -e "s|__PRICE_CPU__|$(sq "$(price cpu)")|g" -e "s|__PRICE_MEM__|$(sq "$(price mem)")|g" \
      -e "s|__PRICE_STORAGE__|$(sq "$(price storage)")|g" -e "s|__NODE_CPU__|$(sq "$NODE_CPU")|g" \
      -e "s|__NODE_MEMORY_GIB__|$(sq "$NODE_MEMORY_GIB")|g" -e "s|__NODE_PODS__|$(sq "$NODE_PODS")|g" \
      -e "s|__NODE_PACKABLE__|$(sq "$NODE_PACKABLE")|g" "$HERE/manifests/exporter.yaml"
}

render_pods() {
  local model="$1" i
  for i in $(seq 1 "$AGENTS"); do
    echo "---"
    sed -e "s|__NAME__|$(name_of pod "$i")|g" -e "s|__NS__|$(sq "$NS")|g" -e "s|__IMAGE__|$(sq "$IMAGE")|g" \
        -e "s|__AGW_URL__|$(sq "$AGW_URL")|g" -e "s|__MODEL__|$(sq "$model")|g" \
        -e "s|__BALLAST_MB__|${BALLAST_MB}|g" -e "s|__CPU_REQUEST__|$(sq "$POD_CPU")|g" \
        -e "s|__MEMORY_REQUEST__|$(sq "$POD_MEMORY")|g" -e "s|__MEMORY_LIMIT__|$(sq "$POD_MEMORY_LIMIT")|g" \
        "$HERE/manifests/pods-agent.yaml"
  done
}

render_substrate() {
  local i prompt_file
  prompt_file="$(mktemp)"; printf '%s\n' "$PROMPT" | sed 's/^/        /' > "$prompt_file"
  for i in $(seq 1 "$AGENTS"); do
    echo "---"
    sed -e "s|__NAME__|$(name_of sub "$i")|g" -e "s|__KAGENT_NS__|$(sq "$KAGENT_NS")|g" \
        -e "s|__HARNESS__|$(sq "$HARNESS")|g" -e "s|__MODEL_CONFIG__|$(sq "$MODEL_CONFIG")|g" \
        "$HERE/manifests/substrate-agent.yaml" \
      | awk -v f="$prompt_file" '$0=="__PROMPT_INDENTED__"{while((getline l < f)>0) print l; close(f); next} {print}'
  done
  rm -f "$prompt_file"
}

# Price for the exporter (cost recording rules): explicit setting, else the preset's.
price() {
  local v=""
  case "$1" in cpu) v="$PRICE_CPU";; mem) v="$PRICE_MEM";; storage) v="$PRICE_STORAGE";; esac
  if [ -z "$v" ]; then
    case "$PRICE_PRESET:$1" in
      gke-autopilot:cpu) v=0.0445;; gke-autopilot:mem) v=0.0049225;; *:storage) v=0.023;;
      custom:cpu) v=0.04;; custom:mem) v=0.005;; *) die "unknown PRICE_PRESET $PRICE_PRESET";;
    esac
  fi
  printf '%s' "$v"
}

# Mi / millicores from Kubernetes quantities (enough for the units used here)
to_mi() { awk -v q="$1" 'BEGIN{ n=q+0; u=q; sub(/^[0-9.]+/,"",u)
  f["Ki"]=1/1024; f["Mi"]=1; f["Gi"]=1024; f["Ti"]=1048576; f["k"]=1000/1048576; f["M"]=1e6/1048576; f["G"]=1e9/1048576; f[""]=1/1048576
  printf "%d", n*(u in f ? f[u] : 0) }'; }
to_m() { awk -v q="$1" 'BEGIN{ n=q+0; if (q ~ /m$/) printf "%d", n; else printf "%d", n*1000 }'; }

# Will N baseline pods fit next to what already runs? Warn with the numbers, don't block.
capacity_check() {
  local alloc_mi=0 alloc_m=0 req_mi=0 req_m=0 pods_max=0 pods_now v need_mi need_m
  for v in $(k get nodes -o jsonpath='{range .items[*]}{.status.allocatable.memory}{" "}{end}' 2>/dev/null); do alloc_mi=$((alloc_mi + $(to_mi "$v"))); done
  for v in $(k get nodes -o jsonpath='{range .items[*]}{.status.allocatable.cpu}{" "}{end}' 2>/dev/null); do alloc_m=$((alloc_m + $(to_m "$v"))); done
  for v in $(k get nodes -o jsonpath='{range .items[*]}{.status.allocatable.pods}{" "}{end}' 2>/dev/null); do pods_max=$((pods_max + v)); done
  [ "$alloc_mi" -gt 0 ] || return 0
  for v in $(k get pods -A --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.resources.requests.memory}{" "}{end}{end}' 2>/dev/null); do req_mi=$((req_mi + $(to_mi "$v"))); done
  for v in $(k get pods -A --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.resources.requests.cpu}{" "}{end}{end}' 2>/dev/null); do req_m=$((req_m + $(to_m "$v"))); done
  pods_now="$(k get pods -A --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  need_mi=$(( AGENTS * $(to_mi "$POD_MEMORY") )); need_m=$(( AGENTS * $(to_m "$POD_CPU") ))
  # pods already in this namespace are counted in req_* already; this is a first-time estimate
  log "capacity: ${AGENTS} baseline pods need ${need_m}m CPU / ${need_mi}Mi; cluster has $((alloc_m - req_m))m / $((alloc_mi - req_mi))Mi unrequested, $((pods_max - pods_now)) pod slots"
  if [ $((req_mi + need_mi)) -gt "$alloc_mi" ] || [ $((req_m + need_m)) -gt "$alloc_m" ] || [ $((pods_now + AGENTS + 2)) -gt "$pods_max" ]; then
    warn "the baseline pods will not all fit: some stay Pending (they are not counted as running, so the"
    warn "comparison would undercount the pods mode). Lower AGENTS / POD_CPU / POD_MEMORY, or add room:"
    warn "  ./agentpocctl install --create-cluster --workers 1 --worker-memory 8g   (see presets/*.env)"
  fi
}

# ------------------------------------------------------------------ actions ----
cmd_up() {
  validate
  local model; model="$(model_name)"
  if ! $DRY_RUN; then
    need kubectl
    k -n "$KAGENT_NS" get modelconfigs.api.kagent.dev "$MODEL_CONFIG" >/dev/null 2>&1 \
      || die "ModelConfig ${KAGENT_NS}/${MODEL_CONFIG} not found: run 'agentpocctl install' first"
    k -n "$KAGENT_NS" get harnesses.api.kagent.dev "$HARNESS" >/dev/null 2>&1 \
      || warn "Harness ${KAGENT_NS}/${HARNESS} not found; the Substrate agents will not become Ready"
  fi
  $DRY_RUN || capacity_check
  log "${AGENTS} agents per mode${PRESET:+ (preset ${PRESET})}, model ${model} via ${AGW_URL}"
  { render_shared "$model"; render_pods "$model"; } | kapply
  # The gateway's placeholder client key, so baseline agents authenticate like kagent's.
  if ! $DRY_RUN; then
    local key; key="$(k -n "$KAGENT_NS" get secret agentgateway-client-key -o jsonpath='{.data.API_KEY}' 2>/dev/null || true)"
    [ -n "$key" ] || key="$(printf 'via-agentgateway' | base64)"
    printf 'apiVersion: v1\nkind: Secret\nmetadata: {name: agentgateway-client-key, namespace: %s}\ndata: {API_KEY: %s}\n' "$NS" "$key" | kapply
  fi
  ok "pods mode: ${AGENTS} Deployments in ${NS} (requests ${POD_CPU} CPU / ${POD_MEMORY} each)"
  render_substrate | kapply
  ok "substrate mode: ${AGENTS} Agents in ${KAGENT_NS} on Harness ${HARNESS}"
  $DRY_RUN && return 0
  log "waiting for the baseline pods"
  k -n "$NS" wait deploy -l agentpoc.dev/savings-mode=pods --for=condition=Available --timeout=10m >/dev/null \
    || warn "some baseline Deployments are not Available (./deploy.sh status)"
  log "waiting for the Substrate Agents to be Ready (actors start on the first request, not now)"
  k -n "$KAGENT_NS" wait agents.api.kagent.dev -l agentpoc.dev/savings-mode=substrate --for=condition=Ready --timeout=10m >/dev/null \
    || warn "some Agents are not Ready (./deploy.sh status)"
  k -n "$NS" rollout status deploy/savings-exporter --timeout=2m >/dev/null || warn "savings-exporter not ready"
  ok "ready. Next: ./deploy.sh run   (or ./deploy.sh dashboard to watch)"
}

prom_values() { # prometheus chart values = our file + the recording rules
  local out="$1"
  cp "$HERE/monitoring/prometheus-values.yaml" "$out"
  { echo "serverFiles:"; echo "  recording_rules.yml:"; grep -v '^#' "$HERE/monitoring/recording-rules.yaml" | sed 's/^/    /'; } >> "$out"
  # OpenCost's own metrics (node_*_hourly_cost, container_*_allocation); honor_labels keeps
  # their namespace/pod labels instead of the OpenCost pod's.
  cat >> "$out" <<EOF
extraScrapeConfigs: |
  - job_name: opencost
    honor_labels: true
    scrape_interval: 1m
    scrape_timeout: 10s
    metrics_path: /metrics
    static_configs:
    - targets: ["opencost.${OPENCOST_NS}.svc.cluster.local:9003"]
  # same job as 'agentpocctl install --monitoring', so upgrading its release keeps it
  - job_name: agentgateway
    kubernetes_sd_configs:
    - role: pod
      namespaces: {names: [${AGW_NS}]}
    relabel_configs:
    - source_labels: [__meta_kubernetes_pod_label_gateway_networking_k8s_io_gateway_name]
      regex: .+
      action: keep
    - source_labels: [__meta_kubernetes_pod_ip]
      regex: (.+)
      replacement: \${1}:15020
      target_label: __address__
    - source_labels: [__meta_kubernetes_pod_name]
      target_label: pod
    - source_labels: [__meta_kubernetes_namespace]
      target_label: namespace
EOF
}

prom_url() {
  if [ "$PROMETHEUS" = install ]; then echo "http://prometheus-server.${MONITORING_NS}.svc.cluster.local"; else echo "$PROMETHEUS"; fi
}

cmd_monitoring() {
  validate
  local tmp; tmp="$(mktemp -d)"; TMPDIRS="$TMPDIRS $tmp"
  prom_values "$tmp/prom.yaml"
  sed "s|__PROMETHEUS_URL__|$(sq "$(prom_url)")|" "$HERE/monitoring/grafana-values.yaml" > "$tmp/grafana.yaml"
  if $DRY_RUN; then
    log "[dry-run] helm upgrade -i prometheus prometheus-community/prometheus -n ${MONITORING_NS} -f:"; cat "$tmp/prom.yaml"
    log "[dry-run] helm upgrade -i grafana grafana/grafana -n ${MONITORING_NS} -f:"; cat "$tmp/grafana.yaml"
    return 0
  fi
  need helm; need kubectl
  k create namespace "$MONITORING_NS" --dry-run=client -o yaml | k apply -f - >/dev/null
  if [ "$PROMETHEUS" = install ]; then
    h repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
    h repo update prometheus-community >/dev/null
    log "Prometheus + kube-state-metrics in ${MONITORING_NS} (with the agent_savings:* recording rules)"
    h upgrade -i prometheus prometheus-community/prometheus -n "$MONITORING_NS" \
      ${PROMETHEUS_CHART_VERSION:+--version "$PROMETHEUS_CHART_VERSION"} -f "$tmp/prom.yaml" \
      ${PROMETHEUS_VALUES:+-f "$PROMETHEUS_VALUES"} --wait --timeout 10m >/dev/null
    ok "Prometheus: $(prom_url)"
  else
    warn "using your Prometheus at ${PROMETHEUS}: load monitoring/recording-rules.yaml into it and make sure it"
    warn "scrapes kube-state-metrics, cAdvisor and pods annotated prometheus.io/scrape (savings-exporter)"
  fi
  if [ "$GRAFANA" = install ]; then
    k -n "$MONITORING_NS" create configmap agent-savings-dashboard --from-file=agent-savings.json="$HERE/monitoring/dashboard.json" \
      --from-file=agent-savings-assess.json="$HERE/monitoring/assess-dashboard.json" \
      --dry-run=client -o yaml | k apply -f - >/dev/null
    h repo add grafana https://grafana.github.io/helm-charts >/dev/null 2>&1 || true
    h repo update grafana >/dev/null
    log "Grafana in ${MONITORING_NS} with dashboards 'Agent savings: Deployments vs Agent Substrate' and 'Agent pods today vs on Agent Substrate (assessment)'"
    h upgrade -i grafana grafana/grafana -n "$MONITORING_NS" ${GRAFANA_CHART_VERSION:+--version "$GRAFANA_CHART_VERSION"} \
      -f "$tmp/grafana.yaml" ${GRAFANA_VALUES:+-f "$GRAFANA_VALUES"} --wait --timeout 10m >/dev/null
    # dashboard changes need a restart to be re-read from the ConfigMap
    k -n "$MONITORING_NS" rollout restart deploy/grafana >/dev/null 2>&1 || true
    ok "Grafana ready: ./deploy.sh dashboard"
  else
    ok "import monitoring/dashboard.json into your Grafana (it asks for a Prometheus datasource)"
  fi
  if [ "$OPENCOST" = install ]; then cmd_opencost; else warn "OPENCOST=none: the OpenCost panels and report section stay empty"; fi
}

cmd_opencost() {
  local tmp; tmp="$(mktemp -d)"; TMPDIRS="$TMPDIRS $tmp"
  local sto_hr; sto_hr="$(awk -v m="$(price storage)" 'BEGIN{printf "%.8f", m/730}')"
  sed -e "s|__MONITORING_NS__|$(sq "$MONITORING_NS")|" -e "s|__PRICE_CPU__|$(price cpu)|" \
      -e "s|__PRICE_MEM__|$(price mem)|" -e "s|__PRICE_STORAGE_HOURLY__|${sto_hr}|" \
      "$HERE/monitoring/opencost-values.yaml" > "$tmp/opencost.yaml"
  if $DRY_RUN; then log "[dry-run] helm upgrade -i opencost opencost/opencost -n opencost -f:"; cat "$tmp/opencost.yaml"; return 0; fi
  need helm
  [ "$PROMETHEUS" = install ] || warn "OpenCost values point at prometheus-server in ${MONITORING_NS}; edit monitoring/opencost-values.yaml for your own Prometheus"
  log "OpenCost in ${OPENCOST_NS}: \$$(price cpu)/vCPU-h, \$$(price mem)/GiB-h (custom pricing, same as the dashboard)"
  h repo add opencost https://opencost.github.io/opencost-helm-chart >/dev/null 2>&1 || true
  h repo update opencost >/dev/null
  h upgrade -i opencost opencost/opencost -n "$OPENCOST_NS" --create-namespace \
    ${OPENCOST_CHART_VERSION:+--version "$OPENCOST_CHART_VERSION"} -f "$tmp/opencost.yaml" --wait --timeout 10m >/dev/null
  ok "OpenCost UI: kubectl -n ${OPENCOST_NS} port-forward svc/opencost 9090   ->  http://localhost:9090"
  echo "   Namespaces: ${NS} = Pods mode; ${SUBSTRATE_NS} + Substrate workers = Substrate; ${KAGENT_NS} = kagent (shared)."
  echo "   The dashboard's OpenCost row and the run report split OpenCost's \$ by mode per pod."
}

PF_PID=""; PROM_URL=""
stop_pf() {
  if [ -n "$PF_PID" ]; then kill "$PF_PID" 2>/dev/null || true; fi
  if [ -n "${PF2_PID:-}" ]; then kill "$PF2_PID" 2>/dev/null || true; fi
  PF_PID=""; PF2_PID=""
}
local_prom() { # sets PROM_URL to a Prometheus this machine can query (port-forward if needed)
  if [ -n "$PROMETHEUS_LOCAL_URL" ]; then PROM_URL="$PROMETHEUS_LOCAL_URL"; return; fi
  [ "$PROMETHEUS" = install ] || die "set PROMETHEUS_LOCAL_URL to reach ${PROMETHEUS} from here"
  need curl
  k -n "$MONITORING_NS" port-forward svc/prometheus-server 19090:80 >/dev/null 2>&1 &
  PF_PID=$!
  local i; for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    curl -fsS -o /dev/null http://localhost:19090/-/ready 2>/dev/null && break; sleep 1
  done
  PROM_URL="http://localhost:19090"
}

PF2_PID=""; OPENCOST_URL=""
local_opencost() { # sets OPENCOST_URL (empty if OpenCost isn't there)
  if [ -n "$OPENCOST_LOCAL_URL" ]; then OPENCOST_URL="$OPENCOST_LOCAL_URL"; return; fi
  [ "$OPENCOST" = install ] || return 0
  k -n "$OPENCOST_NS" get svc opencost >/dev/null 2>&1 || { warn "OpenCost not found in ${OPENCOST_NS}: report without it"; return 0; }
  k -n "$OPENCOST_NS" port-forward svc/opencost 19003:9003 >/dev/null 2>&1 &
  PF2_PID=$!
  local i; for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    curl -fsS -o /dev/null "http://localhost:19003/healthz" 2>/dev/null && break
    curl -fsS -o /dev/null "http://localhost:19003/allocation?window=1h" 2>/dev/null && break
    sleep 1
  done
  OPENCOST_URL="http://localhost:19003"
}

run_load() { # run_load MODE MINUTES OUTFILE [sweep]
  local mode="$1" minutes="$2" out="$3" job="agent-savings-load-$1-$(date +%s)" prompt i s f extra=""
  [ "${4:-}" = sweep ] && { extra=', "--sweep"'; job="agent-savings-wake-$1-$(date +%s)"; minutes=$(( (AGENTS * 2 + ACTIVE - 1) / ACTIVE * 5 / 60 + 5 )); }
  prompt="$(printf '%s' "$LOAD_PROMPT" | sed 's/[\\"]/\\&/g')"
  sed -e "s|__JOB__|${job}|g" -e "s|__NS__|$(sq "$NS")|g" -e "s|__IMAGE__|$(sq "$IMAGE")|g" -e "s|__MODE__|${mode}|g" \
      -e "s|__DURATION__|$((minutes * 60))|" -e "s|__INTERVAL__|${INTERVAL}|" -e "s|__ACTIVE__|${ACTIVE}|" \
      -e "s|__SEED__|${SEED}|" -e "s|__LOAD_PROMPT__|$(sq "$prompt")|" -e "s|__EXTRA_ARGS__|${extra}|" \
      "$HERE/manifests/loadgen-job.yaml" | kapply
  $DRY_RUN && return 0
  if [ -n "$extra" ]; then log "time to first response on ${mode}: wake each of ${AGENTS} agents, then call it warm, ${ACTIVE} at a time (job ${job})"
  else log "load on ${mode}: ${ACTIVE} of ${AGENTS} agents every ${INTERVAL}s for ${minutes} min (job ${job})"; fi
  for i in $(seq 1 $(( (minutes * 60 + 600) / 10 ))); do
    s="$(k -n "$NS" get job "$job" -o jsonpath='{.status.succeeded}' 2>/dev/null || true)"
    f="$(k -n "$NS" get job "$job" -o jsonpath='{.status.failed}' 2>/dev/null || true)"
    [ "${s:-0}" -ge 1 ] || [ "${f:-0}" -ge 1 ] && break
    sleep 10
  done
  k -n "$NS" logs "job/${job}" > "$out" 2>/dev/null || warn "no log from ${job}"
  local n okn; n="$(grep -c '^{' "$out" || true)"; okn="$(grep -c '"ok": true' "$out" || true)"
  [ "${f:-0}" -ge 1 ] && warn "load job ${job} failed (see ${out})"
  ok "${mode}: ${n:-0} requests, ${okn:-0} ok -> ${out}"
}

cmd_load() {
  validate
  local mode="${1:-}" minutes="${2:-$LOAD_MINUTES}" dir m
  case "$mode" in pods|substrate|both) ;; *) die "usage: ./deploy.sh load pods|substrate|both [MINUTES] [--active N --interval S]";; esac
  dir="$RESULTS_DIR/adhoc"; mkdir -p "$dir"
  for m in pods substrate; do
    [ "$mode" = both ] || [ "$mode" = "$m" ] || continue
    run_load "$m" "$minutes" "$dir/loadgen-${m}-$(date +%Y%m%d-%H%M%S).jsonl"
  done
}

# Cold-start test on its own: optionally idle first, then wake every agent and call it warm.
cmd_wake() {
  validate; need python3
  local mode="${1:-both}" m
  case "$mode" in pods|substrate|both) ;; *) die "usage: ./deploy.sh wake [pods|substrate|both] [--wait MINUTES]";; esac
  k -n "$NS" get deploy savings-exporter >/dev/null 2>&1 || $DRY_RUN || die "run ./deploy.sh up first"
  RUN="$RESULTS_DIR/$(date +%Y%m%d-%H%M%S)-wake"; mkdir -p "$RUN"
  echo "phase,start_epoch,end_epoch" > "$RUN/phases.csv"
  [ "$WAKE_WAIT" -gt 0 ] && phase idle "$WAKE_WAIT"
  for m in substrate pods; do
    [ "$mode" = both ] || [ "$mode" = "$m" ] || continue
    phase "wake-$m" 0 wake "$m"
  done
  $DRY_RUN && return 0
  local args=() a
  while IFS= read -r a; do args+=("$a"); done < <(model_args)
  python3 "$HERE/cost_model.py" "${args[@]}" --latency "$RUN"/wake-*.jsonl --sections first-response \
    --json "$RUN/report.json" | tee "$RUN/report.md"
  publish_first_response "$RUN/report.json"
}

publish_first_response() { # report.json -> ConfigMap -> savings-exporter -> dashboard
  if python3 -c "import json,sys; d=json.load(open(sys.argv[1])).get('first_response'); sys.exit(0 if d else 1)" "$1" 2>/dev/null; then
    python3 -c "import json,sys; print(json.dumps(json.load(open(sys.argv[1]))['first_response']))" "$1" > "$TMP_WORK/fr.json"
    configmap agent-savings-latency first_response.json="$TMP_WORK/fr.json" | kapply
  fi
}

# Nodes each mode needs: for what runs now (Prometheus, last --now-minutes) and projected to --fleet.
cmd_nodes() {
  need python3
  local args=() a
  if [ -n "$PROMETHEUS_LOCAL_URL" ] || k -n "$MONITORING_NS" get svc prometheus-server >/dev/null 2>&1; then
    local_prom; args+=(--prometheus "$PROM_URL" --now-minutes "$NOW_MINUTES")
  else
    warn "no Prometheus found: projection from ASSUMED sizes only (./deploy.sh monitoring for measured ones)"
  fi
  while IFS= read -r a; do args+=("$a"); done < <(model_args)
  python3 "$HERE/cost_model.py" "${args[@]}" --sections nodes,units,projection
}

phase() { # phase NAME MINUTES [load|wake MODE]
  local name="$1" minutes="$2" start end
  start="$(date +%s)"
  if [ "${3:-}" = load ]; then run_load "$4" "$minutes" "$RUN/loadgen-$4.jsonl"
  elif [ "${3:-}" = wake ]; then run_load "$4" 0 "$RUN/wake-$4.jsonl" sweep
  else log "phase ${name}: ${minutes} min without traffic"; sleep $((minutes * 60)); fi
  end="$(date +%s)"
  echo "${name},${start},${end}" >> "$RUN/phases.csv"
  ok "phase ${name} done"
}

cmd_run() {
  validate; need kubectl; need python3; need curl
  k -n "$NS" get deploy savings-exporter >/dev/null 2>&1 || die "run ./deploy.sh up first"
  if [ "$PROMETHEUS" = install ]; then
    k -n "$MONITORING_NS" get svc prometheus-server >/dev/null 2>&1 || die "run ./deploy.sh monitoring first"
  fi
  RUN="$RESULTS_DIR/$(date +%Y%m%d-%H%M%S)"; mkdir -p "$RUN"
  echo "phase,start_epoch,end_epoch" > "$RUN/phases.csv"
  cmd_config > "$RUN/settings.txt"
  local p
  for p in $(echo "$RUN_PHASES" | tr ',' ' '); do
    case "$p" in idle|load|load-pods|load-substrate|cooldown|wake|wake-pods|wake-substrate) ;;
      *) die "--phases: unknown phase '$p' (idle, load, load-pods, load-substrate, cooldown, wake, wake-pods, wake-substrate)";; esac
  done
  log "benchmark run ${RUN##*/}: phases ${RUN_PHASES} (idle ${IDLE_MINUTES} min, load ${LOAD_MINUTES} min per mode, cool-down ${COOLDOWN_MINUTES} min, ${AGENTS} agents per mode)"
  for p in $(echo "$RUN_PHASES" | tr ',' ' '); do
    case "$p" in
      idle) phase idle "$IDLE_MINUTES";;
      load) phase load-pods "$LOAD_MINUTES" load pods; phase load-substrate "$LOAD_MINUTES" load substrate;;
      load-pods|load-substrate) phase "$p" "$LOAD_MINUTES" load "${p#load-}";;
      cooldown) phase cooldown "$COOLDOWN_MINUTES";;
      wake) [ "$WAKE_PROBE" = on ] || continue
            # Substrate first: its actors have been idle for the whole cool-down.
            phase wake-substrate 0 wake substrate; phase wake-pods 0 wake pods;;
      wake-pods|wake-substrate) phase "$p" 0 wake "${p#wake-}";;
    esac
  done
  k get actors.ate.dev -A > "$RUN/actors.txt" 2>&1 || true
  k get pods -A -o wide > "$RUN/pods.txt" 2>&1 || true
  cmd_report "$RUN"
}

model_args() {
  printf '%s\n' --preset "$PRICE_PRESET" --fleet "$FLEET" --duty "$DUTY" --idle-gap "$((INTERVAL * 4))" \
    --node-cpu "$NODE_CPU" --node-mem-gib "$NODE_MEMORY_GIB" --node-pods "$NODE_PODS" --packable "$NODE_PACKABLE" \
    --sweep-active "$ACTIVE"
  [ -n "$PRICE_CPU" ] && printf '%s\n' --price-cpu "$PRICE_CPU"
  [ -n "$PRICE_MEM" ] && printf '%s\n' --price-mem "$PRICE_MEM"
  [ -n "$PRICE_STORAGE" ] && printf '%s\n' --price-storage "$PRICE_STORAGE"
  return 0
}

cmd_report() {
  need python3
  local run="${1:-}" args=() a
  if $REPORT_NOW; then  # no run: the last NOW_MINUTES of the cluster as one phase
    run="$RESULTS_DIR/$(date +%Y%m%d-%H%M%S)-now"; mkdir -p "$run"
    printf 'phase,start_epoch,end_epoch\nnow,%s,%s\n' "$(( $(date +%s) - NOW_MINUTES * 60 ))" "$(date +%s)" > "$run/phases.csv"
    args+=(--unit-phase now)
  fi
  [ -n "$run" ] || run="$(ls -d "$RESULTS_DIR"/2* 2>/dev/null | grep -v -- '-now$' | tail -1)"
  [ -n "$run" ] && [ -f "$run/phases.csv" ] || die "no benchmark run found in ${RESULTS_DIR} (./deploy.sh run)"
  local_prom
  local_opencost
  [ -z "$OPENCOST_URL" ] || args+=(--opencost "$OPENCOST_URL")
  while IFS= read -r a; do args+=("$a"); done < <(model_args)
  python3 "$HERE/cost_model.py" --prometheus "$PROM_URL" --phases "$run/phases.csv" \
    --latency "$run"/loadgen-*.jsonl "$run"/wake-*.jsonl ${args[@]+"${args[@]}"} --out "$run/report.md" --json "$run/report.json"
  stop_pf
  publish_first_response "$run/report.json"
  ok "report: ${run}/report.md"
  sed -n '/^## What the cluster did/,/^## Unit costs/p' "$run/report.md" | sed '$d'
}

cmd_model() {
  need python3
  local args=() a
  while IFS= read -r a; do args+=("$a"); done < <(model_args)
  python3 "$HERE/cost_model.py" "${args[@]}" "$@"
}

cmd_assess() {
  need python3; need kubectl
  local args=() a
  [ -n "$ASSESS_NAMESPACES" ] && args+=(--namespace "$ASSESS_NAMESPACES")
  [ -n "$ASSESS_SELECTOR" ] && args+=(--selector "$ASSESS_SELECTOR")
  [ -n "${KUBE_CONTEXT:-}" ] && args+=(--context "$KUBE_CONTEXT")
  if [ -n "$PROMETHEUS_LOCAL_URL" ] || k -n "$MONITORING_NS" get svc prometheus-server >/dev/null 2>&1; then
    local_prom; args+=(--prometheus "$PROM_URL" --window "$ASSESS_WINDOW")
  else
    warn "no Prometheus found: busy agents are ASSUMED from --duty (./deploy.sh monitoring, then wait a while, for measured ones)"
  fi
  args+=(--preset "$PRICE_PRESET" --node-cpu "$NODE_CPU" --node-mem-gib "$NODE_MEMORY_GIB" --node-pods "$NODE_PODS" --packable "$NODE_PACKABLE")
  [ -n "$PRICE_CPU" ] && args+=(--price-cpu "$PRICE_CPU")
  [ -n "$PRICE_MEM" ] && args+=(--price-mem "$PRICE_MEM")
  [ -n "$PRICE_STORAGE" ] && args+=(--price-storage "$PRICE_STORAGE")
  mkdir -p "$RESULTS_DIR"
  python3 "$HERE/assess.py" "${args[@]}" "$@" --json "$RESULTS_DIR/assess-$(date +%Y%m%d-%H%M%S).json"
}

cmd_dashboard() {
  [ "$GRAFANA" = install ] || die "--grafana none: import monitoring/dashboard.json into your Grafana"
  local pw; pw="$(k -n "$MONITORING_NS" get secret grafana -o jsonpath='{.data.admin-password}' | base64 -d)"
  echo "Grafana: http://localhost:${GRAFANA_PORT}  (admin / ${pw})  folder 'Agent savings': the benchmark dashboard and the assessment of your own agent pods"
  exec kubectl ${KCTX[@]+"${KCTX[@]}"} -n "$MONITORING_NS" port-forward svc/grafana "${GRAFANA_PORT}:80"
}

cmd_status() {
  log "pods mode (${NS})"
  k -n "$NS" get deploy,pods -l agentpoc.dev/savings-mode=pods 2>/dev/null | sed 's/^/  /' || true
  log "substrate mode (${KAGENT_NS})"
  k -n "$KAGENT_NS" get agents.api.kagent.dev -l agentpoc.dev/savings-mode=substrate 2>/dev/null | sed 's/^/  /' || true
  log "Substrate actors, worker pools"
  k get actors.ate.dev -A 2>/dev/null | sed 's/^/  /' || true
  k get workerpools.ate.dev -A 2>/dev/null | sed 's/^/  /' || true
  log "what the exporter classifies (role per pod)"
  k -n "$NS" exec deploy/savings-exporter -- python3 -c \
    "import urllib.request;print(urllib.request.urlopen('http://localhost:9101/metrics').read().decode())" 2>/dev/null \
    | grep -E '^agent_savings_(pod_role|agents|workerpool|substrate_actors)' | sed 's/^/  /' \
    || warn "savings-exporter not reachable"
  echo "  No substrate-worker rows? Set AGENT_SAVINGS_WORKER_POD_SELECTOR to the worker pods' labels."
}

cmd_render() {
  validate
  local dir="${1:-$HERE/rendered}" model; model="$(DRY_RUN=true model_name)"
  mkdir -p "$dir"
  render_shared "$model" > "$dir/00-shared.yaml"
  render_pods "$model" > "$dir/10-pods-mode.yaml"
  render_substrate > "$dir/20-substrate-mode.yaml"
  prom_values "$dir/30-prometheus-values.yaml"
  sed "s|__PROMETHEUS_URL__|$(sq "$(prom_url)")|" "$HERE/monitoring/grafana-values.yaml" > "$dir/31-grafana-values.yaml"
  ok "wrote ${dir}/ (the gateway client-key Secret is copied at 'up' time and not rendered)"
}

cmd_config() {
  local v
  for v in $SETTINGS; do printf '%-26s %s\n' "$v" "${!v}"; done
  printf '%-26s %s\n' KAGENT_NS "$KAGENT_NS" AGW_URL "$AGW_URL" MODEL_CONFIG "$MODEL_CONFIG" \
    "price \$/vCPU-h" "$(price cpu)" "price \$/GiB-h" "$(price mem)" "price \$/GB-month" "$(price storage)"
}

cmd_down() {
  log "removing the benchmark agents and exporter"
  k -n "$KAGENT_NS" delete agents.api.kagent.dev -l agentpoc.dev/demo=agent-savings --ignore-not-found
  k delete namespace "$NS" --ignore-not-found
  k delete clusterrolebinding,clusterrole -l agentpoc.dev/demo=agent-savings --ignore-not-found
  if $DOWN_ALL || [ "${1:-}" = --all ]; then
    h uninstall opencost -n "$OPENCOST_NS" 2>/dev/null || true
    h uninstall grafana -n "$MONITORING_NS" 2>/dev/null || true
    h uninstall prometheus -n "$MONITORING_NS" 2>/dev/null || true
    k -n "$MONITORING_NS" delete configmap agent-savings-dashboard --ignore-not-found
  fi
  ok "done (results stay in ${RESULTS_DIR})"
}

$SHOW_HELP && { usage; exit 0; }
set -- ${ACTION_ARGS[@]+"${ACTION_ARGS[@]}"}
case "${ACTION:-help}" in
  assess|model) ;;   # their extra flags go to assess.py / cost_model.py
  *) for a in "$@"; do case "$a" in -*) [ "$a" = --all ] || { printf 'unknown option %s for %s (./deploy.sh --help)\n' "$a" "$ACTION" >&2; exit 2; };; esac; done;;
esac
case "${ACTION:-help}" in
  up) cmd_up ;;
  monitoring) cmd_monitoring ;;
  run) cmd_run ;;
  load) cmd_load "$@" ;;
  wake) cmd_wake "$@" ;;
  nodes) cmd_nodes ;;
  report) cmd_report "${1:-}" ;;
  model) cmd_model "$@" ;;
  assess) cmd_assess "$@" ;;
  dashboard) cmd_dashboard ;;
  opencost) cmd_opencost ;;
  status) cmd_status ;;
  render) cmd_render "${1:-}" ;;
  config) validate; cmd_config ;;
  down) cmd_down "${1:-}" ;;
  help) usage ;;
  *) printf 'unknown action %s\n\n' "$ACTION" >&2; usage >&2; exit 2 ;;
esac
