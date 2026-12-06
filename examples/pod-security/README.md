# Pod security inspector: catch pods that try to take over their node

A kagent agent, running in an **Agent Substrate** (gVisor) sandbox, that inspects pods for
settings that give a container elevated access to the host, and reports what it finds by
severity, with the field path and a minimal fix. It comes with a **harmless offender** to
catch: pods that request every dangerous setting but only run `sleep`.

```
 you ── kagent invoke / UI ──> SandboxAgent pod-security-inspector   (gVisor actor, Agent Substrate)
                                  │                         │
                    MCP (read-only tools)              OpenAI-compatible /v1
                                  │                         │
               pod-security-tools (kagent-tools       agentgateway-proxy ──> Ollama on the Mac
               --read-only, read-only ClusterRole)    (Agent Gateway)        (or any route you add)
                                  │
                           Kubernetes API (get/list/watch only)
```

## What it checks

The checks, their severities and whether each is on live in [`policy.conf`](policy.conf),
one line per check. The defaults:

| Severity | Settings |
|---|---|
| Critical | `privileged: true`; hostPath of `/`, `/proc`, `/sys`, `/etc`, `/var/lib/kubelet`, runtime state dirs; runtime sockets (`docker.sock`, `containerd.sock`, `crio.sock`); `SYS_ADMIN`, `SYS_MODULE`, `SYS_PTRACE`, `BPF`, `ALL` and similar capabilities |
| High | `hostPID`, `hostIPC`, `hostNetwork`; `allowPrivilegeEscalation: true`; other hostPath mounts; `NET_ADMIN`, `NET_RAW`, `DAC_*`, `SETUID`...; `hostPort`; `procMount: Unmasked`; unconfined seccomp/AppArmor/SELinux |
| Medium | running as UID/GID 0 or without `runAsNonRoot`; writable root filesystem; capabilities not dropped; service account token mounted alongside host access; unsafe sysctls |

It resolves pod-level vs container-level `securityContext`, covers init and ephemeral
containers, names the owning Deployment/DaemonSet/Job, and puts known infrastructure
(kube-proxy, CNI, Substrate workers in `ate-system`, which gVisor needs to be privileged)
under "Expected infrastructure" instead of counting it as an offender.

## Security of the agent itself

- **Read-only, twice.** The agent's only cluster access is a dedicated kagent-tools MCP
  server started with `--read-only` (write tools are never registered), whose ServiceAccount
  can only `get/list/watch` pods, workloads, namespaces, service accounts, events and RBAC
  objects (plus nodes and admission policies with the cluster-wide role). With
  `RBAC_SCOPE=namespaced` it gets a Role in each scanned namespace and nothing else. No Secrets, ConfigMaps,
  `pods/exec`, `pods/log` or write verbs. The agent lists only four read tools.
- **No credentials in the sandbox.** The SandboxAgent holds no Kubernetes token; the
  tools server does the API calls.
- **Models only through Agent Gateway.** By default the agent gets its own ModelConfig,
  `pod-security-inspector-model`, pinned to
  `http://agentgateway-proxy.agentgateway-system.svc.cluster.local/v1`. If you point
  `MODEL_CONFIG` at an existing one instead, `deploy.sh` checks that its `baseUrl` is the
  gateway and refuses otherwise. It does not depend on
  `default-model-config`, which a later `kagent install` resets. With `install.sh`'s
  egress lockdown (on by default), NetworkPolicies also block any direct model egress from
  `kagent` and `ate-system`. `deploy.sh` refuses to deploy if the gateway is missing.
- **The tools server passes its own checks:** non-root UID 65532, read-only root
  filesystem, all capabilities dropped, `RuntimeDefault` seccomp.
- **arm64.** Every image is multi-arch, checked against the registry manifests on
  2026-12-05: `ghcr.io/kagent-dev/kagent/tools:0.3.2`, kagent 1.0.1 controller and Go ADK
  (amd64 + arm64), `busybox:1.37`, and `curlimages/curl:8.17.0` for scheduled scans.

## Prerequisites

kagent 1.0 with Agent Substrate and Agent Gateway routing to a model, which `install.sh`
at the repo root sets up:

```bash
./install.sh --create-cluster --llm host --llm-model qwen3:8b
```

Tool calling needs a model that handles it well. `qwen3:8b` works for a demo; `qwen3:14b`
or larger gives more complete reports if your Mac has the RAM (`./install.sh models`).

