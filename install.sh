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
INSTALLER_REV="2026-12-14.7"   # bumped on every change; printed at start and by 'agentpocctl version'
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
: "${TEMPO_CHART_VERSION:=1.24.4}"           # grafana/tempo (agentgateway's OTel stack guide)
: "${GRAFANA_CHART_VERSION:=}"               # grafana/grafana; empty = latest
: "${PROMETHEUS_CHART_VERSION:=}"            # prometheus-community/prometheus (--monitoring); empty = latest
: "${HOSTPATH_CSI_VERSION:=v1.19.0}"         # kubernetes-csi/csi-driver-host-path (deploy/kubernetes-latest): Mac block storage
: "${SNAPSHOTTER_VERSION:=v8.7.0}"           # kubernetes-csi/external-snapshotter: VolumeSnapshot CRDs + snapshot-controller
: "${CSI_NFS_CHART_VERSION:=4.13.6}"         # kubernetes-csi/csi-driver-nfs chart: Mac file storage (NFS from macOS)

# ----------------------------- defaults --------------------------------------
CMD="install"
ALL=false                  # --all: every core component (kagent + Substrate, Agent Gateway, monitoring, local CA)
CLUSTER_PROFILE="auto"     # auto | local | datacenter: which cluster settings apply (see resolve_cluster_profile)
API_TUNNEL="auto"          # auto | on | off: kubectl reaches the local cluster's API server through
                           # 127.0.0.1:API_TUNNEL_PORT (container exec, not the VPN-affected route to
                           # the node IP). auto = on for the local profile when the node IP is unreachable
API_TUNNEL_PORT="16443"
LLM_EGRESS="auto"          # auto | on | off: hosted model APIs (Anthropic, OpenAI, ...) reached through the Mac:
                           # CoreDNS points them at a TLS passthrough relay on the Mac (nodes without
                           # internet); auto = on for the local profile when PREFETCH_IMAGES is on
LLM_EGRESS_HOSTS=""        # extra API hostnames for the relay (space separated)
EGRESS_RELAY_INFRA="storage.googleapis.com ghcr.io pkg-containers.githubusercontent.com"
                           # with nodes offline (PREFETCH_IMAGES on) these go through the relay too:
                           # atelet's gVisor download (GCS) and its own image pulls (ghcr.io + blobs)
GVISOR_STAGE="off"         # auto | on | off: copy Substrate's gVisor release into the in-cluster object store
                           # (nodes without internet can't download it); auto = when PREFETCH_IMAGES is on
PREFETCH_IMAGES="auto"     # auto | on | off: pull every image on the Mac so nodes without internet run them
                           # (shared image store). auto = on for the local profile with the shared image store
CREATE_CLUSTER=false
CLUSTER_NAME="kagent"
WORKERS=0                  # 0 = single node that also runs workloads
NODE_CPUS=6
NODE_MEMORY="12g"          # control-plane / single node; Substrate + kagent + Postgres want ~8 GiB
WORKER_CPUS=4
WORKER_MEMORY="8g"
CNI="auto"                 # auto | cilium | kindnet. auto = cilium when --egress-lockdown on (kindnet may not enforce NetworkPolicy)
SHARED_IMAGE_STORE=true    # nodes can use images from the Mac's `container` image store
REGISTRY=true              # derived from REGISTRY_MODE
REGISTRY_MODE="cluster"    # cluster (registry pod inside the cluster, NodePort) | local (registry container
                           # on the Mac, localhost:5001) | external (REGISTRY_URL) | none
REGISTRY_NS="kagent-registry"   # cluster: namespace of the in-cluster registry
REGISTRY_NODEPORT="30500"  # cluster: nodes and atelet pull from <node ip>:REGISTRY_NODEPORT (plain HTTP)
REGISTRY_STORAGE="hostpath" # cluster: hostpath (survives pod restarts, pinned to one node) | emptydir
REGISTRY_HOSTPATH="/var/lib/kagent-registry"
REGISTRY_URL=""            # external: host:port of a plain-HTTP registry the nodes can reach
REGISTRY_NAME="kagent-registry"
CNI_MANIFEST=""            # your own CNI manifest for --create-cluster (overrides --cni)
REGISTRY_PORT="5001"
MIRROR_IMAGES=""
KAGENT_IMAGE_REGISTRY="auto" # kagent chart global.imageRegistry: auto | off | local | HOST[/PATH]. "local" = the
                           # installer's registry as the nodes reach it (--registry cluster: <node ip>:30500,
                           # --registry local: <container ip>:5000). Nodes without internet: atelet
                           # pulls the agent runtime images itself, so they must come from a registry the
                           # nodes reach (kagent air-gap guide). auto = local for the local profile with
                           # --prefetch-images on and the local registry reachable from the nodes
INSTALL_KAGENT=true
PROVIDER="auto"            # auto | local | openai | anthropic
LLM="none"                 # none | host | cluster | external
LLM_URL=""                 # external: any OpenAI-compatible base URL (LM Studio, vLLM, llama.cpp, another Ollama)
LLM_MODEL="qwen3:8b"
LLM_HOST_IP=""
LLM_PVC_SIZE="40Gi"
# Storage
STORAGE_CLASS=""           # StorageClass for every PVC this script creates (Ollama, step-ca); empty = cluster default
STORAGE="auto"             # Mac provisioner: auto (block on an Apple container cluster, none elsewhere) | none | block | file | block,file
STORAGE_DEFAULT=true       # make the Mac block (or file) class the cluster default StorageClass
BLOCK_CLASS="block"        # name of the Mac block StorageClass (CSI hostpath: RWO, raw block, snapshots, expansion)
FILE_CLASS="file"          # name of the Mac file StorageClass (NFS: RWX, snapshots, expansion)
NFS_SERVER=""              # file: NFS server; empty = the Mac itself (macOS nfsd, exported to the container network only)
NFS_SHARE=""               # file: export path on the server (default: NFS_HOST_PATH when the Mac serves it)
NFS_HOST_PATH="/Users/Shared/agentpoc-nfs"
NFS_MOUNT_OPTIONS="nfsvers=3,tcp,hard,nolock"
NFS_CONTROLLER_REPLICAS=1
AGENTGATEWAY=false         # forced on whenever kagent or a local LLM is installed: models are only reached through it
MODEL=""                   # model name the gateway serves; defaults per provider
LOCKDOWN_NAMESPACES=""     # namespaces that get the egress NetworkPolicy (default: kagent); never ate-system
EGRESS_LOCKDOWN="on"       # on | off: NetworkPolicies so kagent/Substrate pods can only reach models via the gateway
TARGET_ARCH=""             # arm64 | amd64, detected from the nodes (Apple container: always arm64)
MODEL_SET=false
TRACING=false              # OTel Collector + a trace backend; kagent, sandbox runtimes and Agent Gateway export spans
TRACING_BACKEND="jaeger"   # jaeger | tempo (Tempo + Grafana) | otlp (your own OTLP endpoint)
OTLP_ENDPOINT=""           # otlp: where the collector exports, e.g. http://collector.example:4317
COLLECTOR_CONFIG_FILE=""   # replace the generated OTel Collector config entirely
EXTRA_PROVIDERS=""         # hosted providers added next to the main model: anthropic and/or openai
ANTHROPIC_MODEL="claude-sonnet-5-5"   # model for the extra anthropic ModelConfig
OPENAI_MODEL="gpt-5.4-nano"           # model for the extra openai ModelConfig
ANTHROPIC_AUTH="secret"    # secret: API key in a Secret in agentgateway-system
                           # wif:    no key at all; claude-key-broker trades the pod's K8s identity for
                           #         short-lived Claude tokens (Workload Identity Federation)
                           # file:   claude-key-broker reads a key from a mounted file (Vault Agent,
                           #         Secrets Store CSI, ...), never from a Kubernetes Secret
ANTHROPIC_KEY_VOLUME=""    # file: YAML of one pod volume named claude-key that holds the file api-key
BROKER_IMAGE="python:3.13-alpine"   # claude-key-broker runtime (stock image; the script is a ConfigMap)
BROKER_REPLICAS=2
WIF_TOKEN_LIFETIME=600     # informational: set the same token_lifetime_seconds on the federation rule
GATEWAY_BACKEND_FILE=""    # your own AgentgatewayBackend named "models" (any provider agentgateway supports)
ADDONS=""                  # extra manifests / scripts applied after install (files or directories)
RENDER_DIR=""              # also write every generated manifest here (GitOps / review)
CONFIG_FILES=""
# Scale and resources
WORKERPOOL_REPLICAS=""     # Substrate WorkerPool kagent-default (sandbox worker pods)
GATEWAY_REPLICAS=""        # agentgateway-proxy Deployment
COLLECTOR_REPLICAS=1
OLLAMA_REPLICAS=1          # --llm cluster: StatefulSet replicas, each with its own model cache
OLLAMA_CPU="1"
OLLAMA_MEMORY="4Gi"
OLLAMA_CPU_LIMIT=""
OLLAMA_MEMORY_LIMIT=""
COLLECTOR_CPU="100m"
COLLECTOR_MEMORY="128Mi"
COLLECTOR_MEMORY_LIMIT="512Mi"
JAEGER_MEMORY_LIMIT="1Gi"
# Per-component Helm values files (-f), applied after the script's own settings
VALUES_KAGENT=""
VALUES_AGENTGATEWAY=""
VALUES_CERT_MANAGER=""
VALUES_TRUST_MANAGER=""
VALUES_STEP_CA=""
VALUES_CILIUM=""
VALUES_TEMPO=""
VALUES_GRAFANA=""
VALUES_CSI_NFS=""
CERT_MANAGER=false
TRUST_MANAGER=false
PKI="none"                 # none | cert-manager | step-ca
# Monitoring (--monitoring): Prometheus + kube-state-metrics + Grafana
MONITORING=false
MONITORING_NS="monitoring"
PROMETHEUS="install"       # install | in-cluster URL of a Prometheus you already run (Grafana points at it)
GRAFANA="install"          # install | none
PROMETHEUS_RETENTION="7d"
PROMETHEUS_STORAGE_SIZE="" # empty = no PVC (data lost on restart); e.g. 20Gi uses STORAGE_CLASS / cluster default
PROMETHEUS_MEMORY_LIMIT="1536Mi"
GRAFANA_REPLICAS=1
VALUES_PROMETHEUS=""
VALUES_MONITORING_GRAFANA=""
FORCE=false
ASSUME_YES=false
DRY_RUN=false

STATE_DIR="${HOME}/.kagent-local"
LLM_NS="llm"
AGW_NS="agentgateway-system"
KAGENT_NS="kagent"
TEL_NS="telemetry"
OTEL_HTTP="http://otel-collector.telemetry.svc.cluster.local:4318"   # OTLP/HTTP: plain HTTP/1.1, which Substrate's egress gateway can match by Host
PROVIDER_WHY=""
GATEWAY_CLIENT_KEY="via-agentgateway" # placeholder kagent sends to the gateway; real provider keys live only in the gateway
DEFAULT_OPENAI_MODEL="gpt-5.4-nano"
DEFAULT_ANTHROPIC_MODEL="claude-sonnet-5-5"
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# Keys a config file / profile may set (KEY=value lines). Same names as the variables above.
CONFIG_KEYS="CREATE_CLUSTER CLUSTER_NAME WORKERS NODE_CPUS NODE_MEMORY WORKER_CPUS WORKER_MEMORY NODE_IMAGE
CNI CNI_MANIFEST SHARED_IMAGE_STORE REGISTRY_MODE REGISTRY_URL REGISTRY_PORT REGISTRY_NS REGISTRY_NODEPORT REGISTRY_STORAGE REGISTRY_HOSTPATH
INSTALL_KAGENT KAGENT_VERSION PROVIDER MODEL LLM LLM_MODEL LLM_URL LLM_HOST_IP LLM_PVC_SIZE
STORAGE_CLASS STORAGE STORAGE_DEFAULT BLOCK_CLASS FILE_CLASS NFS_SERVER NFS_SHARE NFS_HOST_PATH NFS_MOUNT_OPTIONS
NFS_CONTROLLER_REPLICAS VALUES_CSI_NFS HOSTPATH_CSI_VERSION SNAPSHOTTER_VERSION CSI_NFS_CHART_VERSION
GATEWAY_BACKEND_FILE EXTRA_PROVIDERS ANTHROPIC_MODEL OPENAI_MODEL ANTHROPIC_AUTH ANTHROPIC_KEY_VOLUME BROKER_IMAGE BROKER_REPLICAS
ANTHROPIC_FEDERATION_RULE_ID ANTHROPIC_ORGANIZATION_ID ANTHROPIC_SERVICE_ACCOUNT_ID ANTHROPIC_WORKSPACE_ID EGRESS_LOCKDOWN LOCKDOWN_NAMESPACES TRACING TRACING_BACKEND OTLP_ENDPOINT COLLECTOR_CONFIG_FILE
CERT_MANAGER TRUST_MANAGER PKI ADDONS RENDER_DIR ALL CLUSTER_PROFILE PREFETCH_IMAGES API_TUNNEL API_TUNNEL_PORT GVISOR_STAGE LLM_EGRESS LLM_EGRESS_HOSTS EGRESS_RELAY_INFRA KAGENT_IMAGE_REGISTRY
MONITORING MONITORING_NS PROMETHEUS GRAFANA PROMETHEUS_RETENTION PROMETHEUS_STORAGE_SIZE PROMETHEUS_MEMORY_LIMIT
GRAFANA_REPLICAS VALUES_PROMETHEUS VALUES_MONITORING_GRAFANA PROMETHEUS_CHART_VERSION
WORKERPOOL_REPLICAS GATEWAY_REPLICAS COLLECTOR_REPLICAS OLLAMA_REPLICAS OLLAMA_CPU OLLAMA_MEMORY
OLLAMA_CPU_LIMIT OLLAMA_MEMORY_LIMIT COLLECTOR_CPU COLLECTOR_MEMORY COLLECTOR_MEMORY_LIMIT JAEGER_MEMORY_LIMIT
VALUES_KAGENT VALUES_AGENTGATEWAY VALUES_CERT_MANAGER VALUES_TRUST_MANAGER VALUES_STEP_CA VALUES_CILIUM
VALUES_TEMPO VALUES_GRAFANA
AGW_VERSION GWAPI_VERSION CERT_MANAGER_VERSION TRUST_MANAGER_VERSION CILIUM_VERSION OLLAMA_IMAGE
SUBSTRATE_WORKER_IMAGE OTEL_COLLECTOR_IMAGE JAEGER_IMAGE TEMPO_CHART_VERSION GRAFANA_CHART_VERSION MIN_CONTAINER_VERSION"
BOOL_KEYS="CREATE_CLUSTER SHARED_IMAGE_STORE INSTALL_KAGENT TRACING CERT_MANAGER TRUST_MANAGER STORAGE_DEFAULT ALL MONITORING"
PATH_KEYS="CNI_MANIFEST GATEWAY_BACKEND_FILE COLLECTOR_CONFIG_FILE RENDER_DIR VALUES_KAGENT VALUES_AGENTGATEWAY
VALUES_CERT_MANAGER VALUES_TRUST_MANAGER VALUES_STEP_CA VALUES_CILIUM VALUES_TEMPO VALUES_GRAFANA VALUES_CSI_NFS
VALUES_PROMETHEUS VALUES_MONITORING_GRAFANA"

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
# kubectl apply from stdin; with RENDER_DIR also keep a numbered copy of every manifest.
kapply() {
  local tmp n name
  tmp=$(mktemp "${TMPDIR:-/tmp}/kagent-local.XXXXXX")
  cat > "$tmp"
  if [ -n "$RENDER_DIR" ]; then
    mkdir -p "$RENDER_DIR"
    n=$(find "$RENDER_DIR" -maxdepth 1 -name '*.yaml' | wc -l | tr -d ' ')
    name=$(awk '/^kind:/ && !k {k=tolower($2)} /^  name:/ && !m {m=$2} END {if (k == "") print "manifest"; else print k "-" m}' "$tmp")
    cp "$tmp" "$RENDER_DIR/$(printf '%03d' $((n+1)))-${name}.yaml"
  fi
  if $DRY_RUN; then printf '  [dry-run] kubectl apply:\n'; sed 's/^/    /' "$tmp"; else kubectl apply -f "$tmp"; fi
  rm -f "$tmp"
}
# helm upgrade -i with an optional per-component values file appended last.
helm_up() { # helm_up <values-file-or-empty> <release> <chart> [args...]
  local vf="$1"; shift
  if [ -n "$vf" ]; then
    [ -f "$vf" ] || die "values file not found: $vf"
    run helm upgrade -i "$@" -f "$vf"
  else
    run helm upgrade -i "$@"
  fi
}
confirm() {
  $ASSUME_YES && return 0
  [ -t 0 ] || return 1
  printf '%s [y/N] ' "$1"; read -r a; case "$a" in y|Y|yes|YES) return 0;; *) return 1;; esac
}
# Report only failures that stop the script. With set -E the trap is inherited by $(...)
# subshells, where a non-zero pipeline (e.g. `git rev-parse` outside a checkout) is
# harmless and must not print a scary "failed at line" message.
trap '[ "$BASH_SUBSHELL" -eq 0 ] && bad "failed at line $LINENO: $BASH_COMMAND"' ERR

