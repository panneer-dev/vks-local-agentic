#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# kagent + Agent Substrate installer for a local Kubernetes cluster on an Apple
# silicon Mac running Apple's `container` runtime (`container cluster`, one
# lightweight VM per node), or for any cluster your current kubecontext points at.
#
#   ./install.sh --help
#
# Written to run with the bash 3.2 that ships with macOS (no assoc arrays,
# no ${var,,}, no mapfile).
# -----------------------------------------------------------------------------
set -Eeuo pipefail

# ----------------------------- pinned versions -------------------------------
# Override any of these through the environment, e.g. KAGENT_VERSION=1.0.2 ./install.sh
# Checked against upstream docs on 2026-12-05.
: "${KAGENT_VERSION:=1.0.1}"                 # kagent CLI + charts (kagent.dev/docs/kagent/latest/setup/installation)
: "${NODE_IMAGE:=docker.io/kindest/node:v1.37.0}" # `container cluster` defaults to v1.35.x; kagent 1.0 / Substrate 1.0 need 1.37+
: "${MIN_CONTAINER_VERSION:=1.7.1}"          # apple/container with the `container cluster` command (renamed from `k8s`)
: "${CILIUM_VERSION:=1.20.1}"                # CNI that enforces NetworkPolicy (rendered with helm template, passed to --cni)
: "${REGISTRY_IMAGE:=docker.io/library/registry:3}"
: "${GWAPI_VERSION:=1.7.0}"                  # Gateway API CRDs used by agentgateway docs
: "${AGW_VERSION:=v1.8.1}"                   # agentgateway charts (oci://cr.agentgateway.dev/charts)
: "${CERT_MANAGER_VERSION:=v1.21.3}"
: "${TRUST_MANAGER_VERSION:=v0.26.0}"
: "${OLLAMA_IMAGE:=ollama/ollama:latest}"
: "${STEP_CA_CHART_VERSION:=}"               # empty = latest smallstep/step-certificates chart
: "${SUBSTRATE_WORKER_IMAGE:=ghcr.io/kagent-dev/substrate/ateworker-gvisor:v1.0.0}" # checked for arm64 before install
: "${PROBE_IMAGE:=curlimages/curl:latest}"
: "${OTEL_COLLECTOR_IMAGE:=otel/opentelemetry-collector-contrib:latest}"
: "${JAEGER_IMAGE:=jaegertracing/jaeger:latest}"   # Jaeger v2 (OTel-collector based), multi-arch

# ----------------------------- defaults --------------------------------------
CMD="install"
CREATE_CLUSTER=false
CLUSTER_NAME="kagent"
WORKERS=0                  # 0 = single node that also runs workloads
NODE_CPUS=6
NODE_MEMORY="12g"          # control-plane / single node; Substrate + kagent + Postgres want ~8 GiB
WORKER_CPUS=4
WORKER_MEMORY="8g"
CNI="auto"                 # auto | cilium | kindnet. auto = cilium when --egress-lockdown on (kindnet may not enforce NetworkPolicy)
SHARED_IMAGE_STORE=true    # nodes can use images from the Mac's `container` image store
REGISTRY=true
REGISTRY_NAME="kagent-registry"
REGISTRY_PORT="5001"
INSTALL_KAGENT=true
PROVIDER="auto"            # auto | local | openai | anthropic
KAGENT_VALUES=""
LLM="none"                 # none | host | cluster
LLM_MODEL="qwen3:8b"
LLM_HOST_IP=""
LLM_PVC_SIZE="40Gi"
AGENTGATEWAY=false         # forced on whenever kagent or a local LLM is installed: models are only reached through it
MODEL=""                   # model name the gateway serves; defaults per provider
EGRESS_LOCKDOWN="on"       # on | off: NetworkPolicies so kagent/Substrate pods can only reach models via the gateway
TARGET_ARCH=""             # arm64 | amd64, detected from the nodes (Apple container: always arm64)
MODEL_SET=false
TRACING=false              # OTel Collector + Jaeger; kagent, sandbox runtimes and Agent Gateway export spans
CERT_MANAGER=false
TRUST_MANAGER=false
PKI="none"                 # none | cert-manager | step-ca
FORCE=false
ASSUME_YES=false
DRY_RUN=false

STATE_DIR="${HOME}/.kagent-local"
LLM_NS="ollama"
AGW_NS="agentgateway-system"
KAGENT_NS="kagent"
TEL_NS="telemetry"
OTEL_HTTP="http://otel-collector.telemetry.svc.cluster.local:4318"   # OTLP/HTTP: plain HTTP/1.1, which Substrate's egress gateway can match by Host
GATEWAY_CLIENT_KEY="via-agentgateway" # placeholder kagent sends to the gateway; real provider keys live only in the gateway
DEFAULT_OPENAI_MODEL="gpt-5.4-nano"
DEFAULT_ANTHROPIC_MODEL="claude-sonnet-5-5"

# ----------------------------- output helpers --------------------------------
if [ -t 1 ]; then C_B=$'\033[1m'; C_G=$'\033[32m'; C_Y=$'\033[33m'; C_R=$'\033[31m'; C_0=$'\033[0m'
else C_B=""; C_G=""; C_Y=""; C_R=""; C_0=""; fi
log()  { printf '%s==>%s %s\n' "$C_B" "$C_0" "$*"; }
ok()   { printf '  %s✓%s %s\n' "$C_G" "$C_0" "$*"; }
warn() { printf '  %s!%s %s\n' "$C_Y" "$C_0" "$*" >&2; }
bad()  { printf '  %s✗%s %s\n' "$C_R" "$C_0" "$*" >&2; }
die()  { printf '%serror:%s %s\n' "$C_R" "$C_0" "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
run()  { if $DRY_RUN; then printf '  [dry-run] %s\n' "$*"; else "$@"; fi; }
kapply() { if $DRY_RUN; then printf '  [dry-run] kubectl apply:\n'; sed 's/^/    /'; else kubectl apply -f - ; fi; }
confirm() {
  $ASSUME_YES && return 0
  [ -t 0 ] || return 1
  printf '%s [y/N] ' "$1"; read -r a; case "$a" in y|Y|yes|YES) return 0;; *) return 1;; esac
}
trap 'bad "failed at line $LINENO: $BASH_COMMAND"' ERR

usage() {
  cat <<'EOF'
Install kagent with Agent Substrate on a local container-based cluster (macOS).

USAGE
  ./install.sh [command] [flags]

COMMANDS
  install          (default) preflight, then install everything selected by flags
  preflight        only check the current kubecontext and print what is missing
  push-image IMG   copy the linux/arm64 variant of an image into the local registry
                   with the `container` CLI (prints the name to use in pod specs)
  check-images [IMG...]  check that images have a variant for the cluster's CPU
                   (no args: everything this script uses + every image running in
                   the kagent, Substrate, gateway, LLM, telemetry and cert-manager namespaces)
  verify           probe the model path from inside the cluster: through Agent
                   Gateway must work, direct to Ollama / provider APIs must be blocked
  models           list suggested Ollama models for --llm-model

CLUSTER
  (default)                use the cluster of the current kubecontext as is
  --create-cluster         create an Apple container cluster (`container cluster create`,
                           apple/container >= 1.7.1, macOS 26+)
  --name NAME              cluster name, also the kubecontext (default: kagent)
  --node-image IMG         node image (default: kindest/node:v1.37.0). Must be >= v1.37:
                           `container cluster` can't set feature gates or runtime-config
  --cpus N / --memory SIZE control-plane (or single) node size (default: 6 / 12g)
  --workers N              worker VMs (default: 0 = single node)
  --worker-cpus N / --worker-memory SIZE   per worker (default: 4 / 8g)
  --cni auto|cilium|kindnet  auto = cilium when --egress-lockdown on, so NetworkPolicy
                           is enforced; kindnet is the bundled default
  --no-shared-image-store  don't let nodes use the Mac's local `container` images
  --no-registry            do not run/wire the local registry (localhost:5001)
  --force                  continue even if preflight finds blocking problems

KAGENT
  --skip-kagent            do not install kagent / Agent Substrate
  --kagent-version V       kagent version (default: 1.0.1)
  --provider P             auto|local|openai|anthropic. auto = local if --llm is set,
                           otherwise openai. openai/anthropic read OPENAI_API_KEY /
                           ANTHROPIC_API_KEY; the key is stored only in Agent Gateway's
                           namespace, never in kagent's.
  --model NAME             hosted model for openai/anthropic (defaults: gpt-5.4-nano,
                           claude-sonnet-5-5). For local models use --llm-model.
  --kagent-values FILE     extra Helm values file passed to `kagent install`

LOCAL LLM
  --llm MODE               none|host|cluster
                           host    = Ollama on the Mac (Metal GPU, recommended)
                           cluster = Ollama Deployment in the cluster (CPU only on macOS)
  --llm-model TAG          Ollama model tag (default: qwen3:8b). See `./install.sh models`
  --llm-host-ip IP         IP the cluster uses to reach Ollama on the Mac (default: the
                           gateway of the `container` default network, e.g. 192.168.64.1)
  --llm-pvc-size SIZE      model cache PVC for --llm cluster (default: 40Gi)

GATEWAY / CERTS / PKI
  Agent Gateway is always installed with kagent or --llm: every ModelConfig points at
  it, and it is the only path from the cluster to a model.
  --egress-lockdown on|off on (default): NetworkPolicies that stop kagent and Substrate
                           pods from reaching Ollama or the internet directly (also
                           blocks other internet egress from those namespaces)
  --cert-manager           install cert-manager
  --trust-manager          install trust-manager (implies --cert-manager)
  --pki MODE               none|cert-manager|step-ca
                           cert-manager = self-signed root -> intermediate CA chain as
                                          ClusterIssuers, root published as a
                                          ClusterTrustBundle + trust-manager Bundle
                           step-ca      = smallstep step-ca in the cluster (needs `step`)

TRACING
  --tracing                OpenTelemetry Collector + Jaeger in namespace telemetry. kagent
                           agents (including Substrate sandbox runtimes) and Agent Gateway
                           export spans, so one trace shows agent -> gateway -> LLM.
                           UI: kubectl -n telemetry port-forward svc/jaeger 16686

MISC
  -y, --yes                do not ask before installing host tools (brew) or Ollama
  --dry-run                print what would be done
  -h, --help

EXAMPLES
  # New Apple container cluster, kagent + Substrate, Ollama on the Mac via Agent Gateway
  ./install.sh --create-cluster --llm host --llm-model qwen3:8b --tracing

  # Existing cluster from the current kubecontext, OpenAI via Agent Gateway, plus cert-manager PKI
  export OPENAI_API_KEY=sk-...
  ./install.sh --pki cert-manager

  # Only check an existing cluster
  ./install.sh preflight
EOF
}

