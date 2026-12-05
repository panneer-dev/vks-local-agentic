#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# kagent + Agent Substrate installer for a local container-based Kubernetes
# cluster on macOS (kind on Docker Desktop / OrbStack / Colima), or for any
# cluster your current kubecontext points at.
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
: "${KIND_NODE_IMAGE:=kindest/node:v1.37.0}" # K8s >= 1.37 is what kagent 1.0 / Substrate 1.0 require
: "${MIN_KIND_VERSION:=0.32.0}"              # first kind release with v1.37 node images
: "${GWAPI_VERSION:=1.7.0}"                  # Gateway API CRDs used by agentgateway docs
: "${AGW_VERSION:=v1.8.1}"                   # agentgateway charts (oci://cr.agentgateway.dev/charts)
: "${CERT_MANAGER_VERSION:=v1.21.3}"
: "${TRUST_MANAGER_VERSION:=v0.26.0}"
: "${OLLAMA_IMAGE:=ollama/ollama:latest}"
: "${STEP_CA_CHART_VERSION:=}"               # empty = latest smallstep/step-certificates chart

# ----------------------------- defaults --------------------------------------
CMD="install"
CREATE_CLUSTER=false
CLUSTER_NAME="kagent"
WORKERS=1
CERT_GATES="auto"          # auto | on | off  (only used when this script creates the cluster)
REGISTRY=true
REGISTRY_NAME="kind-registry"
REGISTRY_PORT="5001"
INSTALL_KAGENT=true
PROVIDER="auto"            # auto | local | openai | anthropic
KAGENT_VALUES=""
LLM="none"                 # none | host | cluster
LLM_MODEL="qwen3:8b"
LLM_HOST_IP=""
LLM_PVC_SIZE="40Gi"
AGENTGATEWAY=false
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
LOCAL_LLM_KEY="ollama-local"   # Ollama ignores keys; OpenAI-compatible clients need a non-empty one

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
  kind-config      print the kind cluster config this script would use
  push-image IMG   copy a local/remote image into the local registry
                   (prints the localhost:5001/... name to use in pod specs)
  models           list suggested Ollama models for --llm-model

CLUSTER
  (default)                use the cluster of the current kubecontext as is
  --create-cluster         create a kind cluster with the pod-certificate and
                           ClusterTrustBundle feature gates/API groups set
  --name NAME              kind cluster name (default: kagent)
  --workers N              kind worker nodes (default: 1)
  --node-image IMG         kind node image (default: $KIND_NODE_IMAGE)
  --cert-gates MODE        auto|on|off. auto adds PodCertificateRequest,
                           ClusterTrustBundle, ClusterTrustBundleProjection gates and
                           the certificates.k8s.io runtime-config only for K8s < 1.37
                           (they are GA and on by default from 1.37)
  --no-registry            do not create/wire the local registry (localhost:5001)
  --force                  continue even if preflight finds blocking problems

KAGENT
  --skip-kagent            do not install kagent / Agent Substrate
  --kagent-version V       kagent version (default: $KAGENT_VERSION)
  --provider P             auto|local|openai|anthropic. auto = local if --llm is set,
                           otherwise openai. openai/anthropic read OPENAI_API_KEY /
                           ANTHROPIC_API_KEY from the environment.
  --kagent-values FILE     extra Helm values file passed to `kagent install`

LOCAL LLM
  --llm MODE               none|host|cluster
                           host    = Ollama on the Mac (Metal GPU, recommended)
                           cluster = Ollama Deployment in the cluster (CPU only on macOS)
  --llm-model TAG          Ollama model tag (default: qwen3:8b). See `./install.sh models`
  --llm-host-ip IP         IP the cluster should use to reach Ollama on the host
                           (auto-detected via host.docker.internal / host.lima.internal)
  --llm-pvc-size SIZE      model cache PVC for --llm cluster (default: 40Gi)

GATEWAY / CERTS / PKI
  --agentgateway           install Agent Gateway and route kagent's model traffic
                           through it to the local LLM
  --cert-manager           install cert-manager
  --trust-manager          install trust-manager (implies --cert-manager)
  --pki MODE               none|cert-manager|step-ca
                           cert-manager = self-signed root -> intermediate CA chain as
                                          ClusterIssuers, root published as a
                                          ClusterTrustBundle + trust-manager Bundle
                           step-ca      = smallstep step-ca in the cluster (needs `step`)

