#!/usr/bin/env bash
# scripts/collect-rosa-ce-support.sh
# Calico Precheck Collector (ROSA + Calico Enterprise)
#
# What it does:
# - Gathers non-sensitive cluster metadata for ROSA/OpenShift + Calico Enterprise readiness
# - No writes, no secrets, no ConfigMap data, no pod env dumps
# - Gracefully handles RBAC denials and missing resources (.err files)
#
# Requirements: oc, jq, tar  (optional: rosa)
# Permissions: view or cluster-reader (read-only)
#
# Output bundle (by default):
#   ./output/calico-precheck-<clusterName>-<YYYYmmdd-HHMMSS>.tar.gz
#   (override final folder with env var OUTPUT_DIR=/custom/path)
#
# Usage:
#   bash scripts/collect-rosa-ce-support.sh
#
# Notes:
# - Safe to run multiple times; each run gets its own timestamped folder + tar.gz
# - Use `--outdir <path>` to override the *working* folder (not the final tar location)
# - Set KEEP_WORKDIR=1 to keep the uncompressed working folder for inspection

set -euo pipefail

# ------------------------
# Helpers
# ------------------------
ts() { date +"%Y%m%d-%H%M%S"; }
log() { echo "[$(date +'%H:%M:%S')] $*"; }

require() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "ERROR: Required command '$1' not found in PATH" >&2
    exit 1
  fi
}

# Run a command, write stdout to file; keep stderr as .err (if any), continue on failure
oc_safe() {
  local outfile="$1"; shift
  # shellcheck disable=SC2068
  if ! "$@" >"$outfile" 2>"$outfile.err"; then
    {
      echo "COMMAND: $*"
      echo "NOTE: Command failed; likely due to RBAC limits or resource absence. Continuing."
    } >>"$outfile.err"
  else
    [[ -s "$outfile.err" ]] || rm -f "$outfile.err"
  fi
}

# Check if a CRD exists
crd_exists() {
  oc get crd "$1" >/dev/null 2>&1
}

# Get IPReservations regardless of CRD group or pluralization
collect_ipreservations() {
  # Try known CRD group names first
  if crd_exists ipreservations.projectcalico.org || crd_exists ipreservations.crd.projectcalico.org; then
    # Try singular, then plural
    oc get ipreservation -A -o json 2>/dev/null || oc get ipreservations -A -o json
    return 0
  fi
  return 1
}

# ------------------------
# Parse args (optional)
# ------------------------
OUTDIR_OVERRIDE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --outdir)
      OUTDIR_OVERRIDE="${2:-}"
      shift 2
      ;;
    -h|--help)
      grep -E '^(#|$)' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

# ------------------------
# Pre-flight
# ------------------------
require oc
require jq
require tar

if ! oc whoami &>/dev/null; then
  echo "ERROR: 'oc whoami' failed. Please 'oc login' with read-only access." >&2
  exit 1
fi

USER_NAME="$(oc whoami 2>/dev/null || echo unknown)"
API_SERVER="$(oc whoami --show-server 2>/dev/null || echo unknown)"
STAMP="$(ts)"

# Best-effort cluster name (ROSA/OpenShift)
CLUSTER_NAME="$(oc get infrastructure cluster -o jsonpath='{.status.infrastructureName}' 2>/dev/null || true)"
[[ -z "${CLUSTER_NAME:-}" ]] && CLUSTER_NAME="unknown"

# Working directory for raw outputs (will be tarred)
OUTDIR="${OUTDIR_OVERRIDE:-calico-precheck-${CLUSTER_NAME}-${STAMP}}"
mkdir -p "$OUTDIR"

log "Collecting into: $OUTDIR"
log "User: $USER_NAME  API: $API_SERVER  Cluster: $CLUSTER_NAME"

# README / Manifest
cat >"$OUTDIR/README.txt" <<EOF
Calico Precheck (ROSA + Calico Enterprise) – Read-Only Support Bundle
Generated: ${STAMP}
Cluster: ${CLUSTER_NAME}
User: ${USER_NAME}
API: ${API_SERVER}

Scope:
- Metadata and health only (read-only: get/list/watch)
- No Secrets, no ConfigMap data, no pod env vars, no credentials
- RBAC denials are recorded as .err files and collection continues
EOF

# ------------------------
# Cluster basics
# ------------------------
mkdir -p "$OUTDIR/cluster"
oc_safe "$OUTDIR/cluster/oc_version.txt"               oc version
oc_safe "$OUTDIR/cluster/cluster_info.txt"             sh -c "echo USER: \$(oc whoami); echo SERVER: \$(oc whoami --show-server); echo KUBECONFIG: \${KUBECONFIG:-unset}"
oc_safe "$OUTDIR/cluster/api_resources.txt"            oc api-resources
oc_safe "$OUTDIR/cluster/projects.txt"                 oc get projects -o wide

# ------------------------
# OpenShift core health
# ------------------------
mkdir -p "$OUTDIR/openshift"
oc_safe "$OUTDIR/openshift/clusterversion.json"        oc get clusterversion -o json
oc_safe "$OUTDIR/openshift/clusteroperators.json"      oc get clusteroperators -o json
oc_safe "$OUTDIR/openshift/infrastructure.json"        oc get infrastructure cluster -o json
oc_safe "$OUTDIR/openshift/network.json"               oc get network cluster -o json
oc_safe "$OUTDIR/openshift/proxy.json"                 oc get proxy cluster -o json
oc_safe "$OUTDIR/openshift/dns.json"                   oc get dns cluster -o json