models() {
  cat <<'EOF'
Suggested Ollama models (kagent agents need tool calling). Any tag from
https://ollama.com/library works with --llm-model.

  TAG              SIZE    NOTES
  qwen3:4b         ~2.6GB  fits 16GB Macs; ok for simple tool calls
  qwen3:8b         ~5.2GB  default; good tool calling for its size
  llama3.1:8b      ~4.9GB  widely tested with tool calling
  mistral-nemo     ~7.1GB  12B, solid function calling
  qwen3:14b        ~9.3GB  better reasoning, needs 24GB+ unified memory
  gpt-oss:20b      ~14GB   strong tool use, needs 32GB+ unified memory
  qwen3:32b        ~20GB   needs 48GB+ unified memory

With --llm cluster the model runs on CPU inside the Docker VM: stay at 8B or
smaller and give the VM at least 12GB RAM.
EOF
}

# ----------------------------- arg parsing -----------------------------------
parse_args() {
  if [ $# -gt 0 ]; then
    case "$1" in
      install|preflight|models|verify) CMD="$1"; shift;;
      check-images) CMD="check-images"; shift; CHECK_IMAGES="$*"; set --;;
      push-image) CMD="push-image"; shift; PUSH_IMAGE="${1:-}"; [ -n "$PUSH_IMAGE" ] || die "push-image needs an image"; shift;;
    esac
  fi
  while [ $# -gt 0 ]; do
    case "$1" in
      --create-cluster) CREATE_CLUSTER=true;;
      --name) CLUSTER_NAME="$2"; shift;;
      --workers) WORKERS="$2"; shift;;
      --node-image) NODE_IMAGE="$2"; shift;;
      --cpus) NODE_CPUS="$2"; shift;;
      --memory) NODE_MEMORY="$2"; shift;;
      --worker-cpus) WORKER_CPUS="$2"; shift;;
      --worker-memory) WORKER_MEMORY="$2"; shift;;
      --cni) CNI="$2"; shift;;
      --no-shared-image-store) SHARED_IMAGE_STORE=false;;
      --no-registry) REGISTRY=false;;
      --force) FORCE=true;;
      --skip-kagent) INSTALL_KAGENT=false;;
      --kagent-version) KAGENT_VERSION="${2#v}"; shift;;
      --provider) PROVIDER="$2"; shift;;
      --kagent-values) KAGENT_VALUES="$2"; shift;;
      --llm) LLM="$2"; shift;;
      --llm-model) LLM_MODEL="$2"; shift;;
      --llm-host-ip) LLM_HOST_IP="$2"; shift;;
      --llm-pvc-size) LLM_PVC_SIZE="$2"; shift;;
      --agentgateway) AGENTGATEWAY=true;;   # kept for compatibility; it is on by default now
      --model) MODEL="$2"; MODEL_SET=true; shift;;
      --egress-lockdown) EGRESS_LOCKDOWN="$2"; shift;;
      --tracing) TRACING=true;;
      --cert-manager) CERT_MANAGER=true;;
      --trust-manager) TRUST_MANAGER=true; CERT_MANAGER=true;;
      --pki) PKI="$2"; shift;;
      -y|--yes) ASSUME_YES=true;;
      --dry-run) DRY_RUN=true;;
      -h|--help) usage; exit 0;;
      *) die "unknown flag: $1 (see --help)";;
    esac
    shift
  done

  case "$CNI" in auto|cilium|kindnet) ;; *) die "--cni must be auto|cilium|kindnet";; esac
  case "$LLM" in none|host|cluster) ;; *) die "--llm must be none|host|cluster";; esac
  case "$PKI" in none|cert-manager|step-ca) ;; *) die "--pki must be none|cert-manager|step-ca";; esac
  [ "$PKI" = "cert-manager" ] && { CERT_MANAGER=true; TRUST_MANAGER=true; }
  if [ "$PROVIDER" = "auto" ]; then
    if [ "$LLM" != "none" ]; then PROVIDER="local"; else PROVIDER="openai"; fi
  fi
  case "$PROVIDER" in local|openai|anthropic) ;; *) die "--provider must be auto|local|openai|anthropic";; esac
  if [ "$PROVIDER" = "local" ] && [ "$LLM" = "none" ]; then
    die "--provider local needs --llm host|cluster"
  fi
  case "$EGRESS_LOCKDOWN" in on|off) ;; *) die "--egress-lockdown must be on|off";; esac
  if [ "$CNI" = "auto" ]; then
    if [ "$EGRESS_LOCKDOWN" = "on" ]; then CNI="cilium"; else CNI="kindnet"; fi
  fi
  # Models are only reached through Agent Gateway.
  if $INSTALL_KAGENT || [ "$LLM" != "none" ]; then AGENTGATEWAY=true; fi
  if [ -z "$MODEL" ]; then
    case "$PROVIDER" in
      local) MODEL="$LLM_MODEL";; openai) MODEL="$DEFAULT_OPENAI_MODEL";; anthropic) MODEL="$DEFAULT_ANTHROPIC_MODEL";;
    esac
  fi
  [ "$PROVIDER" = "local" ] && MODEL="$LLM_MODEL"
  return 0
}

# ----------------------------- small utils -----------------------------------
# version_ge A B  -> true if A >= B (dotted numeric, leading v ignored)
version_ge() {
  local a="${1#v}" b="${2#v}" i x y
  for i in 1 2 3; do
    x=$(printf '%s' "$a" | cut -d. -f$i | sed 's/[^0-9].*//'); y=$(printf '%s' "$b" | cut -d. -f$i | sed 's/[^0-9].*//')
    x=${x:-0}; y=${y:-0}
    [ "$x" -gt "$y" ] && return 0
    [ "$x" -lt "$y" ] && return 1
  done
  return 0
}
node_image_minor() { printf '%s' "${NODE_IMAGE##*:v}" | cut -d. -f2 | sed 's/[^0-9].*//'; }
# Is the current kubecontext a cluster made by `container cluster`?
is_apple_cluster() {
  have container || return 1
  local ctx; ctx=$(kubectl config current-context 2>/dev/null || true)
  [ -n "$ctx" ] && container cluster list -q 2>/dev/null | grep -qx "$ctx"
}
# IPv4 value of the first JSON key named $1 in stdin ("address": "192.168.64.7/24" -> 192.168.64.7).
json_ipv4() { grep -Eo "\"$1\"[^0-9]*[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+" | head -1 | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || true; }
# Preferred apiVersion the server uses for a certificates.k8s.io resource.
cert_api_version() {
  kubectl api-resources --api-group=certificates.k8s.io --no-headers 2>/dev/null \
    | awk -v r="$1" '$1==r{for(i=2;i<=NF;i++) if ($i ~ /^certificates\.k8s\.io\//) {print $i; exit}}'
}

ensure_tool() { # ensure_tool <cmd> <brew formula>
  have "$1" && return 0
  if have brew && confirm "  '$1' is missing. Install it with 'brew install $2'?"; then
    run brew install "$2"
  else
    die "'$1' is required (brew install $2)"
  fi
}

# ----------------------------- CPU architecture ------------------------------
# Apple container runs arm64 Linux VMs only, so every image (including Agent
# Substrate's gVisor worker and sandbox images) must have a linux/arm64 variant.
ARCH_FAIL=0
norm_arch() { case "$1" in aarch64|arm64|arm64/v8) echo arm64;; x86_64|amd64) echo amd64;; *) echo "$1";; esac; }

detect_target_arch() {
  [ -n "$TARGET_ARCH" ] && return 0
  local a=""
  a=$(kubectl get nodes -o jsonpath='{.items[0].status.nodeInfo.architecture}' 2>/dev/null || true)
  [ -z "$a" ] && have container && a=arm64
  [ -z "$a" ] && a=$(uname -m)
  TARGET_ARCH=$(norm_arch "$a")
}

# Space-separated linux architectures an image provides ("?" if it can't be inspected).
# Remote manifests are read with crane or skopeo; local images with `container image inspect`.
image_archs() {
  local img="$1" raw="" a=""
  if have crane; then raw=$(crane manifest "$img" 2>/dev/null || true)
  elif have skopeo; then raw=$(skopeo inspect --raw "docker://$img" 2>/dev/null || true); fi
  if [ -n "$raw" ] && printf '%s' "$raw" | grep -q '"manifests"'; then
    printf '%s' "$raw" | tr -d ' \n' | grep -o '"architecture":"[^"]*"' | cut -d'"' -f4 \
      | grep -v '^unknown$' | sort -u | tr '\n' ' '
    return 0
  fi
  if [ -n "$raw" ]; then
    if have crane; then a=$(crane config "$img" 2>/dev/null || true)
    else a=$(skopeo inspect --config "docker://$img" 2>/dev/null || true); fi
    a=$(printf '%s' "$a" | tr -d ' \n' | grep -o '"architecture":"[^"]*"' | head -1 | cut -d'"' -f4 || true)
  fi
  if [ -z "$a" ] && have container; then
    a=$(container image inspect "$img" 2>/dev/null | tr -d ' \n' | grep -o '"architecture":"[^"]*"' | cut -d'"' -f4 \
        | grep -v '^unknown$' | sort -u | tr '\n' ' ' || true)
  fi
  echo "${a:-?}"
}

