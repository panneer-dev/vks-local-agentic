#!/usr/bin/env bash
# Sample script add-on. install.sh runs *.sh add-ons with these variables exported:
#   KUBE_CONTEXT KAGENT_NS AGW_NS AGW_URL TEL_NS LLM_NS MODEL PROVIDER OTEL_HTTP
#   REGISTRY_PREFIX MODEL_CONFIG DRY_RUN
# Exit non-zero to fail the install.
set -euo pipefail
echo "add-on: context=${KUBE_CONTEXT} kagent=${KAGENT_NS} gateway=${AGW_URL} modelConfig=${MODEL_CONFIG}"