# ------------------------
# Compute (best-effort, RBAC may restrict)
# ------------------------
mkdir -p "$OUTDIR/compute"
oc_safe "$OUTDIR/compute/nodes.json"                   oc get nodes -o json
oc_safe "$OUTDIR/compute/node_summary.txt"             sh -c "oc get nodes --no-headers | awk '{print \$1,\$2,\$3}'"
oc_safe "$OUTDIR/compute/machineconfigpools.json"      oc get machineconfigpools -o json
oc_safe "$OUTDIR/compute/machinesets.json"             oc get machinesets -A -o json

# ------------------------
# Workloads & events (summaries only)
# ------------------------
mkdir -p "$OUTDIR/workloads"
oc_safe "$OUTDIR/workloads/namespaces.json"            oc get ns -o json
oc_safe "$OUTDIR/workloads/pods_all.json"              oc get pods -A -o json
oc_safe "$OUTDIR/workloads/pod_phase_summary.txt"      sh -c "oc get pods -A --no-headers | awk '{print \$4}' | sort | uniq -c | sort -nr"
oc_safe "$OUTDIR/workloads/warn_events_24h.txt"        oc get events -A --field-selector type=Warning --since=24h

# ------------------------
# Operators (OLM)
# ------------------------
mkdir -p "$OUTDIR/operators"
oc_safe "$OUTDIR/operators/clusterserviceversions.json" oc get clusterserviceversions -A -o json
oc_safe "$OUTDIR/operators/subscriptions.json"         oc get subscriptions -A -o json
oc_safe "$OUTDIR/operators/operators_config.txt"       oc get operators.config.openshift.io -o name

# ------------------------
# Network policies (counts only)
# ------------------------
mkdir -p "$OUTDIR/network"
oc_safe "$OUTDIR/network/netpol_counts.txt" sh -c '
  printf "%-40s %s\n" "NAMESPACE" "NETWORKPOLICY_COUNT"
  oc get ns --no-headers | awk "{print \$1}" | while read -r ns; do
    c=$(oc get networkpolicy -n "$ns" --no-headers 2>/dev/null | wc -l | tr -d " ")
    printf "%-40s %s\n" "$ns" "$c"
  done
'

# GlobalNetworkPolicy count (if CRD exists)
if crd_exists globalnetworkpolicies.projectcalico.org; then
  oc_safe "$OUTDIR/network/gnp_count.txt" sh -c '
    echo "GlobalNetworkPolicy count:"
    oc get globalnetworkpolicy --no-headers 2>/dev/null | wc -l
  '
fi

# ------------------------
# Calico / Tigera CRDs (best-effort)
# ------------------------
mkdir -p "$OUTDIR/calico"

# Tigera operator CRDs
if crd_exists installation.operator.tigera.io; then
  oc_safe "$OUTDIR/calico/installation.json"           oc get installation.operator.tigera.io -A -o json
fi
if crd_exists apiservers.operator.tigera.io; then
  oc_safe "$OUTDIR/calico/apiservers.json"             oc get apiservers.operator.tigera.io -A -o json
fi
if crd_exists tigerastatuses.operator.tigera.io; then
  oc_safe "$OUTDIR/calico/tigerastatus.json"           oc get tigerastatuses.operator.tigera.io -A -o json
fi
if crd_exists licenses.operator.tigera.io; then
  oc_safe "$OUTDIR/calico/license.json"                oc get licenses.operator.tigera.io -A -o json
fi

# Core Calico CRDs
for CRD in \
  ippools.projectcalico.org \
  bgppeers.projectcalico.org \
  bgpconfigurations.projectcalico.org \
  felixconfigurations.projectcalico.org \
  globalnetworkpolicies.projectcalico.org \
  tiers.projectcalico.org \
  hostendpoints.projectcalico.org
 do
  if crd_exists "$CRD"; then
    KIND="${CRD%%.*}"              # e.g., ippools
    oc_safe "$OUTDIR/calico/${KIND}.json" oc get "$KIND" -A -o json
  fi
 done

# IPReservations (handle group/plural variations)
if collect_ipreservations >/dev/null; then
  collect_ipreservations > "$OUTDIR/calico/ipreservations.json" 2> "$OUTDIR/calico/ipreservations.json.err" || true
fi

# ------------------------
# ROSA context (optional)
# ------------------------
if command -v rosa >/dev/null 2>&1; then
  mkdir -p "$OUTDIR/rosa"
  oc_safe "$OUTDIR/rosa/rosa_version.txt"              rosa version
  echo "Tip: rosa describe cluster -c <name> --output json" > "$OUTDIR/rosa/_howto.txt"
fi

# ------------------------
# High-level summary
# ------------------------
SUMMARY_JSON="$OUTDIR/summary.json"
jq -n --arg ts "$STAMP" --arg cluster "$CLUSTER_NAME" --arg user "$USER_NAME" --arg api "$API_SERVER" '
{
  generated_at: $ts,
  cluster: $cluster,
  user: $user,
  api_server: $api,
  notes: "Metadata-only. Read-only get/list/watch. No Secrets/ConfigMap data. RBAC denials recorded as .err files."
}
' > "$SUMMARY_JSON"

# ------------------------
# Package (store in local ./output by default)
# ------------------------
OUTPUT_DIR="${OUTPUT_DIR:-output}"
mkdir -p "$OUTPUT_DIR"

PKG="calico-precheck-${CLUSTER_NAME}-${STAMP}.tar.gz"
tar -czf "${OUTPUT_DIR}/${PKG}" "$OUTDIR"
log "Bundle created: ${OUTPUT_DIR}/${PKG}"

# Optionally clean up working folder
if [[ "${KEEP_WORKDIR:-0}" != "1" ]]; then
  rm -rf "$OUTDIR"
fi

# Short success note
echo
echo "✅ Done. Share the bundle with your Tigera contact:"
echo "   ${OUTPUT_DIR}/${PKG}"