check_image_arch() {
  local img="$1" archs
  archs=$(image_archs "$img")
  case " $archs " in
    *" ? "*|"  ") warn "${img}: could not inspect the manifest (private, not pushed yet, or no crane/skopeo)";;
    *" ${TARGET_ARCH} "*) ok "${img}: ${TARGET_ARCH}${archs:+ (has: ${archs% })}";;
    *) bad "${img}: no linux/${TARGET_ARCH} variant (has: ${archs% }). Rebuild with: container build --arch ${TARGET_ARCH} ... (or docker buildx --platform linux/${TARGET_ARCH})"; ARCH_FAIL=1;;
  esac
}

# Images this script itself pulls or deploys.
script_images() {
  $CREATE_CLUSTER && echo "$NODE_IMAGE"
  $CREATE_CLUSTER && [ "$CNI" = "cilium" ] && echo "quay.io/cilium/cilium:v${CILIUM_VERSION}"
  $REGISTRY && echo "$REGISTRY_IMAGE"
  echo "$PROBE_IMAGE"
  echo "alpine:3.22"
  [ "$LLM" = "cluster" ] && echo "$OLLAMA_IMAGE"
  $TRACING && { echo "$OTEL_COLLECTOR_IMAGE"; echo "$JAEGER_IMAGE"; }
  $INSTALL_KAGENT && echo "$SUBSTRATE_WORKER_IMAGE"
  return 0
}

# Images running (or configured) in the namespaces this script manages.
cluster_images() {
  local ns
  for ns in kube-system "$KAGENT_NS" ate-system podcertificate-controller-system "$AGW_NS" "$LLM_NS" cert-manager step-ca "$TEL_NS"; do
    kubectl get pods -n "$ns" -o jsonpath='{range .items[*]}{range .spec.initContainers[*]}{.image}{"\n"}{end}{range .spec.containers[*]}{.image}{"\n"}{end}{end}' 2>/dev/null || true
  done
  # WorkerPool worker / sandbox images (field names vary between Substrate releases).
  kubectl get workerpools.ate.dev -A -o yaml 2>/dev/null | grep -Ei '^[[:space:]-]*[a-z]*image:[[:space:]]' | awk '{print $NF}' | tr -d '"' || true
}

check_images() {
  detect_target_arch
  log "Image architecture check (cluster CPU: ${TARGET_ARCH})"
  if ! have crane && ! have skopeo; then
    if have brew && confirm "  Install 'crane' (brew install crane) to read image manifests?"; then run brew install crane
    else warn "no crane/skopeo: only images already in the local container store can be checked"; fi
  fi
  local list img
  if [ -n "${1:-}" ]; then list="$*"
  else
    list=$(script_images)
    if kubectl version >/dev/null 2>&1; then list="${list}
$(cluster_images)"; fi
  fi
  # shellcheck disable=SC2086
  for img in $(printf '%s\n' $list | sed '/^$/d' | sort -u); do check_image_arch "$img"; done
  # Containers that already died with the classic wrong-architecture error.
  local ns pod
  for ns in "$KAGENT_NS" ate-system "$AGW_NS" "$LLM_NS"; do
    for pod in $(kubectl get pods -n "$ns" --no-headers 2>/dev/null | awk '$3!="Running" && $3!="Completed"{print $1}'); do
      if kubectl logs -n "$ns" "$pod" --all-containers --previous --tail=20 2>/dev/null | grep -q 'exec format error'; then
        bad "${ns}/${pod}: 'exec format error' (an amd64-only image on ${TARGET_ARCH} nodes)"; ARCH_FAIL=1
      fi
    done
  done
  # Substrate's sandbox assets are keyed by architecture.
  if kubectl get sandboxconfigs -A >/dev/null 2>&1; then
    if kubectl get sandboxconfigs -A -o yaml 2>/dev/null | grep -q "^[[:space:]]*${TARGET_ARCH}:"; then ok "Substrate SandboxConfig has ${TARGET_ARCH} assets"
    else bad "Substrate SandboxConfig has no ${TARGET_ARCH} assets: sandboxes can't start on these nodes"; ARCH_FAIL=1; fi
  fi
  [ "$ARCH_FAIL" -eq 0 ] || warn "some images don't match ${TARGET_ARCH}; pods using them will fail on this cluster"
  return 0
}

# Run a shell command in a short-lived curl pod that passes the "restricted" pod security level.
probe() { # probe <namespace> <sh -c command>
  local name="probe-$$-${RANDOM}"
  kubectl run "$name" -n "$1" --rm -i --restart=Never --quiet --image="$PROBE_IMAGE" \
    --overrides="{\"spec\":{\"securityContext\":{\"runAsNonRoot\":true,\"runAsUser\":100,\"seccompProfile\":{\"type\":\"RuntimeDefault\"}},\"containers\":[{\"name\":\"${name}\",\"securityContext\":{\"allowPrivilegeEscalation\":false,\"capabilities\":{\"drop\":[\"ALL\"]}}}]}}" \
    --command -- sh -c "$2" 2>/dev/null | tr -d '\r' || true
}

# ----------------------------- prerequisites ---------------------------------
check_host() {
  log "Checking host tools"
  if [ "$(uname -s)" = "Darwin" ]; then
    if [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = "1" ]; then
      ok "Apple silicon Mac"
      [ "$(uname -m)" = "x86_64" ] && warn "this shell runs under Rosetta (x86_64); prefer an arm64 shell and arm64 Homebrew (/opt/homebrew)"
    fi
  else
    warn "not macOS ($(uname -s)); continuing, the script is portable but tuned for macOS"
  fi
  ensure_tool kubectl kubectl
  ensure_tool helm helm
  ok "$(kubectl version --client 2>/dev/null | head -1)"
  ok "helm $(helm version --short 2>/dev/null)"
  if $CREATE_CLUSTER || $REGISTRY || [ "$CMD" = "push-image" ]; then
    if [ "$(uname -s)" = "Darwin" ]; then
      local mv; mv=$(sw_vers -productVersion 2>/dev/null | cut -d. -f1)
      [ "${mv:-0}" -ge 26 ] || warn "macOS ${mv:-?}: container clusters and vmnet networks need macOS 26+"
    fi
    have container || die "Apple's container CLI not found. Install the signed package from https://github.com/apple/container/releases"
    local cv; cv=$(container --version 2>/dev/null | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
    if $CREATE_CLUSTER && ! version_ge "${cv:-0}" "$MIN_CONTAINER_VERSION"; then
      die "container ${cv:-?} is too old for 'container cluster'; need >= ${MIN_CONTAINER_VERSION}"
    fi
    if ! container system status >/dev/null 2>&1; then
      log "Starting the container system service"
      run container system start
    fi
    ok "apple/container ${cv:-?} (system service running)"
    local mem_gb; mem_gb=$(( $(sysctl -n hw.memsize 2>/dev/null || echo 0) / 1024 / 1024 / 1024 ))
    if [ "$mem_gb" -gt 0 ] && [ "$mem_gb" -lt 24 ]; then
      warn "${mem_gb} GiB RAM on this Mac: a ${NODE_MEMORY} node plus Ollama models is tight; consider --memory 10g and a small model"
    fi
  fi
}

# ----------------------------- Apple container cluster -----------------------
create_cluster() {
  log "Creating Apple container cluster '${CLUSTER_NAME}' (${NODE_IMAGE}, CNI ${CNI})"
  local m; m=$(node_image_minor)
  if [ -n "$m" ] && [ "$m" -lt 37 ]; then
    die "'container cluster' has no way to set feature gates or --runtime-config, so pod certificates and ClusterTrustBundles need a node image >= v1.37 (got ${NODE_IMAGE})"
  fi
  if container cluster list -q 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
    ok "cluster already exists; reusing it"
  else
    mkdir -p "$STATE_DIR"
    set -- --name "$CLUSTER_NAME" --node-image "$NODE_IMAGE" --cpus "$NODE_CPUS" --memory "$NODE_MEMORY"
    [ "$WORKERS" -gt 0 ] && set -- "$@" --workers "count=${WORKERS},cpus=${WORKER_CPUS},memory=${WORKER_MEMORY}"
    $SHARED_IMAGE_STORE && set -- "$@" --shared-image-store
    if [ "$CNI" = "cilium" ]; then
      # apple/container's documented Cilium setup: plain manifest, Kubernetes IPAM so the
      # pod CIDR doesn't collide with the default 10.0.0.0/8 cluster-pool.
      local cni_file="$STATE_DIR/cilium-${CILIUM_VERSION}.yaml"
      run helm repo add cilium https://helm.cilium.io >/dev/null 2>&1 || true
      run helm repo update cilium >/dev/null
      if $DRY_RUN; then echo "  [dry-run] helm template cilium cilium/cilium --version ${CILIUM_VERSION} --set ipam.mode=kubernetes > ${cni_file}"
      else
        helm template cilium cilium/cilium --version "$CILIUM_VERSION" --namespace kube-system \
          --set ipam.mode=kubernetes > "$cni_file"
      fi
      set -- "$@" --cni "$cni_file"
    fi
    run container cluster create "$@"
  fi
  run container cluster write-config --name "$CLUSTER_NAME" >/dev/null
  if ! $DRY_RUN; then
    local ctx; ctx=$(kubectl config get-contexts -o name | grep -x "$CLUSTER_NAME" || kubectl config get-contexts -o name | grep -- "$CLUSTER_NAME" | head -1)
    [ -n "$ctx" ] || die "cluster created, but no kubecontext named like '${CLUSTER_NAME}' was found"
    kubectl config use-context "$ctx" >/dev/null
    kubectl wait --for=condition=Ready nodes --all --timeout=5m >/dev/null && ok "nodes Ready (context ${ctx})"
  fi
}

# ----------------------------- local registry --------------------------------
setup_registry() {
  log "Local registry ${REGISTRY_NAME} on localhost:${REGISTRY_PORT}"
  if container inspect "$REGISTRY_NAME" >/dev/null 2>&1; then
    run container start "$REGISTRY_NAME" >/dev/null 2>&1 || true
  else
    run container run -d --name "$REGISTRY_NAME" -p "127.0.0.1:${REGISTRY_PORT}:5000" "$REGISTRY_IMAGE" >/dev/null
  fi
  local reg_ip=""
  $DRY_RUN || reg_ip=$(container inspect "$REGISTRY_NAME" 2>/dev/null | json_ipv4 address)
  $DRY_RUN && reg_ip="192.168.64.10"
  [ -n "$reg_ip" ] || { warn "could not read the registry container's IP; nodes can't be wired to it"; return 0; }
  ok "registry running at ${reg_ip}:5000 (push from the Mac to localhost:${REGISTRY_PORT})"

  # Nodes are VMs the `container` CLI hides, so a small DaemonSet writes containerd
  # hosts.toml files on every node: localhost:5001/* and <ip>:5000/* pull over plain
  # HTTP from the registry container. Node images set config_path=/etc/containerd/certs.d.
  kapply <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: local-registry-hosts
  namespace: kube-system
data:
  hosts.toml: |
    server = "http://${reg_ip}:5000"
    [host."http://${reg_ip}:5000"]
      capabilities = ["pull", "resolve"]
---
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: local-registry-hosts
  namespace: kube-system
  labels: {app.kubernetes.io/part-of: kagent-local}
spec:
  selector: {matchLabels: {app: local-registry-hosts}}
  template:
    metadata:
      labels: {app: local-registry-hosts}
      annotations: {kagent-local/registry-ip: "${reg_ip}"}
    spec:
      tolerations: [{operator: Exists}]
      containers:
      - name: write-hosts-toml
        image: alpine:3.22
        command: ["sh", "-c"]
        args:
        - |
          for d in "localhost:${REGISTRY_PORT}" "${reg_ip}:5000" "${REGISTRY_NAME}:5000"; do
            mkdir -p "/certs.d/\$d" && cp /cfg/hosts.toml "/certs.d/\$d/hosts.toml"
          done
          echo "wrote hosts.toml for localhost:${REGISTRY_PORT} -> ${reg_ip}:5000"
          while true; do sleep 3600; done
        resources:
          requests: {cpu: 5m, memory: 8Mi}
          limits: {memory: 32Mi}
        volumeMounts:
        - {name: certs, mountPath: /certs.d}
        - {name: cfg, mountPath: /cfg}
      volumes:
      - name: certs
        hostPath: {path: /etc/containerd/certs.d, type: DirectoryOrCreate}
      - name: cfg
        configMap: {name: local-registry-hosts}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: local-registry-hosting
  namespace: kube-public
data:
  localRegistryHosting.v1: |
    host: "localhost:${REGISTRY_PORT}"
    hostFromContainerRuntime: "${reg_ip}:5000"
    hostFromClusterNetwork: "${reg_ip}:5000"
    help: "https://github.com/apple/container/blob/main/docs/cluster.md"
EOF
  $DRY_RUN || kubectl -n kube-system rollout status ds/local-registry-hosts --timeout=3m >/dev/null && ok "every node pulls localhost:${REGISTRY_PORT}/* from ${reg_ip}:5000"
  is_apple_cluster && $SHARED_IMAGE_STORE && ok "tip: with --shared-image-store, images in 'container image list' work in pods without a push"
  return 0
}

push_image() {
  local src="$1" path="$1" first
  # Drop a leading registry host (ghcr.io/..., localhost:5000/...) but keep docker hub org/name.
  first="${src%%/*}"
  case "$src" in */*) case "$first" in *.*|*:*|localhost) path="${src#*/}";; esac;; esac
  local dst="localhost:${REGISTRY_PORT}/${path}" archs
  detect_target_arch
  have container || die "push-image needs Apple's container CLI"
  if container image inspect "$src" >/dev/null 2>&1; then
    archs=$(container image inspect "$src" 2>/dev/null | tr -d ' \n' | grep -o '"architecture":"[^"]*"' | cut -d'"' -f4 | sort -u | tr '\n' ' ')
    case " $archs " in
      *" ${TARGET_ARCH} "*|"  ") ;;
      *) die "${src} is ${archs% } locally; the cluster runs ${TARGET_ARCH}. Rebuild: container build --arch ${TARGET_ARCH} -t ${src} .";;
    esac
  else
    archs=$(image_archs "$src")
    case " $archs " in
      *" ${TARGET_ARCH} "*|*" ? "*) ;;
      *) die "${src} has no linux/${TARGET_ARCH} variant (has: ${archs% })";;
    esac
    run container image pull --platform "linux/${TARGET_ARCH}" "$src"
  fi
  run container image tag "$src" "$dst"
  run container image push --scheme http --platform "linux/${TARGET_ARCH}" "$dst"
  ok "pushed linux/${TARGET_ARCH}. Use image: ${dst}"
}