MISC
  -y, --yes                do not ask before installing host tools (brew) or Ollama
  --dry-run                print what would be done
  -h, --help

EXAMPLES
  # New kind cluster, kagent + Substrate, Ollama on the Mac via Agent Gateway
  ./install.sh --create-cluster --llm host --llm-model qwen3:8b --agentgateway

  # Existing cluster from the current kubecontext, OpenAI, plus cert-manager PKI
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
      install|preflight|kind-config|models) CMD="$1"; shift;;
      push-image) CMD="push-image"; shift; PUSH_IMAGE="${1:-}"; [ -n "$PUSH_IMAGE" ] || die "push-image needs an image"; shift;;
    esac
  fi
  while [ $# -gt 0 ]; do
    case "$1" in
      --create-cluster) CREATE_CLUSTER=true;;
      --name) CLUSTER_NAME="$2"; shift;;
      --workers) WORKERS="$2"; shift;;
      --node-image) KIND_NODE_IMAGE="$2"; shift;;
      --cert-gates) CERT_GATES="$2"; shift;;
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
      --agentgateway) AGENTGATEWAY=true;;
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

  case "$CERT_GATES" in auto|on|off) ;; *) die "--cert-gates must be auto|on|off";; esac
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
  if $AGENTGATEWAY && [ "$LLM" = "none" ]; then
    warn "--agentgateway without --llm: Agent Gateway is installed, but no model route is created"
  fi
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
node_image_minor() { printf '%s' "${KIND_NODE_IMAGE##*:v}" | cut -d. -f2 | sed 's/[^0-9].*//'; }
is_kind_context() { kubectl config current-context 2>/dev/null | grep -q '^kind-'; }
# Preferred apiVersion the server uses for a certificates.k8s.io resource.
cert_api_version() {
  kubectl api-resources --api-group=certificates.k8s.io --no-headers 2>/dev/null \
    | awk -v r="$1" '$1==r{for(i=2;i<=NF;i++) if ($i ~ /^certificates\.k8s\.io\//) {print $i; exit}}'
}
kind_name_from_context() { kubectl config current-context | sed 's/^kind-//'; }

ensure_tool() { # ensure_tool <cmd> <brew formula>
  have "$1" && return 0
  if have brew && confirm "  '$1' is missing. Install it with 'brew install $2'?"; then
    run brew install "$2"
  else
    die "'$1' is required (brew install $2)"
  fi
}

# ----------------------------- prerequisites ---------------------------------
check_host() {
  log "Checking host tools"
  [ "$(uname -s)" = "Darwin" ] || warn "not macOS ($(uname -s)); continuing, the script is portable but tuned for macOS"
  ensure_tool kubectl kubectl
  ensure_tool helm helm
  ok "$(kubectl version --client 2>/dev/null | head -1)"
  ok "helm $(helm version --short 2>/dev/null)"
  if $CREATE_CLUSTER || $REGISTRY || [ "$CMD" = "push-image" ]; then
    have docker || die "docker CLI not found. Install Docker Desktop, OrbStack, or 'brew install colima docker' and 'colima start --cpu 6 --memory 16'"
    docker info >/dev/null 2>&1 || die "docker daemon not reachable (is Docker Desktop / OrbStack / Colima running?)"
    local mem_b cpus; mem_b=$(docker info --format '{{.MemTotal}}' 2>/dev/null || echo 0); cpus=$(docker info --format '{{.NCPU}}' 2>/dev/null || echo 0)
    ok "container runtime: $(docker context show 2>/dev/null || echo default), ${cpus} CPU, $((mem_b/1024/1024/1024)) GiB"
    if [ "$mem_b" -lt $((12*1024*1024*1024)) ]; then
      warn "the Docker VM has under 12 GiB RAM. Substrate + kagent + Postgres want ~8 GiB; give the VM 12-16 GiB (more with --llm cluster)"
    fi
  fi
  if $CREATE_CLUSTER; then
    ensure_tool kind kind
    local kv; kv=$(kind version 2>/dev/null | awk '{print $2}')
    version_ge "$kv" "$MIN_KIND_VERSION" || die "kind $kv is too old for $KIND_NODE_IMAGE; need >= v$MIN_KIND_VERSION (brew upgrade kind)"
    ok "kind $kv"
  fi
}

