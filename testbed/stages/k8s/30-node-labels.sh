#!/bin/bash
#
# k8s stage: label every node with its CloudLab name and role, and taint the
# load generator so workload pods never schedule there.  Workloads pin
# services with   nodeSelector: {vtracing/node: node-2}
#
# NoSchedule does not move pods that are already running, so pods that the
# cluster add-ons placed on the load generator before the taint (anything not
# owned by a DaemonSet and not a static pod) are evicted to other nodes.
#
set -Eeuo pipefail
# shellcheck source=../../lib/common.sh
. "$(dirname "$(readlink -f "$0")")/../../lib/common.sh"
# shellcheck source=../../lib/k8s.sh
. "$TB_LIB/k8s.sh"
tb_init node-labels "$@"
tb_is_head || die "run this on the head node ($TB_HEAD)"

mapfile -t nodes < <(tb_nodes)
printf '%s\n' "${nodes[@]}" | grep -qxF "$TB_LOADGEN" \
    || die "load generator $TB_LOADGEN is not on LAN $TB_LAN (nodes: ${nodes[*]})"

for node in "${nodes[@]}"; do
    tb_kubectl get node "$node" >/dev/null || die "experiment node $node is not a Kubernetes node"
    role=worker
    [ "$node" = "$TB_LOADGEN" ] && role=loadgen
    tb_kubectl label node "$node" --overwrite "$TB_LABEL_NODE=$node" "$TB_LABEL_ROLE=$role" >/dev/null
    log "$node: $TB_LABEL_NODE=$node $TB_LABEL_ROLE=$role"
done

tb_kubectl taint node "$TB_LOADGEN" --overwrite "$TB_TAINT_LOADGEN" >/dev/null
log "$TB_LOADGEN: taint $TB_TAINT_LOADGEN"

tb_kubectl get pods -A --field-selector "spec.nodeName=$TB_LOADGEN" -o json \
    | jq -r '.items[]
        | select([.metadata.ownerReferences[]?.kind] | index("DaemonSet") | not)
        | select(.metadata.annotations["kubernetes.io/config.mirror"] == null)
        | "\(.metadata.namespace) \(.metadata.name)"' \
    | while read -r ns pod; do
        log "evicting $ns/$pod from $TB_LOADGEN"
        tb_kubectl delete pod -n "$ns" "$pod" --wait=false >/dev/null
    done