# ----------------------------- preflight -------------------------------------
PRE_FAIL=0
preflight() {
  log "Preflight on context '$(kubectl config current-context 2>/dev/null || echo none)'"
  kubectl version -o json >/dev/null 2>&1 || die "cannot reach the cluster of the current kubecontext (use --create-cluster to make one)"
  local sv minor
  sv=$(kubectl version -o json | grep -A8 '"serverVersion"' | grep -m1 gitVersion | sed 's/.*: "\(.*\)".*/\1/')
  minor=$(printf '%s' "$sv" | cut -d. -f2 | sed 's/[^0-9].*//')
  if [ "${minor:-0}" -ge 37 ]; then ok "Kubernetes $sv (>= 1.37: pod certificates and ClusterTrustBundles are GA)"
  elif [ "${minor:-0}" -ge 35 ]; then warn "Kubernetes $sv: kagent 1.0 documents 1.37+; 1.35/1.36 only work with the gates + runtime-config enabled"
  else bad "Kubernetes $sv is too old for Agent Substrate 1.0 (needs 1.37+)"; PRE_FAIL=1; fi

  local res
  res=$(kubectl api-resources --api-group=certificates.k8s.io -o name 2>/dev/null || true)
  if printf '%s\n' "$res" | grep -q '^podcertificaterequests'; then ok "API served: podcertificaterequests.certificates.k8s.io ($(cert_api_version podcertificaterequests))"
  else bad "API missing: podcertificaterequests (kube-apiserver needs --feature-gates=PodCertificateRequest=true and --runtime-config=certificates.k8s.io/v1beta1/podcertificaterequests=true on < 1.37)"; PRE_FAIL=1; fi
  if printf '%s\n' "$res" | grep -q '^clustertrustbundles'; then ok "API served: clustertrustbundles.certificates.k8s.io ($(cert_api_version clustertrustbundles))"
  else bad "API missing: clustertrustbundles (kube-apiserver needs --feature-gates=ClusterTrustBundle=true and --runtime-config=certificates.k8s.io/v1beta1/clustertrustbundles=true on < 1.37)"; PRE_FAIL=1; fi

  # Feature gates as reported by the API server (needs RBAC for /metrics; skipped if denied)
  local metrics g line
  metrics=$(kubectl get --raw /metrics 2>/dev/null | grep '^kubernetes_feature_enabled' || true)
  if [ -n "$metrics" ]; then
    for g in PodCertificateRequest ClusterTrustBundle ClusterTrustBundleProjection; do
      line=$(printf '%s\n' "$metrics" | grep "name=\"$g\"" | head -1 || true)
      if [ -z "$line" ]; then
        if [ "${minor:-0}" -ge 37 ]; then ok "apiserver gate $g: not listed (GA)"; else warn "apiserver gate $g: not reported"; fi
      elif printf '%s' "$line" | grep -q ' 1$'; then ok "apiserver gate $g: enabled"
      else bad "apiserver gate $g: disabled"; PRE_FAIL=1; fi
    done
  else
    warn "could not read apiserver /metrics; skipping apiserver feature gate check"
  fi

  # Kubelet gates via the node configz endpoint
  local node cfg
  node=$(kubectl get nodes -o name 2>/dev/null | head -1 | sed 's#node/##')
  cfg=$(kubectl get --raw "/api/v1/nodes/${node}/proxy/configz" 2>/dev/null || true)
  if [ -n "$cfg" ]; then
    if [ "${minor:-0}" -ge 37 ]; then ok "kubelet on ${node}: projection gates GA in $sv"
    else
      for g in PodCertificateRequest ClusterTrustBundleProjection; do
        if printf '%s' "$cfg" | grep -q "\"$g\":true"; then ok "kubelet gate $g on ${node}: enabled"
        else bad "kubelet gate $g on ${node}: not enabled (add to kubelet featureGates on every node)"; PRE_FAIL=1; fi
      done
    fi
  else
    warn "could not read kubelet configz for ${node}; skipping kubelet gate check"
  fi

  # Local registry
  if kubectl -n kube-public get configmap local-registry-hosting >/dev/null 2>&1; then
    ok "local registry advertised: $(kubectl -n kube-public get cm local-registry-hosting -o jsonpath='{.data.localRegistryHosting\.v1}' | awk '/^host:/{print $2}')"
  elif [ "$CMD" != "preflight" ] && $REGISTRY; then
    warn "no local registry wired in yet; this run will add one"
  else
    warn "no local registry advertised (kube-public/local-registry-hosting). Sandbox images must come from a registry the nodes can pull"
  fi

  # Capacity
  local alloc
  alloc=$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" cpu="}{.status.allocatable.cpu}{" mem="}{.status.allocatable.memory}{"\n"}{end}' 2>/dev/null || true)
  printf '%s\n' "$alloc" | sed '/^$/d; s/^/  · /'

  # Other components already present
  kubectl get ns ate-system >/dev/null 2>&1 && ok "Agent Substrate namespace ate-system already exists (install will upgrade)"
  kubectl get crd certificates.cert-manager.io >/dev/null 2>&1 && ok "cert-manager already installed"
  kubectl get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1 && ok "Gateway API CRDs present"

  if [ "$PRE_FAIL" -ne 0 ]; then
    if [ "$CMD" = "preflight" ]; then return 1; fi
    if $FORCE; then warn "blocking problems found; continuing because of --force (Substrate pods will fail to get certificates)"
    elif $INSTALL_KAGENT; then die "the cluster can't run Agent Substrate as is. Fix the items above, use --create-cluster (node image >= v1.37), or pass --force"
    else warn "blocking problems for Substrate found, but --skip-kagent is set; continuing"; fi
  fi
}