# ----------------------------- kind cluster ----------------------------------
gates_wanted() {
  case "$CERT_GATES" in
    on) return 0;; off) return 1;;
    auto) local m; m=$(node_image_minor); [ -n "$m" ] && [ "$m" -lt 37 ];;
  esac
}

kind_config() {
  local m; m=$(node_image_minor)
  cat <<EOF
# Generated by install.sh for ${KIND_NODE_IMAGE}
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: ${CLUSTER_NAME}
EOF
  if gates_wanted; then
    # featureGates at cluster level are applied by kind to every component:
    # kube-apiserver, kube-controller-manager, kube-scheduler, kubelet, kube-proxy.
    cat <<'EOF'
featureGates:
  PodCertificateRequest: true        # KEP-4317 podCertificate projected volumes
  ClusterTrustBundle: true           # certificates.k8s.io ClusterTrustBundle API
  ClusterTrustBundleProjection: true # kubelet clusterTrustBundle projected volumes
EOF
    if [ -n "$m" ] && [ "$m" -le 35 ]; then
      cat <<'EOF'
runtimeConfig:
  "certificates.k8s.io/v1alpha1/podcertificaterequests": "true"
  "certificates.k8s.io/v1beta1/clustertrustbundles": "true"
EOF
    else
      cat <<'EOF'
runtimeConfig:
  "certificates.k8s.io/v1beta1/podcertificaterequests": "true"
  "certificates.k8s.io/v1beta1/clustertrustbundles": "true"
EOF
    fi
  else
    echo "# Pod certificates and ClusterTrustBundles are GA in K8s >= 1.37: no feature gates needed."
  fi
  cat <<'EOF'
networking:
  # Keep the API server on loopback; only you need it.
  apiServerAddress: "127.0.0.1"
nodes:
- role: control-plane
EOF
  local i=0
  while [ "$i" -lt "$WORKERS" ]; do echo "- role: worker"; i=$((i+1)); done
}

create_cluster() {
  log "Creating kind cluster '${CLUSTER_NAME}' (${KIND_NODE_IMAGE})"
  if kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
    ok "cluster already exists; reusing it"
    run kubectl config use-context "kind-${CLUSTER_NAME}"
    return
  fi
  mkdir -p "$STATE_DIR"
  kind_config > "$STATE_DIR/kind-${CLUSTER_NAME}.yaml"
  ok "config written to $STATE_DIR/kind-${CLUSTER_NAME}.yaml"
  run kind create cluster --config "$STATE_DIR/kind-${CLUSTER_NAME}.yaml" --image "$KIND_NODE_IMAGE" --wait 180s
}

# ----------------------------- local registry --------------------------------
setup_registry() {
  log "Local registry ${REGISTRY_NAME} on localhost:${REGISTRY_PORT}"
  if [ "$(docker inspect -f '{{.State.Running}}' "$REGISTRY_NAME" 2>/dev/null || true)" != "true" ]; then
    if docker inspect "$REGISTRY_NAME" >/dev/null 2>&1; then run docker start "$REGISTRY_NAME" >/dev/null
    else run docker run -d --restart=always -p "127.0.0.1:${REGISTRY_PORT}:5000" --network bridge --name "$REGISTRY_NAME" registry:3 >/dev/null; fi
  fi
  ok "registry container running"

  if ! is_kind_context; then
    warn "current context is not a kind cluster: the registry is running on this Mac, but wiring it into"
    warn "the nodes is up to you (containerd /etc/containerd/certs.d/localhost:${REGISTRY_PORT}/hosts.toml)"
    return
  fi
  local name; name=$(kind_name_from_context)
  if [ "$(docker inspect -f '{{json .NetworkSettings.Networks.kind}}' "$REGISTRY_NAME" 2>/dev/null)" = "null" ]; then
    run docker network connect kind "$REGISTRY_NAME"
  fi
  # kind node images >= v0.27 already set containerd config_path=/etc/containerd/certs.d,
  # so dropping hosts.toml files in is enough (no containerd restart).
  local node dir
  for node in $(kind get nodes --name "$name"); do
    for dir in "localhost:${REGISTRY_PORT}" "${REGISTRY_NAME}:5000"; do
      run docker exec "$node" mkdir -p "/etc/containerd/certs.d/${dir}"
      if $DRY_RUN; then echo "  [dry-run] write hosts.toml for ${dir} on ${node}"; else
        printf '[host."http://%s:5000"]\n  capabilities = ["pull", "resolve"]\n' "$REGISTRY_NAME" \
          | docker exec -i "$node" cp /dev/stdin "/etc/containerd/certs.d/${dir}/hosts.toml"
      fi
    done
  done
  ok "nodes pull localhost:${REGISTRY_PORT}/* from ${REGISTRY_NAME}"
  kapply <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: local-registry-hosting
  namespace: kube-public
data:
  localRegistryHosting.v1: |
    host: "localhost:${REGISTRY_PORT}"
    hostFromContainerRuntime: "${REGISTRY_NAME}:5000"
    hostFromClusterNetwork: "${REGISTRY_NAME}:5000"
    help: "https://kind.sigs.k8s.io/docs/user/local-registry/"
EOF
}

