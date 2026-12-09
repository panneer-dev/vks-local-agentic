#!/usr/bin/env bash
# Resource savings of Agent Substrate vs one Deployment per agent: same agents, both ways,
# measured by Prometheus, shown in Grafana, priced by cost_model.py.
#
#   ./deploy.sh monitoring        Prometheus (+ kube-state-metrics) with the savings rules, Grafana + dashboard
#   ./deploy.sh up                N agents as Deployments + the same N as kagent Agents on Substrate + exporter
#   ./deploy.sh run               full benchmark: idle, load on pods, load on Substrate, cool-down, report
#   ./deploy.sh load pods|substrate [MINUTES]   one load phase against one mode (log in results/)
#   ./deploy.sh report [RUN_DIR]  rebuild report.md for a run (default: latest)
#   ./deploy.sh model [ARGS]      cost model only, no cluster (cost_model.py ARGS)
#   ./deploy.sh dashboard         port-forward Grafana and print the login
#   ./deploy.sh opencost          optional: OpenCost on the same Prometheus, same prices
#   ./deploy.sh status            agents, pods, actors, workers per mode
#   ./deploy.sh render [DIR]      write the manifests to DIR (default ./rendered), apply nothing
#   ./deploy.sh config            print the effective settings
#   ./deploy.sh down [--all]      remove the agents and exporter (--all: monitoring and OpenCost too)
#   ./deploy.sh help              this text
#
# Settings: AGENT_SAVINGS_<KEY>=value in the environment or the shared agentpocctl config
# file ($AGENTPOC_CONFIG); environment wins. Keys and defaults: ./deploy.sh config.
# Works with the bash 3.2 that ships with macOS.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
usage() { sed -n '2,22p' "$HERE/deploy.sh" | sed 's/^# \{0,1\}//'; }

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
FLEET="10,100,1000,10000"      # report: fleet sizes to project to
DUTY="0.01,0.05,0.2"           # report: fraction of agents active at the same moment
MONITORING_NS="monitoring"
PROMETHEUS="install"           # install | in-cluster URL of your own Prometheus (load monitoring/recording-rules.yaml there)
PROMETHEUS_LOCAL_URL=""        # how this Mac reaches that Prometheus (empty = port-forward svc/prometheus-server)
GRAFANA="install"              # install | none (import monitoring/dashboard.json yourself)
PROMETHEUS_CHART_VERSION=""    # prometheus-community/prometheus; empty = latest
GRAFANA_CHART_VERSION=""       # grafana/grafana; empty = latest
OPENCOST_CHART_VERSION=""      # opencost/opencost; empty = latest
PROMETHEUS_VALUES=""           # extra values file, applied last
GRAFANA_VALUES=""
RESULTS_DIR="$HERE/results"
SETTINGS="AGENTS NS IMAGE POD_CPU POD_MEMORY POD_MEMORY_LIMIT BALLAST_MB HARNESS SUBSTRATE_NS WORKER_POD_SELECTOR
PROMPT LOAD_PROMPT IDLE_MINUTES LOAD_MINUTES COOLDOWN_MINUTES INTERVAL ACTIVE SEED PRICE_PRESET PRICE_CPU PRICE_MEM
PRICE_STORAGE FLEET DUTY MONITORING_NS PROMETHEUS PROMETHEUS_LOCAL_URL GRAFANA PROMETHEUS_CHART_VERSION
GRAFANA_CHART_VERSION OPENCOST_CHART_VERSION PROMETHEUS_VALUES GRAFANA_VALUES RESULTS_DIR"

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
load_settings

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
      -e "s|__PRICE_STORAGE__|$(sq "$(price storage)")|g" "$HERE/manifests/exporter.yaml"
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
  log "${AGENTS} agents per mode, model ${model} via ${AGW_URL}"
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
  k -n "$NS" wait deploy -l agentpoc.dev/savings-mode=pods --for=condition=Available --timeout=5m >/dev/null \
    || warn "some baseline Deployments are not Available (./deploy.sh status)"
  log "waiting for the Substrate Agents to be Ready (actors start on the first request, not now)"
  k -n "$KAGENT_NS" wait agents.api.kagent.dev -l agentpoc.dev/savings-mode=substrate --for=condition=Ready --timeout=5m >/dev/null \
    || warn "some Agents are not Ready (./deploy.sh status)"
  k -n "$NS" rollout status deploy/savings-exporter --timeout=2m >/dev/null || warn "savings-exporter not ready"
  ok "ready. Next: ./deploy.sh run   (or ./deploy.sh dashboard to watch)"
}