# ----------------------------- local LLM -------------------------------------
LLM_SVC_HOST="ollama.${LLM_NS}.svc.cluster.local"
LLM_SVC_PORT=11434

# The Mac as seen from the cluster: the gateway of the `container` default (vmnet)
# network that the node VMs sit on. There is no host.docker.internal here.
host_ip_for_cluster() {
  [ -n "$LLM_HOST_IP" ] && { echo "$LLM_HOST_IP"; return; }
  local ip="" nip
  if have container; then
    ip=$(container network inspect default 2>/dev/null | json_ipv4 gateway)
  fi
  if [ -z "$ip" ]; then  # fall back to <node subnet>.1
    nip=$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true)
    [ -n "$nip" ] && ip="${nip%.*}.1"
  fi
  echo "$ip"
}

install_llm_host() {
  log "Ollama on the Mac (model ${LLM_MODEL}, Metal GPU)"
  if ! have ollama; then
    if have brew && confirm "  Ollama is not installed. Install it with 'brew install ollama'?"; then run brew install ollama
    else die "install Ollama from https://ollama.com/download or rerun with -y"; fi
  fi
  local ip; ip=$(host_ip_for_cluster)
  [ -n "$ip" ] || die "could not find the container network gateway. Pass --llm-host-ip <IP> (see: container network inspect default)"
  ok "the cluster reaches this Mac at ${ip} (container network gateway)"
  # Bind Ollama to the container network's gateway address only, not every interface:
  # only the node VMs (and from them, only Agent Gateway) can reach it.
  local url="http://${ip}:${LLM_SVC_PORT}"
  if curl -fsS -m 3 "${url}/api/version" >/dev/null 2>&1; then
    ok "Ollama already answers on ${ip}:${LLM_SVC_PORT}"
  elif curl -fsS -m 3 "http://127.0.0.1:${LLM_SVC_PORT}/api/version" >/dev/null 2>&1; then
    die "Ollama is running but only on 127.0.0.1, which the cluster VMs can't reach. Quit it, then either rerun this script (it starts 'ollama serve' on ${ip}) or for the Ollama app run: launchctl setenv OLLAMA_HOST ${ip}:${LLM_SVC_PORT} and reopen it"
  else
    mkdir -p "$STATE_DIR"
    log "Starting 'ollama serve' on ${ip}:${LLM_SVC_PORT} (log: $STATE_DIR/ollama.log)"
    if ! $DRY_RUN; then
      OLLAMA_HOST="${ip}:${LLM_SVC_PORT}" OLLAMA_KEEP_ALIVE="${OLLAMA_KEEP_ALIVE:-30m}" nohup ollama serve >"$STATE_DIR/ollama.log" 2>&1 &
      local i=0; until curl -fsS "${url}/api/version" >/dev/null 2>&1; do i=$((i+1)); [ $i -gt 30 ] && die "ollama did not start on ${ip}; see $STATE_DIR/ollama.log"; sleep 1; done
    fi
    ok "macOS may ask once to allow incoming connections for ollama; allow it"
  fi
  run env OLLAMA_HOST="${ip}:${LLM_SVC_PORT}" ollama pull "$LLM_MODEL"

  kubectl create namespace "$LLM_NS" --dry-run=client -o yaml | kapply >/dev/null
  # Selector-less headless Service + EndpointSlice pointing at the host,
  # so everything in the cluster uses ollama.ollama.svc.cluster.local.
  kapply <<EOF
apiVersion: v1
kind: Service
metadata:
  name: ollama
  namespace: ${LLM_NS}
  labels: {app.kubernetes.io/part-of: kagent-local, kagent-local/llm-mode: host}
spec:
  clusterIP: None
  ports:
  - name: http
    port: ${LLM_SVC_PORT}
    targetPort: ${LLM_SVC_PORT}
    protocol: TCP
---
apiVersion: discovery.k8s.io/v1
kind: EndpointSlice
metadata:
  name: ollama-host
  namespace: ${LLM_NS}
  labels:
    kubernetes.io/service-name: ollama
    endpointslice.kubernetes.io/managed-by: kagent-local
addressType: IPv4
endpoints:
- addresses: ["${ip}"]
ports:
- name: http
  port: ${LLM_SVC_PORT}
  protocol: TCP
EOF
}

install_llm_cluster() {
  log "Ollama in the cluster (namespace ${LLM_NS}, model ${LLM_MODEL}, CPU only)"
  kubectl create namespace "$LLM_NS" --dry-run=client -o yaml | kapply >/dev/null
  kapply <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ollama-models
  namespace: ${LLM_NS}
spec:
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: ${LLM_PVC_SIZE}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ollama
  namespace: ${LLM_NS}
  labels: {app: ollama, app.kubernetes.io/part-of: kagent-local}
spec:
  replicas: 1
  strategy: {type: Recreate}
  selector:
    matchLabels: {app: ollama}
  template:
    metadata:
      labels: {app: ollama}
    spec:
      containers:
      - name: ollama
        image: ${OLLAMA_IMAGE}
        env:
        - {name: OLLAMA_HOST, value: "0.0.0.0:${LLM_SVC_PORT}"}
        - {name: OLLAMA_KEEP_ALIVE, value: "30m"}
        ports:
        - {name: http, containerPort: ${LLM_SVC_PORT}}
        readinessProbe:
          httpGet: {path: /api/version, port: http}
          periodSeconds: 5
        resources:
          requests: {cpu: "1", memory: 4Gi}
        volumeMounts:
        - {name: models, mountPath: /root/.ollama}
      volumes:
      - name: models
        persistentVolumeClaim: {claimName: ollama-models}
---
apiVersion: v1
kind: Service
metadata:
  name: ollama
  namespace: ${LLM_NS}
spec:
  selector: {app: ollama}
  ports:
  - {name: http, port: ${LLM_SVC_PORT}, targetPort: http}
EOF
  run kubectl -n "$LLM_NS" rollout status deploy/ollama --timeout=10m
  log "Pulling ${LLM_MODEL} inside the pod (first time can take a while)"
  run kubectl -n "$LLM_NS" exec deploy/ollama -- ollama pull "$LLM_MODEL"
}

verify_llm() {
  $DRY_RUN && return 0
  log "Checking Ollama from the Agent Gateway namespace"
  local out
  out=$(probe "$AGW_NS" "curl -fsS -m 10 http://${LLM_SVC_HOST}:${LLM_SVC_PORT}/v1/models")
  if printf '%s' "$out" | grep -q "\"${LLM_MODEL}\""; then ok "${LLM_MODEL} reachable from ${AGW_NS}"
  else warn "could not confirm ${LLM_MODEL} at http://${LLM_SVC_HOST}:${LLM_SVC_PORT}/v1 (got: ${out:-nothing}). Check Ollama binds 0.0.0.0 and the macOS firewall"; fi
}

# ----------------------------- Agent Gateway ---------------------------------
AGW_URL="http://agentgateway-proxy.${AGW_NS}.svc.cluster.local/v1"

install_agentgateway() {
  log "Agent Gateway ${AGW_VERSION} (Gateway API v${GWAPI_VERSION})"
  run kubectl apply --server-side --force-conflicts -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/v${GWAPI_VERSION}/standard-install.yaml" >/dev/null
  ok "Gateway API CRDs"
  run helm upgrade -i agentgateway-crds oci://cr.agentgateway.dev/charts/agentgateway-crds \
    --create-namespace --namespace "$AGW_NS" --version "$AGW_VERSION" --wait
  run helm upgrade -i agentgateway oci://cr.agentgateway.dev/charts/agentgateway \
    --namespace "$AGW_NS" --version "$AGW_VERSION" --wait
  kapply <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: agentgateway-proxy
  namespace: ${AGW_NS}
spec:
  gatewayClassName: agentgateway
  listeners:
  - name: http
    port: 80
    protocol: HTTP
    allowedRoutes:
      namespaces:
        from: All
EOF
  gateway_model_route
  $DRY_RUN && return 0
  if kubectl -n "$AGW_NS" wait gateway/agentgateway-proxy --for=condition=Programmed --timeout=3m >/dev/null 2>&1; then
    ok "gateway agentgateway-proxy programmed"
  else
    warn "gateway not Programmed yet; check: kubectl -n ${AGW_NS} describe gateway agentgateway-proxy"
  fi
}

# The one model route: /v1/* on agentgateway-proxy -> AgentgatewayBackend "models".
# kagent always speaks OpenAI chat completions to the gateway; agentgateway forwards
# to Ollama's OpenAI-compatible API or to OpenAI / Anthropic (translating for Anthropic).
gateway_model_route() {
  local provider_yaml auth_yaml="" key="" keyvar secret
  case "$PROVIDER" in
    local)
      provider_yaml="      openai:
        model: \"${MODEL}\"
      host: ${LLM_SVC_HOST}
      port: ${LLM_SVC_PORT}
      path: /v1/chat/completions";;
    openai|anthropic)
      if [ "$PROVIDER" = "openai" ]; then keyvar=OPENAI_API_KEY; key="${OPENAI_API_KEY:-}"
      else keyvar=ANTHROPIC_API_KEY; key="${ANTHROPIC_API_KEY:-}"; fi
      secret="${PROVIDER}-secret"
      [ -n "$key" ] || die "export ${keyvar} first (or use --llm host|cluster for a local model)"
      if $DRY_RUN; then echo "  [dry-run] secret ${AGW_NS}/${secret} (Authorization: \$${keyvar})"
      else
        kubectl create secret generic "$secret" -n "$AGW_NS" --from-literal=Authorization="$key" \
          --dry-run=client -o yaml | kubectl apply -f - >/dev/null
      fi
      provider_yaml="      ${PROVIDER}:
        model: \"${MODEL}\""
      auth_yaml="  policies:
    auth:
      secretRef:
        name: ${secret}";;
  esac
  kapply <<EOF
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayBackend
metadata:
  name: models
  namespace: ${AGW_NS}
  labels: {app.kubernetes.io/part-of: kagent-local}