usage() {
  cat <<'EOF'
Install kagent with Agent Substrate on a local container-based cluster (macOS).

USAGE
  ./install.sh [command] [flags]

COMMANDS
  install          (default) preflight, then install everything selected by flags
  api-tunnel [start|stop|status]
                   run/stop the localhost API forwarder for the local cluster (survives the
                   installer; restart it after a reboot) and point the kubeconfig at it
  mirror-images [IMG...|--list]
                   nodes without internet: copy images atelet pulls itself (agent workload,
                   built-in Harness images claude/codex/golang-adk, worker and sandbox
                   images; default: read from the cluster) byte-for-byte into the local
                   registry, digests unchanged. --list only prints them (to copy them into
                   a registry of your own for --kagent-image-registry HOST[/PATH])
  llm-egress [start|stop|status]
                   relay hosted model APIs (Anthropic/OpenAI) through the Mac for nodes
                   without internet (restart it after a reboot)
  gvisor-assets    nodes without internet: download Substrate's gVisor release on the Mac, put
                   it in the cluster's object store (RustFS) and point SandboxConfig at it
  node-images      pull on the Mac every image a pod can't pull and restart those pods
                   (nodes without internet; e.g. after deploying an example)
  preflight        only check the current kubecontext and print what is missing
  wif-info         print the issuer, JWKS and rule values to register for --anthropic-auth wif
  push-image IMG   copy the linux/arm64 variant of an image into the local registry
                   with the `container` CLI (prints the name to use in pod specs)
  check-images [IMG...]  check that images have a variant for the cluster's CPU
                   (no args: everything this script uses + every image running in
                   the kagent, Substrate, gateway, LLM, telemetry and cert-manager namespaces)
  verify           probe the model path from inside the cluster: through Agent
                   Gateway must work, direct to Ollama / provider APIs must be blocked;
                   also checks the storage class (PVC write/read, snapshot for block)
  verify-storage   only the storage check
  models           list suggested Ollama models for --llm-model

EVERYTHING
  --all                    install every core component: kagent with Agent Substrate, Agent
                           Gateway, monitoring (Prometheus + Grafana) and a local CA
                           (cert-manager root -> intermediate CA + trust-manager). Same as
                           --monitoring --pki cert-manager on top of the defaults. Other flags
                           still apply (e.g. --pki step-ca, --tracing, --llm host)
  --cluster-profile P      auto (default) | local | datacenter: which cluster settings apply
                           local      = Apple container cluster on the Mac: local registry
                                        wired into the nodes, Mac storage (block, default
                                        class), Cilium CNI + node image >= v1.37 when
                                        creating, LLM on the Mac reachable
                           datacenter = a managed cluster: none of the above is touched; no
                                        cluster creation, no node registry config, no storage
                                        provisioner (use --storage-class), external registry only
                           auto       = local with --create-cluster or when the current context
                                        is a `container cluster`, otherwise datacenter
                           (profiles: --profile local-container | datacenter set this and --all)
  --api-tunnel auto|on|off  local cluster behind a VPN: kubectl talks to 127.0.0.1:PORT and a
                           small forwarder (components/api-tunnel, python3) carries each
                           connection into the node with `container exec`, so it doesn't need
                           the route to the node IP that VPNs often take over. The kubeconfig
                           entry is pointed at it (127.0.0.1 is in the API server certificate).
                           auto (default): on for the local profile when the node IP is unreachable
  --api-tunnel-port N      local port (default 16443)
  --llm-egress auto|on|off hosted model APIs through the Mac (nodes without internet): a TLS
                           passthrough relay on the Mac's vmnet IP :443 plus CoreDNS entries for
                           the provider hostnames, so Agent Gateway's calls leave via the laptop.
                           TLS stays end to end. auto: local profile with --prefetch-images on
  --llm-egress-host H      extra hostname for the relay (repeatable)
  --kagent-image-registry R
                           kagent chart global.imageRegistry (kagent's air-gap setting): moves the
                           controller, UI, worker, sandbox and built-in Harness images (claude,
                           codex, golang-adk) to R, same paths and digests (ghcr.io/kagent-dev/X
                           -> R/kagent-dev/X). "local": the installer's registry (--registry) as the nodes reach it
                           (run `mirror-images` first). For any other R, copy the images there
                           yourself first (mirror-images --list). auto (default): "local" (images
                           copied there on every install) for the local profile with
                           --prefetch-images on and the local registry reachable from the nodes;
                           off otherwise. off: images stay on ghcr.io (offline nodes then depend
                           on the Mac relay)
  --gvisor-stage auto|on|off
                           copy the gVisor release atelet needs into the cluster's object store
                           and point SandboxConfig gvisor-default at it (kagent's air-gap steps).
                           on for the local-container profile; elsewhere off (default): offline
                           nodes fetch gVisor through the Mac relay instead,
                           so nothing in the chart is patched. auto: when --prefetch-images is on
  --prefetch-images auto|on|off
                           for nodes without internet (e.g. a locked-down laptop): pull every
                           image on the Mac and let the nodes use it through the shared image
                           store. Before the cluster is created: kubeadm's control-plane images
                           and Cilium; while installing: any image a pod can't pull. auto (default)
                           = on for the local profile with the shared image store

CONFIG
  --config FILE            KEY=value settings (see config.example.env); repeatable, later
                           files win, command-line flags win over files
  --profile NAME           profiles/NAME.env (minimal, local-dev, full, or your own)

CLUSTER
  (default)                use the cluster of the current kubecontext as is
  --create-cluster         create an Apple container cluster (`container cluster create`,
                           apple/container >= 1.7.1, macOS 26+)
  --name NAME              cluster name, also the kubecontext (default: kagent)
  --node-image IMG         node image (default: kindest/node:v1.37.0). v1.35/v1.36 work too: the
                           installer then switches on PodCertificateRequest, ClusterTrustBundle,
                           ClusterTrustBundleProjection and certificates.k8s.io/v1beta1 inside the
                           node after creation. Otherwise >= v1.37:
                           `container cluster` can't set feature gates or runtime-config
  --cpus N / --memory SIZE control-plane (or single) node size (default: 6 / 12g)
  --workers N              worker VMs (default: 0 = single node)
  --worker-cpus N / --worker-memory SIZE   per worker (default: 4 / 8g)
  --cni auto|cilium|kindnet  auto = cilium when --egress-lockdown on, so NetworkPolicy
                           is enforced; kindnet is the bundled default
  --cni-manifest FILE      your own CNI manifest instead (e.g. Calico)
  --no-shared-image-store  don't let nodes use the Mac's local `container` images
  --registry MODE          cluster (default: registry pod inside the cluster; nodes and atelet
                           pull from <node ip>:30500, the Mac loads it through kubectl
                           port-forward, so no route from the Mac to the nodes is needed),
                           local (registry container on the Mac, localhost:5001),
                           external (--registry-url host:port, plain HTTP) or none
  --no-registry            same as --registry none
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
  --llm MODE               none|host|cluster|external
                           host     = Ollama on the Mac (Metal GPU, recommended)
                           cluster  = Ollama StatefulSet in the cluster (CPU only)
                           external = any OpenAI-compatible server (--llm-url), e.g.
                                      LM Studio, vLLM or llama.cpp on the Mac or the LAN
  --llm-url URL            external: base URL, e.g. http://localhost:1234/v1
                           (localhost is rewritten to the Mac's container network address)
  --llm-model TAG          model name (Ollama tag for host/cluster; default: qwen3:8b)
  --llm-host-ip IP         IP the cluster uses to reach Ollama on the Mac (default: the
                           gateway of the `container` default network, e.g. 192.168.64.1)
  --llm-pvc-size SIZE      model cache PVC for --llm cluster (default: 40Gi)

STORAGE
  --storage-class NAME     StorageClass for the PVCs this script creates (Ollama model cache,
                           step-ca DB); also passed to add-ons and examples as STORAGE_CLASS.
                           Use it on clusters whose storage is already managed (no provisioner
                           is installed there). Default: the Mac class below, else the
                           cluster's default StorageClass
  --storage MODE           provisioner for the local Mac (Apple container) cluster only:
                           auto (default: block on an Apple container cluster, none elsewhere)
                           none | block | file | block,file
                           block = EBS-style volumes from the CSI hostpath driver on the node
                                   VM's disk: RWO, raw block, snapshots, expansion
                           file  = NFS (csi-driver-nfs) from the Mac itself: RWX across nodes,
                                   snapshots, expansion; asks before editing /etc/exports (sudo)
  --no-default-storage-class  don't make the Mac class the cluster default
  --nfs-server HOST        file: use this NFS server instead of the Mac (--nfs-share PATH)
  --nfs-path DIR           file: directory the Mac exports (default: /Users/Shared/agentpoc-nfs)
  --nfs-mount-options O    file: default nfsvers=3,tcp,hard,nolock (macOS nfsd serves NFSv3)

GATEWAY / CERTS / PKI
  Agent Gateway is always installed with kagent or --llm: every ModelConfig points at
  it, and it is the only path from the cluster to a model.
  --add-provider P[=MODEL] also offer a hosted model next to the main one (repeatable):
                           anthropic (ANTHROPIC_API_KEY, default claude-sonnet-5-5) or
                           openai (OPENAI_API_KEY, default gpt-5.4-nano). Adds backend P,
                           route /P on Agent Gateway and ModelConfig kagent/P, which agents
                           pick by name. The key is stored only in agentgateway-system.
  --anthropic-auth secret|wif|file   how the gateway authenticates to Claude (default secret):
                           wif  = no static key; claude-key-broker exchanges its service-account
                                  JWT for short-lived Claude tokens (needs ANTHROPIC_FEDERATION_RULE_ID,
                                  ANTHROPIC_ORGANIZATION_ID, ANTHROPIC_SERVICE_ACCOUNT_ID,
                                  optional ANTHROPIC_WORKSPACE_ID; run 'install.sh wif-info' first)
                           file = claude-key-broker reads the key from --anthropic-key-volume FILE
                                  (e.g. Secrets Store CSI + Vault/OpenBao), no Kubernetes Secret
  --gateway-backend FILE   your own AgentgatewayBackend named "models" in
                           agentgateway-system (any provider agentgateway supports:
                           Bedrock, Vertex, Azure OpenAI, ...); needs --model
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

MONITORING
  --monitoring             Prometheus (+ kube-state-metrics, kubelet/cAdvisor, Agent Gateway
                           proxy metrics on :15020, pods annotated prometheus.io/scrape) and
                           Grafana with a Prometheus datasource (+ Jaeger/Tempo with --tracing)
                           in namespace monitoring
  --monitoring-ns NS       namespace (default: monitoring)
  --prometheus install|URL install (default) or the in-cluster URL of your own Prometheus
  --no-grafana             skip Grafana (import into your own)
  --prometheus-retention D default 7d
  --prometheus-storage SIZE  keep Prometheus data on a PVC of SIZE (STORAGE_CLASS / default class)

TRACING
  --tracing                OpenTelemetry Collector + trace backend in namespace telemetry.
                           kagent agents (including Substrate sandbox runtimes) and Agent
                           Gateway export spans: one trace shows agent -> gateway -> LLM.
  --tracing-backend B      jaeger (default, one pod + UI) | tempo (Tempo + Grafana) |
                           otlp (export to --otlp-endpoint, e.g. an existing collector)
  --otlp-endpoint URL      otlp backend target, e.g. http://otel.example:4317
  --collector-config FILE  replace the generated collector config

SCALE AND OVERRIDES
  --values COMP=FILE       extra Helm values for: kagent, agentgateway, cert-manager,
                           trust-manager, step-ca, cilium, tempo, grafana (Tempo's), csi-nfs,
                           prometheus, monitoring-grafana (repeatable)
  --scale COMP=N           workerpool (Substrate sandbox workers), gateway, collector,
                           ollama (--llm cluster StatefulSet), nfs-controller (--storage file),
                           grafana (--monitoring)
  --resources COMP=K=V,..  ollama: cpu, memory, cpu-limit, memory-limit
                           collector: cpu, memory, memory-limit;  jaeger: memory-limit
                           prometheus: memory-limit
  --addon PATH             after install, apply PATH (*.yaml) or run it (*.sh); a
                           directory applies/runs its files in order (repeatable)
  --render-dir DIR         also write every generated manifest to DIR

MISC
  -y, --yes                do not ask before installing host tools (brew) or Ollama
  --dry-run                print what would be done
  -h, --help

EXAMPLES
  # Every core component on a new Apple container cluster, with all local cluster settings
  ./install.sh --all --create-cluster --llm host

  # Every core component on a datacenter cluster (current kubecontext), managed storage
  export OPENAI_API_KEY=sk-...
  ./install.sh --all --cluster-profile datacenter --storage-class fast-ssd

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
# Load KEY=value lines. Only known keys; relative paths resolve against the file's dir.
load_config() {
  local file="$1" dir line key val v out
  [ -f "$file" ] || die "config file not found: $file"
  dir=$(cd "$(dirname "$file")" && pwd)
  while IFS= read -r line || [ -n "$line" ]; do
    line=$(printf '%s' "$line" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    case "$line" in ''|'#'*) continue;; *=*) ;; *) die "${file}: not KEY=value: ${line}";; esac
    key="${line%%=*}"; val="${line#*=}"
    val=$(printf '%s' "$val" | sed 's/[[:space:]]#.*$//; s/[[:space:]]*$//; s/^"\(.*\)"$/\1/; s/^'"'"'\(.*\)'"'"'$/\1/')
    case " $(printf '%s' "$CONFIG_KEYS" | tr '\n' ' ') " in
      *" $key "*) ;;
      *) case "$key" in [A-Z]*_*) continue;; esac   # example-specific keys (e.g. POD_SECURITY_*) are ignored here
         die "${file}: unknown key ${key}";;
    esac
    case " $BOOL_KEYS " in *" $key "*) case "$val" in true|false) ;; *) die "${file}: ${key} must be true or false";; esac;; esac
    case " $(printf '%s' "$PATH_KEYS" | tr '\n' ' ') " in *" $key "*) case "$val" in ''|/*) ;; *) val="${dir}/${val}";; esac;; esac
    if [ "$key" = "ADDONS" ]; then
      out=""; for v in $val; do case "$v" in /*) ;; *) v="${dir}/${v}";; esac; out="${out:+$out }$v"; done; val="$out"
    fi
    printf -v "$key" '%s' "$val"
  done < "$file"
  CONFIG_FILES="${CONFIG_FILES:+$CONFIG_FILES }$file"
}

set_kv() { # set_kv <flag> <COMP=VALUE> -> echoes "COMP VALUE"
  case "$2" in *=*) echo "${2%%=*} ${2#*=}";; *) die "$1 needs COMP=VALUE, got: $2";; esac
}

parse_args() {
  # Config files and profiles first, so any flag can override them.
  local a prev=""
  for a in "$@"; do
    case "$prev" in
      --config) load_config "$a";;
      --profile) load_config "${SCRIPT_DIR}/profiles/${a}.env";;
    esac
    prev="$a"
  done
  if [ $# -gt 0 ]; then
    case "$1" in
      install|preflight|models|verify|verify-storage|wif-info|node-images|gvisor-assets) CMD="$1"; shift;;
      mirror-images) CMD="mirror-images"; shift; MIRROR_IMAGES="$*"; set --;;
      api-tunnel) CMD="api-tunnel"; shift; TUNNEL_ACTION="${1:-start}"; [ $# -eq 0 ] || shift;;
      llm-egress) CMD="llm-egress"; shift; EGRESS_ACTION="${1:-start}"; [ $# -eq 0 ] || shift;;
      check-images) CMD="check-images"; shift; CHECK_IMAGES="$*"; set --;;
      push-image) CMD="push-image"; shift; PUSH_IMAGE="${1:-}"; [ -n "$PUSH_IMAGE" ] || die "push-image needs an image"; shift;;
    esac
  fi
  while [ $# -gt 0 ]; do
    case "$1" in
      --config|--profile) shift;;
      --all) ALL=true;;
      --cluster-profile) CLUSTER_PROFILE="$2"; shift;;
      --prefetch-images) PREFETCH_IMAGES="$2"; shift;;
      --api-tunnel) API_TUNNEL="$2"; shift;;
      --api-tunnel-port) API_TUNNEL_PORT="$2"; shift;;
      --gvisor-stage) GVISOR_STAGE="$2"; shift;;
      --llm-egress) LLM_EGRESS="$2"; shift;;
      --kagent-image-registry) KAGENT_IMAGE_REGISTRY="$2"; shift;;
      --llm-egress-host) LLM_EGRESS_HOSTS="${LLM_EGRESS_HOSTS:+$LLM_EGRESS_HOSTS }$2"; shift;;
      --monitoring) MONITORING=true;;
      --monitoring-ns) MONITORING=true; MONITORING_NS="$2"; shift;;
      --prometheus) MONITORING=true; PROMETHEUS="$2"; shift;;
      --no-grafana) GRAFANA=none;;
      --prometheus-retention) PROMETHEUS_RETENTION="$2"; shift;;
      --prometheus-storage) PROMETHEUS_STORAGE_SIZE="$2"; shift;;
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
      --no-registry) REGISTRY_MODE=none;;
      --registry) REGISTRY_MODE="$2"; shift;;
      --registry-url) REGISTRY_URL="$2"; shift;;
      --cni-manifest) CNI_MANIFEST="$2"; shift;;
      --llm-url) LLM_URL="$2"; shift;;
      --gateway-backend) GATEWAY_BACKEND_FILE="$2"; shift;;
      --anthropic-auth)
        case "$2" in secret|wif|file) ANTHROPIC_AUTH="$2";; *) die "--anthropic-auth: secret, wif or file";; esac
        shift;;
      --anthropic-key-volume) ANTHROPIC_KEY_VOLUME="$2"; ANTHROPIC_AUTH="file"; shift;;
      --add-provider)
        case "${2%%=*}" in anthropic|openai) ;; *) die "--add-provider: anthropic or openai";; esac
        EXTRA_PROVIDERS="${EXTRA_PROVIDERS:+$EXTRA_PROVIDERS }${2%%=*}"
        case "$2" in anthropic=*) ANTHROPIC_MODEL="${2#*=}";; openai=*) OPENAI_MODEL="${2#*=}";; esac
        shift;;
      --tracing-backend) TRACING=true; TRACING_BACKEND="$2"; shift;;
      --otlp-endpoint) OTLP_ENDPOINT="$2"; shift;;
      --collector-config) COLLECTOR_CONFIG_FILE="$2"; shift;;
      --addon) ADDONS="${ADDONS:+$ADDONS }$2"; shift;;
      --render-dir) RENDER_DIR="$2"; shift;;
      --values)
        read -r c v <<< "$(set_kv --values "$2")"
        case "$c" in
          kagent) VALUES_KAGENT="$v";; agentgateway) VALUES_AGENTGATEWAY="$v";;
          cert-manager) VALUES_CERT_MANAGER="$v";; trust-manager) VALUES_TRUST_MANAGER="$v";;
          step-ca) VALUES_STEP_CA="$v";; cilium) VALUES_CILIUM="$v";;
          tempo) VALUES_TEMPO="$v";; grafana) VALUES_GRAFANA="$v";; csi-nfs) VALUES_CSI_NFS="$v";;
          prometheus) VALUES_PROMETHEUS="$v";; monitoring-grafana) VALUES_MONITORING_GRAFANA="$v";;
          *) die "--values: unknown component '$c'";;
        esac; shift;;
      --scale)
        read -r c v <<< "$(set_kv --scale "$2")"
        case "$v" in *[!0-9]*|'') die "--scale ${c}: replicas must be a number";; esac
        case "$c" in
          workerpool) WORKERPOOL_REPLICAS="$v";; gateway) GATEWAY_REPLICAS="$v";;
          collector) COLLECTOR_REPLICAS="$v";; ollama) OLLAMA_REPLICAS="$v";;
          nfs-controller) NFS_CONTROLLER_REPLICAS="$v";; grafana) GRAFANA_REPLICAS="$v";;
          *) die "--scale: unknown component '$c' (workerpool, gateway, collector, ollama, nfs-controller, grafana)";;
        esac; shift;;
      --resources)
        read -r c v <<< "$(set_kv --resources "$2")"
        local kv k val
        for kv in $(echo "$v" | tr ',' ' '); do
          k="${kv%%=*}"; val="${kv#*=}"
          case "$c:$k" in
            ollama:cpu) OLLAMA_CPU="$val";; ollama:memory) OLLAMA_MEMORY="$val";;
            ollama:cpu-limit) OLLAMA_CPU_LIMIT="$val";; ollama:memory-limit) OLLAMA_MEMORY_LIMIT="$val";;
            collector:cpu) COLLECTOR_CPU="$val";; collector:memory) COLLECTOR_MEMORY="$val";;
            collector:memory-limit) COLLECTOR_MEMORY_LIMIT="$val";; jaeger:memory-limit) JAEGER_MEMORY_LIMIT="$val";;
            prometheus:memory-limit) PROMETHEUS_MEMORY_LIMIT="$val";;
            *) die "--resources: unknown setting ${c}:${k}";;
          esac
        done; shift;;
      --force) FORCE=true;;
      --skip-kagent) INSTALL_KAGENT=false;;
      --kagent-version) KAGENT_VERSION="${2#v}"; shift;;
      --provider) PROVIDER="$2"; shift;;
      --kagent-values) VALUES_KAGENT="$2"; shift;;
      --llm) LLM="$2"; shift;;
      --llm-model) LLM_MODEL="$2"; shift;;
      --llm-host-ip) LLM_HOST_IP="$2"; shift;;
      --llm-pvc-size) LLM_PVC_SIZE="$2"; shift;;
      --storage-class) STORAGE_CLASS="$2"; shift;;
      --storage) STORAGE="$2"; shift;;
      --no-default-storage-class) STORAGE_DEFAULT=false;;
      --nfs-server) NFS_SERVER="$2"; shift;;
      --nfs-share) NFS_SHARE="$2"; shift;;
      --nfs-path) NFS_HOST_PATH="$2"; shift;;
      --nfs-mount-options) NFS_MOUNT_OPTIONS="$2"; shift;;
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
  case "$CLUSTER_PROFILE" in auto|local|datacenter) ;; *) die "--cluster-profile must be auto|local|datacenter";; esac
  case "$PREFETCH_IMAGES" in auto|on|off) ;; *) die "--prefetch-images must be auto|on|off";; esac
  case "$API_TUNNEL" in auto|on|off) ;; *) die "--api-tunnel must be auto|on|off";; esac
  case "$GVISOR_STAGE" in auto|on|off) ;; *) die "--gvisor-stage must be auto|on|off";; esac
  case "$LLM_EGRESS" in auto|on|off) ;; *) die "--llm-egress must be auto|on|off";; esac
  case "$API_TUNNEL_PORT" in ''|*[!0-9]*) die "--api-tunnel-port must be a port number";; esac
  case "$PROMETHEUS" in install|http://*|https://*) ;; *) die "--prometheus must be install or an http(s) URL";; esac
  case "$GRAFANA" in install|none) ;; *) die "GRAFANA must be install or none";; esac
  if $ALL; then
    # Every core component. Only switches things on; explicit choices (e.g. --pki step-ca) stay.
    $INSTALL_KAGENT || die "--all installs kagent with Agent Substrate; drop --skip-kagent (or drop --all)"
    MONITORING=true
    [ "$PKI" = "none" ] && PKI="cert-manager"
  fi
  case "$LLM" in none|host|cluster|external) ;; *) die "--llm must be none|host|cluster|external";; esac
  if [ "$LLM" = "external" ] && [ -z "$LLM_URL" ]; then die "--llm external needs --llm-url"; fi
  case "$REGISTRY_MODE" in cluster|local|external|none) ;; *) die "--registry must be cluster|local|external|none";; esac
  case "$REGISTRY_STORAGE" in hostpath|emptydir) ;; *) die "REGISTRY_STORAGE must be hostpath|emptydir";; esac
  if [ "$REGISTRY_MODE" = "external" ] && [ -z "$REGISTRY_URL" ]; then die "--registry external needs --registry-url host:port"; fi
  if [ "$REGISTRY_MODE" = "none" ]; then REGISTRY=false; else REGISTRY=true; fi
  case "$TRACING_BACKEND" in jaeger|tempo|otlp) ;; *) die "--tracing-backend must be jaeger|tempo|otlp";; esac
  if $TRACING && [ "$TRACING_BACKEND" = "otlp" ] && [ -z "$OTLP_ENDPOINT" ]; then die "--tracing-backend otlp needs --otlp-endpoint"; fi
  if [ -n "$GATEWAY_BACKEND_FILE" ] && ! $MODEL_SET && [ -z "$MODEL" ]; then die "--gateway-backend needs --model (the model name kagent sends)"; fi
  case "$PKI" in none|cert-manager|step-ca) ;; *) die "--pki must be none|cert-manager|step-ca";; esac
  case "$STORAGE" in auto|none|block|file|block,file|file,block) ;; *) die "--storage must be auto|none|block|file|block,file";; esac
  if [ -n "$NFS_SERVER" ] && [ -z "$NFS_SHARE" ]; then die "--nfs-server needs --nfs-share PATH"; fi
  [ "$PKI" = "cert-manager" ] && { CERT_MANAGER=true; TRUST_MANAGER=true; }
  if [ "$PROVIDER" = "auto" ]; then
    if [ "$LLM" != "none" ]; then PROVIDER="local"; PROVIDER_WHY="--llm ${LLM}"
    else PROVIDER="openai"; PROVIDER_WHY="no --llm given, so the hosted default; use --llm host|cluster for a local model"; fi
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
  local img="$1" archs src
  # Images in the local mirror are byte-for-byte copies of ghcr.io/kagent-dev/... (same
  # manifests): read the source, since the Mac may not reach the mirror (VPN).
  case "$img" in
    "localhost:${REGISTRY_PORT}/"*|"127.0.0.1:${REGISTRY_PORT}/"*|[0-9]*.[0-9]*.[0-9]*.[0-9]*:[0-9]*/*)
      src=$(printf '%s\n' "$img" | mirror_source_ref)
      if [ -n "$src" ]; then archs=$(image_archs "$src")
      else ok "${img}: in the local registry (copied with its digests; not checked)"; return 0; fi;;
    *) archs=$(image_archs "$img");;
  esac
  case " $archs " in
    *" ? "*|"  ") warn "${img}: could not inspect the manifest (private, not pushed yet, or no crane/skopeo)";;
    *" ${TARGET_ARCH} "*) ok "${img}: ${TARGET_ARCH}${archs:+ (has: ${archs% })}";;
    *) bad "${img}: no linux/${TARGET_ARCH} variant (has: ${archs% }). Rebuild with: container build --arch ${TARGET_ARCH} ... (or docker buildx --platform linux/${TARGET_ARCH})"; ARCH_FAIL=1;;
  esac
}

# Images this script itself pulls or deploys.
script_images() {
  $CREATE_CLUSTER && echo "$NODE_IMAGE"
  $CREATE_CLUSTER && [ "$CNI" = "cilium" ] && [ -z "$CNI_MANIFEST" ] && echo "quay.io/cilium/cilium:v${CILIUM_VERSION}"
  $REGISTRY && echo "$REGISTRY_IMAGE"
  echo "$PROBE_IMAGE"
  echo "alpine:3.22"
  [ "$LLM" = "cluster" ] && echo "$OLLAMA_IMAGE"
  $TRACING && echo "$OTEL_COLLECTOR_IMAGE"
  $TRACING && [ "$TRACING_BACKEND" = "jaeger" ] && echo "$JAEGER_IMAGE"
  $INSTALL_KAGENT && echo "$SUBSTRATE_WORKER_IMAGE"
  return 0
}

# Images running (or configured) in the namespaces this script manages.
cluster_images() {
  local ns
  for ns in kube-system "$KAGENT_NS" ate-system podcertificate-controller-system "$AGW_NS" "$LLM_NS" cert-manager step-ca "$TEL_NS" "$MONITORING_NS"; do
    kubectl get pods -n "$ns" -o jsonpath='{range .items[*]}{range .spec.initContainers[*]}{.image}{"\n"}{end}{range .spec.containers[*]}{.image}{"\n"}{end}{end}' 2>/dev/null || true
  done
  kubectl get pods -A -l app.kubernetes.io/part-of=csi-driver-host-path \
    -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.image}{"\n"}{end}{end}' 2>/dev/null || true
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
# Run <sh -c command> in a throwaway pod in <namespace> and print its output. The pod
# runs detached and its log is read once it finishes: `kubectl run -i` races short pods
# ("couldn't attach ... falling back to streaming logs") and then loses the output, which
# made verify report allowed paths as "no answer" (seen on the Mac).
# Returns 1 when the pod didn't run to completion; the reason is printed to stderr.
probe_run() { # probe_run <namespace> <sh -c command>
  local name="probe-$$-${RANDOM}" ns="$1" phase="" i rc=0
  if ! kubectl run "$name" -n "$ns" --restart=Never --image="$PROBE_IMAGE" \
      --overrides="{\"spec\":{\"securityContext\":{\"runAsNonRoot\":true,\"runAsUser\":100,\"seccompProfile\":{\"type\":\"RuntimeDefault\"}},\"containers\":[{\"name\":\"${name}\",\"securityContext\":{\"allowPrivilegeEscalation\":false,\"capabilities\":{\"drop\":[\"ALL\"]}}}]}}" \
      --command -- sh -c "$2" >/dev/null 2>"${TMPDIR:-/tmp}/$name.err"; then
    tail -n 1 "${TMPDIR:-/tmp}/$name.err" >&2; rm -f "${TMPDIR:-/tmp}/$name.err"; return 1
  fi
  rm -f "${TMPDIR:-/tmp}/$name.err"
  for i in $(seq 1 90); do   # up to ~3 min (image pull + the command's own timeout)
    phase=$(kubectl get pod "$name" -n "$ns" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    case "$phase" in Succeeded|Failed) break;; esac
    sleep 2
  done
  case "$phase" in
    Succeeded|Failed) kubectl logs "$name" -n "$ns" 2>/dev/null | tr -d '\r';;
    *) echo "pod ${ns}/${name} still ${phase:-not created} after 3 min: $(kubectl get pod "$name" -n "$ns" \
         -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null)" >&2; rc=1;;
  esac
  kubectl delete pod "$name" -n "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  return "$rc"
}
probe() { probe_run "$@" 2>/dev/null || true; }

# probe_code <namespace> <curl ... -w '%{http_code}'>: prints the HTTP code ("000" = no
# connection), or "ERR:<reason>" when the probe pod itself didn't run (image pull,
# admission, scheduling), so a broken probe is never mistaken for "blocked".
probe_code() {
  local out err
  err=$(mktemp "${TMPDIR:-/tmp}/kagent-local-probe.XXXXXX")
  out=$(probe_run "$1" "printf 'probe:'; $2" 2>"$err" || true)
  case "$out" in
    *probe:*) out=${out##*probe:}; echo "${out:-000}";;
    *) echo "ERR:$(grep -v '^ *$' "$err" | tail -n 1 | cut -c1-200) (image ${PROBE_IMAGE})";;
  esac
  rm -f "$err"
}

