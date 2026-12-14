# vks-local-agentic

Sets up **kagent with Agent Substrate** on a Kubernetes cluster on an Apple silicon Mac
running **Apple's `container` runtime** (`container cluster`, one lightweight VM per node),
with **Agent Gateway as the only path from agents to models**, plus optional local LLM,
end-to-end tracing, cert-manager/trust-manager and a local PKI with intermediate CAs.

- [`agentpocctl`](agentpocctl) is the single entry point: install, checks, status and the
  example plugins.
- [`install.sh`](install.sh) is the engine behind `agentpocctl install`; you can also run it
  directly with the same flags.

**[USE-CASES.md](USE-CASES.md)** lists every use case (platform, Agent Substrate, savings,
Agent Gateway) with the one command that runs it on its own.

It installs into **the cluster your current kubecontext points at** by default, and checks
that cluster first. Pass `--create-cluster` to have it run `container cluster create` for you.
Every component is optional and swappable through flags, a config file or a profile.

## Quick start

```bash
# Every core component (kagent + Agent Substrate, Agent Gateway, Prometheus + Grafana,
# cert-manager local CA) on a new Apple container cluster with all local cluster settings
./agentpocctl --profile local-container install
# ... or on a datacenter cluster from the current kubecontext (no local cluster tweaks)
export OPENAI_API_KEY=sk-...
./agentpocctl --profile datacenter install --storage-class fast-ssd
# ... or the same with flags, on whatever the current context is (profile auto-detected)
./agentpocctl install --all

# New Apple container cluster, Ollama on the Mac (Metal GPU), Jaeger tracing, local registry
./agentpocctl --profile local-dev install

# Existing cluster from the current kubecontext, OpenAI through Agent Gateway, local PKI
export OPENAI_API_KEY=sk-...
./agentpocctl install --pki cert-manager

# Your own settings: start from the documented example, then install
./agentpocctl config init          # writes config.env (picked up automatically)
./agentpocctl install

./agentpocctl preflight            # can the current cluster run Agent Substrate?
./agentpocctl verify               # gateway path works, direct paths blocked, traces join, PVC check
./agentpocctl status               # pods per component namespace + ModelConfigs

# Example plugins
./agentpocctl example list
./agentpocctl example hello up        # minimal Agent on Agent Gateway
./agentpocctl example hello ask       # one A2A message end to end
kubectl apply -f examples/hello/agent-claude.yaml   # same agent on Claude (needs --add-provider anthropic)
./agentpocctl example pod-security up
./agentpocctl example pod-security offender
./agentpocctl example pod-security scan

# Resource savings: same agents as one Deployment each vs on Agent Substrate, with dashboard + $
./agentpocctl example agent-savings monitoring && ./agentpocctl example agent-savings up
./agentpocctl example agent-savings run

# Agent Gateway showcase: guardrails, rate/token limits, failover, JWT, MCP, A2A, tracing
./examples/agentgateway-showcase/showcase.sh --pause
```

Then open the UI and try a sandboxed agent:

```bash
kubectl -n kagent port-forward svc/kagent-ui 8082:8080      # http://localhost:8082
kubectl apply -f examples/sandbox-agent.yaml
kubectl -n kagent wait agents.api.kagent.dev/hello-substrate --for=condition=Ready --timeout=5m
```

## agentpocctl

```
agentpocctl [--config FILE] [--profile NAME] [--context CTX] <command> [args]
```

| Command | What it does |
|---|---|
| `install [flags]` | Runs `install.sh` with the profile, config file and any installer flag. |
| `preflight`, `verify`, `verify-storage`, `check-images [IMG...]`, `push-image IMG`, `models` | The installer's other commands. |
| `status` | Current context, pods in kagent, ate-system, agentgateway-system, llm, telemetry, cert-manager, step-ca, and every ModelConfig. |
| `example list` | Example plugins with description, actions and path. |
| `example NAME [ACTION] [args]` | Runs `examples/NAME/deploy.sh ACTION`; no action prints its help. |
| `config init [FILE]` / `config show` | Copy `config.example.env` / print the non-default settings. |
| `version` | agentpocctl and every pinned component version. |