spec:
  ai:
    provider:
${provider_yaml}
${auth_yaml}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: models
  namespace: ${AGW_NS}
spec:
  parentRefs:
  - name: agentgateway-proxy
    namespace: ${AGW_NS}
  rules:
  - matches:
    - path: {type: PathPrefix, value: /v1}
    backendRefs:
    - name: models
      namespace: ${AGW_NS}
      group: agentgateway.dev
      kind: AgentgatewayBackend
EOF
  ok "route ${AGW_URL}/chat/completions -> ${PROVIDER} model ${MODEL}"
  if $TRACING; then gateway_tracing; fi
}

# ----------------------------- tracing ---------------------------------------
# Jaeger v2 all-in-one (in-memory) behind an OpenTelemetry Collector. Chosen over
# Tempo + Grafana because it is one small pod with its own UI, takes OTLP natively, is
# multi-arch, and is what kagent's tracing docs use. Swap the collector exporter for
# Tempo if you later want Grafana with metrics and logs too.
install_tracing() {
  log "Tracing: OpenTelemetry Collector + Jaeger (namespace ${TEL_NS})"
  kubectl create namespace "$TEL_NS" --dry-run=client -o yaml | kapply >/dev/null
  kapply <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: jaeger
  namespace: ${TEL_NS}
  labels: {app: jaeger, app.kubernetes.io/part-of: kagent-local}
spec:
  replicas: 1
  selector: {matchLabels: {app: jaeger}}
  template:
    metadata: {labels: {app: jaeger}}
    spec:
      containers:
      - name: jaeger
        image: ${JAEGER_IMAGE}
        ports:
        - {name: ui, containerPort: 16686}
        - {name: otlp-grpc, containerPort: 4317}
        - {name: otlp-http, containerPort: 4318}
        resources:
          requests: {cpu: 100m, memory: 256Mi}
          limits: {memory: 1Gi}
---
apiVersion: v1
kind: Service
metadata:
  name: jaeger
  namespace: ${TEL_NS}
spec:
  selector: {app: jaeger}
  ports:
  - {name: ui, port: 16686, targetPort: ui}
  - {name: otlp-grpc, port: 4317, targetPort: otlp-grpc}
  - {name: otlp-http, port: 4318, targetPort: otlp-http}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: otel-collector
  namespace: ${TEL_NS}
data:
  config.yaml: |
    receivers:
      otlp:
        protocols:
          grpc: {endpoint: 0.0.0.0:4317}
          http: {endpoint: 0.0.0.0:4318}
    processors:
      batch: {}
      memory_limiter: {check_interval: 1s, limit_percentage: 80, spike_limit_percentage: 20}
    exporters:
      otlp/jaeger:
        endpoint: jaeger.${TEL_NS}.svc.cluster.local:4317
        tls: {insecure: true}
    extensions:
      health_check: {endpoint: 0.0.0.0:13133}
    service:
      extensions: [health_check]
      pipelines:
        traces:
          receivers: [otlp]
          processors: [memory_limiter, batch]
          exporters: [otlp/jaeger]
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: otel-collector
  namespace: ${TEL_NS}
  labels: {app: otel-collector, app.kubernetes.io/part-of: kagent-local}
spec:
  replicas: 1
  selector: {matchLabels: {app: otel-collector}}
  template:
    metadata: {labels: {app: otel-collector}}
    spec:
      containers:
      - name: otel-collector
        image: ${OTEL_COLLECTOR_IMAGE}
        args: ["--config=/conf/config.yaml"]
        ports:
        - {name: otlp-grpc, containerPort: 4317}
        - {name: otlp-http, containerPort: 4318}
        readinessProbe:
          httpGet: {path: /, port: 13133}
        resources:
          requests: {cpu: 100m, memory: 128Mi}
          limits: {memory: 512Mi}
        volumeMounts:
        - {name: conf, mountPath: /conf}
      volumes:
      - name: conf
        configMap: {name: otel-collector}
---
apiVersion: v1
kind: Service
metadata:
  name: otel-collector
  namespace: ${TEL_NS}
spec:
  selector: {app: otel-collector}
  ports:
  - {name: otlp-grpc, port: 4317, targetPort: otlp-grpc}
  - {name: otlp-http, port: 4318, targetPort: otlp-http}
EOF
  if ! $DRY_RUN; then
    kubectl -n "$TEL_NS" rollout status deploy/jaeger --timeout=5m >/dev/null && ok "jaeger ready"
    kubectl -n "$TEL_NS" rollout status deploy/otel-collector --timeout=5m >/dev/null && ok "otel-collector ready"
  fi
}

# Agent Gateway: trace every request on the proxy; it continues an incoming traceparent,
# so its spans (including the gen_ai/LLM call) join the agent's trace.
gateway_tracing() {
  kapply <<EOF
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayPolicy
metadata:
  name: tracing
  namespace: ${AGW_NS}
  labels: {app.kubernetes.io/part-of: kagent-local}
spec:
  targetRefs:
  - group: gateway.networking.k8s.io
    kind: Gateway
    name: agentgateway-proxy
  frontend:
    tracing:
      backendRef:
        name: otel-collector
        namespace: ${TEL_NS}
        port: 4317
      protocol: GRPC
      randomSampling: "true"
---
apiVersion: gateway.networking.k8s.io/v1beta1
kind: ReferenceGrant
metadata:
  name: agentgateway-tracing
  namespace: ${TEL_NS}
spec:
  from:
  - {group: agentgateway.dev, kind: AgentgatewayPolicy, namespace: ${AGW_NS}}
  to:
  - {group: "", kind: Service, name: otel-collector}
EOF
  ok "Agent Gateway exports spans to otel-collector.${TEL_NS}:4317"
}

# kagent Helm values for tracing (kagent >= 1.0 uses SDK-spec OTEL settings; they are
# rendered as OTEL_* env vars into every agent runtime, Substrate sandboxes included).
kagent_tracing_values() {
  cat <<EOF
otel:
  exporter:
    otlp:
      endpoint: ${OTEL_HTTP}
      protocol: http/protobuf
  traces:
    enabled: true
EOF
}

# ----------------------------- egress lockdown -------------------------------
# Which of the private ranges below holds this IPv4 address (empty if none)?
private_range_of() {
  local o
  case "$1" in
    10.*) echo 10.0.0.0/8;;
    192.168.*) echo 192.168.0.0/16;;
    172.*) o=$(echo "$1" | cut -d. -f2); if [ "$o" -ge 16 ] && [ "$o" -le 31 ]; then echo 172.16.0.0/12; fi;;
    100.*) o=$(echo "$1" | cut -d. -f2); if [ "$o" -ge 64 ] && [ "$o" -le 127 ]; then echo 100.64.0.0/10; fi;;
  esac
}

apply_egress_lockdown() {
  [ "$EGRESS_LOCKDOWN" = "on" ] || { warn "egress lockdown off: pods could bypass Agent Gateway"; return 0; }
  log "NetworkPolicies: models only through Agent Gateway"
  local host_ip="" host_range="" ns apis="" a cidr blocks=""
  [ "$LLM" = "host" ] && host_ip=$(kubectl -n "$LLM_NS" get endpointslice ollama-host -o jsonpath='{.endpoints[0].addresses[0]}' 2>/dev/null || true)
  if [ -z "$host_ip" ] && [ "$LLM" = "host" ]; then host_ip=$(host_ip_for_cluster); fi
  [ -n "$host_ip" ] && host_range=$(private_range_of "$host_ip")
  # API server endpoints must stay reachable (they can be public IPs on cloud clusters).
  for a in $(kubectl get endpointslices -n default -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[*].endpoints[*].addresses[*]}' 2>/dev/null); do
    apis="${apis}    - ipBlock: {cidr: ${a}/32}
"
  done
  # Private ranges cover pod, service and node networks (and LAN model servers);
  # the Mac running Ollama is carved out so only the gateway can reach it.
  for cidr in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10; do
    if [ "$cidr" = "$host_range" ]; then blocks="${blocks}    - ipBlock: {cidr: ${cidr}, except: [${host_ip}/32]}
"
    else blocks="${blocks}    - ipBlock: {cidr: ${cidr}}
"; fi
  done

  for ns in "$KAGENT_NS" ate-system; do
    if ! $DRY_RUN && ! kubectl get ns "$ns" >/dev/null 2>&1; then continue; fi
    kapply <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: models-via-agentgateway-only
  namespace: ${ns}
  labels: {app.kubernetes.io/part-of: kagent-local}
  annotations:
    kagent-local/purpose: "No direct internet or host-Ollama egress; reach models through ${AGW_URL}"
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
  - to:
    - namespaceSelector: {}      # any pod in the cluster (Agent Gateway, Postgres, Substrate, MCP servers)
${blocks}${apis}
EOF
    ok "${ns}: egress limited to in-cluster/private addresses${host_ip:+, Mac ${host_ip} excluded}"
  done

  if [ "$LLM" != "none" ]; then
    kapply <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: only-agentgateway
  namespace: ${LLM_NS}
  labels: {app.kubernetes.io/part-of: kagent-local}
spec:
  podSelector: {}
  policyTypes: [Ingress]
  ingress:
  - from:
    - namespaceSelector:
        matchLabels: {kubernetes.io/metadata.name: ${AGW_NS}}
EOF
    ok "${LLM_NS}: Ollama accepts traffic only from ${AGW_NS}"
  fi
  if ! $DRY_RUN && ! kubectl -n kube-system get ds cilium >/dev/null 2>&1; then
    warn "no Cilium found: the bundled kindnet may not enforce NetworkPolicy. './install.sh verify' shows"
    warn "whether direct paths are really blocked; if not, recreate the cluster with --cni cilium"
  fi
}

# ----------------------------- cert-manager / PKI ----------------------------
install_cert_manager() {
  log "cert-manager ${CERT_MANAGER_VERSION}"
  run helm upgrade -i cert-manager oci://quay.io/jetstack/charts/cert-manager \
    --namespace cert-manager --create-namespace --version "$CERT_MANAGER_VERSION" \
    --set crds.enabled=true --wait
  if $TRUST_MANAGER; then
    log "trust-manager ${TRUST_MANAGER_VERSION}"
    run helm upgrade -i trust-manager oci://quay.io/jetstack/charts/trust-manager \
      --namespace cert-manager --version "$TRUST_MANAGER_VERSION" --wait
  fi
}