push_image() {
  local src="$1" path="$1" first
  # Drop a leading registry host (ghcr.io/..., localhost:5000/...) but keep docker hub org/name.
  first="${src%%/*}"
  case "$src" in */*) case "$first" in *.*|*:*|localhost) path="${src#*/}";; esac;; esac
  local dst="localhost:${REGISTRY_PORT}/${path}"
  docker image inspect "$src" >/dev/null 2>&1 || run docker pull "$src"
  run docker tag "$src" "$dst"
  run docker push "$dst"
  ok "pushed. Use image: ${dst}"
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
  elif [ "$CMD" != "preflight" ] && $REGISTRY && is_kind_context; then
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
    elif $INSTALL_KAGENT; then die "the cluster can't run Agent Substrate as is. Fix the items above, use --create-cluster, or pass --force"
    else warn "blocking problems for Substrate found, but --skip-kagent is set; continuing"; fi
  fi
}

# ----------------------------- local LLM -------------------------------------
LLM_SVC_HOST="ollama.${LLM_NS}.svc.cluster.local"
LLM_SVC_PORT=11434

host_ip_for_cluster() {
  [ -n "$LLM_HOST_IP" ] && { echo "$LLM_HOST_IP"; return; }
  local name ip="" h
  if is_kind_context && have kind && have docker; then
    name=$(kind get nodes --name "$(kind_name_from_context)" 2>/dev/null | head -1)
    for h in host.docker.internal host.lima.internal host.orb.internal; do
      ip=$(docker exec "$name" getent ahostsv4 "$h" 2>/dev/null | awk 'NR==1{print $1}' || true)
      [ -n "$ip" ] && break
    done
  fi
  if [ -z "$ip" ]; then
    for h in host.docker.internal host.lima.internal; do
      ip=$(kubectl run "hostip-probe-$$" --rm -i --restart=Never --quiet --image=alpine:3.22 -- \
            sh -c "getent hosts $h | awk '{print \$1}' | head -1" 2>/dev/null | tr -d '\r' | grep -E '^[0-9.]+$' || true)
      [ -n "$ip" ] && break
    done
  fi
  echo "$ip"
}