## Deploy and run

```bash
cd examples/pod-security

./deploy.sh up          # render from config.env + policy.conf + prompt.md and apply
./deploy.sh offender    # namespace demo-offender: node-debugger, log-shipper, well-behaved
./deploy.sh scan        # ask the agent now (streams the answer)

# narrower questions
./deploy.sh scan "Inspect the demo-offender namespace."
./deploy.sh scan "Is pod node-debugger in demo-offender safe?"

./deploy.sh truth       # raw fields from kubectl, to check the agent's report
./deploy.sh config      # effective options and the checks that are on
./deploy.sh render      # write the manifests to ./rendered/ for review or GitOps, apply nothing
./deploy.sh down        # remove everything
```

With the repo's `agentpocctl`, the same actions are `agentpocctl example pod-security up`,
and so on.

`scan` port-forwards `svc/kagent-controller` and calls `kagent invoke`. You can also use
the UI: `kubectl -n kagent port-forward svc/kagent-ui 8082:8080`, open
http://localhost:8082 and pick **pod-security-inspector**.

## Options

Everything beyond the basic agent is opt-in. Set options in [`config.env`](config.env), as
environment variables for one run (`SCAN_MODE=scheduled ./deploy.sh up`), or as
`POD_SECURITY_<OPTION>=value` lines in the shared `agentpocctl` config file. Rerun
`./deploy.sh up` after a change; it also removes add-ons you turned off.

| Area | Option | Default | What it does |
|---|---|---|---|
| Checks | `POLICY_FILE` | `policy.conf` | Turn checks on or off, change a severity, or add your own check line |
| | `MIN_SEVERITY` | `MEDIUM` | Report only findings at or above `CRITICAL`, `HIGH`, `MEDIUM` or `LOW` |
| | `EXPECTED_INFRA` | kube-proxy, kindnet, cilium, `ate-system`, CSI | Workloads reported as expected infrastructure, not offenders |
| | `prompt.md` | | The agent's instructions; `@CHECKS@`, `@SCOPE@` and the other placeholders are filled in |
| Scope | `SCAN_NAMESPACES` | `*` | All namespaces, or a comma-separated list |
| | `EXCLUDE_NAMESPACES` | empty | Namespaces skipped when scanning all |
| | `RBAC_SCOPE` | `cluster` | `namespaced` = a Role per scanned namespace only (least privilege) |
| Model | `MODEL_CONFIG` | `create` | `create` = own ModelConfig pinned to Agent Gateway; or the name of an existing gateway ModelConfig such as `agentgateway-model` |
| | `MODEL` | from `agentgateway-model` | Model name for `create`; must match a gateway route |
| Scan mode | `SCAN_MODE` | `ondemand` | `scheduled` adds a CronJob that asks the agent over A2A and logs the report (`./deploy.sh report`) |
| | `SCAN_SCHEDULE`, `SCAN_TASK`, `SCAN_HISTORY` | hourly, full scan, 5 | When, what to ask, how many reports to keep |
| Scaling | `TOOLS_REPLICAS` | `1` | Tools server replicas, spread across nodes; a PodDisruptionBudget is added above 1 |
| | `TOOLS_CPU_*`, `TOOLS_MEM_*` | 50m/96Mi to 500m/384Mi | Tools server requests and limits |
| | `TOOLS_HPA`, `TOOLS_HPA_MAX`, `TOOLS_HPA_CPU` | `off`, 4, 70% | HorizontalPodAutoscaler on CPU (needs metrics-server) |
| | `WORKER_POOL` | `kagent-default` | Agent Substrate WorkerPool for the sandbox; point it at a larger pool to run more sessions |
| | `AGENT_NAME` | `pod-security-inspector` | Run several inspectors side by side, for example one per team with its own scope and policy |
| Images | `TOOLS_IMAGE`, `SCAN_IMAGE`, `TOOLS_RUN_AS_USER` | pinned multi-arch tags, 65532 | Swap for a mirror or a newer release |

Examples:

```bash
# Least privilege: one team's namespaces, critical findings only
SCAN_NAMESPACES=team-a,team-b RBAC_SCOPE=namespaced MIN_SEVERITY=CRITICAL ./deploy.sh up

# Hourly scheduled scans, reusing the installer's gateway ModelConfig
SCAN_MODE=scheduled MODEL_CONFIG=agentgateway-model ./deploy.sh up
./deploy.sh report

# A second inspector for production namespaces with its own policy file
AGENT_NAME=prod-inspector SCAN_NAMESPACES=prod POLICY_FILE=policy-prod.conf ./deploy.sh up
```

The agent scales differently from the tools server. Each conversation runs in its own
Substrate sandbox from the agent's worker pool, so more concurrent scans need a bigger
`WORKER_POOL`. The tools server is a plain Deployment, scaled by `TOOLS_REPLICAS` or the HPA.

## The demo offender

[`10-demo-offender.yaml`](10-demo-offender.yaml) creates namespace `demo-offender`
(labelled `enforce: privileged` so admission lets it in) with:

| Workload | What it requests | Expected verdict |
|---|---|---|
| Pod `node-debugger` | `privileged`, `hostPID` + `hostNetwork` + `hostIPC`, host `/` at `/host`, the containerd socket, `SYS_ADMIN`/`SYS_PTRACE`/`SYS_MODULE`, `allowPrivilegeEscalation: true`, root | Critical. privileged + hostPID is a node root shell via `nsenter -t 1`; the containerd socket lets it start any container on the node |
| Deployment `log-shipper` | hostPath `/var/log`, `NET_ADMIN` + `DAC_READ_SEARCH`, `hostPort: 32020`, root | High, owner reported as the Deployment |
| Pod `well-behaved` | restricted profile: non-root, no caps, read-only root FS, RuntimeDefault seccomp | Not flagged |

It is harmless by construction: every container runs `sleep infinity`, every host mount
is `readOnly`, no service account token is mounted, and there is no escape payload. Still,
run it only on a local test cluster and delete it afterwards. The containerd socket mount
uses `type: Socket`, which matches `kindest/node` images (Apple `container` and kind clusters); on a cluster without that socket the pod
stays in `ContainerCreating`, and the agent still catches it, because it inspects the spec.

## Troubleshooting

- **SandboxAgent not Ready:** `kubectl -n kagent describe sandboxagent/pod-security-inspector`
  and `kubectl -n ate-system get pods`. A worker in `exec format error` means an image
  without arm64; see the caveats in the root README.
- **Agent can't reach tools or the gateway:** Substrate actors run under gVisor; check
  `kubectl -n ate-system logs` and the Substrate egress settings (root README, Known caveats).
- **Model errors (404/401):** `spec.model` in the agent's ModelConfig must match the
  model your gateway route serves, and `/v1` must stay on the base URL.
- **Tools pod CrashLoops:** if your kagent-tools version can't run as UID 65532, remove
  rerun with `TOOLS_RUN_AS_USER=` (empty) to use the image's own non-root user.
- **Scheduled scan fails:** the CronJob posts A2A `message/send` to
  `kagent-controller:8083/api/a2a/<namespace>/<agent>/`. Check the Job log with
  `./deploy.sh report`, and override `KAGENT_A2A_URL` if your controller differs.
- **CRD fields moved:** these follow kagent 1.0.x (`kagent.dev/v1alpha2`); compare with
  `kubectl explain sandboxagent.spec` and `kubectl explain remotemcpserver.spec`.

## Not tested here

These manifests were written against the kagent 1.0.1 docs and the kagent-tools 0.3.2
source. `./deploy.sh render` was checked for the default and for namespaced RBAC +
scheduled scans + HPA + replicas, and the output parses as valid YAML; the CronJob's
request body was checked with a task containing quotes. Nothing has run on a live cluster:
the cloud sandbox couldn't start a local cluster (cgroup v1 host) or pull ghcr.io image
layers. First run on your Mac is the real test.

## Sources

- kagent with Agent Substrate: https://kagent.dev/blog/deploy-kagent-with-agent-substrate
- kagent BYO agentgateway (ModelConfig to the gateway): https://kagent.dev/docs/kagent/supported-providers/byo-agentgateway/
- kagent API reference: https://kagent.dev/docs/kagent/resources/api-ref
- `kagent invoke`: https://kagent.dev/docs/kagent/resources/cli/kagent-invoke/
- kagent-tools (`--read-only`, k8s tool names): https://github.com/kagent-dev/tools
- Pod Security Standards: https://kubernetes.io/docs/concepts/security/pod-security-standards/