ctb_api_version() {
  local v
  v=$(cert_api_version clustertrustbundles)
  echo "${v:-certificates.k8s.io/v1}"
}

install_pki_cert_manager() {
  log "Local PKI: cert-manager root CA -> intermediate CA chain"
  kapply <<'EOF'
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: selfsigned-bootstrap
spec:
  selfSigned: {}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: local-root-ca
  namespace: cert-manager
spec:
  isCA: true
  commonName: kagent-local Root CA
  subject: {organizations: [kagent-local]}
  secretName: local-root-ca
  duration: 87600h        # 10y
  renewBefore: 720h
  privateKey: {algorithm: ECDSA, size: 384, rotationPolicy: Never}
  issuerRef: {name: selfsigned-bootstrap, kind: ClusterIssuer, group: cert-manager.io}
---
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: local-root-ca
spec:
  ca: {secretName: local-root-ca}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: local-intermediate-ca
  namespace: cert-manager
spec:
  isCA: true
  commonName: kagent-local Intermediate CA 1
  subject: {organizations: [kagent-local]}
  secretName: local-intermediate-ca
  duration: 43800h        # 5y
  renewBefore: 720h
  privateKey: {algorithm: ECDSA, size: 256}
  usages: [cert sign, crl sign, digital signature]
  issuerRef: {name: local-root-ca, kind: ClusterIssuer, group: cert-manager.io}
---
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: local-intermediate-ca
spec:
  ca: {secretName: local-intermediate-ca}
EOF
  $DRY_RUN || kubectl -n cert-manager wait certificate/local-root-ca certificate/local-intermediate-ca --for=condition=Ready --timeout=2m >/dev/null
  ok "ClusterIssuers: local-root-ca (signs more intermediates), local-intermediate-ca (signs leaf certs)"

  # Publish the root as a ClusterTrustBundle so pods can mount it with a
  # clusterTrustBundle projected volume (name: kagent-local-root-ca).
  if ! $DRY_RUN; then
    local pem ver
    pem=$(kubectl -n cert-manager get secret local-root-ca -o jsonpath='{.data.ca\.crt}' | base64 --decode)
    ver=$(ctb_api_version)
    { printf 'apiVersion: %s\nkind: ClusterTrustBundle\nmetadata:\n  name: kagent-local-root-ca\nspec:\n  trustBundle: |\n' "$ver"
      printf '%s\n' "$pem" | sed 's/^/    /'; } | kubectl apply -f - >/dev/null
    ok "ClusterTrustBundle kagent-local-root-ca (${ver})"
  fi
  if $TRUST_MANAGER; then
    kapply <<'EOF'
apiVersion: trust.cert-manager.io/v1alpha1
kind: Bundle
metadata:
  name: kagent-local-root-ca
spec:
  sources:
  - useDefaultCAs: false
  - secret: {name: local-root-ca, key: ca.crt}
  target:
    configMap: {key: ca.crt}
    namespaceSelector:
      matchExpressions:
      - {key: kubernetes.io/metadata.name, operator: Exists}
EOF
    ok "trust-manager Bundle: ConfigMap kagent-local-root-ca (key ca.crt) in every namespace"
  fi
}

install_pki_step_ca() {
  log "Local PKI: smallstep step-ca"
  if $DRY_RUN; then
    echo "  [dry-run] step ca init --helm ... > $STATE_DIR/step-ca/values.yaml"
    echo "  [dry-run] helm upgrade -i step-certificates smallstep/step-certificates -n step-ca --create-namespace -f values.yaml"
    return 0
  fi
  ensure_tool step step
  mkdir -p "$STATE_DIR/step-ca"
  local values="$STATE_DIR/step-ca/values.yaml" pw="$STATE_DIR/step-ca/password.txt"
  if [ ! -s "$values" ]; then
    [ -s "$pw" ] || { LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 32 > "$pw"; chmod 600 "$pw"; }
    # step ca init creates a root + an intermediate; --helm renders chart values.
    run env STEPPATH="$STATE_DIR/step-ca/home" step ca init --helm --deployment-type standalone \
      --name "kagent-local" --dns "step-certificates.step-ca.svc.cluster.local" --dns localhost \
      --address ":9000" --provisioner admin --password-file "$pw" --provisioner-password-file "$pw" \
      > "$values"
    chmod 600 "$values"
  fi
  run helm repo add smallstep https://smallstep.github.io/helm-charts >/dev/null 2>&1 || true
  run helm repo update smallstep >/dev/null
  local verflag=""; [ -n "$STEP_CA_CHART_VERSION" ] && verflag="--version $STEP_CA_CHART_VERSION"
  # shellcheck disable=SC2086
  run helm upgrade -i step-certificates smallstep/step-certificates -n step-ca --create-namespace \
    -f "$values" --set inject.secrets.ca_password="$(base64 < "$pw" | tr -d '\n')" \
    --set inject.secrets.provisioner_password="$(base64 < "$pw" | tr -d '\n')" $verflag --wait
  ok "step-ca at https://step-certificates.step-ca.svc.cluster.local (values + password in $STATE_DIR/step-ca)"
}

# ----------------------------- kagent + Substrate ----------------------------
ensure_kagent_cli() {
  local want="$KAGENT_VERSION" have_v=""
  if have kagent; then have_v=$(kagent version 2>/dev/null | grep -Eo 'v?[0-9]+\.[0-9]+\.[0-9]+[^ "]*' | head -1 || true); fi
  if [ "${have_v#v}" != "$want" ]; then
    log "Installing kagent CLI v${want}"
    if $DRY_RUN; then echo "  [dry-run] curl -sL https://kagent.dev/install | bash -s -- --version v${want}"
    else curl -fsSL https://kagent.dev/install | bash -s -- --version "v${want}"; fi
  fi
  ok "kagent CLI $(kagent version 2>/dev/null | head -1 || echo "v$want")"
}

install_kagent() {
  ensure_kagent_cli
  log "kagent ${KAGENT_VERSION} + Agent Substrate (via 'kagent install')"
  mkdir -p "$STATE_DIR"
  local cfg_flag="" cfg="$STATE_DIR/kagent-config.yaml" files=""
  if $TRACING; then
    kagent_tracing_values > "$STATE_DIR/kagent-tracing-values.yaml"
    files="\"$STATE_DIR/kagent-tracing-values.yaml\""
  fi
  if [ -n "$KAGENT_VALUES" ]; then   # last file wins, so the user's values go last
    [ -f "$KAGENT_VALUES" ] || die "--kagent-values file not found: $KAGENT_VALUES"
    files="${files:+$files, }\"$(cd "$(dirname "$KAGENT_VALUES")" && pwd)/$(basename "$KAGENT_VALUES")\""
  fi
  if [ -n "$files" ]; then
    printf 'install:\n  kagent:\n    valuesFiles: [%s]\n' "$files" > "$cfg"
    cfg_flag="--config $cfg"
  fi

  # kagent is installed with its OpenAI-compatible provider and a placeholder key; the
  # real provider key (if any) only lives in Agent Gateway. default-model-config is then
  # pointed at the gateway in configure_kagent_model.
  # shellcheck disable=SC2086
  if $DRY_RUN; then echo "  [dry-run] OPENAI_API_KEY=<placeholder> kagent $cfg_flag install"
  else OPENAI_API_KEY="$GATEWAY_CLIENT_KEY" kagent $cfg_flag install; fi

  if ! $DRY_RUN; then
    kubectl -n "$KAGENT_NS" rollout status deploy/kagent-controller --timeout=12m >/dev/null && ok "kagent-controller ready"
    kubectl get pods -n ate-system --no-headers 2>/dev/null | awk '{print "  · ate-system/"$1" "$3}'
  fi
}

configure_kagent_model() {
  log "kagent ModelConfigs -> Agent Gateway ${AGW_URL} (${PROVIDER}: ${MODEL})"
  kubectl create secret generic agentgateway-client-key -n "$KAGENT_NS" --from-literal=API_KEY="$GATEWAY_CLIENT_KEY" \
    --dry-run=client -o yaml | kapply >/dev/null
  kapply <<EOF
apiVersion: kagent.dev/v1alpha2
kind: ModelConfig
metadata:
  name: agentgateway-model
  namespace: ${KAGENT_NS}
  labels: {app.kubernetes.io/part-of: kagent-local}
spec:
  provider: OpenAI
  model: "${MODEL}"
  apiKeySecret: agentgateway-client-key
  apiKeySecretKey: API_KEY
  openAI:
    baseUrl: "${AGW_URL}"
EOF
  # Point the built-in default at the gateway too, so bundled and new agents never call a
  # provider directly. A later 'kagent install' / helm upgrade resets it: rerun this script.
  if $DRY_RUN; then echo "  [dry-run] patch modelconfig/default-model-config -> ${AGW_URL}"
  elif kubectl -n "$KAGENT_NS" get modelconfig default-model-config >/dev/null 2>&1; then
    kubectl -n "$KAGENT_NS" patch modelconfig default-model-config --type merge -p \
      "{\"spec\":{\"provider\":\"OpenAI\",\"model\":\"${MODEL}\",\"apiKeySecret\":\"agentgateway-client-key\",\"apiKeySecretKey\":\"API_KEY\",\"openAI\":{\"baseUrl\":\"${AGW_URL}\"}}}" >/dev/null
    ok "default-model-config -> Agent Gateway"
  fi
  # Report (don't change) any other ModelConfig that bypasses the gateway.
  if ! $DRY_RUN; then
    kubectl get modelconfigs -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{" "}{.spec.provider}{" "}{.spec.openAI.baseUrl}{"\n"}{end}' 2>/dev/null \
      | while read -r name prov url; do
          case "$url" in "$AGW_URL"*) ;; *) warn "ModelConfig ${name} (${prov}) does not use Agent Gateway${url:+ (${url})}";; esac
        done
  fi
}