- **Config file.** Defaults to `$AGENTPOC_CONFIG`, else `config.env` next to `agentpocctl`.
- **Precedence.** Profile < config file < command-line flags.
- **`--context`.** Applies to `verify`, `status`, `check-images` and examples without
  switching your current context. `install` and `preflight` always use the current context
  (or `--create-cluster`).

**Flags everywhere.** The installer, agentpocctl and every example take command-line flags
with `--help` (`agentpocctl help`, `agentpocctl install --help`,
`agentpocctl example NAME --help`); config-file keys and environment variables still work,
and flags win over them. Put the action first: `agentpocctl example NAME ACTION [flags]`.

**Example plugins.** An example is any directory with a `deploy.sh`, under `examples/` or in
`AGENTPOC_EXAMPLES_PATH` (colon-separated, for your own repos).
- An optional `example.env` holds `DESCRIPTION="..."` and `ACTIONS="up scan ..."`; unknown
  actions are rejected.
- `deploy.sh` gets `AGENTPOC_ROOT`, `AGENTPOC_CONFIG`, `KUBE_CONTEXT`, `KAGENT_NS`, `AGW_NS`,
  `AGW_URL` and `MODEL_CONFIG=agentgateway-model` in its environment. It reads its own
  prefixed keys (e.g. `POD_SECURITY_SCAN_NAMESPACES=...`) from the shared config file,
  prints usage for `help`, and exits non-zero on failure.
- The installer ignores prefixed keys, so one `config.env` covers the platform and every
  example.

## Install everything (`--all`) and cluster profiles

`--all` installs every core component in one run, reusing the same steps as the single flags:

| Component | Same as | Namespace |
|---|---|---|
| kagent with Agent Substrate | default (`kagent install`) | `kagent`, `ate-system` |
| Agent Gateway, the only model path | default | `agentgateway-system` |
| Prometheus (+ kube-state-metrics, kubelet/cAdvisor, Agent Gateway `:15020/metrics`) and Grafana | `--monitoring` | `monitoring` |
| Local CA: cert-manager root -> intermediate ClusterIssuers, ClusterTrustBundle, trust-manager Bundle | `--pki cert-manager` | `cert-manager` |

It only switches things on: `--pki step-ca`, `--tracing`, `--llm ...`, `--prometheus URL`,
`--no-grafana` and every other flag still apply. `--all --skip-kagent` is refused.

`--cluster-profile auto|local|datacenter` (key `CLUSTER_PROFILE`) decides which **cluster
settings** the installer touches:

| | `local` (Apple container cluster on the Mac) | `datacenter` (managed cluster) |
|---|---|---|
| Cluster | `--create-cluster` allowed: node image >= v1.37, Cilium so NetworkPolicy is enforced | never created; `--create-cluster` is refused |
| Registry | in-cluster registry pod (NodePort), `hosts.toml` written onto every node | nothing written onto nodes; `--registry external` only |
| Storage | Mac `block` provisioner as the default class (`--storage`) | no provisioner; PVCs use `--storage-class` or the cluster default |
| Local LLM | `--llm host` (Ollama on the Mac) | `--llm host` refused unless `--llm-host-ip`; use `cluster` or `external` |
| CNI check | warns if Cilium is missing | skipped (your CNI) |

**Kubernetes 1.35 on the local cluster.** `local-container` uses `kindest/node:v1.35.5`
(apple/container's default; v1.37.0 hangs in `kubeadm init` on locked-down laptops whose nodes
have no internet). `container cluster create` can't pass feature gates, so for a v1.35/v1.36
node image the installer edits the nodes after creation: `--feature-gates=PodCertificateRequest=true,ClusterTrustBundle=true,ClusterTrustBundleProjection=true`
on kube-apiserver, kube-controller-manager and kube-scheduler (static pod manifests),
`--runtime-config=certificates.k8s.io/v1beta1/podcertificaterequests=true,certificates.k8s.io/v1beta1/clustertrustbundles=true`
on kube-apiserver, and `featureGates: {PodCertificateRequest: true, ClusterTrustBundleProjection: true}`
in every kubelet's config, then waits for the API server to serve `podcertificaterequests`.

