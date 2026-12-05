# vks-local-agentic

One script, [`install.sh`](install.sh), that sets up **kagent with Agent Substrate** on a
local container-based Kubernetes cluster on an Apple silicon Mac, with **Agent Gateway as
the only path from agents to models**, plus optional local LLM (Ollama), end-to-end
tracing, cert-manager/trust-manager and a local PKI with intermediate CAs.

It installs into **the cluster your current kubecontext points at** by default, and checks
that cluster first. Pass `--create-cluster` to have it build a kind cluster for you.

## Quick start

```bash
# New kind cluster, kagent + Substrate, Ollama on the Mac (Metal GPU), tracing on
./install.sh --create-cluster --llm host --llm-model qwen3:8b --tracing

# Existing cluster from the current kubecontext, OpenAI through Agent Gateway, local PKI
export OPENAI_API_KEY=sk-...
./install.sh --pki cert-manager

# Just check whether the current cluster can run Agent Substrate
./install.sh preflight

# After install: arm64 image check + model path (gateway works, direct paths blocked) + traces
./install.sh verify
```

Then open the UI and try a sandboxed agent:

```bash
kubectl -n kagent port-forward svc/kagent-ui 8082:8080      # http://localhost:8082
kubectl apply -f examples/sandbox-agent.yaml
kubectl -n kagent wait sandboxagent/hello-substrate --for=condition=Ready --timeout=5m
```

## What it needs on the Mac

- A container runtime: Docker Desktop, OrbStack or Colima (`colima start --cpu 6 --memory 16`).
  Give the VM **12-16 GiB RAM** (more with `--llm cluster`).
- `kubectl`, `helm`, and `kind` >= v0.32.0 for `--create-cluster`. The script offers
  `brew install` for anything missing (`-y` to accept without prompting).
- The `kagent` CLI is installed/pinned by the script from `https://kagent.dev/install`.
- Works with the bash 3.2 that ships with macOS.

## Flags

| Area | Flag | What it does |
|---|---|---|
| Cluster | *(default)* | Use the current kubecontext as is. Preflight reports what is missing. |
| | `--create-cluster` | Create a kind cluster (`--name`, `--workers N`, `--node-image`). |
| | `--cert-gates auto\|on\|off` | Pod certificate / ClusterTrustBundle gates for clusters the script creates. `auto` adds them only below K8s 1.37. |
| | `--no-registry` | Skip the local registry. |
| | `--force` | Continue even if preflight finds blocking problems. |
| kagent | `--provider auto\|local\|openai\|anthropic` | `auto` = `local` when `--llm` is set, else `openai`. Hosted providers read `OPENAI_API_KEY` / `ANTHROPIC_API_KEY`. |
| | `--kagent-version V`, `--kagent-values FILE`, `--skip-kagent` | Pin the version, pass extra Helm values to `kagent install`, or skip kagent. |
| Local LLM | `--llm none\|host\|cluster` | `host`: Ollama on the Mac. `cluster`: Ollama Deployment + PVC in namespace `ollama`. |
| | `--llm-model TAG` | Any Ollama tag (default `qwen3:8b`). `./install.sh models` lists suggestions by RAM size. |
| | `--llm-host-ip IP` | Override how the cluster reaches the Mac (auto-detected). |
| Gateway | *(always)* | Installed with kagent or `--llm`: Gateway API CRDs, agentgateway, a `Gateway`, and one `AgentgatewayBackend` + `HTTPRoute` (`/v1`) to the chosen model. |
| | `--model NAME` | Hosted model for `openai`/`anthropic` (defaults `gpt-5.4-nano`, `claude-sonnet-5-5`). |
| | `--egress-lockdown on\|off` | `on` (default): NetworkPolicies so kagent and Substrate pods can't reach Ollama or the internet directly. |
| Tracing | `--tracing` | OTel Collector + Jaeger; kagent runtimes (sandboxes included) and Agent Gateway export spans. |
| Certs | `--cert-manager`, `--trust-manager` | Install cert-manager (and trust-manager). |
| PKI | `--pki cert-manager\|step-ca` | Local PKI with intermediate CAs (see below). |
| Misc | `--dry-run`, `-y` | Print instead of applying; don't prompt. |

Other commands: `preflight`, `verify`, `check-images [IMG...]`, `kind-config` (print the
kind config), `models`, `push-image IMG` (copy the arm64 variant of an image into the local
registry).