# ----------------------------- verify ----------------------------------------
verify_model_path() {
  log "Model path checks (Agent Gateway must work; direct paths must be blocked)"
  local ns code body fails=0 host_ip
  [ -n "$MODEL" ] || MODEL=$(kubectl -n "$KAGENT_NS" get modelconfig agentgateway-model -o jsonpath='{.spec.model}' 2>/dev/null || true)
  body="{\\\"model\\\":\\\"${MODEL}\\\",\\\"max_tokens\\\":5,\\\"messages\\\":[{\\\"role\\\":\\\"user\\\",\\\"content\\\":\\\"Reply with OK\\\"}]}"
  host_ip=$(kubectl -n "$LLM_NS" get endpointslice ollama-host -o jsonpath='{.endpoints[0].addresses[0]}' 2>/dev/null || true)
  # ate-system is where Substrate's egress gateway sends sandbox traffic from; kagent is
  # where non-sandboxed agents run.
  for ns in ate-system "$KAGENT_NS"; do
    kubectl get ns "$ns" >/dev/null 2>&1 || continue
    code=$(probe "$ns" "curl -s -o /dev/null -w '%{http_code}' -m 120 -H 'Content-Type: application/json' -H 'Authorization: Bearer ${GATEWAY_CLIENT_KEY}' -d \"${body}\" ${AGW_URL}/chat/completions")
    if [ "$code" = "200" ]; then ok "${ns} -> Agent Gateway -> ${MODEL}: HTTP 200"
    else bad "${ns} -> Agent Gateway: HTTP ${code:-no answer}"; fails=1; fi

    code=$(probe "$ns" "curl -s -o /dev/null -w '%{http_code}' -m 5 http://${LLM_SVC_HOST}:${LLM_SVC_PORT}/api/version")
    if kubectl get ns "$LLM_NS" >/dev/null 2>&1; then
      case "$code" in 000|"") ok "${ns} -> Ollama service directly: blocked";; *) bad "${ns} -> Ollama service directly: HTTP ${code} (should be blocked)"; fails=1;; esac
    fi
    if [ -n "$host_ip" ]; then
      code=$(probe "$ns" "curl -s -o /dev/null -w '%{http_code}' -m 5 http://${host_ip}:${LLM_SVC_PORT}/api/version")
      case "$code" in 000|"") ok "${ns} -> Mac ${host_ip}:${LLM_SVC_PORT} directly: blocked";; *) bad "${ns} -> Mac ${host_ip}:${LLM_SVC_PORT} directly: HTTP ${code} (should be blocked)"; fails=1;; esac
    fi
    code=$(probe "$ns" "curl -s -o /dev/null -w '%{http_code}' -m 5 https://api.openai.com/v1/models")
    case "$code" in 000|"") ok "${ns} -> api.openai.com directly: blocked";; *) bad "${ns} -> api.openai.com directly: HTTP ${code} (should be blocked)"; fails=1;; esac
  done

  # Substrate's egress gateway is default-deny; kagent derives an allow rule from each
  # ModelConfig endpoint. Look for recent denials of the gateway host.
  local eg
  eg=$(kubectl get pods -n ate-system --no-headers 2>/dev/null | awk '/atenet-egress/{print $1}' | head -1)
  if [ -n "$eg" ]; then
    if kubectl logs -n ate-system "$eg" --since=30m 2>/dev/null | grep -i 'den' | grep -q 'agentgateway-proxy'; then
      bad "Substrate egress denied requests to agentgateway-proxy in the last 30m: sandboxed agents can't reach the model"
      warn "check the agent's ModelConfig points at ${AGW_URL}, or grant it: kubectl ate create egress-policy ... (http rule for agentgateway-proxy.${AGW_NS}.svc.cluster.local:80)"
      fails=1
    else ok "no Substrate egress denials for agentgateway-proxy in the last 30m"; fi
  fi
  if kubectl get sandboxagents -A >/dev/null 2>&1; then
    kubectl get sandboxagents -A 2>/dev/null | sed 's/^/  · /'
  fi
  if kubectl -n "$TEL_NS" get svc jaeger >/dev/null 2>&1; then verify_traces || fails=1; fi
  [ "$fails" -eq 0 ] && ok "model traffic goes only through Agent Gateway"
  return "$fails"
}

# Look in Jaeger for a trace that spans more than one service and includes Agent Gateway.
verify_traces() {
  local services gw traces n
  services=$(probe "$TEL_NS" "curl -fsS -m 10 http://jaeger.${TEL_NS}.svc.cluster.local:16686/api/services")
  ok "services reporting traces: $(printf '%s' "$services" | grep -o '"data":\[[^]]*\]' | sed 's/"data":\[//; s/\]//; s/"//g')"
  gw=$(printf '%s' "$services" | grep -o '"[^"]*agentgateway[^"]*"' | head -1 | tr -d '"')
  if [ -z "$gw" ]; then
    warn "no Agent Gateway spans in Jaeger yet. Chat with an agent, then rerun ./install.sh verify"
    return 0
  fi
  traces=$(probe "$TEL_NS" "curl -fsS -m 20 'http://jaeger.${TEL_NS}.svc.cluster.local:16686/api/traces?service=${gw}&limit=50&lookback=1h'")
  # A joined trace has spans from the gateway and from at least one other service (the agent).
  n=$(printf '%s' "$traces" | perl -0777 -ne 'my $n=0; for my $t (split /"traceID"/) { my %s = map { $_ => 1 } ($t =~ /"serviceName":"([^"]*)"/g); $n++ if keys(%s) > 1 } print $n')
  if [ "${n:-0}" -gt 0 ]; then ok "${n} trace(s) span agent -> ${gw} (open Jaeger, service ${gw})"
  else
    warn "Agent Gateway traces exist but none include an agent span yet. If agents have run,"
    warn "the runtime isn't sending traceparent, or a sandbox's OTLP export was denied by Substrate egress"
  fi
  # Substrate egress is default-deny: sandbox runtimes need the collector allowed.
  local eg; eg=$(kubectl get pods -n ate-system --no-headers 2>/dev/null | awk '/atenet-egress/{print $1}' | head -1)
  if [ -n "$eg" ] && kubectl logs -n ate-system "$eg" --since=30m 2>/dev/null | grep -i 'den' | grep -q 'otel-collector'; then
    bad "Substrate egress denied sandbox spans to otel-collector.${TEL_NS}. Grant it with an http rule for otel-collector.${TEL_NS}.svc.cluster.local:4318"
    return 1
  fi
  return 0
}

# ----------------------------- summary ---------------------------------------
summary() {
  log "Done"
  cat <<EOF
  Context:        $(kubectl config current-context 2>/dev/null)
  kagent UI:      kubectl -n ${KAGENT_NS} port-forward svc/kagent-ui 8082:8080   ->  http://localhost:8082
EOF
  $REGISTRY && echo "  Registry:       container image push --scheme http localhost:${REGISTRY_PORT}/<image>   (or: ./install.sh push-image <image>)"
  $AGENTGATEWAY && echo "  Model:          ${PROVIDER} ${MODEL} via ${AGW_URL} (ModelConfigs kagent/agentgateway-model, kagent/default-model-config)"
  $TRACING && echo "  Traces:         kubectl -n ${TEL_NS} port-forward svc/jaeger 16686   ->  http://localhost:16686"
  [ "$EGRESS_LOCKDOWN" = "on" ] && $INSTALL_KAGENT && echo "  Egress:         kagent + ate-system pods can't reach models except through Agent Gateway (./install.sh verify)"
  [ "$PKI" = "cert-manager" ] && echo "  PKI:            ClusterIssuer local-intermediate-ca (leafs), local-root-ca (new intermediates)"
  [ "$PKI" = "step-ca" ] && echo "  PKI:            step-ca in namespace step-ca"
  $INSTALL_KAGENT || return 0
  cat <<EOF

  Try a sandboxed agent:
    kubectl apply -f examples/sandbox-agent.yaml
    kubectl -n ${KAGENT_NS} wait sandboxagent/hello-substrate --for=condition=Ready --timeout=5m
EOF
}

# ----------------------------- main ------------------------------------------
main() {
  parse_args "$@"
  case "$CMD" in
    models) models; return;;
    push-image) REGISTRY=true; check_host; push_image "$PUSH_IMAGE"; return;;
    check-images) # shellcheck disable=SC2086
                  check_images $CHECK_IMAGES; [ "$ARCH_FAIL" -eq 0 ] || exit 1; return;;
    verify) $MODEL_SET || MODEL=""; check_images; verify_model_path || exit 1; [ "$ARCH_FAIL" -eq 0 ] || exit 1; return;;
  esac

  check_host
  if $CREATE_CLUSTER; then create_cluster
  else log "Using the current kubecontext: $(kubectl config current-context 2>/dev/null || echo '<none>')"; fi

  if [ "$CMD" = "preflight" ]; then
    if preflight; then ok "cluster is ready for Agent Substrate"; else bad "cluster is not ready for Agent Substrate (see above)"; exit 1; fi
    return
  fi

  if $REGISTRY; then
    if have container; then setup_registry
    else warn "Apple's container CLI not available; skipping the local registry"; fi
  fi
  preflight
  check_images

  $CERT_MANAGER && install_cert_manager
  case "$PKI" in cert-manager) install_pki_cert_manager;; step-ca) install_pki_step_ca;; esac
  if $TRACING; then install_tracing; fi
  case "$LLM" in host) install_llm_host; verify_llm;; cluster) install_llm_cluster; verify_llm;; esac
  $AGENTGATEWAY && install_agentgateway
  if $INSTALL_KAGENT; then install_kagent; fi
  if $INSTALL_KAGENT || kubectl get crd modelconfigs.kagent.dev >/dev/null 2>&1; then configure_kagent_model; fi
  apply_egress_lockdown
  if $INSTALL_KAGENT && ! $DRY_RUN; then
    ARCH_FAIL=0; check_images
    verify_model_path || warn "model path checks failed (see above); rerun with: ./install.sh verify"
  fi
  summary
}

main "$@"
