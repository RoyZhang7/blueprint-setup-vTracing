#!/bin/bash
#
# k8s stage: make containerd on every node trust the head's registry, then
# prove it by pulling a probe image through the CRI on every node.
#
# Kubespray configures containerd with the legacy registry.mirrors table, so
# containerd ignores certs.d/hosts.toml and there is no place to mark a
# plain-HTTP registry short of editing kubespray's config.toml.  Instead the
# registry serves TLS (10-registry.sh) and its CA goes into the system trust
# store, which containerd uses for registries that have no mirror entry.
# containerd reads that store once at start, so a node whose pull fails is
# restarted once (KillMode=process: running containers are not touched).
#
#   20-registry-trust.sh                            on the head: all nodes
#   20-registry-trust.sh --local REG PROBE CA_B64   on one node (root)
#
set -Eeuo pipefail
# shellcheck source=../../lib/common.sh
. "$(dirname "$(readlink -f "$0")")/../../lib/common.sh"
# shellcheck source=../../lib/k8s.sh
. "$TB_LIB/k8s.sh"

if [ "${1:-}" = --local ]; then
    tb_require_root "$@"
    tb_init registry-trust "$@"
    reg=$2 probe=$3
    ca=/usr/local/share/ca-certificates/testbed-registry-ca.crt
    tb_tmpdir
    base64 -d <<<"$4" > "$TB_TMP/ca.crt"
    openssl x509 -in "$TB_TMP/ca.crt" -noout || die "the registry CA certificate passed in is not valid"
    if ! cmp -s "$TB_TMP/ca.crt" "$ca"; then
        install -m 0644 "$TB_TMP/ca.crt" "$ca"
        update-ca-certificates >/dev/null
        log "added the registry CA to the system trust store"
    fi
    if ! crictl pull "$probe" >/dev/null 2>&1; then
        log "restarting containerd so it reloads the trust store (running containers are kept)"
        systemctl restart containerd
        for _ in $(seq 1 60); do crictl info >/dev/null 2>&1 && break; sleep 1; done
        crictl pull "$probe" >/dev/null || die "cannot pull $probe from $reg through containerd"
    fi
    crictl rmi "$probe" >/dev/null 2>&1 || true
    log "containerd pulls from https://$reg"
    exit 0
fi

tb_init registry-trust "$@"
tb_is_head || die "run this on the head node ($TB_HEAD)"
reg=$(tb_registry)
probe=$reg/testbed/probe:latest

# A one-file image built here, so the probe needs nothing from the Internet.
ctr=$(sudo -n buildah from scratch)
sudo -n buildah copy "$ctr" /etc/os-release /probe >/dev/null
sudo -n buildah commit -q "$ctr" "$probe" >/dev/null
sudo -n buildah rm "$ctr" >/dev/null
sudo -n buildah push -q "$probe" >/dev/null || die "cannot push $probe"

mapfile -t nodes < <(tb_nodes)
ca_b64=$(base64 -w0 /etc/testbed/registry-ca.crt)
tb_on_nodes "sudo -n $(tb_q "$(readlink -f "$0")" --local "$reg" "$probe" "$ca_b64")" "${nodes[@]}" \
    || die "registry trust failed on some nodes"
log "all ${#nodes[@]} nodes pull from https://$reg"
