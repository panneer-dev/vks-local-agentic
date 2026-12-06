# Add-ons

Anything extra you want applied after the base install, without editing `install.sh`.

```bash
./install.sh --addon addons/examples            # a directory: files in name order
./install.sh --addon my-policy.yaml --addon hook.sh
ADDONS="addons/examples ../team/addons"          # same thing from a config file
```

- `*.yaml` / `*.yml` are applied with `kubectl apply` to the current kubecontext.
- `*.sh` are run with bash, with `KUBE_CONTEXT`, `KAGENT_NS`, `AGW_NS`,
  `AGW_URL`, `TEL_NS`, `LLM_NS`, `MODEL`, `PROVIDER`, `OTEL_HTTP`, `REGISTRY_PREFIX`,
  `MODEL_CONFIG` and `DRY_RUN` exported. A non-zero exit fails the install.
- Add-ons run after the egress lockdown, so they cannot weaken it by ordering.
  Don't add ModelConfigs that point anywhere but `$AGW_URL`; `verify` flags them.

`examples/` holds a gateway HPA (needs metrics-server) and a script hook that prints
its environment.