# ----------------------------- prerequisites ---------------------------------
check_host() {
  local git_rev; git_rev=$(git -C "$SCRIPT_DIR" rev-parse --short HEAD 2>/dev/null || true)
  log "install.sh ${INSTALLER_REV}${git_rev:+ (git ${git_rev})}"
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
  if [ -n "$m" ] && [ "$m" -lt 35 ]; then
    die "Agent Substrate needs pod certificates and ClusterTrustBundles: node image >= v1.37, or v1.35/v1.36 with the gates the installer switches on (got ${NODE_IMAGE})"
  fi
  [ -n "$m" ] && [ "$m" -lt 37 ] && ok "node image ${NODE_IMAGE}: the installer switches on the pod-certificate feature gates inside the node after creation"
  if container cluster list -q 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
    ok "cluster already exists; reusing it"
  else
    mkdir -p "$STATE_DIR"
    local cni_file=""
    set -- --name "$CLUSTER_NAME" --node-image "$NODE_IMAGE" --cpus "$NODE_CPUS" --memory "$NODE_MEMORY"
    [ "$WORKERS" -gt 0 ] && set -- "$@" --workers "count=${WORKERS},cpus=${WORKER_CPUS},memory=${WORKER_MEMORY}"
    $SHARED_IMAGE_STORE && set -- "$@" --shared-image-store
    if [ -n "$CNI_MANIFEST" ]; then
      [ -f "$CNI_MANIFEST" ] || die "CNI manifest not found: $CNI_MANIFEST"
      set -- "$@" --cni "$CNI_MANIFEST"; cni_file="$CNI_MANIFEST"
    elif [ "$CNI" = "cilium" ]; then
      # apple/container's documented Cilium setup: plain manifest, Kubernetes IPAM so the
      # pod CIDR doesn't collide with the default 10.0.0.0/8 cluster-pool.
      cni_file="$STATE_DIR/cilium-${CILIUM_VERSION}.yaml"
      run helm repo add cilium https://helm.cilium.io >/dev/null 2>&1 || true
      run helm repo update cilium >/dev/null
      # helm template has no cluster to ask, so it assumes a built-in Kubernetes version;
      # some Helm 4.0.0 builds report v1.20 there, which fails Cilium's
      # kubeVersion check. Tell it the node image's version instead.
      local kube_ver="${NODE_IMAGE##*:}"
      case "$kube_ver" in v[0-9]*.[0-9]*) ;; *) kube_ver="v1.37.0";; esac
      # Nodes without internet get Cilium's images preloaded by tag: reference them by tag too.
      local cilium_set=(--set ipam.mode=kubernetes)
      [ "$PREFETCH_IMAGES" = on ] && cilium_set+=(--set image.useDigest=false --set operator.image.useDigest=false --set envoy.image.useDigest=false)
      if $DRY_RUN; then echo "  [dry-run] helm template cilium cilium/cilium --version ${CILIUM_VERSION} --kube-version ${kube_ver} ${cilium_set[*]} > ${cni_file}"
      else
        helm template cilium cilium/cilium --version "$CILIUM_VERSION" --kube-version "$kube_ver" --namespace kube-system \
          "${cilium_set[@]}" ${VALUES_CILIUM:+-f "$VALUES_CILIUM"} > "$cni_file"
      fi
      set -- "$@" --cni "$cni_file"
    fi
    if [ "$PREFETCH_IMAGES" = on ]; then
      prefetch_cluster_images "${cni_file:-}"
      # kubeadm init inside the node doesn't see the shared image store (seen on a Mac
      # whose nodes have no internet: it hung pulling images the Mac had). So bake the
      # images into a node image of our own, imported into the node's containerd at boot.
      local preload_img a args=() next=false
      if [ -n "$m" ] && [ "$m" -lt 37 ]; then
        :   # the stock < 1.37 node images boot fine without internet; nothing to bake in
      elif preload_img=$(build_preload_node_image "${cni_file:-}"); then
        for a in "$@"; do if $next; then args+=("$preload_img"); next=false; else args+=("$a"); fi
          [ "$a" = "--node-image" ] && next=true; done
        set -- "${args[@]}"
        ok "node image ${preload_img} (${NODE_IMAGE} + control-plane and CNI images)"
      else
        warn "could not build a node image with the images preloaded; using ${NODE_IMAGE} and fixing the node as it boots"
      fi
      # Either way, alias kubeadm's pause tag on the node as soon as it boots (cheap, idempotent).
      local want_pause; want_pause=$($DRY_RUN || control_plane_images | grep '^registry.k8s.io/pause:' | sort -V | tail -1)
      if [ -n "$want_pause" ] && ! $DRY_RUN && { [ -z "$m" ] || [ "$m" -ge 37 ]; }; then ( trap - ERR; set +e; node_early_fixup "$want_pause" ) & fi
    fi
    if $DRY_RUN; then run container cluster create "$@"
    else
      # Keep the full output: kubeadm's error is long and terminals cut it off.
      local create_log="$STATE_DIR/cluster-create.log"
      if ! container cluster create "$@" 2>&1 | tee "$create_log"; then
        bad "container cluster create failed; full output: ${create_log}"
        if grep -qi 'kubeadm init failed' "$create_log"; then
          warn "kubeadm init failed on the node. Its own error is near the end of ${create_log}"
          warn "(grep -A40 'kubeadm init failed' ${create_log}). Common causes:"
          warn " - the node can't pull control-plane images (registry.k8s.io): check the Mac's network/VPN/proxy"
          $SHARED_IMAGE_STORE && warn " - the shared image store: retry with --no-shared-image-store (SHARED_IMAGE_STORE=false)"
          warn " - node image vs apple/container: try --node-image with another kindest/node v1.37.x tag"
        fi
        warn "clean up before retrying: container cluster delete --name ${CLUSTER_NAME}"
        die "cluster ${CLUSTER_NAME} was not created"
      fi
    fi
  fi
  run container cluster write-config --name "$CLUSTER_NAME" >/dev/null
  if ! $DRY_RUN; then
    local ctx; ctx=$(kubectl config get-contexts -o name | grep -x "$CLUSTER_NAME" || kubectl config get-contexts -o name | grep -- "$CLUSTER_NAME" | head -1)
    [ -n "$ctx" ] || die "cluster created, but no kubecontext named like '${CLUSTER_NAME}' was found"
    kubectl config use-context "$ctx" >/dev/null
    api_access   # write-config points at the node IP again; a VPN may hide it
    kubectl wait --for=condition=Ready nodes --all --timeout=5m >/dev/null && ok "nodes Ready (context ${ctx})"
  fi
  if [ -n "$m" ] && [ "$m" -lt 37 ]; then enable_cert_feature_gates; fi
}

# ----------------------------- v1.35 / v1.36 nodes ---------------------------
# `container cluster create` can't pass feature gates or --runtime-config to kubeadm, so on
# a < 1.37 node image switch them on afterwards, inside the nodes: the control-plane static
# pod manifests (the kubelet restarts those pods when the file changes) and every kubelet's
# config. Idempotent: reruns leave already-set flags alone.
CERT_GATES="PodCertificateRequest=true,ClusterTrustBundle=true,ClusterTrustBundleProjection=true"
CERT_RUNTIME_CONFIG="certificates.k8s.io/v1beta1/podcertificaterequests=true,certificates.k8s.io/v1beta1/clustertrustbundles=true"
enable_cert_feature_gates() {
  log "Switching on pod certificates + ClusterTrustBundles (feature gates, certificates.k8s.io/v1beta1) on the nodes"
  local cp_script kl_script node
  cp_script='M=/etc/kubernetes/manifests
for c in kube-apiserver kube-controller-manager kube-scheduler; do
  f=$M/$c.yaml; [ -f "$f" ] || continue
  if grep -q -- "--feature-gates=" "$f"; then
    grep -q "PodCertificateRequest" "$f" || sed -i "s|--feature-gates=\(.*\)|--feature-gates=\1,'"$CERT_GATES"'|" "$f"
  else
    sed -i "s|^\( *\)- $c\$|&\n\1- --feature-gates='"$CERT_GATES"'|" "$f"
  fi
done
f=$M/kube-apiserver.yaml
if grep -q -- "--runtime-config=" "$f"; then
  grep -q "podcertificaterequests" "$f" || sed -i "s|--runtime-config=\(.*\)|--runtime-config=\1,'"$CERT_RUNTIME_CONFIG"'|" "$f"
else
  sed -i "s|^\( *\)- kube-apiserver\$|&\n\1- --runtime-config='"$CERT_RUNTIME_CONFIG"'|" "$f"
fi
grep -c -e PodCertificateRequest -e podcertificaterequests $M/*.yaml'
  # Back up the kubelet config, make sure the file ends with a newline before appending
  # (otherwise "featureGates:" glues onto the last line and the kubelet can't start, so
  # the API server static pod never comes back), and roll back if the kubelet won't run.
  kl_script='f=/var/lib/kubelet/config.yaml
grep -q "PodCertificateRequest" "$f" && exit 0
cp "$f" "$f.pre-gates"
[ -z "$(tail -c1 "$f")" ] || echo >> "$f"
if grep -q "^featureGates:" "$f"; then
  sed -i "s|^featureGates:.*|featureGates:\n  PodCertificateRequest: true\n  ClusterTrustBundle: true\n  ClusterTrustBundleProjection: true|" "$f"
else
  printf "featureGates:\n  PodCertificateRequest: true\n  ClusterTrustBundle: true\n  ClusterTrustBundleProjection: true\n" >> "$f"
fi
systemctl restart kubelet
sleep 15
if ! systemctl is-active -q kubelet; then
  journalctl -u kubelet --no-pager -n 300 | grep -m 8 -iE "panic|fatal|error|depends|unrecognized" >&2
  cp "$f.pre-gates" "$f"; systemctl restart kubelet
  echo "kubelet did not start with the gates; restored $f" >&2; exit 3
fi'
  if $DRY_RUN; then
    echo "  [dry-run] container exec ${CLUSTER_NAME} sh -c <add --feature-gates=${CERT_GATES} and --runtime-config=${CERT_RUNTIME_CONFIG} to the static pod manifests>"
    echo "  [dry-run] container exec <each node> sh -c <add featureGates PodCertificateRequest, ClusterTrustBundle, ClusterTrustBundleProjection to the kubelet config; restart kubelet>"
    return 0
  fi
  # List the nodes BEFORE touching the manifests: the API server restarts right after and
  # kubectl then gets "EOF", which left the kubelets without their gates (seen on the Mac).
  local nodes
  nodes=$(kubectl get nodes -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || true)
  [ -n "$nodes" ] || nodes="$CLUSTER_NAME"
  echo "  · editing the control-plane manifests on ${CLUSTER_NAME} (the API server restarts)"
  container exec "$CLUSTER_NAME" sh -c "$cp_script" >/dev/null || die "could not edit the control-plane manifests on ${CLUSTER_NAME}"
  for node in $nodes; do
    echo "  · kubelet feature gates on ${node}"
    container exec "$node" sh -c "$kl_script" >/dev/null || warn "could not set the kubelet feature gates on ${node} (kubelet log above; config restored)"
  done
  # Wait inside the node first (no tunnel, no VPN), then through kubectl. Every kubectl call
  # has a request timeout: a connection cut by the API server restart must not hang the run.
  local i in_node=""
  echo "  · waiting for the API server to come back inside ${CLUSTER_NAME}"
  for i in $(seq 1 60); do
    in_node=$(container exec "$CLUSTER_NAME" sh -c 'kubectl --kubeconfig /etc/kubernetes/admin.conf --request-timeout=5s api-resources --api-group=certificates.k8s.io -o name 2>/dev/null' 2>/dev/null || true)
    case "$in_node" in *podcertificaterequests*) break;; esac
    sleep 5
  done
  case "$in_node" in *podcertificaterequests*) ;;
    *) die "the API server didn't come back with podcertificaterequests after enabling the gates. Check: container exec ${CLUSTER_NAME} crictl ps -a | grep kube-apiserver; container exec ${CLUSTER_NAME} sh -c 'crictl logs \$(crictl ps -a --name kube-apiserver -q | head -1) 2>&1 | tail -20'";;
  esac
  ok "API server is back with certificates.k8s.io/v1beta1 (checked inside ${CLUSTER_NAME})"
  if ! kubectl --request-timeout=10s api-resources --api-group=certificates.k8s.io -o name 2>/dev/null | grep -q '^podcertificaterequests'; then
    if tunnel_running; then
      warn "kubectl can't reach the API server through the tunnel after the restart; restarting the tunnel"
      kill "$(cat "$TUNNEL_PID_FILE")" 2>/dev/null || true; rm -f "$TUNNEL_PID_FILE"; sleep 1
      api_tunnel_start
    fi
    for i in $(seq 1 12); do
      kubectl --request-timeout=10s api-resources --api-group=certificates.k8s.io -o name 2>/dev/null | grep -q '^podcertificaterequests' && break
      sleep 5
    done
  fi
  kubectl --request-timeout=30s wait --for=condition=Ready nodes --all --timeout=3m >/dev/null || true
  ok "pod certificates and ClusterTrustBundles served (certificates.k8s.io/v1beta1); kubelets have the projection gates"
}

# ----------------------------- local registry --------------------------------
# Prefix to push to / use in pod specs for the configured registry.
registry_prefix() {
  case "$REGISTRY_MODE" in
    external) echo "$REGISTRY_URL";;
    cluster) cluster_registry_endpoint;;
    *) echo "localhost:${REGISTRY_PORT}";;
  esac
}
# cluster mode: the registry pod runs on the first node; every node and atelet pull from
# that node's InternalIP:NodePort (RFC1918, so atelet's go-containerregistry uses HTTP).
CLUSTER_REGISTRY_NODE=""; CLUSTER_REGISTRY_IP=""
cluster_registry_node() {
  if [ -z "$CLUSTER_REGISTRY_IP" ]; then
    if $DRY_RUN; then CLUSTER_REGISTRY_NODE="kagent-control-plane"; CLUSTER_REGISTRY_IP="192.168.64.10"
    else
      CLUSTER_REGISTRY_NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
      [ -n "$CLUSTER_REGISTRY_NODE" ] && CLUSTER_REGISTRY_IP=$(kubectl get node "$CLUSTER_REGISTRY_NODE" \
        -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true)
    fi
  fi
  [ -n "$CLUSTER_REGISTRY_IP" ]
}
cluster_registry_endpoint() { cluster_registry_node && echo "${CLUSTER_REGISTRY_IP}:${REGISTRY_NODEPORT}"; }
# Address nodes and atelet pull from (what --kagent-image-registry local resolves to).
registry_endpoint() {
  local ip
  case "$REGISTRY_MODE" in
    cluster) cluster_registry_endpoint;;
    external) echo "$REGISTRY_URL";;
    local) ip=$(registry_ip); [ -n "$ip" ] && echo "${ip}:5000";;
  esac
}

# In-cluster registry: Deployment + NodePort Service. Its image (registry:3) is pulled like
# any other pod image (shared image store / prefetch on offline nodes).
deploy_cluster_registry() {
  cluster_registry_node || die "--registry cluster: could not read a node's InternalIP"
  local vol
  if [ "$REGISTRY_STORAGE" = hostpath ]; then vol="hostPath: {path: ${REGISTRY_HOSTPATH}, type: DirectoryOrCreate}"
  else vol="emptyDir: {}"; fi
  log "In-cluster registry ${REGISTRY_NS}/registry on node ${CLUSTER_REGISTRY_NODE} (${CLUSTER_REGISTRY_IP}:${REGISTRY_NODEPORT})"
  kapply <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: ${REGISTRY_NS}
  labels: {app.kubernetes.io/part-of: kagent-local}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: registry
  namespace: ${REGISTRY_NS}
  labels: {app: registry, app.kubernetes.io/part-of: kagent-local}
spec:
  replicas: 1
  strategy: {type: Recreate}
  selector: {matchLabels: {app: registry}}
  template:
    metadata:
      labels: {app: registry}
    spec:
      nodeSelector: {kubernetes.io/hostname: "${CLUSTER_REGISTRY_NODE}"}
      tolerations: [{operator: Exists}]
      containers:
      - name: registry
        image: ${REGISTRY_IMAGE}
        imagePullPolicy: IfNotPresent
        env:
        - {name: REGISTRY_STORAGE_DELETE_ENABLED, value: "true"}
        ports: [{containerPort: 5000, name: http}]
        readinessProbe: {httpGet: {path: /v2/, port: 5000}, periodSeconds: 5}
        resources:
          requests: {cpu: 20m, memory: 64Mi}
          limits: {memory: 512Mi}
        volumeMounts: [{name: data, mountPath: /var/lib/registry}]
      volumes:
      - name: data
        ${vol}
---
apiVersion: v1
kind: Service
metadata:
  name: registry
  namespace: ${REGISTRY_NS}
  labels: {app.kubernetes.io/part-of: kagent-local}
spec:
  type: NodePort
  selector: {app: registry}
  ports: [{name: http, port: 5000, targetPort: 5000, nodePort: ${REGISTRY_NODEPORT}}]
YAML
  if ! $DRY_RUN; then
    kubectl -n "$REGISTRY_NS" rollout status deploy/registry --timeout=5m >/dev/null \
      || die "the in-cluster registry didn't start (kubectl -n ${REGISTRY_NS} describe pod -l app=registry)"
  fi
  rm -f "$REGISTRY_UNREACHABLE_FILE"
  ok "in-cluster registry ready: nodes and atelet pull from ${CLUSTER_REGISTRY_IP}:${REGISTRY_NODEPORT}; the Mac loads it through kubectl port-forward"
}

# Can the node reach the registry container over vmnet? A corporate VPN can break that
# path like it breaks Mac -> API server. Without it, images still reach pods through the
# shared image store: push-image keeps the localhost:PORT tag in the Mac's store, and the
# kubelet reads that store over `container`'s own channel (no IP routing).
container_network() { container inspect "$1" 2>/dev/null | tr -d ' \n' | grep -o '"network":"[^"]*"' | head -1 | cut -d'"' -f4; }
REGISTRY_UNREACHABLE_FILE="$STATE_DIR/registry-unreachable"
registry_node_check() {
  $DRY_RUN && return 0
  is_apple_cluster || return 0
  local code nnet rnet
  nnet=$(container_network "$CLUSTER_NAME"); rnet=$(container_network "$REGISTRY_NAME")
  if [ -n "$nnet" ] && [ -n "$rnet" ] && [ "$nnet" != "$rnet" ]; then
    warn "registry ${REGISTRY_NAME} is on network '${rnet}', node ${CLUSTER_NAME} on '${nnet}'"
  fi
  code=$(container exec "$CLUSTER_NAME" sh -c "curl -s -m 5 -o /dev/null -w '%{http_code}' http://$1/v2/ || echo 000" 2>/dev/null | tail -1) || true
  mkdir -p "$STATE_DIR"
  case "$code" in
    200|401) rm -f "$REGISTRY_UNREACHABLE_FILE"
             ok "node ${CLUSTER_NAME} reaches the registry at $1 (network ${nnet:-?}); push-image uses it";;
    *) echo "$1" > "$REGISTRY_UNREACHABLE_FILE"
       if $SHARED_IMAGE_STORE; then
         warn "node ${CLUSTER_NAME} can't reach the registry at $1 (VPN? networks: node ${nnet:-?}, registry ${rnet:-?}). push-image falls back to the shared image store"
       else
         warn "node ${CLUSTER_NAME} can't reach the registry at $1 (VPN? networks: node ${nnet:-?}, registry ${rnet:-?}). push-image falls back to ctr import into each node"
       fi;;
  esac
}
# Fallback without the registry: put an image straight into the nodes. With the shared
# image store the kubelet reads the Mac's store (the tag is already there); without it,
# stream the image into each node's containerd over `container exec` (no IP routing).
node_import_image() { # node_import_image <ref>
  if $SHARED_IMAGE_STORE; then ok "${1} is in the Mac's image store; nodes read it through the shared image store"; return 0; fi
  local tar node; tar="${TMPDIR:-/tmp}/import-$$.tar"
  run container image save --output "$tar" "$1" >/dev/null || die "container image save ${1} failed"
  for node in $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}' 2>/dev/null || echo "$CLUSTER_NAME"); do
    if $DRY_RUN; then echo "  [dry-run] container exec -i ${node} ctr -n k8s.io images import - < ${tar}"; continue; fi
    container exec -i "$node" ctr -n k8s.io images import --all-platforms - < "$tar" >/dev/null \
      && ok "imported ${1} into ${node}" || warn "ctr import of ${1} into ${node} failed"
  done
  rm -f "$tar"
}

# The local registry container's IP on the vmnet network (what the nodes dial).
# container 1.x reports networks[].ipv4Address ("192.168.64.5/24"), 0.x networks[].address;
# right after `run -d` the address can still be empty, so retry for a bit.
registry_ip() {
  local i insp ip=""
  $DRY_RUN && { echo "192.168.64.10"; return 0; }
  for i in $(seq 1 20); do
    insp=$(container inspect "$REGISTRY_NAME" 2>/dev/null || true)
    ip=$(printf '%s' "$insp" | json_ipv4 ipv4Address)
    [ -n "$ip" ] || ip=$(printf '%s' "$insp" | json_ipv4 address)
    [ -n "$ip" ] || ip=$(printf '%s' "$insp" | json_ipv4 ipv4)
    [ -n "$ip" ] && break
    sleep 1
  done
  echo "$ip"
}

setup_registry() {
  local reg_ip="" endpoint aliases
  if [ "$REGISTRY_MODE" = "external" ]; then
    log "External registry ${REGISTRY_URL} (plain HTTP)"
    endpoint="$REGISTRY_URL"; aliases="$REGISTRY_URL"; reg_ip="${REGISTRY_URL%%:*}"
  elif [ "$REGISTRY_MODE" = "cluster" ]; then
    deploy_cluster_registry
    endpoint=$(cluster_registry_endpoint); aliases="${endpoint} localhost:${REGISTRY_PORT}"
  else
    log "Local registry ${REGISTRY_NAME} on localhost:${REGISTRY_PORT}"
    have container || { warn "Apple's container CLI not available; skipping the local registry"; return 0; }
    if container inspect "$REGISTRY_NAME" >/dev/null 2>&1; then
      run container start "$REGISTRY_NAME" >/dev/null 2>&1 || true
    else
      run container run -d --name "$REGISTRY_NAME" -p "127.0.0.1:${REGISTRY_PORT}:5000" "$REGISTRY_IMAGE" >/dev/null
    fi
    reg_ip=$(registry_ip)
    [ -n "$reg_ip" ] || { warn "could not read the registry container's IP; nodes can't be wired to it (container inspect kagent-registry shows its networks)"; return 0; }
    endpoint="${reg_ip}:5000"; aliases="localhost:${REGISTRY_PORT} ${reg_ip}:5000 ${REGISTRY_NAME}:5000"
    ok "registry running at ${endpoint} (push from the Mac to localhost:${REGISTRY_PORT})"
    registry_node_check "$endpoint"
  fi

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
    server = "http://${endpoint}"
    [host."http://${endpoint}"]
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
      annotations: {kagent-local/registry: "${endpoint}"}
    spec:
      tolerations: [{operator: Exists}]
      containers:
      - name: write-hosts-toml
        image: alpine:3.22
        command: ["sh", "-c"]
        args:
        - |
          for d in ${aliases}; do
            mkdir -p "/certs.d/\$d" && cp /cfg/hosts.toml "/certs.d/\$d/hosts.toml"
          done
          echo "wrote hosts.toml for ${aliases} -> ${endpoint}"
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
    host: "$(registry_prefix)"
    hostFromContainerRuntime: "${endpoint}"
    hostFromClusterNetwork: "${endpoint}"
    help: "https://github.com/apple/container/blob/main/docs/cluster.md"
EOF
  $DRY_RUN || kubectl -n kube-system rollout status ds/local-registry-hosts --timeout=3m >/dev/null && ok "every node pulls $(registry_prefix)/* from ${endpoint}"
  is_apple_cluster && $SHARED_IMAGE_STORE && ok "tip: with --shared-image-store, images in 'container image list' work in pods without a push"
  return 0
}

push_image() {
  local src="$1" path="$1" first
  # Drop a leading registry host (ghcr.io/..., localhost:5000/...) but keep docker hub org/name.
  first="${src%%/*}"
  case "$src" in */*) case "$first" in *.*|*:*|localhost) path="${src#*/}";; esac;; esac
  local dst; dst="$(registry_prefix)/${path}"; local archs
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
  if [ "$REGISTRY_MODE" = cluster ] && ! $DRY_RUN; then
    # Push through kubectl port-forward; pods pull the same path from <node ip>:NodePort.
    ensure_local_registry || die "can't reach the in-cluster registry through kubectl port-forward"
    local pdst="${LOCAL_REGISTRY_DEST}/${path}" rc=0
    run container image tag "$src" "$pdst"
    run container image push --scheme http --platform "linux/${TARGET_ARCH}" "$pdst" || rc=$?
    registry_tunnel_stop
    [ "$rc" = 0 ] || die "push through the port-forward failed"
    ok "pushed linux/${TARGET_ARCH}. Use image: ${dst}"
    return 0
  fi
  run container image tag "$src" "$dst"
  if [ "$REGISTRY_MODE" != external ] && [ -f "$REGISTRY_UNREACHABLE_FILE" ]; then
    warn "nodes can't reach the local registry (found by install); putting ${dst} on the nodes directly"
    node_import_image "$dst"; ok "use image: ${dst} with imagePullPolicy: IfNotPresent"
  elif run container image push --scheme http --platform "linux/${TARGET_ARCH}" "$dst"; then
    ok "pushed linux/${TARGET_ARCH}. Use image: ${dst}"
  elif [ "$REGISTRY_MODE" != external ]; then
    warn "push to $(registry_prefix) failed; putting ${dst} on the nodes directly"
    node_import_image "$dst"; ok "use image: ${dst} with imagePullPolicy: IfNotPresent"
  else
    die "push to $(registry_prefix) failed"
  fi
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
  local cv cminor
  cv=$(kubectl version -o json 2>/dev/null | grep -A8 '"clientVersion"' | grep -m1 gitVersion | grep -o 'v[0-9][^"]*' || true)
  cminor=$(printf '%s' "$cv" | cut -d. -f2 | sed 's/[^0-9].*//')
  if [ -n "$cminor" ] && [ -n "$minor" ] && [ $((minor - cminor)) -gt 1 ]; then
    warn "kubectl ${cv} is more than one minor version behind the cluster (${sv}); upgrade it: brew upgrade kubectl"
  fi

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
  node_egress_check
  storage_preflight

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
LLM_SVC_HOST="llm.${LLM_NS}.svc.cluster.local"   # one in-cluster name for every LLM mode
LLM_SVC_PORT=11434
LLM_BASE_PATH="/v1"
LLM_BACKEND_HOST=""   # what Agent Gateway dials; defaults to LLM_SVC_HOST
LLM_DIRECT_IP=""      # a host-side IP to carve out of the egress lockdown (host / external-on-Mac)