`auto` (default) picks `local` with `--create-cluster` or when the current context is a
`container cluster`, otherwise `datacenter`. Profiles `local-container` and `datacenter`
set `ALL=true` plus the matching cluster settings.

**Nodes without internet** (e.g. a locked-down company laptop where only the Mac can reach
registries): `--prefetch-images on` (on by default for the local profile with the shared
image store; set in `local-container`). Before `container cluster create`, the Mac pulls
kubeadm's control-plane images (listed by the node image's own kubeadm), containerd's pause
image and every image in the Cilium manifest. During the install, a background loop pulls
on the Mac the image of any pod stuck in `ErrImagePull`/`ImagePullBackOff` and recreates
the pod. Nodes see the Mac's images through the shared image store, so no image names or
chart values change. Preflight reports whether the nodes can reach the internet. After
deploying an example, `agentpocctl node-images` does one such pass.

Agent runtimes are the exception: Substrate's atelet pulls the built-in Harness images
(`claude-harness`, `codex-harness`, `golang-adk`, digest-pinned on `ghcr.io/kagent-dev/kagent`
in the `kagent-controller` ConfigMap) itself, not through the kubelet, so the shared store
doesn't help. kagent's `global.imageRegistry` value moves them (and the controller, UI,
worker and sandbox images) to another registry, same path and digest:
`ghcr.io/kagent-dev/kagent/claude-harness@sha256:...` becomes
`<registry>/kagent-dev/kagent/claude-harness@sha256:...`. The installer sets it with
`--kagent-image-registry` (default `auto`).

On the local profile with `--prefetch-images on`, `auto` does this on every `install`:
copy kagent's images into the installer's registry (the Mac pulls, digests unchanged; on a
fresh cluster kagent is installed from ghcr.io once first so the ConfigMap names the
digests), install kagent with `global.imageRegistry` pointing at it, copy again for any new
digests and restart the controller. Elsewhere `auto` means off.

The registry is in-cluster by default (`--registry cluster`): a `registry:3` Deployment in
`kagent-registry` with a NodePort Service. Nodes and atelet pull from
`<node ip>:30500` over plain HTTP (containerd via the `hosts.toml` DaemonSet; atelet allows
plain HTTP to private IPs), and the Mac loads it through `kubectl port-forward`, so a VPN
that blocks the Mac's route to the node VMs doesn't matter. Data lives in a hostPath on
the first node (`REGISTRY_STORAGE=hostpath`, or `emptydir`). `--registry local` is the
older registry container on the Mac.

```bash
# check: should show <node ip>:30500/kagent-dev/...
kubectl -n kagent get cm kagent-controller -o yaml | grep harness

# by hand (same thing)
./agentpocctl mirror-images
./agentpocctl install --kagent-image-registry local

# a registry of your own that the nodes reach (Harbor, Artifactory, ...)
./agentpocctl mirror-images --list | while read -r img; do
  crane copy "$img" "harbor.example.com/mirror/${img#*/}"   # or: skopeo copy --all
done
./agentpocctl install --kagent-image-registry harbor.example.com/mirror
```

`--kagent-image-registry off` keeps the images on ghcr.io; offline nodes then depend on the
Mac's SNI relay (CoreDNS + node `/etc/hosts`), which needs the Mac to reach ghcr.io and
bind :443.

Monitoring knobs: `--monitoring-ns`, `--prometheus install|URL` (your own Prometheus; Grafana
points at it), `--no-grafana`, `--prometheus-retention 7d`, `--prometheus-storage 20Gi`
(PVC on `--storage-class`), `--resources prometheus=memory-limit=2Gi`, `--scale grafana=N`,
`--values prometheus=FILE`, `--values monitoring-grafana=FILE`. With `--tracing`, Grafana
also gets a Jaeger or Tempo datasource. The releases are named `prometheus` and `grafana` in
`monitoring`, the same as the agent-savings example, so `agentpocctl example agent-savings
monitoring` upgrades them in place (adding its rules and dashboards, keeping the Agent
Gateway scrape job; its Grafana values have only the Prometheus datasource).

## Pluggable components and scaling