prom_values() { # prometheus chart values = our file + the recording rules
  local out="$1"
  cp "$HERE/monitoring/prometheus-values.yaml" "$out"
  { echo "serverFiles:"; echo "  recording_rules.yml:"; grep -v '^#' "$HERE/monitoring/recording-rules.yaml" | sed 's/^/    /'; } >> "$out"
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
      --dry-run=client -o yaml | k apply -f - >/dev/null
    h repo add grafana https://grafana.github.io/helm-charts >/dev/null 2>&1 || true
    h repo update grafana >/dev/null
    log "Grafana in ${MONITORING_NS} with dashboard 'Agent savings: Deployments vs Agent Substrate'"
    h upgrade -i grafana grafana/grafana -n "$MONITORING_NS" ${GRAFANA_CHART_VERSION:+--version "$GRAFANA_CHART_VERSION"} \
      -f "$tmp/grafana.yaml" ${GRAFANA_VALUES:+-f "$GRAFANA_VALUES"} --wait --timeout 10m >/dev/null
    # dashboard changes need a restart to be re-read from the ConfigMap
    k -n "$MONITORING_NS" rollout restart deploy/grafana >/dev/null 2>&1 || true
    ok "Grafana ready: ./deploy.sh dashboard"
  else
    ok "import monitoring/dashboard.json into your Grafana (it asks for a Prometheus datasource)"
  fi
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
  h repo add opencost https://opencost.github.io/opencost-helm-chart >/dev/null 2>&1 || true
  h repo update opencost >/dev/null
  h upgrade -i opencost opencost/opencost -n opencost --create-namespace \
    ${OPENCOST_CHART_VERSION:+--version "$OPENCOST_CHART_VERSION"} -f "$tmp/opencost.yaml" --wait --timeout 10m >/dev/null
  ok "OpenCost: kubectl -n opencost port-forward svc/opencost 9090   ->  http://localhost:9090"
  echo "   Allocation by namespace: ${NS} = Pods mode, ${SUBSTRATE_NS} + ${KAGENT_NS} = Substrate (kagent shared)."
  echo "   Note: OpenCost splits Substrate worker cost by namespace, not by agent; the dashboard's per-agent view is the one to compare."
}

PF_PID=""; PROM_URL=""
stop_pf() { if [ -n "$PF_PID" ]; then kill "$PF_PID" 2>/dev/null || true; fi; PF_PID=""; }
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

run_load() { # run_load MODE MINUTES OUTFILE
  local mode="$1" minutes="$2" out="$3" job="agent-savings-load-$1-$(date +%s)" prompt i s f
  prompt="$(printf '%s' "$LOAD_PROMPT" | sed 's/[\\"]/\\&/g')"
  sed -e "s|__JOB__|${job}|g" -e "s|__NS__|$(sq "$NS")|g" -e "s|__IMAGE__|$(sq "$IMAGE")|g" -e "s|__MODE__|${mode}|g" \
      -e "s|__DURATION__|$((minutes * 60))|" -e "s|__INTERVAL__|${INTERVAL}|" -e "s|__ACTIVE__|${ACTIVE}|" \
      -e "s|__SEED__|${SEED}|" -e "s|__LOAD_PROMPT__|$(sq "$prompt")|" "$HERE/manifests/loadgen-job.yaml" | kapply
  $DRY_RUN && return 0
  log "load on ${mode}: ${ACTIVE} of ${AGENTS} agents every ${INTERVAL}s for ${minutes} min (job ${job})"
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
  local mode="${1:-}" minutes="${2:-$LOAD_MINUTES}" dir
  case "$mode" in pods|substrate) ;; *) die "usage: ./deploy.sh load pods|substrate [MINUTES]";; esac
  dir="$RESULTS_DIR/adhoc"; mkdir -p "$dir"
  run_load "$mode" "$minutes" "$dir/loadgen-${mode}-$(date +%Y%m%d-%H%M%S).jsonl"
}