# Headless Service "llm" + EndpointSlice -> an address outside the cluster.
llm_endpoint_service() { # llm_endpoint_service <ip> <port> <mode>
  kubectl create namespace "$LLM_NS" --dry-run=client -o yaml | kapply >/dev/null
  kapply <<EOF
apiVersion: v1
kind: Service
metadata:
  name: llm
  namespace: ${LLM_NS}
  labels: {app.kubernetes.io/part-of: kagent-local, kagent-local/llm-mode: $3}
spec:
  clusterIP: None
  ports:
  - {name: http, port: $2, targetPort: $2, protocol: TCP}
---
apiVersion: discovery.k8s.io/v1
kind: EndpointSlice
metadata:
  name: llm-host
  namespace: ${LLM_NS}
  labels:
    kubernetes.io/service-name: llm
    endpointslice.kubernetes.io/managed-by: kagent-local
addressType: IPv4
endpoints:
- addresses: ["$1"]
ports:
- {name: http, port: $2, protocol: TCP}
EOF
}

# --llm external: any OpenAI-compatible server. localhost means "this Mac".
install_llm_external() {
  log "External OpenAI-compatible LLM: ${LLM_URL} (model ${LLM_MODEL})"
  local rest hostport host port path
  case "$LLM_URL" in http://*) rest="${LLM_URL#http://}";; https://*) die "--llm-url https: use --gateway-backend with a TLS backend policy instead";; *) die "--llm-url must start with http://";; esac
  hostport="${rest%%/*}"; path="/${rest#*/}"; [ "$path" = "/${rest}" ] && path=""
  host="${hostport%%:*}"; port="${hostport##*:}"; [ "$port" = "$hostport" ] && port=80
  LLM_SVC_PORT="$port"; LLM_BASE_PATH="${path%/}"
  case "$host" in
    localhost|127.0.0.1)
      host=$(host_ip_for_cluster)
      [ -n "$host" ] || die "could not find the container network gateway; pass --llm-host-ip"
      warn "the server must listen on ${host} (or 0.0.0.0), not only on 127.0.0.1"
      LLM_DIRECT_IP="$host"; llm_endpoint_service "$host" "$port" external;;
    *[!0-9.]*) LLM_BACKEND_HOST="$host"   # a DNS name: Agent Gateway dials it directly
      warn "egress lockdown can't carve out a hostname; if ${host} is on a private network, pods could reach it directly";;
    *) LLM_DIRECT_IP="$host"; llm_endpoint_service "$host" "$port" external;;
  esac
  ok "Agent Gateway will call ${LLM_BACKEND_HOST:-$LLM_SVC_HOST}:${port}${LLM_BASE_PATH}/chat/completions"
}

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

  LLM_DIRECT_IP="$ip"
  llm_endpoint_service "$ip" "$LLM_SVC_PORT" host
}

install_llm_cluster() {
  log "Ollama in the cluster (namespace ${LLM_NS}, model ${LLM_MODEL}, ${OLLAMA_REPLICAS} replica(s), CPU only)"
  kubectl create namespace "$LLM_NS" --dry-run=client -o yaml | kapply >/dev/null
  local limits=""
  [ -n "$OLLAMA_CPU_LIMIT" ] && limits="cpu: \"${OLLAMA_CPU_LIMIT}\""
  [ -n "$OLLAMA_MEMORY_LIMIT" ] && limits="${limits:+$limits, }memory: ${OLLAMA_MEMORY_LIMIT}"
  kapply <<EOF
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: ollama
  namespace: ${LLM_NS}
  labels: {app: ollama, app.kubernetes.io/part-of: kagent-local}
spec:
  serviceName: llm
  replicas: ${OLLAMA_REPLICAS}
  podManagementPolicy: Parallel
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
          requests: {cpu: "${OLLAMA_CPU}", memory: ${OLLAMA_MEMORY}}
          limits: {${limits}}
        volumeMounts:
        - {name: models, mountPath: /root/.ollama}
  volumeClaimTemplates:
  - metadata: {name: models}
    spec:
      accessModes: ["ReadWriteOnce"]${STORAGE_CLASS:+
      storageClassName: ${STORAGE_CLASS}}
      resources:
        requests:
          storage: ${LLM_PVC_SIZE}
---
apiVersion: v1
kind: Service
metadata:
  name: llm
  namespace: ${LLM_NS}
spec:
  selector: {app: ollama}
  ports:
  - {name: http, port: ${LLM_SVC_PORT}, targetPort: http}
EOF
  run kubectl -n "$LLM_NS" rollout status statefulset/ollama --timeout=15m
  log "Pulling ${LLM_MODEL} in each replica (first time can take a while)"
  local pod
  if $DRY_RUN; then echo "  [dry-run] kubectl exec <each ollama pod> -- ollama pull ${LLM_MODEL}"
  else
    for pod in $(kubectl -n "$LLM_NS" get pods -l app=ollama -o name); do
      kubectl -n "$LLM_NS" exec "$pod" -- ollama pull "$LLM_MODEL"
    done
  fi
}

verify_llm() {
  $DRY_RUN && return 0
  log "Checking the model server from the Agent Gateway namespace"
  local out
  local url="http://${LLM_BACKEND_HOST:-$LLM_SVC_HOST}:${LLM_SVC_PORT}${LLM_BASE_PATH}"
  out=$(probe "$AGW_NS" "curl -fsS -m 10 ${url}/models")
  if printf '%s' "$out" | grep -q "\"${LLM_MODEL}\""; then ok "${LLM_MODEL} reachable from ${AGW_NS}"
  else warn "could not confirm ${LLM_MODEL} at ${url} (got: ${out:-nothing}). Check the server listens on the container network address and the macOS firewall"; fi
}

# ----------------------------- Agent Gateway ---------------------------------
AGW_URL="http://agentgateway-proxy.${AGW_NS}.svc.cluster.local/v1"

install_agentgateway() {
  log "Agent Gateway ${AGW_VERSION} (Gateway API v${GWAPI_VERSION})"
  run kubectl apply --server-side --force-conflicts -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/v${GWAPI_VERSION}/standard-install.yaml" >/dev/null
  ok "Gateway API CRDs"
  run helm upgrade -i agentgateway-crds oci://cr.agentgateway.dev/charts/agentgateway-crds \
    --create-namespace --namespace "$AGW_NS" --version "$AGW_VERSION" --wait
  helm_up "$VALUES_AGENTGATEWAY" agentgateway oci://cr.agentgateway.dev/charts/agentgateway \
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
  if $DRY_RUN; then
    [ -z "$GATEWAY_REPLICAS" ] || echo "  [dry-run] kubectl -n ${AGW_NS} scale deploy/agentgateway-proxy --replicas=${GATEWAY_REPLICAS}"
    return 0
  fi
  if kubectl -n "$AGW_NS" wait gateway/agentgateway-proxy --for=condition=Programmed --timeout=3m >/dev/null 2>&1; then
    ok "gateway agentgateway-proxy programmed"
    if [ -n "$GATEWAY_REPLICAS" ]; then
      if kubectl -n "$AGW_NS" scale deploy/agentgateway-proxy --replicas="$GATEWAY_REPLICAS" >/dev/null; then
        ok "agentgateway-proxy scaled to ${GATEWAY_REPLICAS} (the controller may reset this; use --values agentgateway=... or an HPA addon for a lasting setting)"
      else warn "could not scale agentgateway-proxy"; fi
    fi
  else
    warn "gateway not Programmed yet; check: kubectl -n ${AGW_NS} describe gateway agentgateway-proxy"
  fi
}

# The one model route: /v1/* on agentgateway-proxy -> AgentgatewayBackend "models".
# kagent always speaks OpenAI chat completions to the gateway; agentgateway forwards
# to Ollama's OpenAI-compatible API or to OpenAI / Anthropic (translating for Anthropic).
gateway_model_route() {
  local provider_yaml auth_yaml="" key="" keyvar secret
  [ -n "$GATEWAY_BACKEND_FILE" ] && PROVIDER="custom"
  case "$PROVIDER" in
    custom) provider_yaml="";;
    local)
      provider_yaml="      openai:
        model: \"${MODEL}\"
      host: ${LLM_BACKEND_HOST:-$LLM_SVC_HOST}
      port: ${LLM_SVC_PORT}
      path: ${LLM_BASE_PATH}/chat/completions";;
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
  if [ -n "$GATEWAY_BACKEND_FILE" ]; then
    [ -f "$GATEWAY_BACKEND_FILE" ] || die "gateway backend file not found: $GATEWAY_BACKEND_FILE"
    if ! grep -q 'kind: *AgentgatewayBackend' "$GATEWAY_BACKEND_FILE" || ! grep -q 'name: *models' "$GATEWAY_BACKEND_FILE"; then
      die "${GATEWAY_BACKEND_FILE} must define an AgentgatewayBackend named 'models'"
    fi
    kapply < "$GATEWAY_BACKEND_FILE"
    ok "custom backend from ${GATEWAY_BACKEND_FILE}"
    provider_yaml=""
  fi
  [ -n "$provider_yaml" ] && kapply <<EOF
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
EOF
  kapply <<EOF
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
# Where the collector sends traces, per backend.
collector_exporter() {
  case "$TRACING_BACKEND" in
    jaeger) printf '      otlp/backend:\n        endpoint: jaeger.%s.svc.cluster.local:4317\n        tls: {insecure: true}\n' "$TEL_NS";;
    tempo)  printf '      otlp/backend:\n        endpoint: tempo.%s.svc.cluster.local:4317\n        tls: {insecure: true}\n' "$TEL_NS";;
    otlp)   local ins=false; case "$OTLP_ENDPOINT" in http://*) ins=true;; esac
            printf '      otlp/backend:\n        endpoint: %s\n        tls: {insecure: %s}\n' "$OTLP_ENDPOINT" "$ins";;
  esac
}

install_jaeger() {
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
          limits: {memory: ${JAEGER_MEMORY_LIMIT}}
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
EOF
  $DRY_RUN || { kubectl -n "$TEL_NS" rollout status deploy/jaeger --timeout=5m >/dev/null && ok "jaeger ready"; }
}

install_tempo() {
  run helm repo add grafana https://grafana.github.io/helm-charts >/dev/null 2>&1 || true
  run helm repo update grafana >/dev/null
  local tv="$STATE_DIR/tempo-values.yaml" gv="$STATE_DIR/grafana-values.yaml"
  mkdir -p "$STATE_DIR"
  cat > "$tv" <<EOF
persistence: {enabled: false}
tempo:
  receivers:
    otlp:
      protocols:
        grpc: {endpoint: "0.0.0.0:4317"}
        http: {endpoint: "0.0.0.0:4318"}
EOF
  cat > "$gv" <<EOF
datasources:
  datasources.yaml:
    apiVersion: 1
    datasources:
    - name: Tempo
      type: tempo
      uid: tempo
      access: proxy
      url: http://tempo.${TEL_NS}.svc.cluster.local:3100
      isDefault: true
EOF
  if [ -n "$VALUES_TEMPO" ]; then
    helm_up "$VALUES_TEMPO" tempo grafana/tempo -n "$TEL_NS" --version "$TEMPO_CHART_VERSION" -f "$tv" --wait
  else
    run helm upgrade -i tempo grafana/tempo -n "$TEL_NS" --version "$TEMPO_CHART_VERSION" -f "$tv" --wait
  fi
  if [ -n "$GRAFANA_CHART_VERSION" ]; then
    helm_up "$VALUES_GRAFANA" grafana grafana/grafana -n "$TEL_NS" --version "$GRAFANA_CHART_VERSION" -f "$gv" --wait
  else
    helm_up "$VALUES_GRAFANA" grafana grafana/grafana -n "$TEL_NS" -f "$gv" --wait
  fi
  ok "Tempo + Grafana (admin password: kubectl -n ${TEL_NS} get secret grafana -o jsonpath='{.data.admin-password}' | base64 -d)"
}

install_tracing() {
  log "Tracing: OpenTelemetry Collector -> ${TRACING_BACKEND} (namespace ${TEL_NS})"
  kubectl create namespace "$TEL_NS" --dry-run=client -o yaml | kapply >/dev/null
  case "$TRACING_BACKEND" in
    jaeger) install_jaeger;;
    tempo) install_tempo;;
    otlp) ok "exporting to ${OTLP_ENDPOINT}";;
  esac
  local cfg
  if [ -n "$COLLECTOR_CONFIG_FILE" ]; then
    [ -f "$COLLECTOR_CONFIG_FILE" ] || die "collector config not found: $COLLECTOR_CONFIG_FILE"
    cfg=$(sed 's/^/    /' "$COLLECTOR_CONFIG_FILE")
  else
    cfg=$(cat <<EOF
    receivers:
      otlp:
        protocols:
          grpc: {endpoint: 0.0.0.0:4317}
          http: {endpoint: 0.0.0.0:4318}
    processors:
      batch: {}
      memory_limiter: {check_interval: 1s, limit_percentage: 80, spike_limit_percentage: 20}
    exporters:
$(collector_exporter)
    extensions:
      health_check: {endpoint: 0.0.0.0:13133}
    service:
      extensions: [health_check]
      pipelines:
        traces:
          receivers: [otlp]
          processors: [memory_limiter, batch]
          exporters: [otlp/backend]
EOF
)
  fi
  kapply <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: otel-collector
  namespace: ${TEL_NS}
data:
  config.yaml: |
${cfg}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: otel-collector
  namespace: ${TEL_NS}
  labels: {app: otel-collector, app.kubernetes.io/part-of: kagent-local}
spec:
  replicas: ${COLLECTOR_REPLICAS}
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
          requests: {cpu: ${COLLECTOR_CPU}, memory: ${COLLECTOR_MEMORY}}
          limits: {memory: ${COLLECTOR_MEMORY_LIMIT}}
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
    kubectl -n "$TEL_NS" rollout status deploy/otel-collector --timeout=5m >/dev/null && ok "otel-collector ready (${COLLECTOR_REPLICAS} replica(s))"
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

# kagent Helm values for tracing. kagent 1.0: config.telemetry (controller) and
# config.runtimeDefaults.telemetry (every agent runtime, Substrate sandboxes included).
# HTTP endpoints include the signal path. kagent adds the runtime's OTLP endpoint to
# its Substrate egress destinations itself.
kagent_tracing_values() {
  cat <<EOF
config:
  telemetry:
    traces: {endpoint: "${OTEL_HTTP}/v1/traces", protocol: http/protobuf}
  runtimeDefaults:
    telemetry:
      traces: {endpoint: "${OTEL_HTTP}/v1/traces", protocol: http/protobuf}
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
  if [ "$EGRESS_LOCKDOWN" != "on" ]; then
    # Off also removes what an earlier run with the lockdown created (NetworkPolicies and
    # Cilium policies labelled part-of=kagent-local). Substrate's own policies stay.
    if ! $DRY_RUN; then
      kubectl delete networkpolicy -A -l app.kubernetes.io/part-of=kagent-local --ignore-not-found 2>/dev/null | sed 's/^/  /' || true
      if kubectl get crd ciliumnetworkpolicies.cilium.io >/dev/null 2>&1; then
        kubectl delete ciliumnetworkpolicy -A -l app.kubernetes.io/part-of=kagent-local --ignore-not-found 2>/dev/null | sed 's/^/  /' || true
      fi
    fi
    warn "egress lockdown off: no installer network policies; sandboxed agents still leave only through Substrate's egress, other kagent pods could bypass Agent Gateway"
    return 0
  fi
  log "NetworkPolicies: models only through Agent Gateway"
  local host_ip="" host_range="" ns apis="" a cidr blocks=""
  host_ip="$LLM_DIRECT_IP"
  [ -z "$host_ip" ] && host_ip=$(kubectl -n "$LLM_NS" get endpointslice llm-host -o jsonpath='{.endpoints[0].addresses[0]}' 2>/dev/null || true)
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

  # Only the kagent namespace. ate-system is Substrate's own: it ships its NetworkPolicies,
  # and sandboxed agents leave only through atenet-egress, which is default-deny and allows
  # just what kagent derives from ModelConfigs (the gateway) plus EgressPolicies. A blanket
  # policy there also restricted ate-controller, atelet, rustfs and postgres.
  if ! $DRY_RUN && kubectl -n ate-system get networkpolicy models-via-agentgateway-only >/dev/null 2>&1; then
    kubectl -n ate-system delete networkpolicy models-via-agentgateway-only >/dev/null && ok "removed the old ate-system policy (Substrate's atenet-egress enforces this there)"
  fi
  for ns in ${LOCKDOWN_NAMESPACES:-$KAGENT_NS}; do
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
    ok "${LLM_NS}: the in-cluster LLM accepts traffic only from ${AGW_NS}"
  fi
  # Cilium doesn't let ipBlock rules select cluster nodes (its default
  # policy-cidr-match-mode), and the API server runs on the control-plane node, so the
  # policy above would cut the kagent controller and Substrate off from the API server
  # (kagent UI: "Could not load model configurations: the operation timed out").
  # Allow it by entity; Cilium adds this to the NetworkPolicy's allows.
  if kubectl get crd ciliumnetworkpolicies.cilium.io >/dev/null 2>&1 || { $DRY_RUN && [ "$CNI" = "cilium" ]; }; then
    if ! $DRY_RUN; then kubectl -n ate-system delete ciliumnetworkpolicy allow-kube-apiserver --ignore-not-found >/dev/null 2>&1 || true; fi
    for ns in ${LOCKDOWN_NAMESPACES:-$KAGENT_NS}; do
      if ! $DRY_RUN && ! kubectl get ns "$ns" >/dev/null 2>&1; then continue; fi
      kapply >/dev/null <<EOF
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: allow-kube-apiserver
  namespace: ${ns}
  labels: {app.kubernetes.io/part-of: kagent-local}
spec:
  endpointSelector: {}
  egress:
  - toEntities: [kube-apiserver]
EOF
    done
    ok "Cilium: kagent pods may reach the API server (toEntities kube-apiserver)"
  fi
  if [ "$CLUSTER_PROFILE" = local ] && ! $DRY_RUN && ! kubectl -n kube-system get ds cilium >/dev/null 2>&1; then
    warn "no Cilium found: the bundled kindnet may not enforce NetworkPolicy. './install.sh verify' shows"
    warn "whether direct paths are really blocked; if not, recreate the cluster with --cni cilium"
  fi
}

# ----------------------------- gVisor for nodes without internet -------------
# atelet downloads gVisor from storage.googleapis.com (SandboxConfig gvisor-default) and
# fails offline ("Object-store ... InvalidArgument", seen on the Mac). kagent's air-gap
# guide: put the release in the bundled RustFS under s3://ate-snapshots/sandbox-assets/
# gvisor/..., point the default version at it, disable the other versions, restart atelet.
stage_gvisor_assets() {
  log "gVisor release from the Mac into the cluster's object store (nodes have no internet)"
  if $DRY_RUN; then
    echo "  [dry-run] download the gvisor-default ${TARGET_ARCH:-arm64} tarball on the Mac, check sha256, upload to s3://ate-snapshots/sandbox-assets/gvisor/... via a RustFS port-forward"
    echo "  [dry-run] kubectl patch sandboxconfig gvisor-default (s3:// URL, other versions Disabled); kubectl -n ate-system rollout restart ds/atelet"
    return 0
  fi
  have python3 || { warn "gVisor staging needs python3 (xcode-select --install)"; return 0; }
  kubectl get sandboxconfig gvisor-default >/dev/null 2>&1 || { warn "no SandboxConfig gvisor-default yet (is Agent Substrate installed?); skipping gVisor staging"; return 0; }
  detect_target_arch
  local dir="$STATE_DIR/gvisor" ak="" sk="" port=19000 pf patch env
  mkdir -p "$dir"
  kubectl get sandboxconfig gvisor-default -o json > "$dir/sandboxconfig.json"
  # RustFS keys: from the Deployment's env (values or secret refs), else the chart defaults.
  env=$(kubectl -n ate-system get deploy rustfs -o jsonpath='{range .spec.template.spec.containers[0].env[*]}{.name}={.value}{"\n"}{end}' 2>/dev/null || true)
  ak=$(printf '%s\n' "$env" | grep -iE '^[A-Z_]*ACCESS_KEY=' | head -1 | cut -d= -f2-)
  sk=$(printf '%s\n' "$env" | grep -iE '^[A-Z_]*SECRET_KEY=' | head -1 | cut -d= -f2-)
  [ -n "$ak" ] || ak=rustfsadmin; [ -n "$sk" ] || sk=rustfsadmin
  kubectl -n ate-system port-forward svc/rustfs "${port}:9000" >"$dir/port-forward.log" 2>&1 &
  pf=$!
  sleep 3
  if ! patch=$(python3 "$SCRIPT_DIR/components/gvisor-stage/gvisor_stage.py" --config "$dir/sandboxconfig.json" \
        --arch "${TARGET_ARCH:-arm64}" --cache "$dir" --endpoint "http://127.0.0.1:${port}" --access-key "$ak" --secret-key "$sk"); then
    kill "$pf" 2>/dev/null || true
    warn "gVisor staging failed (see above). Sandboxed agents stay at 'waiting for the ActorTemplate golden snapshot'"
    return 0
  fi
  kill "$pf" 2>/dev/null || true
  if [ "$patch" = "[]" ]; then ok "SandboxConfig gvisor-default already uses the object store"; return 0; fi
  kubectl patch sandboxconfig gvisor-default --type=json -p "$patch" >/dev/null || { warn "could not patch SandboxConfig gvisor-default"; return 0; }
  kubectl -n ate-system rollout restart ds/atelet >/dev/null 2>&1 || true
  ok "gVisor served from s3://ate-snapshots (SandboxConfig gvisor-default patched, atelet restarted). A substrate chart upgrade resets this: rerun './agentpocctl gvisor-assets'"
}