install_llm_host() {
  log "Ollama on the Mac (model ${LLM_MODEL})"
  if ! have ollama; then
    if have brew && confirm "  Ollama is not installed. Install it with 'brew install ollama'?"; then run brew install ollama
    else die "install Ollama from https://ollama.com/download or rerun with -y"; fi
  fi
  if ! curl -fsS "http://127.0.0.1:${LLM_SVC_PORT}/api/version" >/dev/null 2>&1; then
    mkdir -p "$STATE_DIR"
    log "Starting 'ollama serve' on 0.0.0.0:${LLM_SVC_PORT} (log: $STATE_DIR/ollama.log)"
    if ! $DRY_RUN; then
      OLLAMA_HOST="0.0.0.0:${LLM_SVC_PORT}" OLLAMA_KEEP_ALIVE="${OLLAMA_KEEP_ALIVE:-30m}" nohup ollama serve >"$STATE_DIR/ollama.log" 2>&1 &
      local i=0; until curl -fsS "http://127.0.0.1:${LLM_SVC_PORT}/api/version" >/dev/null 2>&1; do i=$((i+1)); [ $i -gt 30 ] && die "ollama did not start; see $STATE_DIR/ollama.log"; sleep 1; done
    fi
    warn "Ollama listens on all interfaces so the cluster VM can reach it. Keep the macOS firewall on, or"
    warn "on Docker Desktop/OrbStack run it on 127.0.0.1 yourself if host.docker.internal reaches loopback there"
  else
    ok "Ollama already running on this Mac"
  fi
  run ollama pull "$LLM_MODEL"

  local ip; ip=$(host_ip_for_cluster)
  [ -n "$ip" ] || die "could not work out how the cluster reaches this Mac. Pass --llm-host-ip <IP> (e.g. your LAN IP)"
  ok "cluster reaches the Mac at ${ip}"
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
  log "Checking the model endpoint from inside the cluster"
  local out
  out=$(kubectl run "llm-probe-$$" -n "$LLM_NS" --rm -i --restart=Never --quiet --image=curlimages/curl:latest -- \
        curl -fsS -m 10 "http://${LLM_SVC_HOST}:${LLM_SVC_PORT}/v1/models" 2>/dev/null || true)
  if printf '%s' "$out" | grep -q "\"${LLM_MODEL}\""; then ok "${LLM_MODEL} reachable at http://${LLM_SVC_HOST}:${LLM_SVC_PORT}/v1"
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
  if [ "$LLM" != "none" ]; then
    # One OpenAI-compatible AI backend for the chosen model; Ollama serves /v1/chat/completions.
    kapply <<EOF
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayBackend
metadata:
  name: local-llm
  namespace: ${AGW_NS}
  labels: {app.kubernetes.io/part-of: kagent-local}
spec:
  ai:
    provider:
      openai:
        model: "${LLM_MODEL}"
      host: ${LLM_SVC_HOST}
      port: ${LLM_SVC_PORT}
      path: /v1/chat/completions
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: local-llm
  namespace: ${AGW_NS}
spec:
  parentRefs:
  - name: agentgateway-proxy
    namespace: ${AGW_NS}
  rules:
  - matches:
    - path: {type: PathPrefix, value: /v1}
    backendRefs:
    - name: local-llm
      namespace: ${AGW_NS}
      group: agentgateway.dev
      kind: AgentgatewayBackend
EOF
    ok "route ${AGW_URL}/chat/completions -> ${LLM_MODEL} on ${LLM_SVC_HOST}"
  fi
  $DRY_RUN && return 0
  if kubectl -n "$AGW_NS" wait gateway/agentgateway-proxy --for=condition=Programmed --timeout=3m >/dev/null 2>&1; then
    ok "gateway agentgateway-proxy programmed"
  else
    warn "gateway not Programmed yet; check: kubectl -n ${AGW_NS} describe gateway agentgateway-proxy"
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
  local cfg_flag="" provider_flag="" cfg="$STATE_DIR/kagent-config.yaml"
  if [ -n "$KAGENT_VALUES" ]; then
    [ -f "$KAGENT_VALUES" ] || die "--kagent-values file not found: $KAGENT_VALUES"
    printf 'install:\n  kagent:\n    valuesFiles: ["%s/%s"]\n' \
      "$(cd "$(dirname "$KAGENT_VALUES")" && pwd)" "$(basename "$KAGENT_VALUES")" > "$cfg"
    cfg_flag="--config $cfg"
  fi

  case "$PROVIDER" in
    openai)    [ -n "${OPENAI_API_KEY:-}" ] || die "export OPENAI_API_KEY first (or use --llm ... for a local model)";;
    anthropic) [ -n "${ANTHROPIC_API_KEY:-}" ] || die "export ANTHROPIC_API_KEY first"; provider_flag="--provider Anthropic";;
    local)     # kagent's default provider is OpenAI-compatible; give it a placeholder key,
               # then point default-model-config at the local endpoint below.
               export OPENAI_API_KEY="${OPENAI_API_KEY:-$LOCAL_LLM_KEY}";;
  esac
  # shellcheck disable=SC2086
  if $DRY_RUN; then echo "  [dry-run] kagent $cfg_flag install $provider_flag"
  else kagent $cfg_flag install $provider_flag; fi

  if ! $DRY_RUN; then
    kubectl -n "$KAGENT_NS" rollout status deploy/kagent-controller --timeout=12m >/dev/null && ok "kagent-controller ready"
    kubectl get pods -n ate-system --no-headers 2>/dev/null | awk '{print "  · ate-system/"$1" "$3}'
  fi
}

