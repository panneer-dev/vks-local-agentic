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
  has a ClusterRole with only `get/list/watch` on pods, workloads, namespaces, nodes,
  service accounts, events, RBAC objects and admission policies. No Secrets, ConfigMaps,
  `pods/exec`, `pods/log` or write verbs. The agent lists only four read tools.
- **No credentials in the sandbox.** The SandboxAgent holds no Kubernetes token; the
  tools server does the API calls.
- **Models only through Agent Gateway.** The agent uses its own ModelConfig,
  `pod-security-agentgateway`, pinned to
  `http://agentgateway-proxy.agentgateway-system.svc.cluster.local/v1`. It does not depend on
  `default-model-config`, which a later `kagent install` resets. With `install.sh`'s
  egress lockdown (on by default), NetworkPolicies also block any direct model egress from
  `kagent` and `ate-system`. `deploy.sh` refuses to deploy if the gateway is missing.
- **The tools server passes its own checks:** non-root UID 65532, read-only root
  filesystem, all capabilities dropped, `RuntimeDefault` seccomp.
- **arm64.** Every image is multi-arch, checked against the registry manifests on
  2026-12-05: `ghcr.io/kagent-dev/kagent/tools:0.3.2`, kagent 1.0.1 controller and Go ADK
  (amd64 + arm64), `busybox:1.37`.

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

./deploy.sh up          # tools server + RBAC + RemoteMCPServer, gateway ModelConfig, SandboxAgent
./deploy.sh offender    # namespace demo-offender: node-debugger, log-shipper, well-behaved
./deploy.sh scan        # ask the agent to inspect every pod (streams the answer)

# narrower questions
./deploy.sh scan "Inspect the demo-offender namespace."
./deploy.sh scan "Is pod node-debugger in demo-offender safe?"

./deploy.sh truth       # raw fields from kubectl, to check the agent's report
./deploy.sh down        # remove everything
```

`scan` port-forwards `svc/kagent-controller` and calls `kagent invoke`. You can also use
the UI: `kubectl -n kagent port-forward svc/kagent-ui 8082:8080`, open
http://localhost:8082 and pick **pod-security-inspector**.

By hand, without `deploy.sh`:

```bash
kubectl apply -f 01-tools-readonly.yaml
kubectl apply -f 02-model-via-agentgateway.yaml   # edit spec.model to match your gateway route first
kubectl apply -f 03-pod-security-inspector.yaml
kubectl -n kagent wait sandboxagent/pod-security-inspector --for=condition=Ready --timeout=5m
kubectl apply -f 10-demo-offender.yaml
```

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
- **Model errors (404/401):** `spec.model` in `pod-security-agentgateway` must match the
  model your gateway route serves, and `/v1` must stay on the base URL.
- **Tools pod CrashLoops:** if your kagent-tools version can't run as UID 65532, remove
  `runAsUser`/`runAsGroup` from `01-tools-readonly.yaml`, keeping `runAsNonRoot`.
- **CRD fields moved:** these follow kagent 1.0.x (`kagent.dev/v1alpha2`); compare with
  `kubectl explain sandboxagent.spec` and `kubectl explain remotemcpserver.spec`.

## Not tested here

These manifests were written against the kagent 1.0.1 docs and the kagent-tools 0.3.2
source, and validated for syntax only. They have not run on a live cluster: the cloud
sandbox they were written in couldn't start a local cluster (cgroup v1 host) or pull ghcr.io image
layers. First run on your Mac is the real test.

## Sources

- kagent with Agent Substrate: https://kagent.dev/blog/deploy-kagent-with-agent-substrate
- kagent BYO agentgateway (ModelConfig to the gateway): https://kagent.dev/docs/kagent/supported-providers/byo-agentgateway/
- kagent API reference: https://kagent.dev/docs/kagent/resources/api-ref
- `kagent invoke`: https://kagent.dev/docs/kagent/resources/cli/kagent-invoke/
- kagent-tools (`--read-only`, k8s tool names): https://github.com/kagent-dev/tools
- Pod Security Standards: https://kubernetes.io/docs/concepts/security/pod-security-standards/