# 'kagent install' (re)applies the Substrate chart, which resets SandboxConfig gvisor-default
# to the gs:// URLs, and then waits for the kagent-default worker, whose sandbox runtime
# can't download gVisor offline ("SandboxRuntimeSyncFailed ... object-store plugin rejected
# the request", seen on the Mac). So while kagent installs, re-point it whenever it shows gs://.
GVISOR_WATCH_PID=""
# Off by default now that the relay reaches GCS: patching the SandboxConfig makes Helm 4's
# server-side apply of the substrate chart conflict. "on" (or "auto") keeps the old way.
gvisor_stage_wanted() { [ "$GVISOR_STAGE" = on ] || [ "$GVISOR_STAGE" = auto ]; }
gvisor_default_is_remote() {
  kubectl get sandboxconfig gvisor-default -o json 2>/dev/null | ARCH="${TARGET_ARCH:-arm64}" python3 -c '
import json, os, sys
s = json.load(sys.stdin)["spec"]
v = [x for x in s["versions"] if x["name"] == s["defaultVersion"]][0]
url = v.get("assets", {}).get(os.environ["ARCH"], {}).get("gvisor", {}).get("url", "")
sys.exit(0 if url.startswith(("gs://", "https://")) else 1)' 2>/dev/null
}
gvisor_watch_start() {
  gvisor_stage_wanted && ! $DRY_RUN && have python3 || return 0
  detect_target_arch
  ( trap - ERR; set +e
    while true; do
      if gvisor_default_is_remote; then stage_gvisor_assets; fi
      sleep 10
    done ) &
  GVISOR_WATCH_PID=$!
  trap 'prefetch_watch_stop; gvisor_watch_stop' EXIT
  ok "watching SandboxConfig gvisor-default: the gVisor release is served from the cluster's object store"
}
gvisor_watch_stop() { [ -z "$GVISOR_WATCH_PID" ] || { kill "$GVISOR_WATCH_PID" 2>/dev/null || true; GVISOR_WATCH_PID=""; }; }

# ----------------------------- hosted model APIs through the Mac -------------
# Nodes without internet can't reach api.anthropic.com & co., the Mac can. CoreDNS answers
# those names with the Mac's vmnet IP, where a TLS passthrough relay (SNI allow list)
# dials the real host from the Mac. Agent Gateway stays the only caller of the providers
# and its TLS goes end to end; the relay only sees encrypted bytes.
EGRESS_PID_FILE="$STATE_DIR/llm-egress.pid"
llm_egress_running() { [ -f "$EGRESS_PID_FILE" ] && kill -0 "$(cat "$EGRESS_PID_FILE")" 2>/dev/null; }
llm_egress_hosts() {
  local h="" p
  for p in $PROVIDER $EXTRA_PROVIDERS; do
    case "${p%%=*}" in anthropic) h="$h api.anthropic.com";; openai) h="$h api.openai.com";; esac
  done
  case "$LLM_URL" in https://*) p="${LLM_URL#https://}"; p="${p%%/*}"; h="$h ${p%%:*}";; esac
  [ "$PREFETCH_IMAGES" = on ] && h="$h $EGRESS_RELAY_INFRA"
  echo $h $LLM_EGRESS_HOSTS | tr ' ' '\n' | sed '/^$/d' | sort -u | tr '\n' ' ' | sed 's/ $//'
}
# Corefile with our hosts block (between markers) right after "ready"; empty $2 removes it.
coredns_llm_hosts() { # coredns_llm_hosts <ip> "<hosts>"
  local cf
  cf=$(kubectl -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}')
  CF="$cf" IP="$1" HOSTS="$2" python3 - <<'PY' | kubectl -n kube-system patch configmap coredns --type merge -p "$(cat)" >/dev/null
import json, os, re
cf = re.sub(r"\n *# llm-egress-begin.*?# llm-egress-end", "", os.environ["CF"], flags=re.S)
hosts = os.environ["HOSTS"].split()
if hosts:
    block = "\n    # llm-egress-begin (kagent-local: hosted model APIs via the Mac)\n    hosts {\n" + \
        "".join(f"       {os.environ['IP']} {h}\n" for h in hosts) + "       fallthrough\n    }\n    # llm-egress-end"
    cf = re.sub(r"(\n *ready\b[^\n]*)", lambda m: m.group(1) + block, cf, count=1)
print(json.dumps({"data": {"Corefile": cf}}))
PY
}
# The same names in each node's /etc/hosts: containerd (kubelet pulls) and host-network
# pods such as atelet resolve with the node's resolver, not CoreDNS.
node_hosts_entries() { # node_hosts_entries <ip> "<hosts>" (empty removes)
  is_apple_cluster || return 0
  local node script
  script="sed -i '/# kagent-local-egress\$/d' /etc/hosts 2>/dev/null || { grep -v '# kagent-local-egress\$' /etc/hosts > /tmp/h && cat /tmp/h > /etc/hosts; }"
  for h in $2; do script="$script; echo '$1 $h # kagent-local-egress' >> /etc/hosts"; done
  for node in $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
    container exec "$node" sh -c "$script" >/dev/null 2>&1 || warn "could not update /etc/hosts on ${node}"
  done
}
llm_egress_start() {
  local hosts ip a
  hosts=$(llm_egress_hosts)
  [ -n "$hosts" ] || { warn "no hosted model API configured (--add-provider / --llm-url https / --llm-egress-host); nothing to relay"; return 0; }
  log "Through the Mac (nodes have no internet): ${hosts}"
  if $DRY_RUN; then
    echo "  [dry-run] python3 components/llm-egress/llm_egress.py --listen <mac vmnet ip>:443 (background)"
    echo "  [dry-run] CoreDNS hosts block: ${hosts} -> <mac vmnet ip>"
    echo "  [dry-run] each node's /etc/hosts: ${hosts} -> <mac vmnet ip> (for atelet on the host network)"
    return 0
  fi
  have python3 || die "the model API relay needs python3"
  ip=$(host_ip_for_cluster); [ -n "$ip" ] || die "could not find the Mac's vmnet IP (container network inspect default)"
  mkdir -p "$STATE_DIR"
  if ! llm_egress_running; then
    set --; for a in $hosts; do set -- "$@" --allow "$a"; done
    nohup python3 "$SCRIPT_DIR/components/llm-egress/llm_egress.py" --listen "${ip}:443" "$@" >> "$STATE_DIR/llm-egress.log" 2>&1 &
    echo $! > "$EGRESS_PID_FILE"
    sleep 2
    if ! llm_egress_running; then
      # Never let the relay stop the install: kagent and Substrate still go in, only
      # traffic from the nodes to these hosts stays blocked until the relay runs.
      warn "the relay through the Mac didn't start on ${ip}:443: $(tail -n 1 "$STATE_DIR/llm-egress.log" 2>/dev/null)"
      warn "continuing without it; fix that and run: agentpocctl llm-egress start (full log: $STATE_DIR/llm-egress.log)"
      rm -f "$EGRESS_PID_FILE"
      return 0
    fi
  fi
  coredns_llm_hosts "$ip" "$hosts" || warn "could not add the hosts block to CoreDNS"
  node_hosts_entries "$ip" "$hosts"
  ok "${hosts} -> relay on the Mac ${ip}:443 (pid $(cat "$EGRESS_PID_FILE"), log $STATE_DIR/llm-egress.log); CoreDNS reloads within ~30s"
}
llm_egress_stop() {
  if llm_egress_running; then kill "$(cat "$EGRESS_PID_FILE")" 2>/dev/null || true; fi
  rm -f "$EGRESS_PID_FILE"
  $DRY_RUN || { coredns_llm_hosts "" ""; node_hosts_entries "" ""; }
  ok "model API relay stopped and CoreDNS entries removed"
}