Versions are pinned at the top of the script and can be overridden with env vars
(`KAGENT_VERSION`, `KIND_NODE_IMAGE`, `AGW_VERSION`, `GWAPI_VERSION`,
`CERT_MANAGER_VERSION`, `TRUST_MANAGER_VERSION`, `OLLAMA_IMAGE`). They were checked against
the upstream docs on 2026-12-05: kagent 1.0.1 / Substrate 1.0.0, kind node v1.37.0,
agentgateway v1.8.1, Gateway API v1.7.0, cert-manager v1.21.3, trust-manager v0.26.0.

## Design choices

**kind, not k3d/minikube.** kagent's own docs test on kind, and kind gives direct control
over kube-apiserver, controller-manager, scheduler and kubelet settings (`featureGates`
and `runtimeConfig` in one config file, applied to every component on every node). k3s
lags upstream Kubernetes releases, which matters because Substrate 1.0 needs K8s 1.37.
kind runs on any of Docker Desktop, OrbStack or Colima; OrbStack and Colima use less memory
than Docker Desktop.

**Pod certificates and ClusterTrustBundles.** Agent Substrate issues workload identity with
`PodCertificateRequest` and distributes CAs with `ClusterTrustBundle`. Both are GA and on by
default in Kubernetes 1.37, which is why kagent 1.0 requires 1.37+. On 1.35/1.36 they are
off by default; with `--create-cluster --node-image kindest/node:v1.36.x` the script adds
these to the kind config (print it with `./install.sh kind-config`):

```yaml
featureGates:            # kind applies these to apiserver, controller-manager, scheduler, kubelet, kube-proxy
  PodCertificateRequest: true
  ClusterTrustBundle: true
  ClusterTrustBundleProjection: true
runtimeConfig:           # kube-apiserver --runtime-config
  "certificates.k8s.io/v1beta1/podcertificaterequests": "true"
  "certificates.k8s.io/v1beta1/clustertrustbundles": "true"
```