phase() { # phase NAME MINUTES [load MODE]
  local name="$1" minutes="$2" start end
  start="$(date +%s)"
  if [ "${3:-}" = load ]; then run_load "$4" "$minutes" "$RUN/loadgen-$4.jsonl"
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
  local total=$((IDLE_MINUTES + 2 * LOAD_MINUTES + COOLDOWN_MINUTES))
  log "benchmark run ${RUN##*/}: about ${total} min (idle ${IDLE_MINUTES}, load ${LOAD_MINUTES} per mode, cool-down ${COOLDOWN_MINUTES})"
  phase idle "$IDLE_MINUTES"
  phase load-pods "$LOAD_MINUTES" load pods
  phase load-substrate "$LOAD_MINUTES" load substrate
  phase cooldown "$COOLDOWN_MINUTES"
  k get actors.ate.dev -A > "$RUN/actors.txt" 2>&1 || true
  k get pods -A -o wide > "$RUN/pods.txt" 2>&1 || true
  cmd_report "$RUN"
}

model_args() {
  printf '%s\n' --preset "$PRICE_PRESET" --fleet "$FLEET" --duty "$DUTY" --idle-gap "$((INTERVAL * 4))"
  [ -n "$PRICE_CPU" ] && printf '%s\n' --price-cpu "$PRICE_CPU"
  [ -n "$PRICE_MEM" ] && printf '%s\n' --price-mem "$PRICE_MEM"
  [ -n "$PRICE_STORAGE" ] && printf '%s\n' --price-storage "$PRICE_STORAGE"
  return 0
}

cmd_report() {
  need python3
  local run="${1:-}" args=() a
  [ -n "$run" ] || run="$(ls -d "$RESULTS_DIR"/2* 2>/dev/null | tail -1)"
  [ -n "$run" ] && [ -f "$run/phases.csv" ] || die "no benchmark run found in ${RESULTS_DIR} (./deploy.sh run)"
  local_prom
  while IFS= read -r a; do args+=("$a"); done < <(model_args)
  python3 "$HERE/cost_model.py" --prometheus "$PROM_URL" --phases "$run/phases.csv" \
    --latency "$run"/loadgen-*.jsonl "${args[@]}" --out "$run/report.md" --json "$run/report.json"
  stop_pf
  ok "report: ${run}/report.md"
  sed -n '/^## What the cluster did/,/^## Unit costs/p' "$run/report.md" | sed '$d'
}

cmd_model() {
  need python3
  local args=() a
  while IFS= read -r a; do args+=("$a"); done < <(model_args)
  python3 "$HERE/cost_model.py" "${args[@]}" "$@"
}

cmd_dashboard() {
  [ "$GRAFANA" = install ] || die "GRAFANA=none: import monitoring/dashboard.json into your Grafana"
  local pw; pw="$(k -n "$MONITORING_NS" get secret grafana -o jsonpath='{.data.admin-password}' | base64 -d)"
  echo "Grafana: http://localhost:3001  (admin / ${pw})  dashboard: Agent savings > Agent savings: Deployments vs Agent Substrate"
  exec kubectl ${KCTX[@]+"${KCTX[@]}"} -n "$MONITORING_NS" port-forward svc/grafana 3001:80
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
  if [ "${1:-}" = --all ]; then
    h uninstall opencost -n opencost 2>/dev/null || true
    h uninstall grafana -n "$MONITORING_NS" 2>/dev/null || true
    h uninstall prometheus -n "$MONITORING_NS" 2>/dev/null || true
    k -n "$MONITORING_NS" delete configmap agent-savings-dashboard --ignore-not-found
  fi
  ok "done (results stay in ${RESULTS_DIR})"
}

action="${1:-help}"; [ $# -eq 0 ] || shift
case "$action" in
  up) cmd_up ;;
  monitoring) cmd_monitoring ;;
  run) cmd_run ;;
  load) cmd_load "$@" ;;
  report) cmd_report "${1:-}" ;;
  model) cmd_model "$@" ;;
  dashboard) cmd_dashboard ;;
  opencost) cmd_opencost ;;
  status) cmd_status ;;
  render) cmd_render "${1:-}" ;;
  config) validate; cmd_config ;;
  down) cmd_down "${1:-}" ;;
  help|-h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