# ----------------------------- images atelet pulls itself --------------------
# atelet (Agent Substrate) pulls the agent's workload image and the sandbox pause image on
# its own, not through the kubelet, so neither the shared image store nor the prefetch
# watcher reach it ("Image cache miss" + "dial tcp ...:443: i/o timeout" on the Mac).
# Copy them unchanged (same digests) into the local registry the nodes can reach.
atelet_images() {
  { kubectl get sandboxconfigs -o jsonpath='{..pauseImage}' 2>/dev/null
    echo
    kubectl get agents.kagent.dev -A -o jsonpath='{..workloadImage}' 2>/dev/null
    echo
    kubectl get actortemplates -A -o jsonpath='{..image}' 2>/dev/null
    echo
    # kagent's own images: global.imageRegistry moves them to the mirror as well
    kubectl get pods -n "$KAGENT_NS" -o jsonpath='{..image}' 2>/dev/null
    echo
    kubectl get workerpools -A -o jsonpath='{..workerImage}' 2>/dev/null
    echo
    # Built-in Harness images (claude-harness, codex-harness, golang-adk) and the sandbox
    # guest image. They only live in the controller's config until an Agent uses them, and
    # global.imageRegistry rewrites all of them (kagent chart _helpers.tpl, 1.0.1).
    kagent_config_images
  } | tr ' ' '\n' | grep -E '.+/.+' | mirror_source_ref | sort -u || true
}
kagent_config_images() {
  kubectl -n "$KAGENT_NS" get configmap kagent-controller -o jsonpath='{.data.controller\.yaml}' 2>/dev/null \
    | grep -oE '[A-Za-z0-9.:-]+/[A-Za-z0-9._/-]+(:[A-Za-z0-9._-]+)?@sha256:[0-9a-f]{64}' || true
  kubectl -n "$KAGENT_NS" get configmap kagent-controller -o jsonpath='{.data.controller\.yaml}' 2>/dev/null \
    | sed -n 's/^ *guestImage: *"\{0,1\}\([^" ]*\)"\{0,1\} *$/\1/p' || true
}
# Images already pointed at the local mirror (an earlier --kagent-image-registry run) are
# copied again from where they came from, so a new kagent version's digests still land in
# the mirror. Only kagent's own images (ghcr.io/kagent-dev/...) can be traced back; any
# other mirrored reference is dropped.
mirror_source_ref() {
  local ref path ext="${KAGENT_IMAGE_REGISTRY%/}"
  case "$ext" in local|auto|off) ext="";; esac
  while read -r ref; do
    if [ -n "$ext" ] && [ "${ref#"$ext"/}" != "$ref" ]; then
      path="${ref#"$ext"/}"
      case "$path" in kagent-dev/*) echo "ghcr.io/${path}";; esac
      continue
    fi
    case "$ref" in
      "localhost:${REGISTRY_PORT}/"*|"127.0.0.1:${REGISTRY_PORT}/"*|[0-9]*.[0-9]*.[0-9]*.[0-9]*:[0-9]*/*)
        path="${ref#*/}"
        case "$path" in kagent-dev/*) echo "ghcr.io/${path}";; esac;;
      *) echo "$ref";;
    esac
  done
}
# Where the Mac pushes into the local registry: 127.0.0.1:PORT (published port), else the
# container's own vmnet address <ip>:5000 (works when port publishing doesn't). The
# container stops with the Mac (reboot, `container system stop`) and `container` doesn't
# restart it, so start (or create) it again first; setup_registry also rewires the
# nodes' hosts.toml, since a restarted container can come back on another IP.
LOCAL_REGISTRY_DEST=""
REGISTRY_TUNNEL_PORT="${REGISTRY_TUNNEL_PORT:-15000}"
REGISTRY_TUNNEL_PID=""
# --noproxy: a company HTTP(S)_PROXY would otherwise get 127.0.0.1 / the vmnet IP.
registry_answers() { curl --noproxy '*' -fsS -m 3 "http://$1/v2/" >/dev/null 2>&1; }
# A VPN can capture the Mac's route to the vmnet subnet (seen on the Mac: the node reaches
# the registry at <ip>:5000, the Mac reaches neither that nor the published 127.0.0.1 port).
# Then go through the node: api_tunnel.py listens on 127.0.0.1:REGISTRY_TUNNEL_PORT and relays
# each connection with `container exec -i NODE` to <ip>:5000, which needs no IP routing.
registry_tunnel_start() { # registry_tunnel_start <reg ip>
  is_apple_cluster && have python3 || return 1
  registry_tunnel_stop
  python3 "$SCRIPT_DIR/components/api-tunnel/api_tunnel.py" --node "$CLUSTER_NAME" \
    --port "$REGISTRY_TUNNEL_PORT" --target "$1:5000" >> "$STATE_DIR/registry-tunnel.log" 2>&1 &
  REGISTRY_TUNNEL_PID=$!
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    registry_answers "127.0.0.1:${REGISTRY_TUNNEL_PORT}" && return 0
    sleep 1
  done
  registry_tunnel_stop; return 1
}
registry_tunnel_stop() { [ -z "$REGISTRY_TUNNEL_PID" ] || { kill "$REGISTRY_TUNNEL_PID" 2>/dev/null || true; REGISTRY_TUNNEL_PID=""; }; }
find_local_registry() {
  local ip
  registry_answers "127.0.0.1:${REGISTRY_PORT}" && { LOCAL_REGISTRY_DEST="127.0.0.1:${REGISTRY_PORT}"; return 0; }
  container inspect "$REGISTRY_NAME" >/dev/null 2>&1 || return 1
  ip=$(registry_ip); [ -n "$ip" ] || return 1
  registry_answers "${ip}:5000" && { LOCAL_REGISTRY_DEST="${ip}:5000"; return 0; }
  mkdir -p "$STATE_DIR"
  if registry_tunnel_start "$ip"; then
    LOCAL_REGISTRY_DEST="127.0.0.1:${REGISTRY_TUNNEL_PORT}"
    ok "the Mac can't reach the registry directly (VPN?); copying through node ${CLUSTER_NAME} (container exec)"
    return 0
  fi
  return 1
}
# The registry container stops with the Mac (reboot, `container system stop`) and
# `container` doesn't restart it: start (or create) it once and look again. setup_registry
# also rewires the nodes' hosts.toml, since a restarted container can get another IP.
# cluster mode: kubectl port-forward to the registry Service (rides the API server, so it
# works behind the VPN and through the API tunnel).
registry_port_forward_start() {
  registry_tunnel_stop
  mkdir -p "$STATE_DIR"
  kubectl -n "$REGISTRY_NS" port-forward svc/registry "${REGISTRY_TUNNEL_PORT}:5000" \
    >> "$STATE_DIR/registry-port-forward.log" 2>&1 &
  REGISTRY_TUNNEL_PID=$!
  local i
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    registry_answers "127.0.0.1:${REGISTRY_TUNNEL_PORT}" && { LOCAL_REGISTRY_DEST="127.0.0.1:${REGISTRY_TUNNEL_PORT}"; return 0; }
    sleep 1
  done
  registry_tunnel_stop; return 1
}
ensure_local_registry() {
  if [ "$REGISTRY_MODE" = cluster ]; then
    if ! kubectl -n "$REGISTRY_NS" get deploy registry >/dev/null 2>&1; then
      ( setup_registry ) || return 1
    fi
    registry_port_forward_start
    return
  fi
  find_local_registry && return 0
  [ "$REGISTRY_MODE" = local ] && have container || return 1
  log "Starting the local registry ${REGISTRY_NAME}"
  ( setup_registry ) || return 1
  sleep 2
  find_local_registry
}
# --kagent-image-registry auto|off -> "" or "local". Returns 0 when auto picked "local".
resolve_kagent_image_registry() {
  case "$KAGENT_IMAGE_REGISTRY" in
    off) KAGENT_IMAGE_REGISTRY=""; return 1;;
    auto|"") KAGENT_IMAGE_REGISTRY=""
      [ "$CLUSTER_PROFILE" = local ] && [ "$PREFETCH_IMAGES" = on ] && { [ "$REGISTRY_MODE" = local ] || [ "$REGISTRY_MODE" = cluster ]; } \
        && [ ! -f "$REGISTRY_UNREACHABLE_FILE" ] && $INSTALL_KAGENT || return 1
      return 0;;
    *) return 1;;
  esac
}
# Offline nodes, local registry: kagent's runtime images (Harness images in the controller
# ConfigMap included) are copied into the local registry and kagent is installed with
# global.imageRegistry pointing at it. A first install needs kagent on ghcr.io once so the
# ConfigMap names the digests to copy. After each install, copy again: an upgrade brings
# new digests (mirrored references are traced back to ghcr.io).
install_kagent_from_local_registry() {
  if $DRY_RUN; then
    echo "  [dry-run] mirror-images, then kagent install with global.imageRegistry=<registry ip>:5000"
    KAGENT_IMAGE_REGISTRY=local; install_kagent; return 0
  fi
  local installed=false
  if ! kubectl -n "$KAGENT_NS" get configmap kagent-controller >/dev/null 2>&1; then
    log "First kagent install: from ghcr.io once, to learn which runtime images to copy"
    install_kagent; installed=true
  fi
  if ensure_local_registry && mirror_images; then
    KAGENT_IMAGE_REGISTRY=local; install_kagent
    mirror_images || warn "some images could not be copied after the install (see above)"
    kubectl -n "$KAGENT_NS" rollout restart deploy/kagent-controller >/dev/null 2>&1 || true
    ok "kagent's runtime images come from the local registry (check: kubectl -n ${KAGENT_NS} get cm kagent-controller -o yaml | grep harness)"
  else
    warn "could not copy kagent's runtime images into the local registry; they stay on ghcr.io (Mac relay). Retry: agentpocctl mirror-images && agentpocctl install"
    $installed || install_kagent
  fi
}
mirror_images() {
  local imgs="$*" dest="127.0.0.1:${REGISTRY_PORT}"
  # --list: print what would be copied, e.g. to copy it yourself (crane/skopeo copy --all)
  # into a registry of your own and install with --kagent-image-registry HOST[/PATH]
  if [ "$imgs" = "--list" ]; then atelet_images; return 0; fi
  [ -n "$imgs" ] || imgs=$(atelet_images)
  [ -n "$imgs" ] || { warn "no images to mirror (no Agents/ActorTemplates/SandboxConfigs found)"; return 0; }
  log "Copying images atelet pulls into the local registry (digests unchanged)"
  if $DRY_RUN; then echo "  [dry-run] image_mirror.py --dest ${dest} $(echo $imgs)"; return 0; fi
  have python3 || die "mirror-images needs python3"
  if [ "$REGISTRY_MODE" = cluster ]; then
    ensure_local_registry || die "can't reach the in-cluster registry through kubectl port-forward (see $STATE_DIR/registry-port-forward.log; kubectl -n ${REGISTRY_NS} get pods)"
  else
    ensure_local_registry || die "the local registry isn't answering on ${dest} or its container IP. Check: container ls -a | grep ${REGISTRY_NAME}; container logs ${REGISTRY_NAME}"
  fi
  dest="$LOCAL_REGISTRY_DEST"
  local rc=0
  # shellcheck disable=SC2086
  python3 "$SCRIPT_DIR/components/image-mirror/image_mirror.py" --dest "$dest" $imgs > "$STATE_DIR/mirror-images.out" || rc=$?
  registry_tunnel_stop
  if [ "$rc" = 0 ]; then
    while read -r src _ dst; do ok "${src} -> ${dst}"; done < "$STATE_DIR/mirror-images.out"
    touch "$STATE_DIR/kagent-mirrored"
  else
    while read -r src _ dst; do ok "${src} -> ${dst}"; done < "$STATE_DIR/mirror-images.out"
    warn "some images could not be copied (see above); agents using them won't start on nodes without internet"
    return 1
  fi
}

# ----------------------------- nodes without internet ------------------------
# On a locked-down laptop the node VMs may reach nothing outside the Mac, while the Mac
# itself can pull images. With the shared image store, nodes use images from the Mac's
# `container` image store first ("a local image takes precedence over a registry image of
# the same name, for every pull policy"), so pulling an image on the Mac is enough: no
# image names change and no chart needs a registry override.
#  - before `container cluster create`: kubeadm's control-plane images (asked from the
#    node image's own kubeadm) and every image in the CNI manifest
#  - during the install: a background loop pulls the image of any pod stuck in
#    ErrImagePull/ImagePullBackOff on the Mac and deletes the pod so its controller
#    recreates it with the local image (bare pods are left to the kubelet's retry)
mac_has_image() { container image inspect "$1" >/dev/null 2>&1; }
mac_pull() { # mac_pull IMG...: pull linux/arm64 into the Mac's store unless it is there
  local img alt rc=0
  for img in "$@"; do
    [ -n "$img" ] || continue
    if mac_has_image "$img"; then continue; fi
    if $DRY_RUN; then echo "  [dry-run] container image pull --platform linux/arm64 ${img}"; continue; fi
    if container image pull --platform linux/arm64 "$img" >/dev/null 2>&1; then ok "pulled on the Mac: ${img}"; continue; fi
    # name:tag@sha256:... -> try name@sha256:... (digest only)
    case "$img" in *@sha256:*) alt="${img%%@*}"; alt="${alt%:*}@${img#*@}"
      if container image pull --platform linux/arm64 "$alt" >/dev/null 2>&1; then ok "pulled on the Mac: ${alt}"; continue; fi;; esac
    warn "could not pull ${img} on the Mac (container image pull --platform linux/arm64 ${img})"; rc=1
  done
  return "$rc"
}
control_plane_images() { # what the node needs at boot, read from the node image (no network needed)
  local v="${NODE_IMAGE##*:}"
  # kubeadm's control-plane images for this version
  container run --rm --entrypoint kubeadm "$NODE_IMAGE" config images list --kubernetes-version "$v" 2>/dev/null \
    | grep -E '^[a-z0-9.-]+(\.[a-z]+|:[0-9]+)?/' || true
  # containerd's sandbox (pause) image and the images of kind's bundled manifests (kindnet,
  # local-path), which a node normally has preloaded but may not see through the shared store
  container run --rm --entrypoint sh "$NODE_IMAGE" -c 'cat /etc/containerd/config.toml /kind/manifests/*.yaml 2>/dev/null' 2>/dev/null \
    | grep -Eo '(registry\.k8s\.io|docker\.io)/[A-Za-z0-9._/-]+(:[A-Za-z0-9._-]+)?(@sha256:[a-f0-9]+)?' | sort -u || true
}
manifest_images() { # images referenced in a manifest file
  [ -f "$1" ] || return 0
  sed -n 's/^[[:space:]-]*image:[[:space:]]*//p' "$1" | tr -d '"'"'"' ' | sed '/^$/d' | sort -u
}
prefetch_cluster_images() { # prefetch_cluster_images <cni-manifest-or-empty>
  log "Pulling images on the Mac for nodes without internet (shared image store)"
  if ! $DRY_RUN; then
    mac_has_image "$NODE_IMAGE" || run container image pull --platform linux/arm64 "$NODE_IMAGE" >/dev/null
  fi
  local cp; cp=$($DRY_RUN || control_plane_images | sort -u)
  if $DRY_RUN; then echo "  [dry-run] container run --rm --entrypoint kubeadm ${NODE_IMAGE} config images list --kubernetes-version ${NODE_IMAGE##*:}"
  elif [ -z "$cp" ]; then warn "could not ask kubeadm in ${NODE_IMAGE} for its control-plane images; kubeadm init may try to pull them"
  else
    # shellcheck disable=SC2086
    mac_pull $cp || warn "some control-plane images are missing on the Mac: kubeadm init will fail on nodes without internet"
  fi
  # shellcheck disable=SC2046
  mac_pull $(manifest_images "$1") $(script_images | grep -v -x -e "$NODE_IMAGE" -e "$REGISTRY_IMAGE") || true
}
# FROM NODE_IMAGE + image tarballs + a containerd drop-in that imports them right after
# containerd starts (before kubeadm runs). Prints the new image's name.
PRELOAD_TAG_PREFIX="${PRELOAD_TAG_PREFIX:-localhost/kagent-local/node}"
build_preload_node_image() { # build_preload_node_image <cni-manifest-or-empty>
  local dir="$STATE_DIR/node-image" imgs img n=0 repo tag sum
  imgs=$( { $DRY_RUN || control_plane_images; manifest_images "$1"; } | sed 's/@sha256:.*//' | sort -u)
  sum=$(printf '%s\n%s\n' "$NODE_IMAGE" "$imgs" | cksum | cut -d' ' -f1)
  tag="${PRELOAD_TAG_PREFIX}:${NODE_IMAGE##*:}-${sum}"
  if $DRY_RUN; then
    echo "  [dry-run] container image save each image -> ${dir}/images/*.tar; container build -t ${tag} ${dir}" >&2
    echo "$tag"; return 0
  fi
  if mac_has_image "$tag"; then echo "$tag"; return 0; fi
  log "Building node image ${tag} with the images preloaded" >&2
  rm -rf "$dir"; mkdir -p "$dir/images"
  {
    echo '#!/bin/sh'
    echo '# imported into containerd (namespace k8s.io) at boot, before kubeadm runs'
    echo 'for i in $(seq 1 60); do ctr version >/dev/null 2>&1 && break; sleep 1; done'
  } > "$dir/preload.sh"
  for img in $imgs; do
    n=$((n+1)); repo="${img%:*}"; case "$repo" in */*) ;; *) repo="docker.io/library/${repo}";; esac
    mac_has_image "$img" || mac_pull "$img" >&2 || return 1
    container image save --output "$dir/images/${n}.tar" "$img" >/dev/null 2>&1 \
      || { warn "container image save ${img} failed" >&2; return 1; }
    echo "ctr -n k8s.io images import --base-name '${repo}' /kind/preload/${n}.tar >/dev/null 2>&1 || ctr -n k8s.io images import /kind/preload/${n}.tar >/dev/null 2>&1 || echo 'preload failed: ${img}' >&2" >> "$dir/preload.sh"
  done
  local want_pause; want_pause=$(printf '%s\n' $imgs | grep '^registry.k8s.io/pause:' | sort -V | tail -1)
  [ -z "$want_pause" ] || node_pause_alias_script "$want_pause" >> "$dir/preload.sh"
  cat > "$dir/50-kagent-local-preload.conf" <<'EOF'
[Service]
ExecStartPost=/bin/sh /kind/preload/preload.sh
EOF
  cat > "$dir/Dockerfile" <<EOF
FROM ${NODE_IMAGE}
COPY images/ /kind/preload/
COPY preload.sh /kind/preload/preload.sh
COPY 50-kagent-local-preload.conf /etc/systemd/system/containerd.service.d/50-kagent-local-preload.conf
EOF
  if ! container build --tag "$tag" --file "$dir/Dockerfile" "$dir" > "$STATE_DIR/node-image-build.log" 2>&1; then
    warn "container build failed; see $STATE_DIR/node-image-build.log" >&2; return 1
  fi
  echo "$tag"
}

# Shell for the node: if kubeadm's pause tag is missing, tag the newest pause the node has
# (kindest/node:v1.37.0 ships pause 3.10.1, its kubeadm asks for 3.10.2; pause is the same
# tiny binary across these patch tags).
node_pause_alias_script() { # node_pause_alias_script registry.k8s.io/pause:X
  cat <<EOF
for i in \$(seq 1 120); do ctr -n k8s.io images ls -q >/dev/null 2>&1 && break; sleep 0.5; done
if ! ctr -n k8s.io images ls -q | grep -qxF '$1'; then
  have=\$(ctr -n k8s.io images ls -q | grep '^registry.k8s.io/pause:[0-9]' | sort -V | tail -1)
  [ -n "\$have" ] && ctr -n k8s.io images tag "\$have" '$1' >/dev/null 2>&1 && echo "tagged \$have as $1"
fi
EOF
}
# Fallback when the node image couldn't be rebuilt: as soon as the node accepts
# `container exec` (it boots before kubeadm runs), add the pause alias there.
node_early_fixup() { # node_early_fixup <wanted pause image>  (run in the background)
  local i
  for i in $(seq 1 600); do container exec "$CLUSTER_NAME" true >/dev/null 2>&1 && break; sleep 0.5; done
  container exec "$CLUSTER_NAME" sh -c "$(node_pause_alias_script "$1")" 2>/dev/null | sed 's/^/  ✓ node: /'
}

PREFETCH_PID=""
prefetch_pass() { # one pass: fix every pod stuck pulling an image
  local line ns pod owner item reason img pulled fixed=0
  kubectl get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{" "}{.metadata.ownerReferences[0].kind}{"-"}{range .status.initContainerStatuses[*]}{" "}{.state.waiting.reason}{"="}{.image}{end}{range .status.containerStatuses[*]}{" "}{.state.waiting.reason}{"="}{.image}{end}{"\n"}{end}' 2>/dev/null \
  | grep -E '(ErrImagePull|ImagePullBackOff)=' | while read -r ns pod owner rest; do
      pulled=false
      for item in $rest; do
        reason="${item%%=*}"; img="${item#*=}"
        case "$reason" in ErrImagePull|ImagePullBackOff) ;; *) continue;; esac
        grep -qxF "$img" "$STATE_DIR/prefetch-failed" 2>/dev/null && continue   # warned once already
        if mac_pull "$img"; then pulled=true; else echo "$img" >> "$STATE_DIR/prefetch-failed"; fi
      done
      if $pulled && [ "$owner" != "-" ]; then
        kubectl -n "$ns" delete pod "$pod" --wait=false >/dev/null 2>&1 && ok "restarted ${ns}/${pod} with the image from the Mac"
      fi
    done
  return 0
}
prefetch_watch_start() {
  [ "$PREFETCH_IMAGES" = on ] && ! $DRY_RUN || return 0
  mkdir -p "$STATE_DIR"; rm -f "$STATE_DIR/prefetch-failed"
  ( trap - ERR; set +e; while true; do prefetch_pass; sleep 10; done ) &
  PREFETCH_PID=$!
  trap 'prefetch_watch_stop; gvisor_watch_stop' EXIT
  ok "watching for pods that can't pull images (pulled on the Mac instead)"
}
prefetch_watch_stop() { [ -z "$PREFETCH_PID" ] || { kill "$PREFETCH_PID" 2>/dev/null || true; PREFETCH_PID=""; }; }

# Can pods on the nodes reach the internet? Reported for the local profile only.
node_egress_check() {
  [ "$CLUSTER_PROFILE" = local ] && ! $DRY_RUN || return 0
  local code
  # probe_run returns 1 when its pod can't run (e.g. its image can't be pulled on a node
  # without internet); under set -e/pipefail that must not end the install.
  code=$(probe_run default "curl -s -m 5 -o /dev/null -w '%{http_code}' https://registry.k8s.io/v2/ || echo 000" 2>&1 | tail -1) || true
  case "$code" in [0-9][0-9][0-9]) ;; *) code="unknown: ${code:-no output}";; esac
  case "$code" in
    [1-5][0-9][0-9]) ok "nodes can reach the internet (registry.k8s.io: HTTP ${code})";;
    000) if [ "$PREFETCH_IMAGES" = on ]; then ok "nodes have no internet access: images come from the Mac (--prefetch-images on)"
         else bad "nodes have no internet access and --prefetch-images is off: pods can't pull images. Rerun with --prefetch-images on"; PRE_FAIL=1; fi;;
    *)   warn "could not test the nodes' internet access (${code}). If pods stay in ImagePullBackOff, rerun with --prefetch-images on";;
  esac
}

# ----------------------------- API access behind a VPN -----------------------
TUNNEL_PID_FILE="$STATE_DIR/api-tunnel.pid"
tunnel_running() { [ -f "$TUNNEL_PID_FILE" ] && kill -0 "$(cat "$TUNNEL_PID_FILE")" 2>/dev/null; }
kube_cluster_of_context() { kubectl config view -o jsonpath="{.contexts[?(@.name==\"$1\")].context.cluster}" 2>/dev/null; }
api_reachable() { kubectl version --request-timeout=5s >/dev/null 2>&1; }
api_tunnel_start() {
  local ctx cl
  ctx=$(kubectl config current-context 2>/dev/null || true); [ -n "$ctx" ] || ctx="$CLUSTER_NAME"
  if $DRY_RUN; then
    echo "  [dry-run] python3 components/api-tunnel/api_tunnel.py --node ${CLUSTER_NAME} --port ${API_TUNNEL_PORT} (background)"
    echo "  [dry-run] kubectl config set-cluster <cluster of ${ctx}> --server=https://127.0.0.1:${API_TUNNEL_PORT}"
    return 0
  fi
  have python3 || die "the API tunnel needs python3 (xcode-select --install)"
  have container || die "the API tunnel needs Apple's container CLI"
  mkdir -p "$STATE_DIR"
  if ! tunnel_running; then
    nohup python3 "$SCRIPT_DIR/components/api-tunnel/api_tunnel.py" --node "$CLUSTER_NAME" --port "$API_TUNNEL_PORT" \
      >> "$STATE_DIR/api-tunnel.log" 2>&1 &
    echo $! > "$TUNNEL_PID_FILE"
    sleep 1
    tunnel_running || die "the API tunnel didn't start (see $STATE_DIR/api-tunnel.log; is port ${API_TUNNEL_PORT} free?)"
  fi
  cl=$(kube_cluster_of_context "$ctx"); [ -n "$cl" ] || cl="$ctx"
  kubectl config set-cluster "$cl" --server="https://127.0.0.1:${API_TUNNEL_PORT}" >/dev/null
  local i; for i in 1 2 3 4 5 6; do api_reachable && break; sleep 2; done
  if api_reachable; then ok "API server via 127.0.0.1:${API_TUNNEL_PORT} (tunnel pid $(cat "$TUNNEL_PID_FILE"), kubeconfig cluster ${cl})"
  else warn "the tunnel runs but kubectl still can't reach the API server; see $STATE_DIR/api-tunnel.log"; fi
}
api_tunnel_stop() {
  if tunnel_running; then kill "$(cat "$TUNNEL_PID_FILE")" 2>/dev/null || true; ok "API tunnel stopped"; else ok "no API tunnel running"; fi
  rm -f "$TUNNEL_PID_FILE"
  warn "the kubeconfig still points at 127.0.0.1:${API_TUNNEL_PORT}; restore it with: container cluster write-config --name ${CLUSTER_NAME}"
}
# After the kubeconfig is (re)written: decide whether kubectl needs the tunnel.
api_access() {
  [ "$CLUSTER_PROFILE" = local ] || return 0
  case "$API_TUNNEL" in
    off) return 0;;
    on)  log "API server through a localhost tunnel (--api-tunnel on)"; api_tunnel_start;;
    auto)
      $DRY_RUN && return 0
      api_reachable && return 0
      log "kubectl can't reach the API server at $(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null) (VPN?); using a localhost tunnel"
      api_tunnel_start;;
  esac
}

# ----------------------------- cluster profile -------------------------------
# local:      the Apple container cluster on this Mac. The installer owns the cluster's
#             settings: node image >= v1.37 and Cilium when creating, the local registry
#             wired into every node, Mac storage (block, default class), the Mac's
#             container-network address for Ollama, and a check that NetworkPolicy is enforced.
# datacenter: a managed cluster. None of those node/cluster tweaks are made: no cluster
#             creation, no DaemonSet writing containerd config on nodes, no storage
#             provisioner (PVCs use --storage-class or the default class), no Mac LLM.
resolve_cluster_profile() {
  local why="--cluster-profile ${CLUSTER_PROFILE}"
  if [ "$CLUSTER_PROFILE" = auto ]; then
    if $CREATE_CLUSTER; then CLUSTER_PROFILE=local; why="--create-cluster"
    elif ! have kubectl && have container; then CLUSTER_PROFILE=local; why="Apple container CLI present, no kubectl yet"
    elif is_apple_cluster; then CLUSTER_PROFILE=local; why="current context is an Apple container cluster"
    else CLUSTER_PROFILE=datacenter; why="current context is not an Apple container cluster"; fi
  fi
  if [ "$CLUSTER_PROFILE" = datacenter ]; then
    $CREATE_CLUSTER && die "--create-cluster makes an Apple container cluster on this Mac; drop it, or use --cluster-profile local"
    if [ "$REGISTRY_MODE" = local ] || [ "$REGISTRY_MODE" = cluster ]; then
      REGISTRY_MODE=none; REGISTRY=false   # never write containerd config onto datacenter nodes
    fi
    [ "$STORAGE" = auto ] && STORAGE=none
    if [ "$LLM" = host ] && [ -z "$LLM_HOST_IP" ]; then
      die "--llm host is Ollama on this Mac, which a datacenter cluster can't reach; use --llm external --llm-url URL, --llm cluster, or set --llm-host-ip"
    fi
  fi
  if [ "$PREFETCH_IMAGES" = auto ]; then
    if [ "$CLUSTER_PROFILE" = local ] && $SHARED_IMAGE_STORE; then PREFETCH_IMAGES=on; else PREFETCH_IMAGES=off; fi
  elif [ "$PREFETCH_IMAGES" = on ]; then
    [ "$CLUSTER_PROFILE" = local ] || die "--prefetch-images on is for the local Apple container cluster (datacenter nodes pull from your registries)"
    $SHARED_IMAGE_STORE || die "--prefetch-images on needs the shared image store (drop --no-shared-image-store)"
  fi
  log "Cluster profile: ${CLUSTER_PROFILE} (${why})"
  [ "$PREFETCH_IMAGES" = on ] && ok "images: pulled on the Mac and shared with the nodes (nodes need no internet)"
  if [ "$CLUSTER_PROFILE" = local ]; then
    ok "local cluster settings: registry ${REGISTRY_MODE}, storage ${STORAGE}$($CREATE_CLUSTER && echo ", node image ${NODE_IMAGE}, CNI ${CNI}")"
  else
    ok "datacenter: no cluster creation, node registry config or storage provisioner; registry ${REGISTRY_MODE}, StorageClass ${STORAGE_CLASS:-<cluster default>}"
  fi
}

# ----------------------------- monitoring ------------------------------------
# prometheus-community/prometheus (server + kube-state-metrics; kubelet/cAdvisor and
# annotated pods come from the chart's default jobs) plus grafana/grafana with the
# datasources provisioned. Same namespace and release names as the agent-savings example,
# so `agentpocctl example agent-savings monitoring` upgrades these releases in place.
prometheus_url() {
  if [ "$PROMETHEUS" = install ]; then echo "http://prometheus-server.${MONITORING_NS}.svc.cluster.local"; else echo "$PROMETHEUS"; fi
}

install_monitoring() {
  log "Monitoring: Prometheus + Grafana (namespace ${MONITORING_NS})"
  local pv="$STATE_DIR/prometheus-values.yaml" gv="$STATE_DIR/monitoring-grafana-values.yaml" pvc
  mkdir -p "$STATE_DIR"
  if [ "$PROMETHEUS" = install ]; then
    if [ -n "$PROMETHEUS_STORAGE_SIZE" ]; then
      pvc="{enabled: true, size: ${PROMETHEUS_STORAGE_SIZE}${STORAGE_CLASS:+, storageClass: ${STORAGE_CLASS}}}"
    else
      pvc="{enabled: false}"
    fi
    cat > "$pv" <<EOF
alertmanager: {enabled: false}
prometheus-pushgateway: {enabled: false}
prometheus-node-exporter: {enabled: false}     # kubelet/cAdvisor + kube-state-metrics cover pods and nodes
kube-state-metrics:
  enabled: true
  resources: {requests: {cpu: 10m, memory: 64Mi}, limits: {memory: 256Mi}}
server:
  retention: ${PROMETHEUS_RETENTION}
  persistentVolume: ${pvc}
  global: {scrape_interval: 15s, evaluation_interval: 30s}
  resources: {requests: {cpu: 100m, memory: 512Mi}, limits: {memory: ${PROMETHEUS_MEMORY_LIMIT}}}
# Agent Gateway proxy metrics (requests, tokens, latency per route/model) on :15020/metrics
extraScrapeConfigs: |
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
    run helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
    run helm repo update prometheus-community >/dev/null
    helm_up "$VALUES_PROMETHEUS" prometheus prometheus-community/prometheus -n "$MONITORING_NS" --create-namespace \
      ${PROMETHEUS_CHART_VERSION:+--version "$PROMETHEUS_CHART_VERSION"} -f "$pv" --wait --timeout 10m
    ok "Prometheus: $(prometheus_url)"
  else
    ok "using your Prometheus at ${PROMETHEUS}"
  fi
  [ "$GRAFANA" = install ] || { ok "Grafana skipped (--no-grafana): add $(prometheus_url) as a datasource in yours"; return 0; }
  {
    cat <<EOF
replicas: ${GRAFANA_REPLICAS}
persistence: {enabled: false}
resources: {requests: {cpu: 50m, memory: 128Mi}, limits: {memory: 512Mi}}
datasources:
  datasources.yaml:
    apiVersion: 1
    datasources:
    - {name: Prometheus, uid: prometheus, type: prometheus, access: proxy, isDefault: true, url: "$(prometheus_url)"}
EOF
    if $TRACING; then case "$TRACING_BACKEND" in
      jaeger) echo "    - {name: Jaeger, uid: jaeger, type: jaeger, access: proxy, url: \"http://jaeger.${TEL_NS}.svc.cluster.local:16686\"}";;
      tempo)  echo "    - {name: Tempo, uid: tempo, type: tempo, access: proxy, url: \"http://tempo.${TEL_NS}.svc.cluster.local:3100\"}";;
    esac; fi
  } > "$gv"
  run helm repo add grafana https://grafana.github.io/helm-charts >/dev/null 2>&1 || true
  run helm repo update grafana >/dev/null
  helm_up "$VALUES_MONITORING_GRAFANA" grafana grafana/grafana -n "$MONITORING_NS" --create-namespace \
    ${GRAFANA_CHART_VERSION:+--version "$GRAFANA_CHART_VERSION"} -f "$gv" --wait --timeout 10m
  ok "Grafana (admin password: kubectl -n ${MONITORING_NS} get secret grafana -o jsonpath='{.data.admin-password}' | base64 -d)"
}

# ----------------------------- cert-manager / PKI ----------------------------
install_cert_manager() {
  log "cert-manager ${CERT_MANAGER_VERSION}"
  helm_up "$VALUES_CERT_MANAGER" cert-manager oci://quay.io/jetstack/charts/cert-manager \
    --namespace cert-manager --create-namespace --version "$CERT_MANAGER_VERSION" \
    --set crds.enabled=true --wait
  if $TRUST_MANAGER; then
    log "trust-manager ${TRUST_MANAGER_VERSION}"
    helm_up "$VALUES_TRUST_MANAGER" trust-manager oci://quay.io/jetstack/charts/trust-manager \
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
  helm_up "$VALUES_STEP_CA" step-certificates smallstep/step-certificates -n step-ca --create-namespace \
    -f "$values" --set inject.secrets.ca_password="$(base64 < "$pw" | tr -d '\n')" \
    --set inject.secrets.provisioner_password="$(base64 < "$pw" | tr -d '\n')" $verflag \
    ${STORAGE_CLASS:+--set ca.db.storageClass="$STORAGE_CLASS"} --wait
  ok "step-ca at https://step-certificates.step-ca.svc.cluster.local (values + password in $STATE_DIR/step-ca)"
}

# ----------------------------- kagent + Substrate ----------------------------
# The Homebrew build of the kagent CLI (version shows git_commit "Homebrew") fails at
# "failed to read Substrate chart defaults: invalid Helm values or chart input" (seen on
# the Mac with 1.0.1), so use the official release binary from kagent.dev/install instead.
KAGENT_BIN="${KAGENT_BIN:-kagent}"
kagent_is_brew() { "$1" version 2>/dev/null | grep -q '"git_commit":"Homebrew"'; }
ensure_kagent_cli() {
  local want="$KAGENT_VERSION" have_v="" c
  if have "$KAGENT_BIN"; then have_v=$("$KAGENT_BIN" version 2>/dev/null | grep -Eo 'v?[0-9]+\.[0-9]+\.[0-9]+[^ "]*' | head -1 || true); fi
  if [ "${have_v#v}" != "$want" ] || kagent_is_brew "$KAGENT_BIN"; then
    kagent_is_brew "$KAGENT_BIN" && warn "the kagent CLI on PATH is the Homebrew build ($(command -v "$KAGENT_BIN")); it can't read the Substrate chart. Installing the official v${want} CLI"
    log "Installing kagent CLI v${want}"
    if $DRY_RUN; then echo "  [dry-run] curl -sL https://kagent.dev/install | bash -s -- --version v${want}"
    else curl -fsSL https://kagent.dev/install | bash -s -- --version "v${want}"; fi
  fi
  if ! $DRY_RUN && kagent_is_brew "$KAGENT_BIN"; then
    # The official installer may put it in a directory that comes after Homebrew on PATH.
    for c in /usr/local/bin/kagent "$HOME/.local/bin/kagent" "$HOME/bin/kagent" "$HOME/.kagent/bin/kagent"; do
      if [ -x "$c" ] && ! kagent_is_brew "$c"; then KAGENT_BIN="$c"; break; fi
    done
    kagent_is_brew "$KAGENT_BIN" && die "only the Homebrew kagent CLI was found, and it can't install Agent Substrate. Run 'brew uninstall kagent' and rerun (the installer then fetches the official CLI), or set KAGENT_BIN=/path/to/official/kagent"
  fi
  ok "kagent CLI $("$KAGENT_BIN" version 2>/dev/null | head -1 || echo "v$want") ($(command -v "$KAGENT_BIN" 2>/dev/null || echo "$KAGENT_BIN"))"
}

# Helm releases that are not "deployed", as "namespace/name status" lines.
# Helm 3 needs -a to list failed/pending releases; Helm 4 lists them all and rejects -a.
helm_list_all() { helm list -a "$@" 2>/dev/null || helm list "$@" 2>/dev/null; }

helm_unhealthy_releases() {
  have helm || return 0
  # table, not JSON: NAME NAMESPACE REVISION UPDATED(4 words) STATUS CHART APP_VERSION
  helm_list_all -A --no-headers | awk '{st=$(NF-2)} st != "deployed" {print $2 "/" $1, st}'
}

# A release left in pending-* by an interrupted run blocks every later helm upgrade
# ("another operation is in progress"). Roll it back to its last deployed revision.
recover_pending_helm() {
  local line rel ns name st
  while read -r line; do
    [ -n "$line" ] || continue
    rel=${line% *}; st=${line#* }; ns=${rel%%/*}; name=${rel#*/}
    case "$st" in
      pending-*)
        if helm history "$name" -n "$ns" --max 20 2>/dev/null | grep -q 'deployed\|superseded'; then
          warn "Helm release ${rel} is stuck in ${st} (an earlier run was interrupted); rolling it back"
          run helm rollback "$name" -n "$ns" --wait --timeout 5m >/dev/null || warn "rollback of ${rel} failed"
        else
          warn "Helm release ${rel} is stuck in ${st} and has no good revision; remove it with: helm uninstall ${name} -n ${ns}"
        fi;;
    esac
  done <<EOF
$(helm_unhealthy_releases)
EOF
}

# kagent hides helm's output (it may contain the API key). helm history's DESCRIPTION
# column carries helm's error message without values, so show that instead.
explain_kagent_failure() {
  local ns name
  bad "kagent install failed. Helm releases and their last revisions (helm history shows Helm's error, never values):"
  # kagent may roll a failed upgrade back, leaving the release "deployed", so show every
  # release in the kagent and Substrate namespaces, not only failed ones.
  for ns in "$KAGENT_NS" ate-system; do
    for name in $(helm_list_all -n "$ns" -q); do
      printf '    %s/%s\n' "$ns" "$name"
      helm history "$name" -n "$ns" --max 3 2>/dev/null | sed 's/^/      /' || true
    done
  done
  printf '    pods not running:\n'
  for ns in "$KAGENT_NS" ate-system; do
    kubectl get pods -n "$ns" --no-headers 2>/dev/null \
      | awk -v ns="$ns" '$3 != "Running" && $3 != "Completed" {print "      [" ns "] " $0}' || true
  done
  printf '    pod certificate requests not issued (Substrate/kagent need these):\n'
  # grep -v finds nothing when every request is issued (or there are none): not an error.
  kubectl get podcertificaterequests -A --no-headers 2>/dev/null | { grep -v -i issued || echo "none"; } | tail -n 8 | sed 's/^/      /' || true
  printf '    recent warnings:\n'
  for ns in "$KAGENT_NS" ate-system; do
    kubectl get events -n "$ns" --field-selector type=Warning --sort-by=.lastTimestamp 2>/dev/null \
      | tail -n 8 | sed "s/^/      [$ns] /" || true
  done
}

# This script points kagent's Helm-owned default-model-config at Agent Gateway with a
# kubectl patch. Helm 4 upgrades with server-side apply and does not force conflicts, so
# the next 'kagent install' fails ("conflicts with kubectl-patch"; resetting managedFields
# only renames the owner to "before-first-apply"). Delete the object before every
# 'kagent install': Helm recreates it, and configure_kagent_model re-points it afterwards.
# Agents keep referencing it by name; the egress lockdown covers the moments in between.
# Same Helm 4 server-side-apply conflict for SandboxConfig gvisor-default once the gVisor
# staging patched it ("substrate" upgrade failed: "Apply failed with 2 conflicts: conflicts
# with kubectl-patch", seen on the Mac). Delete it before 'kagent install' only when we
# patched it; the chart recreates it and the gVisor watcher re-points it at the object store.
release_sandboxconfig() {
  kubectl get sandboxconfig gvisor-default -o jsonpath='{.metadata.managedFields[*].manager}' 2>/dev/null | grep -q 'kubectl' || return 0
  if $DRY_RUN; then echo "  [dry-run] delete sandboxconfig gvisor-default (the substrate chart recreates it; gVisor is re-staged)"; return 0; fi
  kubectl delete sandboxconfig gvisor-default --wait=false >/dev/null 2>&1 || true
  local i
  for i in $(seq 1 30); do kubectl get sandboxconfig gvisor-default >/dev/null 2>&1 || break; sleep 2; done
  if kubectl get sandboxconfig gvisor-default >/dev/null 2>&1; then
    warn "SandboxConfig gvisor-default is still being deleted (finalizers: $(kubectl get sandboxconfig gvisor-default -o jsonpath='{.metadata.finalizers}' 2>/dev/null)); the substrate upgrade may fail until it is gone"
  else
    ok "SandboxConfig gvisor-default (patched by an earlier run) removed; the substrate chart recreates it"
  fi
}

