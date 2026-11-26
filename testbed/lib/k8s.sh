# shellcheck shell=bash
# shellcheck disable=SC2034  # variables here are used by the scripts that source this file
#
# Helpers for the Kubernetes topology.  Source after lib/common.sh.
#

# Stable per-node label (value: the CloudLab node name, e.g. node-2) and a
# role label; workloads pin services with nodeSelector on these.
TB_LABEL_NODE=vtracing/node
TB_LABEL_ROLE=vtracing/role
TB_TAINT_LOADGEN=vtracing/role=loadgen:NoSchedule

# The workload registry on the head node (HTTPS, testbed CA).  The port lies
# outside upstream's NodePort range (2000-36767), so a NodePort Service can
# never shadow it.
TB_REGISTRY_PORT=1500
tb_registry() { printf '%s:%s\n' "$(tb_node_ip "$TB_HEAD")" "$TB_REGISTRY_PORT"; }

# kubectl with whatever credentials this user has; upstream installs the
# admin kubeconfig for the experiment creator and for root.
tb_kubectl() {
    if [ -n "${KUBECONFIG:-}" ] || [ -r "$HOME/.kube/config" ]; then
        kubectl "$@"
    else
        sudo -n kubectl --kubeconfig=/root/.kube/config "$@"
    fi
}
