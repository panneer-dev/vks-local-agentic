#!/usr/bin/env bash
# agentpocctl plugin wrapper for the Agent Gateway showcase (showcase.sh is standalone too).
#
#   agentpocctl example agentgateway-showcase run [options]   run the demos (see: help)
#   agentpocctl example agentgateway-showcase list            demos and what they need
#   agentpocctl example agentgateway-showcase status          resources left in the cluster
#   agentpocctl example agentgateway-showcase cleanup         delete them
#
# agentpocctl exports KUBE_CONTEXT, KAGENT_NS, AGW_NS, MODEL_CONFIG and AGENTPOC_CONFIG;
# showcase.sh reads those and the AGW_DEMO_* keys of the shared config file.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
action="${1:-help}"; [ $# -eq 0 ] || shift
exec bash "${HERE}/showcase.sh" "$action" "$@"