configure_kagent_model() {
  [ "$LLM" = "none" ] && return 0
  local base
  if $AGENTGATEWAY; then base="$AGW_URL"; else base="http://${LLM_SVC_HOST}:${LLM_SVC_PORT}/v1"; fi
  log "kagent ModelConfig 'local-llm' -> ${base} (${LLM_MODEL})"
  kubectl create secret generic local-llm-key -n "$KAGENT_NS" --from-literal=API_KEY="$LOCAL_LLM_KEY" \
    --dry-run=client -o yaml | kapply >/dev/null
  kapply <<EOF
apiVersion: kagent.dev/v1alpha2
kind: ModelConfig
metadata:
  name: local-llm
  namespace: ${KAGENT_NS}
  labels: {app.kubernetes.io/part-of: kagent-local}
spec:
  provider: OpenAI
  model: "${LLM_MODEL}"
  apiKeySecret: local-llm-key
  apiKeySecretKey: API_KEY
  openAI:
    baseUrl: "${base}"
EOF
  if [ "$PROVIDER" = "local" ]; then
    # Point the built-in default at the local model too, so the bundled agents work.
    # A later 'kagent install' / helm upgrade resets this; rerun the script to reapply.
    if $DRY_RUN; then echo "  [dry-run] patch modelconfig/default-model-config -> ${base}"
    elif kubectl -n "$KAGENT_NS" get modelconfig default-model-config >/dev/null 2>&1; then
      kubectl -n "$KAGENT_NS" patch modelconfig default-model-config --type merge -p \
        "{\"spec\":{\"provider\":\"OpenAI\",\"model\":\"${LLM_MODEL}\",\"apiKeySecret\":\"local-llm-key\",\"apiKeySecretKey\":\"API_KEY\",\"openAI\":{\"baseUrl\":\"${base}\"}}}" >/dev/null
      ok "default-model-config now uses ${LLM_MODEL}"
    fi
  fi
}

# ----------------------------- summary ---------------------------------------
summary() {
  log "Done"
  cat <<EOF
  Context:        $(kubectl config current-context 2>/dev/null)
  kagent UI:      kubectl -n ${KAGENT_NS} port-forward svc/kagent-ui 8082:8080   ->  http://localhost:8082
EOF
  $REGISTRY && echo "  Registry:       docker push localhost:${REGISTRY_PORT}/<image>   (or: ./install.sh push-image <image>)"
  [ "$LLM" != "none" ] && echo "  Model:          ${LLM_MODEL} via $($AGENTGATEWAY && echo "$AGW_URL" || echo "http://${LLM_SVC_HOST}:${LLM_SVC_PORT}/v1") (ModelConfig kagent/local-llm)"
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
    kind-config) kind_config; return;;
    push-image) REGISTRY=true; check_host; push_image "$PUSH_IMAGE"; return;;
  esac

  check_host
  if $CREATE_CLUSTER; then create_cluster
  else log "Using the current kubecontext: $(kubectl config current-context 2>/dev/null || echo '<none>')"; fi

  if [ "$CMD" = "preflight" ]; then
    if preflight; then ok "cluster is ready for Agent Substrate"; else bad "cluster is not ready for Agent Substrate (see above)"; exit 1; fi
    return
  fi

  if $REGISTRY; then
    if have docker && docker info >/dev/null 2>&1; then setup_registry
    else warn "docker not available; skipping local registry"; fi
  fi
  preflight

  $CERT_MANAGER && install_cert_manager
  case "$PKI" in cert-manager) install_pki_cert_manager;; step-ca) install_pki_step_ca;; esac
  case "$LLM" in host) install_llm_host; verify_llm;; cluster) install_llm_cluster; verify_llm;; esac
  $AGENTGATEWAY && install_agentgateway
  if $INSTALL_KAGENT; then install_kagent; fi
  if $INSTALL_KAGENT || kubectl get crd modelconfigs.kagent.dev >/dev/null 2>&1; then configure_kagent_model; fi
  summary
}

main "$@"
