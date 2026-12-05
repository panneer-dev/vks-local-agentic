# vks-local-agentic

One script, [`install.sh`](install.sh), that sets up **kagent with Agent Substrate** on a
Kubernetes cluster on an Apple silicon Mac running **Apple's `container` runtime**
(`container cluster`, one lightweight VM per node), with **Agent Gateway as
the only path from agents to models**, plus optional local LLM (Ollama), end-to-end
tracing, cert-manager/trust-manager and a local PKI with intermediate CAs.

It installs into **the cluster your current kubecontext points at** by default, and checks
that cluster first. Pass `--create-cluster` to have it run `container cluster create` for you.

## Quick start

```bash
# New Apple container cluster, kagent + Substrate, Ollama on the Mac (Metal GPU), tracing on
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

## Example: pod security inspector

[`examples/pod-security/`](examples/pod-security/) deploys a read-only SandboxAgent that
finds pods trying to gain elevated host access (privileged, host namespaces, hostPath,
runtime sockets, dangerous capabilities, root), plus a harmless offender for it to catch.
Its model traffic goes only through Agent Gateway.

## What it needs on the Mac

- Apple silicon and **macOS 26+**.
- **apple/container >= 1.7.1** (the release with `container cluster`; install the signed
  package from https://github.com/apple/container/releases). The script runs
  `container system start` if the service isn't running.
- `kubectl` and `helm`; `crane` (or `skopeo`) to check image architectures. The script offers
  `brew install` for anything missing (`-y` to accept without prompting).
- The `kagent` CLI is installed/pinned by the script from `https://kagent.dev/install`.
- RAM: the default node is 6 CPUs / 12 GiB. On a 16 GiB Mac use `--memory 10g` and a small
  model.
- Works with the bash 3.2 that ships with macOS. No Docker, kind or minikube needed.

## Flags

| Area | Flag | What it does |
|---|---|---|
| Cluster | *(default)* | Use the current kubecontext as is. Preflight reports what is missing. |
| | `--create-cluster` | `container cluster create` (`--name`, `--node-image`, `--cpus`, `--memory`, `--workers N`, `--worker-cpus`, `--worker-memory`). |
| | `--cni auto\|cilium\|kindnet` | `auto` = Cilium when egress lockdown is on, so NetworkPolicy is enforced. |
| | `--no-shared-image-store` | Don't let nodes use images from the Mac's `container` image store. |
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

Other commands: `preflight`, `verify`, `check-images [IMG...]`, `models`, `push-image IMG`
(copy the arm64 variant of an image into the local registry with `container image push`).

Versions are pinned at the top of the script and can be overridden with env vars
(`KAGENT_VERSION`, `NODE_IMAGE`, `MIN_CONTAINER_VERSION`, `CILIUM_VERSION`, `AGW_VERSION`,
`GWAPI_VERSION`, `CERT_MANAGER_VERSION`, `TRUST_MANAGER_VERSION`, `OLLAMA_IMAGE`). They were
checked against the upstream docs on 2026-12-05: kagent 1.0.1 / Substrate 1.0.0,
apple/container 1.7.1, node image `kindest/node:v1.37.0`, Cilium 1.20.1, agentgateway
v1.8.1, Gateway API v1.7.0, cert-manager v1.21.3, trust-manager v0.26.0.

## Design choices