| Component | Choices | Knobs |
|---|---|---|
| Cluster | current kubecontext (default) or `--create-cluster` | `--workers N`, `--cpus/--memory`, `--worker-cpus/--worker-memory`, `--node-image` |
| CNI | `--cni auto\|cilium\|kindnet`, or `--cni-manifest FILE` (e.g. Calico) | `--values cilium=FILE` |
| Image registry | `--registry local\|external\|none` (`--registry-url host:port`) | shared image store on/off |
| Model provider | `--provider local\|openai\|anthropic`, or `--gateway-backend FILE` with your own `AgentgatewayBackend` named `models` (Bedrock, Vertex, Azure OpenAI, ...) | `--model` |
| Local LLM | `--llm host` (Ollama on the Mac), `cluster` (Ollama StatefulSet), `external` (any OpenAI-compatible URL: LM Studio, vLLM, llama.cpp) | `--scale ollama=N`, `--resources ollama=cpu=2,memory=8Gi,memory-limit=12Gi`, `--llm-pvc-size` |
| Agent Gateway | always on; the one model path | `--scale gateway=N`, `--values agentgateway=FILE`, HPA add-on |
| Substrate | worker pool `kagent-default` | `--scale workerpool=N`, `--values kagent=FILE` |
| Tracing | `--tracing-backend jaeger\|tempo\|otlp` (`--otlp-endpoint` for your own collector or SaaS) | `--scale collector=N`, `--resources collector=...`, `--collector-config FILE`, `--values tempo=FILE`, `--values grafana=FILE` |
| Certificates | `--cert-manager`, `--trust-manager`, `--pki cert-manager\|step-ca` | `--values cert-manager=FILE`, `trust-manager=`, `step-ca=` |
| Monitoring | `--monitoring` (in `--all`), `--prometheus install\|URL`, `--no-grafana` | `--prometheus-retention`, `--prometheus-storage SIZE`, `--resources prometheus=memory-limit=...`, `--scale grafana=N`, `--values prometheus=FILE`, `--values monitoring-grafana=FILE` |
| Anything else | `--addon PATH` (repeatable): `*.yaml` applied, `*.sh` run, directories in name order | see [addons/README.md](addons/README.md) |
| Storage | Managed cluster: `--storage-class NAME`. Mac: `--storage block\|file\|block,file\|none` | `--scale nfs-controller=N`, `--values csi-nfs=FILE`, `--nfs-server/--nfs-share`, `--no-default-storage-class` |
| GitOps / review | `--render-dir DIR` writes every generated manifest, numbered | |

- **`--values COMP=FILE`.** Applied after the script's own settings, so your file wins.
- **Profiles.** [`profiles/`](profiles):
  - `minimal`: hosted model only.
  - `local-dev`: new cluster, Ollama on the Mac, Jaeger.
  - `full`: 2 workers, Tempo + Grafana, PKI, scaled gateway and pool, HPA add-on.
  - `local-container`: `--all` on a new Apple container cluster with every local cluster setting.
  - `datacenter`: `--all` on the current (managed) cluster, no local cluster tweaks.
  - Add your own `profiles/NAME.env`.
- **Every key.** [`config.example.env`](config.example.env) documents them; a key has the
  same name as its variable in `install.sh`.

## Example: pod security inspector

[`examples/pod-security/`](examples/pod-security/) deploys a read-only kagent Agent (Agent Substrate) that
finds pods trying to gain elevated host access (privileged, host namespaces, hostPath,
runtime sockets, dangerous capabilities, root), plus a harmless offender for it to catch.
It scans live by default (a watcher sends new or changed pods to the agent and records
findings as pod Events), with optional scheduled scans and an admission policy. Its model
traffic goes only through Agent Gateway. Run it with `agentpocctl example pod-security up`.

## Example: Agent Gateway showcase

[`examples/agentgateway-showcase/showcase.sh`](examples/agentgateway-showcase/) is a
standalone walkthrough of Agent Gateway's features with kagent agents on Agent Substrate:
gen_ai logs and token metrics, model aliases, PII prompt guards, request and token rate
limits, priority-group failover, JWT auth with CEL authorization, MCP federation with tool
authorization, A2A publishing, header-based multi-provider routing and tracing. Each demo
uses its own gateway route and agent, then cleans up. Pick demos with `--only`/`--skip`,
skip hosted-key demos with `--cloud off`, use `--mode curl` for a quick gateway-only run,
`--context` for another cluster, `--dry-run` to see the manifests. See its
[README](examples/agentgateway-showcase/README.md).