For an existing cluster the script can't change control-plane flags, so `preflight` checks
and reports instead: server version, whether both APIs are served, the apiserver's
`kubernetes_feature_enabled` metrics, and the kubelet gates from `/configz`. If the APIs
are missing it stops before installing, because Substrate otherwise installs cleanly and
then fails to get certificates (see kagent issue #3071).

**Local registry.** A `registry:3` container on `localhost:5001`, wired into every kind node
with containerd `hosts.toml` files and advertised through the standard
`kube-public/local-registry-hosting` ConfigMap. Push sandbox images with
`./install.sh push-image <image>` or `docker push localhost:5001/<name>` and reference them as
`localhost:5001/<name>` in specs. For a non-kind cluster the script starts the registry but
leaves node wiring to you.

**Apple silicon (arm64).** Sandboxed agents run as gVisor actors on the kind nodes, which
are arm64 containers inside the Docker VM, so every image must have a `linux/arm64` variant.
The script:

- checks the Mac is Apple silicon, warns if the shell runs under Rosetta, and stops if the
  Docker VM itself is x86_64 (for Colima: `colima start --arch aarch64 --vm-type vz`);
- takes the target CPU from the nodes (or the Docker VM) and, before installing, checks every
  image it deploys: the kind node, registry, probe images, in-cluster Ollama, OTel/Jaeger and
  Substrate's `ateworker-gvisor` worker;
- after installing, checks every image running in the kagent, Substrate, gateway, LLM,
  cert-manager and telemetry namespaces plus the WorkerPool images, looks for containers that
  died with `exec format error`, and checks Substrate's SandboxConfig has `arm64` assets;
- `push-image` pulls the `linux/arm64` variant and refuses amd64-only images. Build your own
  sandbox images multi-arch:
  `docker buildx build --platform linux/arm64,linux/amd64 -t localhost:5001/my-agent:dev --push .`

Run `./install.sh check-images` any time, or `./install.sh check-images my/image:tag`.

**kagent + Substrate through `kagent install`.** The kagent 1.0 Helm path needs the
`kubectl-ate` plugin, CA/JWT pools and an external Postgres. The CLI installs the CRDs,
Agent Substrate, the PodCertificate controller, a dev Postgres and kagent in one step,
which is what you want locally. Extra Helm values go through `--kagent-values`.

**Local LLM.** `--llm host` is the recommended mode on a Mac: Ollama runs natively with
Metal GPU acceleration, while containers in the Docker VM only get CPU. The script starts
`ollama serve` on `0.0.0.0:11434` if it isn't running, pulls the model, resolves the host
address from inside a node (`host.docker.internal`, Colima's `host.lima.internal`), and
creates a selector-less `ollama/ollama` Service + EndpointSlice pointing at it. Either mode
ends with the same in-cluster name: `http://ollama.ollama.svc.cluster.local:11434`.

**Models only through Agent Gateway.** Agents never talk to a model directly:

- kagent is installed with a placeholder key. `ModelConfig kagent/agentgateway-model` and the
  built-in `default-model-config` point at
  `http://agentgateway-proxy.agentgateway-system.svc.cluster.local/v1`. Any other ModelConfig
  that doesn't use the gateway is reported.
- Agent Gateway has one backend, `models`, for the chosen provider: Ollama's
  OpenAI-compatible API (`--llm host|cluster`), OpenAI, or Anthropic (agentgateway translates
  OpenAI-format requests). Hosted API keys are stored only as Secrets in
  `agentgateway-system`, never in the `kagent` namespace.
- For sandboxed agents, Substrate's egress gateway is default-deny, and kagent derives an allow
  rule from each ModelConfig endpoint. Because every ModelConfig names the gateway, that is
  the only model destination a sandbox is allowed.
- NetworkPolicies (`--egress-lockdown on`, the default): pods in `kagent` and `ate-system`
  may only reach in-cluster and private addresses (plus the API server), with the Mac running
  Ollama carved out, so the public provider APIs and the host Ollama are unreachable except
  through the gateway. The `ollama` namespace only accepts traffic from `agentgateway-system`.
  kind's kindnet enforces NetworkPolicy (kind v0.24+); on other clusters it depends on the CNI.
  This also blocks other internet egress from those namespaces (for example a web-fetch tool);
  use `--egress-lockdown off` if you need that.
- `./install.sh verify` proves it from inside the cluster: a chat completion through the
  gateway from `ate-system` and `kagent` must return 200, while direct calls to the Ollama
  service, to the Mac's Ollama port and to `api.openai.com` must be blocked. It also checks
  Substrate's egress logs for denied requests to the gateway.

A later `kagent install` or Helm upgrade resets `default-model-config`; rerun the script to
reapply. To switch models, rerun with a different `--llm-model` or `--model`.

**Tracing (`--tracing`).** An OpenTelemetry Collector and Jaeger v2 (all-in-one, in-memory)
in namespace `telemetry`. Jaeger rather than Tempo + Grafana because it's one small
multi-arch pod with its own UI, it takes OTLP natively, and it's what kagent's tracing docs
use. If you later want metrics and logs in Grafana, point the collector's exporter at Tempo.

- kagent: `otel.exporter.otlp.endpoint=http://otel-collector.telemetry.svc.cluster.local:4318`,
  `otel.exporter.otlp.protocol=http/protobuf`, `otel.traces.enabled=true`. kagent renders
  these as `OTEL_*` variables into every agent runtime, Substrate sandboxes included, with
  `tracecontext` propagation. OTLP/HTTP is used because Substrate's egress gateway matches
  plain HTTP by Host.
- Agent Gateway: an `AgentgatewayPolicy` on the `agentgateway-proxy` Gateway sends spans to
  the collector. The gateway continues an incoming `traceparent`, so its request and LLM
  (gen_ai) spans, with model and token counts, join the agent's trace.
- View traces: `kubectl -n telemetry port-forward svc/jaeger 16686`, open
  http://localhost:16686, pick the agentgateway service, and open a trace: it shows
  agent run -> LLM call -> gateway -> backend. `./install.sh verify` checks that at least one
  trace spans both an agent and the gateway.
- The Agent Substrate control plane (ate-api, atelet, atenet) has no documented OTel
  settings yet, so its internals don't appear as spans; the sandboxed agent's own spans do.

## Local PKI with intermediate CAs

Short answer: yes, several. For this setup the best fit is **cert-manager CA issuers
chained root -> intermediate, plus trust-manager**, which `--pki cert-manager` installs.

| Option | Intermediates | Fit for a local kagent cluster |
|---|---|---|
| **cert-manager CA issuer chain + trust-manager** | Yes: a self-signed root `ClusterIssuer` signs `isCA` Certificates, each of which becomes another CA `ClusterIssuer`. | **Best fit.** Already Kubernetes-native, declarative, rotates automatically, nothing extra to run. trust-manager distributes the root to every namespace. No CRL/OCSP or ACME. |
| **smallstep step-ca** | Yes: `step ca init` creates a root + intermediate, `step certificate create --profile intermediate-ca` signs more. | Good when you want a real CA server (ACME, OIDC/JWK provisioners, short-lived certs) that also runs on the Mac with `brew install step`. Pair it with `step-issuer` for cert-manager. `--pki step-ca` installs it in-cluster. |
| **HashiCorp Vault PKI / OpenBao** | Yes: mount a root PKI engine, mount intermediates, sign CSRs, CRL + OCSP. | Closest to a production enterprise PKI and integrates with cert-manager's Vault issuer, but heavy for a laptop (unsealing, storage, policy). Use OpenBao for a fully open-source build. |
| **cfssl / openssl / mkcert** | cfssl and openssl can sign intermediates; mkcert can't. | Fine for one-off files, no lifecycle or Kubernetes integration. |

What `--pki cert-manager` creates:

- `ClusterIssuer/selfsigned-bootstrap` -> `Certificate cert-manager/local-root-ca` (ECDSA P-384, 10y)
- `ClusterIssuer/local-root-ca`: signs new intermediates
- `Certificate cert-manager/local-intermediate-ca` (5y) -> `ClusterIssuer/local-intermediate-ca`: signs leaf certs
- `ClusterTrustBundle/kagent-local-root-ca`: mount it in pods with a `clusterTrustBundle` projected volume
- trust-manager `Bundle/kagent-local-root-ca`: ConfigMap with `ca.crt` in every namespace

See [`examples/leaf-cert-from-intermediate.yaml`](examples/leaf-cert-from-intermediate.yaml)
for a leaf cert and a second team intermediate, and
[`examples/pod-certificate-demo.yaml`](examples/pod-certificate-demo.yaml) for the projected
volumes.

Note that Agent Substrate runs its own signers and CA pools for actor identity. This PKI is
for your own services, gateways and MCP servers. Feeding an external intermediate into
Substrate's pools isn't covered by the public kagent docs yet.

## Known caveats

- If `verify` reports Substrate egress denials for `agentgateway-proxy` or `otel-collector`,
  grant them with an `http` egress rule (`kubectl ate create egress-policy ...`); the public
  docs don't say whether kagent derives a rule for the telemetry endpoint.
- `--llm host` exposes Ollama on all interfaces so the cluster VM can reach it. Keep the
  macOS firewall on, or pass `--llm-host-ip` and bind Ollama to that address only.
- `kagent install` is not an in-place upgrade from kagent 0.10.x.

## Sources

- kagent install (1.0.x): https://kagent.dev/docs/kagent/latest/setup/installation/
- kagent with Agent Substrate: https://kagent.dev/blog/deploy-kagent-with-agent-substrate
- Substrate networking and egress: https://kagent.dev/docs/kagent/latest/about/substrate-runtime/networking-and-egress/
- kagent OTEL settings: https://github.com/kagent-dev/kagent/pull/2909
- agentgateway tracing: https://agentgateway.dev/docs/kubernetes/latest/documentation/observability/traces/setup/
- agentgateway OpenAI / Anthropic providers: https://agentgateway.dev/docs/kubernetes/latest/llm/providers/openai/
- kagent BYO agentgateway: https://kagent.dev/docs/kagent/supported-providers/byo-agentgateway/
- agentgateway install and Ollama provider: https://agentgateway.dev/docs/kubernetes/latest/documentation/quickstart/install/ ,
  https://agentgateway.dev/docs/kubernetes/main/llm/providers/ollama/
- Substrate pod-certificate gates issue: https://github.com/kagent-dev/kagent/issues/3071
- Kubernetes v1.37 pod certificates / ClusterTrustBundles: https://kubernetes.io/blog/2026/08/28/kubernetes-v1-37-pod-certificates-and-cluster-trust-bundles/
- kind local registry: https://kind.sigs.k8s.io/docs/user/local-registry/
- trust-manager: https://cert-manager.io/docs/trust/trust-manager/