**Apple container cluster.** `container cluster create` (experimental in apple/container)
boots each node as its own lightweight Linux VM from a `kindest/node` image, runs kubeadm,
and adds the kubecontext under the cluster's name. The script passes `--node-image
kindest/node:v1.37.0` (the built-in default is 1.35.x), sizes the node, and adds
`--shared-image-store` and, by default, a Cilium CNI manifest. Known limits from the
apple/container docs: a cluster can't be restarted after `container system stop` or a
reboot (delete and recreate it), and nodes are hidden from `container list`.

**Pod certificates and ClusterTrustBundles.** Agent Substrate issues workload identity with
`PodCertificateRequest` and distributes CAs with `ClusterTrustBundle`. Both are GA and on by
default in Kubernetes 1.37, which is why kagent 1.0 requires 1.37+. `container cluster`
has no way to pass feature gates or `--runtime-config`, so the script refuses node images
older than v1.37 instead of creating a cluster Substrate can't use. On 1.37 nothing needs
to be turned on.

For an existing cluster the script can't change control-plane flags, so `preflight` checks
and reports instead: server version, whether both APIs are served, the apiserver's
`kubernetes_feature_enabled` metrics, and the kubelet gates from `/configz`. If the APIs
are missing it stops before installing, because Substrate otherwise installs cleanly and
then fails to get certificates (see kagent issue #3071). On a 1.35/1.36 cluster you'd need
`--feature-gates=PodCertificateRequest=true,ClusterTrustBundle=true,ClusterTrustBundleProjection=true`
on the apiserver, controller-manager and kubelets, plus
`--runtime-config=certificates.k8s.io/v1beta1/podcertificaterequests=true,certificates.k8s.io/v1beta1/clustertrustbundles=true`.

**Images for sandboxes: two ways.**

- *Shared image store* (on by default with `--create-cluster`): nodes use images from the
  Mac's `container` image store directly, so `container build -t my-agent:dev .` and then
  `image: my-agent:dev` works with no push. A local image wins over a registry image of the
  same name, so use a new tag or `imagePullPolicy: Always` after rebuilding.
- *Local registry*: a `registry:3` container started with `container run`, published on
  `localhost:5001`. The node VMs are hidden from the `container` CLI, so a small DaemonSet
  in `kube-system` writes containerd `hosts.toml` files on every node that send
  `localhost:5001/*` to the registry container's address over plain HTTP. Push with
  `./install.sh push-image <image>` or
  `container image push --scheme http localhost:5001/<name>`, and use
  `localhost:5001/<name>` in specs. This also works for clusters the script didn't create,
  and for anything that pulls through a registry rather than the node's image store. If the
  registry container's IP changes (after a restart), rerun the script to rewrite the files.

**Apple silicon (arm64).** Sandboxed agents run as gVisor actors inside the node VMs, which
are arm64 Linux, so every image must have a `linux/arm64` variant. The script:

- checks the Mac is Apple silicon and warns if the shell runs under Rosetta;
- takes the target CPU from the nodes and, before installing, checks every image it
  deploys (read with `crane`/`skopeo`, or `container image inspect` for local images): the
  node image, Cilium, registry, probe images, in-cluster Ollama, OTel/Jaeger and Substrate's
  `ateworker-gvisor` worker;
- after installing, checks every image running in the kagent, Substrate, gateway, LLM,
  cert-manager and telemetry namespaces plus the WorkerPool images, looks for containers that
  died with `exec format error`, and checks Substrate's SandboxConfig has `arm64` assets;
- `push-image` pulls the `linux/arm64` variant with `container image pull --platform` and
  refuses amd64-only images. `container build` builds arm64 by default on Apple silicon.

Run `./install.sh check-images` any time, or `./install.sh check-images my/image:tag`.

**kagent + Substrate through `kagent install`.** The kagent 1.0 Helm path needs the
`kubectl-ate` plugin, CA/JWT pools and an external Postgres. The CLI installs the CRDs,
Agent Substrate, the PodCertificate controller, a dev Postgres and kagent in one step,
which is what you want locally. Extra Helm values go through `--kagent-values`.

**Local LLM.** `--llm host` is the recommended mode on a Mac: Ollama runs natively with
Metal GPU acceleration, while the node VMs only get CPU. Apple container has no
`host.docker.internal`; the node VMs reach the Mac at the gateway of the `container`
default (vmnet) network, read from `container network inspect default` (typically
`192.168.64.1`). The script binds `ollama serve` to that address only (not `0.0.0.0`), pulls
the model, and creates a selector-less `ollama/ollama` Service + EndpointSlice pointing at
it. If Ollama is already running on `127.0.0.1` only, the script stops and tells you how to
rebind it (for the Ollama app: `launchctl setenv OLLAMA_HOST 192.168.64.1:11434`). Either
mode ends with the same in-cluster name, `http://ollama.ollama.svc.cluster.local:11434`,
which only Agent Gateway uses.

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
  The bundled kindnet may not enforce NetworkPolicy, so `--create-cluster` installs Cilium
  when lockdown is on (`--cni auto`); on an existing cluster it depends on its CNI, and the
  script warns when it finds no Cilium.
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
- `--llm host` binds Ollama to the container network gateway address, so other machines on
  your LAN can't reach it; macOS may ask once to allow incoming connections for `ollama`.
- `container cluster` is experimental in apple/container and its CLI has changed between
  releases (`k8s` was renamed `cluster`; `load-image` was replaced by
  `--shared-image-store`). If a flag stops working after an upgrade, check
  `container cluster create --help`.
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
- apple/container clusters: https://github.com/apple/container/blob/main/docs/cluster.md
- apple/container command reference: https://github.com/apple/container/blob/main/docs/command-reference.md
- Cilium on apple/container (same doc): `helm template cilium ... --set ipam.mode=kubernetes`
- trust-manager: https://cert-manager.io/docs/trust/trust-manager/
