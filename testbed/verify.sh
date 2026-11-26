#!/bin/bash
#
# verify.sh: check that the testbed is in the state the experiments assume.
# Prints one PASS/FAIL line per check, then exits non-zero if any failed.
#
#   verify.sh           every node and the cluster; run it on the head node
#   verify.sh --local   this node's host checks only (root; used by the above)
#
set -Eeuo pipefail
# shellcheck source=lib/common.sh
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"
# shellcheck source=lib/k8s.sh
. "$TB_LIB/k8s.sh"

FAILED=()
pass() { log "PASS: $*"; }
fail() { log "FAIL: $*" >&2; FAILED+=("$*"); }

host_checks() {
    local kv maj min out src dir root
    kv=$(uname -r)
    maj=${kv%%.*} min=${kv#*.}
    min=${min%%.*}
    if [ "$maj" -gt 5 ] || { [ "$maj" -eq 5 ] && [ "$min" -ge 15 ]; }; then
        pass "kernel $kv >= 5.15"
    else
        fail "kernel $kv is older than 5.15"
    fi

    if [ -r /sys/kernel/btf/vmlinux ]; then
        pass "/sys/kernel/btf/vmlinux exists"
    else
        fail "/sys/kernel/btf/vmlinux is missing (kernel built without CONFIG_DEBUG_INFO_BTF)"
    fi

    if out=$(bpftool prog list 2>&1); then
        pass "bpftool prog list runs ($(grep -c '^[0-9]\+:' <<<"$out") programs loaded)"
    else
        fail "bpftool prog list failed: $(head -n 2 <<<"$out" | tr '\n' ' ')"
    fi

    if [ "$(stat -fc %T /sys/fs/cgroup)" = cgroup2fs ]; then
        pass "cgroup v2 is mounted on /sys/fs/cgroup"
    else
        fail "cgroup v2 is not mounted on /sys/fs/cgroup (found $(stat -fc %T /sys/fs/cgroup))"
    fi

    src=$(findmnt -rn -o SOURCE -M "$TB_DATA" 2>/dev/null || true)
    if [[ $src == /dev/* ]]; then
        pass "$TB_DATA is mounted from $src"
    else
        fail "$TB_DATA is not mounted from a block device (${src:-not a mount point})"
    fi

    root=$(containerd config dump 2>/dev/null | sed -n 's/^root = "\(.*\)"$/\1/p')
    if [ -z "$root" ]; then
        fail "cannot read containerd's root directory (is containerd installed?)"
    elif [[ $src == /dev/* ]] && tb_same_fs "$root"; then
        pass "containerd root $root is on $TB_DATA"
    else
        fail "containerd root $root is not on $TB_DATA"
    fi
    for dir in /var/lib/kubelet /var/log/pods; do
        if [[ $src == /dev/* ]] && tb_same_fs "$dir"; then
            pass "$dir is on $TB_DATA"
        else
            fail "$dir is not on $TB_DATA"
        fi
    done

    # shellcheck source=/dev/null
    . /etc/os-release
    if [ "$VERSION_ID" = 22.04 ]; then
        pass "OS is $PRETTY_NAME"
    else
        fail "OS is $PRETTY_NAME, not Ubuntu 22.04"
    fi
}

# nodejq NODE FILTER: apply a jq FILTER to NODE in `kubectl get nodes -o json`.
nodejq() { jq -r --arg n "$1" ".items[] | select(.metadata.name == \$n) | $2" <<<"$NODES_JSON"; }

cluster_checks() {
    local cidr n ip v plugin extra
    cidr=$(tb_lan_cidr)
    if ! NODES_JSON=$(tb_kubectl get nodes -o json); then
        fail "cannot list Kubernetes nodes"
        return
    fi
    for n in "${nodes[@]}"; do
        if [ -z "$(nodejq "$n" .metadata.name)" ]; then
            fail "experiment node $n is not a Kubernetes node"
            continue
        fi
        v=$(nodejq "$n" '.status.conditions[] | select(.type == "Ready") | .status')
        if [ "$v" = True ]; then pass "node $n is Ready"; else fail "node $n is not Ready (Ready=$v)"; fi

        ip=$(nodejq "$n" '.status.addresses[] | select(.type == "InternalIP") | .address')
        if [ -n "$ip" ] && tb_in_cidr "$ip" "$cidr"; then
            pass "node $n InternalIP $ip is on the experiment LAN $cidr"
        else
            fail "node $n InternalIP ${ip:-<none>} is not on the experiment LAN $cidr"
        fi

        v=$(nodejq "$n" .status.nodeInfo.containerRuntimeVersion)
        if [[ $v == containerd://* ]]; then pass "node $n runs $v"; else fail "node $n runs '$v', not containerd"; fi

        v=$(nodejq "$n" ".metadata.labels[\"$TB_LABEL_NODE\"] // empty")
        if [ "$v" = "$n" ]; then pass "node $n has label $TB_LABEL_NODE=$n"; else fail "node $n: label $TB_LABEL_NODE is '${v}', expected '$n'"; fi
    done
    extra=$(jq -r '.items[].metadata.name' <<<"$NODES_JSON" | grep -vxF -f <(printf '%s\n' "${nodes[@]}") || true)
    [ -z "$extra" ] || fail "Kubernetes nodes that are not on the experiment LAN: $extra"

    v=$(nodejq "$TB_LOADGEN" '[.spec.taints[]? | "\(.key)=\(.value):\(.effect)"] | join(",")')
    if [[ ,$v, == *",$TB_TAINT_LOADGEN,"* ]]; then
        pass "load generator $TB_LOADGEN is tainted $TB_TAINT_LOADGEN"
    else
        fail "load generator $TB_LOADGEN lacks taint $TB_TAINT_LOADGEN (has: ${v:-none})"
    fi

    # Pod traffic: the CNI's per-node tunnel endpoint must be on the LAN too.
    plugin=$(tb_param KUBENETWORKPLUGIN calico)
    for n in "${nodes[@]}"; do
        case $plugin in
            calico)  v=$(nodejq "$n" '.metadata.annotations["projectcalico.org/IPv4Address"] // empty') ;;
            flannel) v=$(nodejq "$n" '.metadata.annotations["flannel.alpha.coreos.com/public-ip"] // empty') ;;
            *) log "NOTE: $plugin has no per-node address to check; pod traffic follows the node IPs"; break ;;
        esac
        if [ -n "$v" ] && tb_in_cidr "${v%/*}" "$cidr"; then
            pass "$plugin endpoint of $n ($v) is on the experiment LAN"
        else
            fail "$plugin endpoint of $n (${v:-<none>}) is not on the experiment LAN $cidr"
        fi
    done

    # The network plugin must not be eBPF-based.
    if tb_kubectl get pods -A -o name | grep -q '/cilium'; then
        fail "Cilium pods are running; the testbed needs a non-eBPF network plugin"
    elif [ "$plugin" = calico ]; then
        v=$(tb_kubectl get felixconfigurations.crd.projectcalico.org default -o jsonpath='{.spec.bpfEnabled}' 2>/dev/null || true)
        if [ "$v" = true ]; then
            fail "Calico runs its eBPF dataplane (FelixConfiguration bpfEnabled=true)"
        else
            pass "network plugin $plugin uses a non-eBPF dataplane"
        fi
    else
        pass "network plugin $plugin is not eBPF-based"
    fi
}

if [ "${1:-}" = --local ]; then
    tb_require_root "$@"
    tb_init verify-local "$@"
    host_checks
else
    tb_init verify "$@"
    tb_is_head || die "run verify.sh on the head node ($TB_HEAD); it checks every node from there"
    mapfile -t nodes < <(tb_nodes)
    [ ${#nodes[@]} -gt 0 ] || die "no experiment nodes found on LAN $TB_LAN"
    cluster_checks
    tb_tmpdir
    rc=0
    tb_on_nodes "sudo -n $(tb_q "$(readlink -f "$0")") --local" "${nodes[@]}" > "$TB_TMP/hosts" 2>&1 || rc=$?
    cat "$TB_TMP/hosts"
    mapfile -t remote < <(sed -n 's/^\[\([^]]*\)\] .*FAIL: \(.*\)$/\1: \2/p' "$TB_TMP/hosts")
    FAILED+=("${remote[@]}")
    if [ "$rc" -ne 0 ] && [ ${#remote[@]} -eq 0 ]; then
        fail "host checks could not run on every node (see above)"
    fi
fi

if [ ${#FAILED[@]} -gt 0 ]; then
    log "${#FAILED[@]} check(s) failed:" >&2
    printf '  - %s\n' "${FAILED[@]}" >&2
    exit 1
fi
log "all checks passed"