## Example: Agent Substrate savings

[`examples/agent-savings/`](examples/agent-savings/) runs the same agents two ways, one
always-on Deployment per agent and kagent Agents on Agent Substrate, puts load on both, and
measures pods, CPU and memory (requested and used) with Prometheus (kube-state-metrics,
cAdvisor, a small exporter). A Grafana dashboard shows them side by side, and a cost model
prices them and projects to larger fleets, tagging every number as measured, price or
assumed. See its [README](examples/agent-savings/README.md).

## Example: kagent Agent Builder lab

[`examples/agent-builder/`](examples/agent-builder/) is the Agent Builder walkthrough as
code: an Open-Meteo weather MCP server in its own namespace, a `weather-agent` built from a
reusable AgentTemplate, a `weekend-weather-planner` that calls it as a subagent, and a
`commute-weather-assistant`, all using the Agent Gateway ModelConfig. An optional second
WorkerPool + Harness (`--pool on`) shows agents on their own Substrate pool. Run it with
`agentpocctl example agent-builder up`, then `demo`. See its
[README](examples/agent-builder/README.md).

## Claude credentials (`--anthropic-auth`)

Agents and kagent never see a Claude credential: their ModelConfig carries a placeholder and
talks to Agent Gateway. What changes is how the gateway gets the credential.

| Mode | Where the credential lives | Rotates? |
|---|---|---|
| `secret` (default) | API key in Secret `agentgateway-system/anthropic-secret` | No. You replace it by hand. |
| `wif` | Nowhere at rest. `claude-key-broker` asks the Kubernetes API for a fresh service-account JWT (audience `https://api.anthropic.com`), exchanges it at `/v1/oauth/token` for a `sk-ant-oat01` token and keeps it in memory | **Yes, truly.** A new token every ~8 min (lifetime set by the federation rule, 600 s by default); nothing long-lived exists to leak. |
| `file` | Static API key in Vault/OpenBao (or any store with a CSI provider), mounted on tmpfs in the broker pod only, with no Secret sync | **Refresh only.** Rotate the key in the store; the broker re-reads the file within ~15 s. |

Why a broker: Agent Gateway's backend auth reads only a Kubernetes Secret or an inline value,
so for `wif` and `file` the `anthropic` backend points at `claude-key-broker` (same namespace,
NetworkPolicy allows only gateway-namespace pods), which adds the credential and streams to
`api.anthropic.com` over TLS. Switching to `wif`/`file` deletes the old `anthropic-secret`.

Why not auto-rotate static keys: the Admin API can list keys and set them `inactive` or
`archived`, but it cannot create one, so a job can retire keys but not mint replacements.
Workload Identity Federation is Anthropic's answer to that.

Set up `wif` once:

```sh
./install.sh wif-info            # prints issuer URL, inline JWKS and the rule values
# Claude Console > Workload identity > Connect workload > Kubernetes: create issuer (inline JWKS),
# service account, rule (subject system:serviceaccount:agentgateway-system:claude-key-broker,
# audience https://api.anthropic.com). Put the IDs (not secrets) in config.env, then:
./agentpocctl install --config config.env --add-provider anthropic --anthropic-auth wif
kubectl -n agentgateway-system logs deploy/claude-key-broker     # "wif: new access token, valid 600s"
```

When the cluster's service-account signing key changes (rebuild/upgrade), rerun `wif-info` and
update the issuer's inline keys. After moving to `wif`, archive the old API key in the Console
(or `POST /v1/organizations/api_keys/{id}` with `{"status":"archived"}`).

## kubectl behind a VPN (`api-tunnel`)