release_default_model_config() {
  local mc; mc=$(kres modelconfigs)
  kubectl -n "$KAGENT_NS" get "$mc" default-model-config >/dev/null 2>&1 || return 0
  if $DRY_RUN; then echo "  [dry-run] delete ${KAGENT_NS}/default-model-config (Helm recreates it)"; return 0; fi
  if kubectl -n "$KAGENT_NS" delete "$mc" default-model-config --wait=true >/dev/null; then
    ok "default-model-config removed for the upgrade; Helm recreates it, then it is re-pointed at Agent Gateway"
  else warn "could not delete default-model-config; the kagent upgrade may conflict"; fi
}

install_kagent() {
  ensure_kagent_cli
  $DRY_RUN || recover_pending_helm
  if have_kagent_api; then release_default_model_config; fi
  release_sandboxconfig
  log "kagent ${KAGENT_VERSION} + Agent Substrate (via 'kagent install')"
  mkdir -p "$STATE_DIR"
  local cfg_flag="" cfg="$STATE_DIR/kagent-config.yaml" files=""
  if $TRACING; then
    kagent_tracing_values > "$STATE_DIR/kagent-tracing-values.yaml"
    files="\"$STATE_DIR/kagent-tracing-values.yaml\""
  fi
  if [ -n "$KAGENT_IMAGE_REGISTRY" ]; then
    local kreg="$KAGENT_IMAGE_REGISTRY" rip
    if [ "$kreg" = local ]; then rip=$(registry_endpoint); [ -n "$rip" ] || die "--kagent-image-registry local: the registry isn't running (--registry ${REGISTRY_MODE})"; kreg="$rip"; fi
    printf 'global:\n  imageRegistry: "%s"\n' "$kreg" > "$STATE_DIR/kagent-registry-values.yaml"
    files="${files:+$files, }\"$STATE_DIR/kagent-registry-values.yaml\""
    ok "kagent images (agent runtime included) from ${kreg}"
  fi
  if [ -n "$VALUES_KAGENT" ]; then   # last file wins, so the user's values go last
    [ -f "$VALUES_KAGENT" ] || die "kagent values file not found: $VALUES_KAGENT"
    files="${files:+$files, }\"$(cd "$(dirname "$VALUES_KAGENT")" && pwd)/$(basename "$VALUES_KAGENT")\""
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
  elif ! OPENAI_API_KEY="$GATEWAY_CLIENT_KEY" "$KAGENT_BIN" $cfg_flag install; then
    explain_kagent_failure; die "kagent install failed (details above)"
  fi

  if ! $DRY_RUN; then
    kubectl -n "$KAGENT_NS" rollout status deploy/kagent-controller --timeout=12m >/dev/null && ok "kagent-controller ready"
    kubectl get pods -n ate-system --no-headers 2>/dev/null | awk '{print "  · ate-system/"$1" "$3}'
    if [ -n "$WORKERPOOL_REPLICAS" ]; then
      if kubectl -n "$KAGENT_NS" scale workerpool kagent-default --replicas="$WORKERPOOL_REPLICAS" >/dev/null; then
        ok "Substrate WorkerPool kagent-default scaled to ${WORKERPOOL_REPLICAS} (reapplied on every run of this script)"
      else warn "could not scale workerpool kagent-default"; fi
    fi
  elif [ -n "$WORKERPOOL_REPLICAS" ]; then
    echo "  [dry-run] kubectl -n ${KAGENT_NS} scale workerpool kagent-default --replicas=${WORKERPOOL_REPLICAS}"
  fi
}

# kagent 1.0 serves its API as api.kagent.dev/v1alpha3 (Agent + Harness + ModelConfig);
# pre-1.0 releases served kagent.dev/v1alpha2. Read the CRD itself rather than API
# discovery: `kubectl api-resources` exits non-zero when any aggregated API (e.g. a
# Substrate or metrics APIService still starting) is unavailable, which under pipefail
# hid a ModelConfig CRD that was there.
KAGENT_API=""
modelconfig_crd_api() { # api.kagent.dev/v1alpha3 if that CRD is Established, else empty
  local g v est
  for g in api.kagent.dev kagent.dev; do
    est=$(kubectl get crd "modelconfigs.${g}" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}' 2>/dev/null || true)
    [ "$est" = "True" ] || continue
    v=$(kubectl get crd "modelconfigs.${g}" -o jsonpath='{range .spec.versions[?(@.storage==true)]}{.name}{end}' 2>/dev/null || true)
    if [ -n "$v" ]; then echo "${g}/${v}"; return 0; fi
  done
  return 0
}
kagent_api() {
  if [ -z "$KAGENT_API" ]; then
    KAGENT_API=$(modelconfig_crd_api)
    if [ -z "$KAGENT_API" ]; then
      $DRY_RUN || die "no kagent ModelConfig CRD is established. Check: kubectl get crd | grep -i kagent"
      KAGENT_API="api.kagent.dev/v1alpha3"   # dry run: what kagent 1.0.x installs
    fi
  fi
  echo "$KAGENT_API"
}
# Fully qualified resource name, so the legacy kagent.dev kinds of the same name never match.
kres() { local api; api=$(kagent_api); echo "$1.${api%%/*}"; }
have_kagent_api() { [ -n "$(modelconfig_crd_api)" ]; }

configure_kagent_model() {
  log "kagent ModelConfigs -> Agent Gateway ${AGW_URL} (${PROVIDER}: ${MODEL}, API $(kagent_api))"
  if ! $DRY_RUN; then
    local i
    for i in $(seq 1 60); do have_kagent_api && break; sleep 2; done
    if ! have_kagent_api; then
      bad "kagent's ModelConfig CRD isn't established after 2 minutes. kagent CRDs on this cluster:"
      kubectl get crd 2>/dev/null | grep -i kagent | sed 's/^/    /' || echo "    (none)"
      die "rerun once 'kubectl get crd modelconfigs.api.kagent.dev' shows it"
    fi
  fi
  local mc; mc=$(kres modelconfigs)
  kubectl create secret generic agentgateway-client-key -n "$KAGENT_NS" --from-literal=API_KEY="$GATEWAY_CLIENT_KEY" \
    --dry-run=client -o yaml | kapply >/dev/null
  kapply <<EOF
apiVersion: $(kagent_api)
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
  elif kubectl -n "$KAGENT_NS" get "$mc" default-model-config >/dev/null 2>&1; then
    kubectl -n "$KAGENT_NS" patch "$mc" default-model-config --type merge -p \
      "{\"spec\":{\"provider\":\"OpenAI\",\"model\":\"${MODEL}\",\"apiKeySecret\":\"agentgateway-client-key\",\"apiKeySecretKey\":\"API_KEY\",\"openAI\":{\"baseUrl\":\"${AGW_URL}\"}}}" >/dev/null
    ok "default-model-config -> Agent Gateway"
  fi
  # Report (don't change) any other ModelConfig that bypasses the gateway.
  if ! $DRY_RUN; then
    kubectl get "$mc" -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{" "}{.spec.provider}{" "}{.spec.openAI.baseUrl}{.spec.anthropic.baseUrl}{"\n"}{end}' 2>/dev/null \
      | while read -r name prov url; do
          case "$url" in "${AGW_URL%/v1}"*) ;; *) warn "ModelConfig ${name} (${prov}) does not use Agent Gateway${url:+ (${url})}";; esac
        done
  fi
}


# Extra hosted providers next to the main model, each on its own gateway path, so one
# cluster can offer e.g. local qwen3 (ModelConfig agentgateway-model) and Claude
# (ModelConfig anthropic). agentgateway rewrites a custom path to the provider's native
# endpoint: /anthropic -> Anthropic Messages, /openai -> OpenAI Chat Completions.
# The provider key lives only in agentgateway-system; kagent gets a placeholder.
# claude-key-broker: holds the Claude credential in memory only (see components/claude-key-broker).
deploy_claude_key_broker() {
  local src="${SCRIPT_DIR}/components/claude-key-broker/broker.py" vol="" automount=true
  [ -f "$src" ] || die "missing $src"
  case "$ANTHROPIC_AUTH" in
    wif)
      local v miss=""
      for v in ANTHROPIC_FEDERATION_RULE_ID ANTHROPIC_ORGANIZATION_ID ANTHROPIC_SERVICE_ACCOUNT_ID; do
        [ -n "${!v:-}" ] || miss="$miss $v"
      done
      [ -z "$miss" ] || $DRY_RUN || die "--anthropic-auth wif needs:${miss} (register the cluster first: ./install.sh wif-info)"
      ;;
    file)
      [ -n "$ANTHROPIC_KEY_VOLUME" ] && [ -f "$ANTHROPIC_KEY_VOLUME" ] \
        || die "--anthropic-auth file needs --anthropic-key-volume FILE (one pod volume named claude-key)"
      grep -q '^name: *claude-key *$' "$ANTHROPIC_KEY_VOLUME" || die "$ANTHROPIC_KEY_VOLUME: the volume must be named claude-key"
      vol=$(sed '1s/^/      - /; 2,$s/^/        /' "$ANTHROPIC_KEY_VOLUME")
      automount=false;;
  esac
  log "claude-key-broker (${ANTHROPIC_AUTH}): the Claude credential stays in its memory, no Secret"
  if $DRY_RUN; then echo "  [dry-run] configmap ${AGW_NS}/claude-key-broker from $src"
  else
    kubectl -n "$AGW_NS" create configmap claude-key-broker --from-file=broker.py="$src" \
      --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  fi
  kapply >/dev/null <<EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: claude-key-broker
  namespace: ${AGW_NS}
  labels: {app.kubernetes.io/part-of: kagent-local}
automountServiceAccountToken: ${automount}
EOF
  if [ "$ANTHROPIC_AUTH" = wif ]; then
    # only permission: mint fresh JWTs for itself (audience api.anthropic.com), one per exchange
    kapply >/dev/null <<EOF
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: claude-key-broker
  namespace: ${AGW_NS}
  labels: {app.kubernetes.io/part-of: kagent-local}
rules:
- apiGroups: [""]
  resources: [serviceaccounts/token]
  resourceNames: [claude-key-broker]
  verbs: [create]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: claude-key-broker
  namespace: ${AGW_NS}
  labels: {app.kubernetes.io/part-of: kagent-local}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: claude-key-broker}
subjects:
- kind: ServiceAccount
  name: claude-key-broker
  namespace: ${AGW_NS}
EOF
  fi
  kapply >/dev/null <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: claude-key-broker
  namespace: ${AGW_NS}
  labels: {app: claude-key-broker, app.kubernetes.io/part-of: kagent-local}
spec:
  replicas: ${BROKER_REPLICAS}
  selector: {matchLabels: {app: claude-key-broker}}
  template:
    metadata:
      labels: {app: claude-key-broker}
      annotations: {kagent-local/broker-script: "$( (cksum < "$src" 2>/dev/null || echo 0) | cut -d' ' -f1)"}
    spec:
      serviceAccountName: claude-key-broker
      automountServiceAccountToken: ${automount}
      securityContext: {runAsNonRoot: true, runAsUser: 65534, seccompProfile: {type: RuntimeDefault}}
      containers:
      - name: broker
        image: ${BROKER_IMAGE}
        command: [python3, -u, /app/broker.py]
        env:
        - {name: BROKER_MODE, value: "${ANTHROPIC_AUTH}"}
        - {name: SERVICE_ACCOUNT, value: claude-key-broker}
        - {name: JWT_TTL, value: "${WIF_TOKEN_LIFETIME}"}
        - {name: ANTHROPIC_FEDERATION_RULE_ID, value: "${ANTHROPIC_FEDERATION_RULE_ID:-}"}
        - {name: ANTHROPIC_ORGANIZATION_ID, value: "${ANTHROPIC_ORGANIZATION_ID:-}"}
        - {name: ANTHROPIC_SERVICE_ACCOUNT_ID, value: "${ANTHROPIC_SERVICE_ACCOUNT_ID:-}"}
        - {name: ANTHROPIC_WORKSPACE_ID, value: "${ANTHROPIC_WORKSPACE_ID:-}"}
        - {name: KEY_FILE, value: /var/run/claude-key/api-key}
        ports: [{name: http, containerPort: 8080}]
        readinessProbe: {httpGet: {path: /readyz, port: http}, periodSeconds: 10}
        resources: {requests: {cpu: 20m, memory: 32Mi}, limits: {memory: 128Mi}}
        securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
        volumeMounts:
        - {name: app, mountPath: /app}
${vol:+        - {name: claude-key, mountPath: /var/run/claude-key, readOnly: true\}}
      volumes:
      - name: app
        configMap: {name: claude-key-broker}
${vol}
---
apiVersion: v1
kind: Service
metadata:
  name: claude-key-broker
  namespace: ${AGW_NS}
  labels: {app.kubernetes.io/part-of: kagent-local}
spec:
  selector: {app: claude-key-broker}
  ports: [{name: http, port: 8080, targetPort: http}]
---
# only pods in ${AGW_NS} (the gateway) may call the broker
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: claude-key-broker
  namespace: ${AGW_NS}
  labels: {app.kubernetes.io/part-of: kagent-local}
spec:
  podSelector: {matchLabels: {app: claude-key-broker}}
  policyTypes: [Ingress]
  ingress:
  - from: [{podSelector: {}}]
    ports: [{port: 8080}]
EOF
  ok "claude-key-broker deployed (${BROKER_REPLICAS} replicas, image ${BROKER_IMAGE})"
}

# Values to register this cluster as a Workload Identity Federation issuer for Claude.
wif_info() {
  local iss jwks
  iss=$(kubectl get --raw /.well-known/openid-configuration 2>/dev/null | sed -n 's/.*"issuer":"\([^"]*\)".*/\1/p')
  jwks=$(kubectl get --raw /openid/v1/jwks 2>/dev/null) || die "can't read /openid/v1/jwks from the current kubecontext"
  cat <<EOF
Register this cluster in the Claude Console: Workload identity > Connect workload > Kubernetes
(https://platform.claude.com/keys/workload-identity). Admin role needed; done once.

1. Federation issuer (JWKS source: inline, since the issuer isn't public)
   issuer_url: ${iss:-<see kubectl get --raw /.well-known/openid-configuration>}
   keys: the "keys" array of:
${jwks}

2. Service account: e.g. kagent-local-gateway (add it to the workspace the tokens should bill to)

3. Federation rule
   subject_prefix: system:serviceaccount:${AGW_NS}:claude-key-broker   (exact, no *)
   audience:       https://api.anthropic.com
   oauth_scope:    workspace:inference (or workspace:developer)
   token_lifetime_seconds: ${WIF_TOKEN_LIFETIME}

Then put the IDs (not secrets) in your config.env and rerun:
   ANTHROPIC_AUTH=wif
   ANTHROPIC_ORGANIZATION_ID=...    ANTHROPIC_SERVICE_ACCOUNT_ID=svac_...
   ANTHROPIC_FEDERATION_RULE_ID=fdrl_...   ANTHROPIC_WORKSPACE_ID=wrkspc_... (if the rule spans workspaces)
   ./agentpocctl install --add-provider anthropic

When the cluster's service-account signing key changes (cluster rebuild/upgrade), rerun
wif-info and update the issuer's inline keys.
EOF
}

add_extra_providers() {
  [ -n "$EXTRA_PROVIDERS" ] || return 0
  local p keyvar key model secret kprov cfg mc ai_routes
  for p in $EXTRA_PROVIDERS; do
    case "$p" in
      anthropic) keyvar=ANTHROPIC_API_KEY; key="${ANTHROPIC_API_KEY:-}"; model="$ANTHROPIC_MODEL"; kprov=Anthropic; cfg=anthropic;;
      openai)    keyvar=OPENAI_API_KEY;    key="${OPENAI_API_KEY:-}";    model="$OPENAI_MODEL";    kprov=OpenAI;    cfg=openAI;;
    esac
    log "Extra provider ${p}: ${model} via ${AGW_URL%/v1}/${p}"
    # kagent's Anthropic client speaks the native Messages API (POST <baseUrl>/v1/messages);
    # without this the gateway parses every request as OpenAI Completions and answers
    # 400 "failed to parse Completions request: missing field type" (seen on the Mac).
    ai_routes="    ai: {}"
    if [ "$p" = anthropic ]; then
      ai_routes="    ai:
      routes:
        '/anthropic/v1/messages': Messages
        '/v1/messages': Messages
        '*': Passthrough"
    fi
    secret="${p}-secret"
    if [ "$p" = anthropic ] && [ "$ANTHROPIC_AUTH" != secret ]; then
      deploy_claude_key_broker
      kapply >/dev/null <<EOF
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayBackend
metadata:
  name: ${p}
  namespace: ${AGW_NS}
  labels: {app.kubernetes.io/part-of: kagent-local}
spec:
  ai:
    provider:
      ${p}:
        model: "${model}"
      # claude-key-broker adds the credential and forwards to api.anthropic.com over TLS
      host: claude-key-broker.${AGW_NS}.svc.cluster.local
      port: 8080
  policies:
${ai_routes}
EOF
      # a key left from --anthropic-auth secret must not linger in a native Secret
      run kubectl -n "$AGW_NS" delete secret "$secret" --ignore-not-found >/dev/null
    else
      [ -n "$key" ] || die "export ${keyvar} first (it is stored only in ${AGW_NS})"
      if $DRY_RUN; then echo "  [dry-run] secret ${AGW_NS}/${secret} (Authorization: \$${keyvar})"
      else
        kubectl create secret generic "$secret" -n "$AGW_NS" --from-literal=Authorization="$key" \
          --dry-run=client -o yaml | kubectl apply -f - >/dev/null
      fi
      if [ "$p" = anthropic ]; then run kubectl -n "$AGW_NS" delete deploy,svc claude-key-broker --ignore-not-found >/dev/null; fi
      kapply >/dev/null <<EOF
apiVersion: agentgateway.dev/v1alpha1
kind: AgentgatewayBackend
metadata:
  name: ${p}
  namespace: ${AGW_NS}
  labels: {app.kubernetes.io/part-of: kagent-local}
spec:
  ai:
    provider:
      ${p}:
        model: "${model}"
  policies:
${ai_routes}
    auth:
      secretRef:
        name: ${secret}
EOF
    fi
    kapply >/dev/null <<EOF
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: ${p}
  namespace: ${AGW_NS}
  labels: {app.kubernetes.io/part-of: kagent-local}
spec:
  parentRefs:
  - name: agentgateway-proxy
    namespace: ${AGW_NS}
  rules:
  - matches:
    - path: {type: PathPrefix, value: /${p}}
    backendRefs:
    - name: ${p}
      namespace: ${AGW_NS}
      group: agentgateway.dev
      kind: AgentgatewayBackend
EOF
    ok "gateway: backend + route /${p} -> ${p} ${model}"
    if $INSTALL_KAGENT || have_kagent_api || $DRY_RUN; then
      kapply >/dev/null <<EOF
apiVersion: $(kagent_api)
kind: ModelConfig
metadata:
  name: ${p}
  namespace: ${KAGENT_NS}
  labels: {app.kubernetes.io/part-of: kagent-local}
spec:
  provider: ${kprov}
  model: "${model}"
  apiKeySecret: agentgateway-client-key   # placeholder; the gateway injects the real key
  apiKeySecretKey: API_KEY
  ${cfg}:
    baseUrl: "${AGW_URL%/v1}/${p}"
EOF
      ok "ModelConfig ${KAGENT_NS}/${p} (${kprov} ${model}) -> Agent Gateway"
    fi
  done
}

# ----------------------------- add-ons ---------------------------------------
# Each add-on is a manifest (*.yaml/*.yml, applied) or an executable script (*.sh, run
# with the environment below), or a directory of them applied/run in name order.
run_addon_file() {
  local f="$1"
  case "$f" in
    *.yaml|*.yml) log "Add-on manifest ${f}"; kapply < "$f";;
    *.sh) log "Add-on script ${f}"
          if $DRY_RUN; then echo "  [dry-run] ${f}"; else bash "$f"; fi;;
    *) warn "skipping add-on ${f} (not .yaml/.yml/.sh)";;
  esac
}
run_addons() {
  [ -n "$ADDONS" ] || return 0
  export KUBE_CONTEXT KAGENT_NS AGW_NS AGW_URL TEL_NS LLM_NS MODEL PROVIDER OTEL_HTTP DRY_RUN STORAGE_CLASS
  KUBE_CONTEXT=$(kubectl config current-context 2>/dev/null || true)
  export REGISTRY_PREFIX; REGISTRY_PREFIX=$(registry_prefix)
  export MODEL_CONFIG="agentgateway-model"
  local a f
  for a in $ADDONS; do
    if [ -d "$a" ]; then
      for f in "$a"/*; do if [ -f "$f" ]; then run_addon_file "$f"; fi; done
    elif [ -f "$a" ]; then run_addon_file "$a"
    else die "add-on not found: $a"; fi
  done
}


# ----------------------------- storage ---------------------------------------
# Managed clusters (DC): nothing is installed; --storage-class names the class to use.
# Local Mac (Apple container) cluster: a provisioner, because kind's node image only has
# local-path (no snapshots, no raw block, no expansion, no RWX).
storage_has() { case ",$STORAGE," in *",$1,"*) return 0;; *) return 1;; esac; }

resolve_storage() {
  local apple=false
  [ "$CLUSTER_PROFILE" = local ] && apple=true
  if [ "$STORAGE" = "auto" ]; then
    if $apple; then STORAGE="block"; else STORAGE="none"; fi
  elif [ "$STORAGE" != "none" ] && ! $apple; then
    $FORCE || die "--storage ${STORAGE} is for the local Mac (Apple container) cluster. This cluster's storage is managed: pass --storage-class NAME instead (or --force)"
    warn "installing --storage ${STORAGE} on a cluster that isn't an Apple container cluster (--force)"
  fi
  if [ -z "$STORAGE_CLASS" ]; then
    if storage_has block; then STORAGE_CLASS="$BLOCK_CLASS"; elif storage_has file; then STORAGE_CLASS="$FILE_CLASS"; fi
  fi
  return 0
}

storage_preflight() {
  if [ "$STORAGE" != "none" ]; then
    ok "storage: will install ${STORAGE} provisioner(s); PVCs use StorageClass ${STORAGE_CLASS}"
    return 0
  fi
  local def
  def=$(kubectl get storageclass -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{" "}{end}' 2>/dev/null || true)
  if [ -n "$STORAGE_CLASS" ]; then
    if kubectl get storageclass "$STORAGE_CLASS" >/dev/null 2>&1; then
      ok "storage: StorageClass ${STORAGE_CLASS} ($(kubectl get storageclass "$STORAGE_CLASS" -o jsonpath='{.provisioner}' 2>/dev/null))"
    else
      bad "storage: StorageClass ${STORAGE_CLASS} not found (kubectl get storageclass)"; PRE_FAIL=1
    fi
    [ -z "$def" ] || [ "$def" = "$STORAGE_CLASS " ] || warn "storage: kagent's bundled dev Postgres uses the default class (${def% }), not ${STORAGE_CLASS}"
  elif [ -n "$def" ]; then ok "storage: default StorageClass ${def% }"
  else warn "storage: no default StorageClass and no --storage-class; PVCs (Ollama cache, kagent dev Postgres) will stay Pending"; fi
}

# Download a manifest and apply it (kept in --render-dir like everything else).
kapply_url() {
  local tmp; tmp=$(mktemp "${TMPDIR:-/tmp}/kagent-local-url.XXXXXX")
  curl -fsSL "$1" -o "$tmp" || { rm -f "$tmp"; die "download failed: $1"; }
  kapply < "$tmp"; rm -f "$tmp"
}

SNAPSHOT_SUPPORT_DONE=false
install_snapshot_support() {
  $SNAPSHOT_SUPPORT_DONE && return 0
  SNAPSHOT_SUPPORT_DONE=true
  local base="https://raw.githubusercontent.com/kubernetes-csi/external-snapshotter/${SNAPSHOTTER_VERSION}" r
  if kubectl get crd volumesnapshots.snapshot.storage.k8s.io >/dev/null 2>&1 && ! $DRY_RUN; then
    ok "VolumeSnapshot CRDs present"
  else
    for r in volumesnapshotclasses volumesnapshotcontents volumesnapshots; do
      kapply_url "${base}/client/config/crd/snapshot.storage.k8s.io_${r}.yaml" >/dev/null
    done
    ok "VolumeSnapshot CRDs ${SNAPSHOTTER_VERSION}"
  fi
  if kubectl get pods -A -o jsonpath='{..image}' 2>/dev/null | tr ' ' '\n' | grep -q '/snapshot-controller:'; then
    ok "snapshot-controller running"
  else
    kapply_url "${base}/deploy/kubernetes/snapshot-controller/rbac-snapshot-controller.yaml" >/dev/null
    kapply_url "${base}/deploy/kubernetes/snapshot-controller/setup-snapshot-controller.yaml" >/dev/null
    ok "snapshot-controller ${SNAPSHOTTER_VERSION} (kube-system)"
  fi
}

storage_class_annotations() { # yaml annotations block for our classes
  if $STORAGE_DEFAULT && [ "$1" = "$STORAGE_CLASS" ]; then
    printf '  annotations: {storageclass.kubernetes.io/is-default-class: "true"}\n'
  fi
}

make_default_class() {
  $STORAGE_DEFAULT || return 0
  local c
  for c in $(kubectl get storageclass -o name 2>/dev/null); do
    [ "$c" = "storageclass.storage.k8s.io/$1" ] && continue
    run kubectl annotate "$c" storageclass.kubernetes.io/is-default-class=false --overwrite >/dev/null
  done
  ok "default StorageClass: $1"
}

# block: csi-driver-host-path, applied the way its deploy/kubernetes-latest/deploy.sh does
# (sidecar RBAC at the versions its StatefulSet pins, then the driver), without running
# that script (it needs GNU sed). Volumes are files / loop devices on the node VM's disk.
install_storage_block() {
  log "Block storage (EBS-style): CSI hostpath driver ${HOSTPATH_CSI_VERSION}, StorageClass ${BLOCK_CLASS}"
  install_snapshot_support
  local raw="https://raw.githubusercontent.com/kubernetes-csi" plugin tag sidecar
  # deploy/kubernetes-latest is a git symlink chain (latest -> 1.36 -> 1.35); raw URLs return
  # a symlink's target as text, so follow it.
  local base="${raw}/csi-driver-host-path/${HOSTPATH_CSI_VERSION}/deploy" d="kubernetes-latest" next _
  for _ in 1 2 3 4; do
    next=$(curl -fsSL "${base}/${d}" 2>/dev/null | head -c 64 || true)
    case "$next" in kubernetes-[0-9a-z.-]*) d="$next";; *) break;; esac
  done
  local dir="${base}/${d}/hostpath"
  plugin=$(mktemp "${TMPDIR:-/tmp}/hostpath-plugin.XXXXXX")
  curl -fsSL "${dir}/csi-hostpath-plugin.yaml" -o "$plugin" || die "download failed: ${dir}/csi-hostpath-plugin.yaml"
  for sidecar in provisioner attacher resizer snapshotter; do
    tag=$(sed -n "s|.*image: *[^ ]*/csi-${sidecar}:\\([^ ]*\\).*|\\1|p" "$plugin" | head -1)
    [ -n "$tag" ] || die "csi-${sidecar} image not found in ${dir}/csi-hostpath-plugin.yaml"
    case "$sidecar" in
      snapshotter) kapply_url "${raw}/external-snapshotter/${tag}/deploy/kubernetes/csi-snapshotter/rbac-csi-snapshotter.yaml" >/dev/null;;
      *) kapply_url "${raw}/external-${sidecar}/${tag}/deploy/kubernetes/rbac.yaml" >/dev/null;;
    esac
  done
  ok "sidecar RBAC (provisioner, attacher, resizer, snapshotter)"
  kapply_url "${dir}/csi-hostpath-driverinfo.yaml" >/dev/null
  kapply < "$plugin" >/dev/null; rm -f "$plugin"
  kapply_url "${dir}/csi-hostpath-snapshotclass.yaml" >/dev/null
  run kubectl annotate volumesnapshotclass csi-hostpath-snapclass snapshot.storage.kubernetes.io/is-default-class=true --overwrite >/dev/null
  kapply >/dev/null <<EOF
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: ${BLOCK_CLASS}
  labels: {app.kubernetes.io/part-of: kagent-local}