Some corporate VPNs take over the route to Apple `container`'s vmnet network
(192.168.64.0/24), so `kubectl` times out against the node IP even though the
cluster is healthy. On the local profile the installer checks whether the API
answers; if not (`API_TUNNEL=auto`, the default) it starts
`components/api-tunnel/api_tunnel.py`, which listens on `127.0.0.1:16443` and
relays each connection into the node through `container exec` (no IP routing,
so the VPN can't break it). It then points the kubecontext's cluster at
`https://127.0.0.1:16443`; 127.0.0.1 is already in the API server's cert SANs.

```bash
./agentpocctl api-tunnel start    # or: status | stop
./agentpocctl install --api-tunnel on --api-tunnel-port 16443
```

The tunnel runs in the background (log and pid in the state dir); start it
again after a reboot. `API_TUNNEL=off` never touches the kubeconfig.
Datacenter profiles ignore it.

## Storage

**Clusters whose storage is already managed (DC).** The installer installs no provisioner. Pass
`--storage-class NAME` (or `STORAGE_CLASS=NAME` in `config.env`).
- Every PVC the installer creates uses that class: the Ollama model cache (`--llm cluster`)
  and the step-ca database.
- Add-ons and examples get it as `STORAGE_CLASS`.
- Preflight checks that the class exists.
- Without the flag, PVCs use the cluster's default class.
- kagent's bundled dev Postgres always uses the default class, and preflight says so when
  that differs from yours.
- `--storage block|file` on such a cluster stops with an error unless you add `--force`.

**Local Mac (Apple container).** kind's node image only ships `local-path`, which has no
snapshots, raw block, expansion or RWX. So on an Apple container cluster the installer adds
a provisioner (`--storage auto`, the default):

| `--storage` | What you get | Built on |
|---|---|---|
| `block` (default on the Mac) | EBS-style volumes: RWO, `volumeMode: Block` or `Filesystem`, VolumeSnapshots, online expansion, `WaitForFirstConsumer` | [CSI hostpath driver](https://github.com/kubernetes-csi/csi-driver-host-path) v1.19.0 + [external-snapshotter](https://github.com/kubernetes-csi/external-snapshotter) v8.7.0; volumes are files / loop devices on the node VM's disk |
| `file` | RWX volumes any node can mount, snapshots (tarballs), expansion; the same access model as NFS file storage in a DC | [csi-driver-nfs](https://github.com/kubernetes-csi/csi-driver-nfs) 4.13.6, served by the Mac's own `nfsd` |
| `block,file` | both; `block` is the default class | |
| `none` | leave storage alone (`local-path` class `standard` stays default) | |

There is no real EBS on a Mac; `block` is the closest local equivalent. It is a CSI driver
with the same volume lifecycle (dynamic provisioning, snapshots, restore, clone, resize, raw
block devices), so manifests written for EBS-style StorageClasses work by changing only the
class name. Its limits:
- It is the Kubernetes CSI team's reference driver, not a production driver.
- Volumes live on the node VM that runs `csi-hostpathplugin-0`, so with `--workers` the
  pods using them are scheduled there.
- Data is gone when the cluster is deleted.

**`file` details.**
- The installer asks before it edits `/etc/exports` with sudo. It exports `--nfs-path`
  (default `/Users/Shared/agentpoc-nfs`) only to the `container` network (`-network
  192.168.64.0 -mask 255.255.255.0`), with `-mapall` to your user, then runs
  `nfsd enable/update`.
- If `showmount -e 192.168.64.1` doesn't list the export, give `/sbin/nfsd` Full Disk
  Access in System Settings.
- `--nfs-server HOST --nfs-share PATH` points it at another NFS server (a NAS) instead of
  the Mac.

**Classes and checks.**
- The Mac class becomes the cluster default (`--no-default-storage-class` to keep
  `standard`), and `STORAGE_CLASS` defaults to it.
- `agentpocctl verify-storage` (also part of `verify`) creates a PVC per class: RWX for
  `file`. A non-root pod then writes and reads it, and a VolumeSnapshot is taken where the
  driver has a VolumeSnapshotClass.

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
| Everything | `--all` | kagent + Substrate, Agent Gateway, Prometheus + Grafana, cert-manager local CA. |
| | `--cluster-profile auto\|local\|datacenter` | Apply the local Apple container cluster settings, or none of them on a datacenter cluster. |
| Cluster | *(default)* | Use the current kubecontext as is. Preflight reports what is missing. |
| | `--create-cluster` | `container cluster create` (`--name`, `--node-image`, `--cpus`, `--memory`, `--workers N`, `--worker-cpus`, `--worker-memory`). |
| | `--cni auto\|cilium\|kindnet` | `auto` = Cilium when egress lockdown is on, so NetworkPolicy is enforced. |
| | `--no-shared-image-store` | Don't let nodes use images from the Mac's `container` image store. |
| | `--registry cluster\|local\|external\|none` | In-cluster registry pod (default), registry container on the Mac, your own registry (`--registry-url`), or none. |
| | `--force` | Continue even if preflight finds blocking problems. |
| kagent | `--provider auto\|local\|openai\|anthropic` | `auto` = `local` when `--llm` is set, else `openai`. Hosted providers read `OPENAI_API_KEY` / `ANTHROPIC_API_KEY`. |
| | `--kagent-version V`, `--kagent-values FILE`, `--skip-kagent` | Pin the version, pass extra Helm values to `kagent install`, or skip kagent. |
| Local LLM | `--llm none\|host\|cluster\|external` | `host`: Ollama on the Mac. `cluster`: Ollama StatefulSet in namespace `llm`. `external`: any OpenAI-compatible server at `--llm-url`. |
| | `--llm-model TAG` | Any Ollama tag (default `qwen3:8b`). `./install.sh models` lists suggestions by RAM size. |
| | `--llm-host-ip IP` | Override how the cluster reaches the Mac (auto-detected). |
| Gateway | *(always)* | Installed with kagent or `--llm`: Gateway API CRDs, agentgateway, a `Gateway`, and one `AgentgatewayBackend` + `HTTPRoute` (`/v1`) to the chosen model. |
| | `--model NAME` | Hosted model for `openai`/`anthropic` (defaults `gpt-5.4-nano`, `claude-sonnet-5-5`). |
| | `--add-provider anthropic\|openai[=MODEL]` | Repeatable. Adds a hosted provider next to the default model: key Secret in `agentgateway-system` (from `ANTHROPIC_API_KEY`/`OPENAI_API_KEY`), backend + route `/<provider>`, and ModelConfig `kagent/<provider>` pointing at the gateway. kagent never holds the real key. |
| | `--anthropic-auth secret\|wif\|file` | How the gateway authenticates to Claude. `wif`: no static key; `claude-key-broker` trades its service-account JWT for short-lived Claude tokens. `file`: broker reads the key from `--anthropic-key-volume` (Vault/OpenBao via Secrets Store CSI). See *Claude credentials*. |
| | `--egress-lockdown on\|off` | `on` (default): NetworkPolicies so kagent and Substrate pods can't reach Ollama or the internet directly. |
| Tracing | `--tracing`, `--tracing-backend jaeger\|tempo\|otlp` | OTel Collector + backend; kagent runtimes (sandboxes included) and Agent Gateway export spans. |
| Monitoring | `--monitoring` | Prometheus + kube-state-metrics + Grafana in `monitoring` (see *Install everything*). |
| Certs | `--cert-manager`, `--trust-manager` | Install cert-manager (and trust-manager). |
| PKI | `--pki cert-manager\|step-ca` | Local PKI with intermediate CAs (see below). |
| Overrides | `--config`, `--profile`, `--values`, `--scale`, `--resources`, `--addon`, `--render-dir` | See *Pluggable components and scaling*. |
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
- *In-cluster registry* (default, `--registry cluster`): a `registry:3` pod in
  `kagent-registry`, NodePort 30500. Pods use `<node ip>:30500/<name>`;
  `./agentpocctl push-image <image>` pushes through `kubectl port-forward`.
- *Local registry* (`--registry local`): a `registry:3` container started with `container run`, published on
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
the model, and creates a selector-less `llm/llm` Service + EndpointSlice pointing at
it. `--llm external` does the same for any OpenAI-compatible server (a `localhost` URL is
rewritten to the Mac's vmnet address), and `--llm cluster` runs an Ollama StatefulSet
behind the same Service. If Ollama is already running on `127.0.0.1` only, the script stops and tells you how to
rebind it (for the Ollama app: `launchctl setenv OLLAMA_HOST 192.168.64.1:11434`). Every
mode ends with the same in-cluster name, `llm.llm.svc.cluster.local`, which only Agent
Gateway may reach (an ingress NetworkPolicy in namespace `llm`).

**Models only through Agent Gateway.** Agents never talk to a model directly:

- kagent 1.0 serves its API as `api.kagent.dev/v1alpha3` (Agent, Harness, ModelConfig);
  the script asks the cluster which group it serves and falls back to the pre-1.0
  `kagent.dev/v1alpha2` only if that is what is installed.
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
- NetworkPolicies (`--egress-lockdown on`, the default): pods in `kagent` (or
  `LOCKDOWN_NAMESPACES`) may only reach in-cluster and private addresses, plus the API server
  (on Cilium through a `toEntities: kube-apiserver` CiliumNetworkPolicy, because Cilium's
  ipBlock doesn't match nodes). `ate-system` is left to Substrate: it ships its own
  NetworkPolicies, and sandboxed agents leave only through `atenet-egress`, which is
  default-deny and allows what kagent derives from ModelConfigs (the gateway) plus
  EgressPolicies. A blanket policy there also restricted Substrate's own components. The Mac running
  Ollama carved out, so the public provider APIs and the host Ollama are unreachable except
  through the gateway. The `llm` namespace only accepts traffic from `agentgateway-system`.
  The bundled kindnet may not enforce NetworkPolicy, so `--create-cluster` installs Cilium
  when lockdown is on (`--cni auto`); on an existing cluster it depends on its CNI, and the
  script warns when it finds no Cilium.
  This also blocks other internet egress from those namespaces (for example a web-fetch tool);
  use `--egress-lockdown off` if you need that.
- `agentpocctl verify` proves it from inside the cluster: a chat completion through the
  gateway from `ate-system` and `kagent` must return 200, while direct calls to the Ollama
  service, to the Mac's Ollama port and to `api.openai.com` must be blocked. It also checks
  Substrate's egress logs for denied requests to the gateway.

A later `kagent install` or Helm upgrade resets `default-model-config`; rerun the script to
reapply. To switch models, rerun with a different `--llm-model` or `--model`.

**Tracing (`--tracing`).** An OpenTelemetry Collector and Jaeger v2 (all-in-one, in-memory)
in namespace `telemetry`. Jaeger rather than Tempo + Grafana because it's one small
multi-arch pod with its own UI, it takes OTLP natively, and it's what kagent's tracing docs
use. If you later want metrics and logs in Grafana, point the collector's exporter at Tempo.

- kagent 1.0: `config.telemetry.traces` (controller) and
  `config.runtimeDefaults.telemetry.traces` (every agent runtime, Substrate sandboxes
  included) set to `http://otel-collector.telemetry.svc.cluster.local:4318/v1/traces`,
  `http/protobuf`. kagent adds a runtime's OTLP endpoint to its Substrate egress
  destinations. OTLP/HTTP is used because Substrate's egress gateway matches plain HTTP by
  Host.
- Agent Gateway: an `AgentgatewayPolicy` on the `agentgateway-proxy` Gateway sends spans to
  the collector. The gateway continues an incoming `traceparent`, so its request and LLM
  (gen_ai) spans, with model and token counts, join the agent's trace.
- View traces: `kubectl -n telemetry port-forward svc/jaeger 16686`, open
  http://localhost:16686, pick the agentgateway service, and open a trace: it shows
  agent run -> LLM call -> gateway -> backend. `agentpocctl verify` checks that at least one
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
- CSI hostpath driver (reference driver, deploy layout): https://github.com/kubernetes-csi/csi-driver-host-path/blob/master/docs/deploy-1.17-and-later.md
- external-snapshotter (CRDs + snapshot-controller): https://github.com/kubernetes-csi/external-snapshotter/releases
- csi-driver-nfs chart and StorageClass parameters: https://github.com/kubernetes-csi/csi-driver-nfs/tree/master/charts ,
  https://github.com/kubernetes-csi/csi-driver-nfs/blob/master/docs/driver-parameters.md