$(storage_class_annotations "$BLOCK_CLASS")
provisioner: hostpath.csi.k8s.io
reclaimPolicy: Delete
volumeBindingMode: WaitForFirstConsumer
allowVolumeExpansion: true
EOF
  [ "$STORAGE_CLASS" = "$BLOCK_CLASS" ] && make_default_class "$BLOCK_CLASS"
  if ! $DRY_RUN; then
    kubectl -n default rollout status statefulset/csi-hostpathplugin --timeout=5m >/dev/null && ok "csi-hostpathplugin ready (namespace default)"
  fi
  local nodes; nodes=$(kubectl get nodes -o name 2>/dev/null | wc -l | tr -d ' ')
  if [ "${nodes:-1}" -gt 1 ] || [ "${WORKERS:-0}" -gt 0 ]; then
    warn "block volumes live on the node running csi-hostpathplugin-0, so pods using them are scheduled there; use --storage block,file for volumes any node can mount"
  fi
  ok "StorageClass ${BLOCK_CLASS}: RWO, volumeMode Filesystem or Block, VolumeSnapshotClass csi-hostpath-snapclass, expansion"
}

# The Mac as NFS server for the node VMs: export one directory to the container network only.
setup_nfs_host_export() {
  local ip="$1" net line
  [ "$(uname -s)" = "Darwin" ] || die "--storage file without --nfs-server needs macOS (the Mac serves NFS)"
  net="${ip%.*}.0"
  line="${NFS_HOST_PATH} -alldirs -mapall=$(id -u):$(id -g) -network ${net} -mask 255.255.255.0"
  if grep -qF "${NFS_HOST_PATH} " /etc/exports 2>/dev/null; then
    ok "/etc/exports already exports ${NFS_HOST_PATH}"
  else
    log "macOS NFS export for the node VMs (needs sudo):"
    echo "    ${line}"
    confirm "  Create ${NFS_HOST_PATH}, append this line to /etc/exports and enable nfsd?" \
      || die "add the line to /etc/exports yourself (sudo nfsd checkexports && sudo nfsd enable), then rerun"
    run mkdir -p "$NFS_HOST_PATH"
    if $DRY_RUN; then echo "  [dry-run] echo '${line}' | sudo tee -a /etc/exports"
    else printf '%s\n' "$line" | sudo tee -a /etc/exports >/dev/null; fi
    run sudo nfsd checkexports
    run sudo nfsd enable
    run sudo nfsd update
  fi
  if ! $DRY_RUN && have showmount && ! showmount -e "$ip" 2>/dev/null | grep -qF "$NFS_HOST_PATH"; then
    warn "showmount -e ${ip} doesn't list ${NFS_HOST_PATH} yet. If nfsd logs 'Operation not permitted', give /sbin/nfsd Full Disk Access (System Settings > Privacy & Security)"
  fi
}

install_storage_file() {
  local server="$NFS_SERVER" share="$NFS_SHARE" vf="$STATE_DIR/csi-nfs-values.yaml" o opts=""
  if [ -z "$server" ]; then
    server=$(host_ip_for_cluster); [ -n "$server" ] || die "could not find the Mac's address on the container network (--llm-host-ip IP)"
    share="$NFS_HOST_PATH"
    setup_nfs_host_export "$server"
  fi
  log "File storage: csi-driver-nfs ${CSI_NFS_CHART_VERSION} -> ${server}:${share}, StorageClass ${FILE_CLASS}"
  install_snapshot_support
  mkdir -p "$STATE_DIR"
  cat > "$vf" <<EOF
controller:
  replicas: ${NFS_CONTROLLER_REPLICAS}
externalSnapshotter: {enabled: false}   # snapshot-controller is installed separately
EOF
  run helm repo add csi-driver-nfs https://kubernetes-csi.github.io/csi-driver-nfs >/dev/null 2>&1 || true
  run helm repo update csi-driver-nfs >/dev/null
  helm_up "$VALUES_CSI_NFS" csi-driver-nfs csi-driver-nfs/csi-driver-nfs -n kube-system \
    --version "$CSI_NFS_CHART_VERSION" -f "$vf" --wait
  for o in $(echo "$NFS_MOUNT_OPTIONS" | tr ',' ' '); do opts="${opts}
  - ${o}"; done
  kapply >/dev/null <<EOF
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: ${FILE_CLASS}
  labels: {app.kubernetes.io/part-of: kagent-local}
$(storage_class_annotations "$FILE_CLASS")
provisioner: nfs.csi.k8s.io
parameters:
  server: ${server}
  share: ${share}
reclaimPolicy: Delete
volumeBindingMode: Immediate
allowVolumeExpansion: true
mountOptions:${opts}
---
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshotClass
metadata:
  name: ${FILE_CLASS}-snapclass
  labels: {app.kubernetes.io/part-of: kagent-local}
driver: nfs.csi.k8s.io
deletionPolicy: Delete
EOF
  [ "$STORAGE_CLASS" = "$FILE_CLASS" ] && make_default_class "$FILE_CLASS"
  ok "StorageClass ${FILE_CLASS}: RWX on every node, VolumeSnapshotClass ${FILE_CLASS}-snapclass, expansion"
}

install_storage() {
  [ "$STORAGE" = "none" ] && return 0
  if storage_has block; then install_storage_block; fi
  if storage_has file; then install_storage_file; fi
}

# PVC write/read through each class (RWX for file), plus a snapshot for block.
verify_storage() {
  local classes="" c ns="agentpoc-storage-check" mode fail=0 i phase
  if [ -n "$STORAGE_CLASS" ]; then classes="$STORAGE_CLASS"; fi
  for c in $(kubectl get storageclass -l app.kubernetes.io/part-of=kagent-local -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
    case " $classes " in *" $c "*) ;; *) classes="${classes:+$classes }$c";; esac
  done
  [ -n "$classes" ] || { ok "storage: no --storage-class and no Mac storage classes; skipping storage check"; return 0; }
  log "Storage check (${classes})"
  kubectl create namespace "$ns" --dry-run=client -o yaml | kapply >/dev/null
  for c in $classes; do
    mode="ReadWriteOnce"
    [ "$(kubectl get storageclass "$c" -o jsonpath='{.provisioner}' 2>/dev/null)" = "nfs.csi.k8s.io" ] && mode="ReadWriteMany"
    kapply >/dev/null <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: check-${c}, namespace: ${ns}}
spec:
  accessModes: [${mode}]
  storageClassName: ${c}
  resources: {requests: {storage: 1Gi}}
---
apiVersion: v1
kind: Pod
metadata: {name: check-${c}, namespace: ${ns}}
spec:
  restartPolicy: Never
  securityContext: {runAsNonRoot: true, runAsUser: 65534, fsGroup: 65534, seccompProfile: {type: RuntimeDefault}}
  containers:
  - name: check
    image: alpine:3.22
    command: ["sh", "-c", "echo ok > /data/check && cat /data/check"]
    securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
    volumeMounts: [{name: data, mountPath: /data}]
  volumes: [{name: data, persistentVolumeClaim: {claimName: check-${c}}}]
EOF
    $DRY_RUN && continue
    phase=""
    for i in $(seq 1 60); do
      phase=$(kubectl -n "$ns" get pod "check-${c}" -o jsonpath='{.status.phase}' 2>/dev/null || true)
      case "$phase" in Succeeded|Failed) break;; esac; sleep 3
    done
    if [ "$phase" = "Succeeded" ]; then ok "${c}: PVC (${mode}) bound, pod wrote and read a file"
    else bad "${c}: storage check pod is ${phase:-not running} (kubectl -n ${ns} describe pvc,pod check-${c})"; fail=1; continue; fi
    if kubectl get volumesnapshotclass -o jsonpath='{.items[*].driver}' 2>/dev/null | tr ' ' '\n' \
        | grep -qx "$(kubectl get storageclass "$c" -o jsonpath='{.provisioner}')"; then
      kapply >/dev/null <<EOF
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata: {name: check-${c}, namespace: ${ns}}
spec:
  source: {persistentVolumeClaimName: check-${c}}
EOF
      for i in $(seq 1 40); do
        [ "$(kubectl -n "$ns" get volumesnapshot "check-${c}" -o jsonpath='{.status.readyToUse}' 2>/dev/null)" = "true" ] && break; sleep 3
      done
      if [ "$(kubectl -n "$ns" get volumesnapshot "check-${c}" -o jsonpath='{.status.readyToUse}' 2>/dev/null)" = "true" ]; then
        ok "${c}: VolumeSnapshot ready"
      else bad "${c}: VolumeSnapshot not ready (kubectl -n ${ns} describe volumesnapshot check-${c})"; fail=1; fi
    fi
  done
  if [ "$fail" -eq 0 ] && ! $DRY_RUN; then kubectl delete namespace "$ns" --wait=false >/dev/null 2>&1 || true
  elif [ "$fail" -ne 0 ]; then warn "left namespace ${ns} for inspection; delete it when done"; fi
  return "$fail"
}

# ----------------------------- verify ----------------------------------------
verify_model_path() {
  log "Model path checks (Agent Gateway must work; direct paths must be blocked)"
  local ns code body fails=0 host_ip
  [ -n "$MODEL" ] || MODEL=$(kubectl -n "$KAGENT_NS" get "$(kres modelconfigs)" agentgateway-model -o jsonpath='{.spec.model}' 2>/dev/null || true)
  body="{\\\"model\\\":\\\"${MODEL}\\\",\\\"max_tokens\\\":5,\\\"messages\\\":[{\\\"role\\\":\\\"user\\\",\\\"content\\\":\\\"Reply with OK\\\"}]}"
  host_ip=$(kubectl -n "$LLM_NS" get endpointslice llm-host -o jsonpath='{.endpoints[0].addresses[0]}' 2>/dev/null || true)
  local llm_port; llm_port=$(kubectl -n "$LLM_NS" get svc llm -o jsonpath='{.spec.ports[0].port}' 2>/dev/null || echo "$LLM_SVC_PORT")
  # kagent is where the controller and non-sandboxed pods run (our NetworkPolicy);
  # sandboxed agents are checked through Substrate's egress-gateway denials below.
  for ns in ${LOCKDOWN_NAMESPACES:-$KAGENT_NS}; do
    kubectl get ns "$ns" >/dev/null 2>&1 || continue
    # The lockdown must not cut pods off from the API server (kagent controller, Substrate).
    code=$(probe_code "$ns" "curl -sk -o /dev/null -w '%{http_code}' -m 5 https://kubernetes.default.svc/version")
    case "$code" in ERR:*) bad "${ns}: the check pod could not run: ${code#ERR:}"; fails=1; continue;;
      000|"") bad "${ns} -> Kubernetes API server: no answer (the egress policy blocks it; kagent UI will time out)"; fails=1;;
      *) ok "${ns} -> Kubernetes API server: reachable (HTTP ${code})";; esac
    code=$(probe_code "$ns" "curl -s -o /dev/null -w '%{http_code}' -m 120 -H 'Content-Type: application/json' -H 'Authorization: Bearer ${GATEWAY_CLIENT_KEY}' -d \"${body}\" ${AGW_URL}/chat/completions")
    if [ "$code" = "200" ]; then ok "${ns} -> Agent Gateway -> ${MODEL}: HTTP 200"
    elif [ "${code#ERR:}" != "$code" ]; then bad "${ns} -> Agent Gateway: check pod could not run: ${code#ERR:}"; fails=1
    else bad "${ns} -> Agent Gateway: HTTP ${code:-no answer}"; fails=1; fi

    code=$(probe_code "$ns" "curl -s -o /dev/null -w '%{http_code}' -m 5 http://${LLM_SVC_HOST}:${llm_port}/")
    if kubectl get ns "$LLM_NS" >/dev/null 2>&1; then
      case "$code" in ERR:*) bad "${ns}: check pod could not run: ${code#ERR:}"; fails=1;; 000|"") ok "${ns} -> LLM service directly: blocked";; *) bad "${ns} -> LLM service directly: HTTP ${code} (should be blocked)"; fails=1;; esac
    fi
    if [ -n "$host_ip" ]; then
      code=$(probe_code "$ns" "curl -s -o /dev/null -w '%{http_code}' -m 5 http://${host_ip}:${llm_port}/")
      case "$code" in ERR:*) bad "${ns}: check pod could not run: ${code#ERR:}"; fails=1;; 000|"") ok "${ns} -> ${host_ip}:${llm_port} directly: blocked";; *) bad "${ns} -> ${host_ip}:${llm_port} directly: HTTP ${code} (should be blocked)"; fails=1;; esac
    fi
    code=$(probe_code "$ns" "curl -s -o /dev/null -w '%{http_code}' -m 5 https://api.openai.com/v1/models")
    case "$code" in ERR:*) bad "${ns}: check pod could not run: ${code#ERR:}"; fails=1;; 000|"") ok "${ns} -> api.openai.com directly: blocked";; *) bad "${ns} -> api.openai.com directly: HTTP ${code} (should be blocked)"; fails=1;; esac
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
  if kubectl get agents.api.kagent.dev -A >/dev/null 2>&1; then
    kubectl get agents.api.kagent.dev -A 2>/dev/null | sed 's/^/  · /'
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
  if [ "$REGISTRY_MODE" = cluster ]; then $REGISTRY && echo "  Registry:       in-cluster ${REGISTRY_NS}/registry, pods pull $(registry_prefix)/<image>   (push: agentpocctl push-image <image>)"
  else $REGISTRY && echo "  Registry:       container image push --scheme http $(registry_prefix)/<image>   (or: agentpocctl push-image <image>)"; fi
  $AGENTGATEWAY && echo "  Model:          ${PROVIDER} ${MODEL} via ${AGW_URL} (ModelConfigs ${KAGENT_NS}/agentgateway-model, ${KAGENT_NS}/default-model-config)"
  if $TRACING; then case "$TRACING_BACKEND" in
    jaeger) echo "  Traces:         kubectl -n ${TEL_NS} port-forward svc/jaeger 16686   ->  http://localhost:16686";;
    tempo)  echo "  Traces:         kubectl -n ${TEL_NS} port-forward svc/grafana 3000:80   ->  http://localhost:3000 (Explore -> Tempo)";;
    otlp)   echo "  Traces:         exported to ${OTLP_ENDPOINT}";;
  esac; fi
  [ -n "$STORAGE_CLASS" ] && echo "  Storage:        PVCs use StorageClass ${STORAGE_CLASS}$( [ "$STORAGE" != none ] && echo " (Mac provisioner: ${STORAGE})")"
  [ -n "$CONFIG_FILES" ] && echo "  Config:         ${CONFIG_FILES}"
  [ -n "$RENDER_DIR" ] && echo "  Manifests:      ${RENDER_DIR}"
  [ "$EGRESS_LOCKDOWN" = "on" ] && $INSTALL_KAGENT && echo "  Egress:         ${LOCKDOWN_NAMESPACES:-$KAGENT_NS} pods (NetworkPolicy) and sandboxed agents (Substrate egress) reach models only through Agent Gateway (agentpocctl verify)"
  [ "$PKI" = "cert-manager" ] && echo "  PKI:            ClusterIssuer local-intermediate-ca (leafs), local-root-ca (new intermediates)"
  [ "$PKI" = "step-ca" ] && echo "  PKI:            step-ca in namespace step-ca"
  if $MONITORING; then
    [ "$PROMETHEUS" = install ] && echo "  Prometheus:     kubectl -n ${MONITORING_NS} port-forward svc/prometheus-server 9090:80   ->  http://localhost:9090"
    [ "$GRAFANA" = install ] && echo "  Grafana:        kubectl -n ${MONITORING_NS} port-forward svc/grafana 3001:80   ->  http://localhost:3001 (user admin)"
  fi
  echo "  Cluster:        profile ${CLUSTER_PROFILE}"
  $INSTALL_KAGENT || return 0
  cat <<EOF

  Try a sandboxed agent:
    kubectl apply -f examples/sandbox-agent.yaml
    kubectl -n ${KAGENT_NS} wait agents.api.kagent.dev/hello-substrate --for=condition=Ready --timeout=5m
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
    verify) $MODEL_SET || MODEL=""; check_images; verify_model_path || exit 1; verify_storage || exit 1; [ "$ARCH_FAIL" -eq 0 ] || exit 1; return;;
    verify-storage) verify_storage || exit 1; return;;
    wif-info) wif_info; return;;
    api-tunnel) case "${TUNNEL_ACTION:-start}" in
                  start) log "API server through a localhost tunnel"; api_tunnel_start;;
                  stop) api_tunnel_stop;;
                  status) if tunnel_running; then ok "running (pid $(cat "$TUNNEL_PID_FILE")) on 127.0.0.1:${API_TUNNEL_PORT}"; else warn "not running"; fi;;
                  *) die "api-tunnel start|stop|status";;
                esac; return;;
    gvisor-assets) stage_gvisor_assets; return;;
    llm-egress) case "${EGRESS_ACTION:-start}" in
                  start) llm_egress_start;;
                  stop) llm_egress_stop;;
                  status) if llm_egress_running; then ok "running (pid $(cat "$EGRESS_PID_FILE")): $(llm_egress_hosts)"; else warn "not running"; fi;;
                  *) die "llm-egress start|stop|status";;
                esac; return;;
    mirror-images) mirror_images ${MIRROR_IMAGES:-}; return;;
    node-images) PREFETCH_IMAGES=on; have container || die "node-images needs Apple's container CLI"
                 mkdir -p "$STATE_DIR"; rm -f "$STATE_DIR/prefetch-failed"
                 log "Pulling on the Mac the images pods can't pull"; prefetch_pass; ok "done"; return;;
  esac

  resolve_cluster_profile
  check_host
  if $CREATE_CLUSTER; then create_cluster
  else log "Using the current kubecontext: $(kubectl config current-context 2>/dev/null || echo '<none>')"; api_access; fi

  log "Main model: provider ${PROVIDER}${MODEL:+, model ${MODEL}}${PROVIDER_WHY:+ (${PROVIDER_WHY})}"
  resolve_storage
  if [ "$CMD" = "preflight" ]; then
    if preflight; then ok "cluster is ready for Agent Substrate"; else bad "cluster is not ready for Agent Substrate (see above)"; exit 1; fi
    return
  fi

  prefetch_watch_start
  if $REGISTRY; then setup_registry; fi
  preflight
  check_images
  install_storage

  $CERT_MANAGER && install_cert_manager
  case "$PKI" in cert-manager) install_pki_cert_manager;; step-ca) install_pki_step_ca;; esac
  if $TRACING; then install_tracing; fi
  if $MONITORING; then install_monitoring; fi
  case "$LLM" in
    host) install_llm_host; verify_llm;;
    cluster) install_llm_cluster; verify_llm;;
    external) install_llm_external; verify_llm;;
  esac
  $AGENTGATEWAY && install_agentgateway
  # Nodes without internet: before kagent/Substrate start, send model APIs and what atelet
  # fetches itself (gVisor from GCS, images from ghcr.io) out through the Mac. Nothing in
  # the charts changes, so Helm upgrades don't conflict.
  if [ "$CLUSTER_PROFILE" = local ] && { [ "$LLM_EGRESS" = on ] || { [ "$LLM_EGRESS" = auto ] && [ "$PREFETCH_IMAGES" = on ]; }; }; then
    if [ -n "$(llm_egress_hosts)" ]; then llm_egress_start; fi
  fi
  local kreg_auto=false
  resolve_kagent_image_registry && kreg_auto=true
  if $INSTALL_KAGENT; then
    gvisor_watch_start
    if $kreg_auto; then install_kagent_from_local_registry; else install_kagent; fi
  fi
  if $INSTALL_KAGENT || have_kagent_api; then configure_kagent_model; fi
  gvisor_watch_stop
  if $INSTALL_KAGENT && gvisor_stage_wanted && { $DRY_RUN || gvisor_default_is_remote; }; then
    stage_gvisor_assets
  fi
  if $AGENTGATEWAY; then add_extra_providers; fi
  apply_egress_lockdown
  run_addons
  if $INSTALL_KAGENT && ! $DRY_RUN; then
    ARCH_FAIL=0; check_images
    verify_model_path || warn "model path checks failed (see above); rerun with: agentpocctl verify"
  fi
  summary
}

main "$@"
