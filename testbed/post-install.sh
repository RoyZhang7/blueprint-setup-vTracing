#!/bin/bash
#
# post-install.sh: the testbed stage.  profile.py runs it on every node after
# upstream's setup-driver.sh succeeds.  Like upstream (which runs kubespray
# from the head), the head node drives it for all nodes over ssh; on the
# other nodes it returns at once.  Waiting for the head avoids running apt
# on a node while kubespray is still installing it.
#
#  1. host stages (stages/host/) on every node, in parallel
#  2. topology stages (stages/$TB_TOPOLOGY/) from the head, in order
#  3. verify.sh
#
# Every stage is idempotent, so this runs again after a reboot (CloudLab
# repeats the startup command) and can be rerun by hand.
#
set -Eeuo pipefail
# shellcheck source=lib/common.sh
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"
tb_init post-install "$@"

if ! tb_is_head; then
    log "$TB_HEAD runs the testbed stage for every node; nothing to do on $TB_SELF"
    exit 0
fi

case $TB_TOPOLOGY in
    k8s)
        for m in kubespray-done kubernetes-extra-done; do
            [ -e "$TB_SETUP_DIR/$m" ] || die "upstream setup has not finished ($TB_SETUP_DIR/$m missing)"
        done ;;
    *) die "unknown topology '$TB_TOPOLOGY'" ;;
esac

mapfile -t nodes < <(tb_nodes)
[ ${#nodes[@]} -gt 0 ] || die "no experiment nodes found on LAN $TB_LAN"
log "nodes: ${nodes[*]}; head $TB_HEAD; load generator $TB_LOADGEN; topology $TB_TOPOLOGY"

log "host stages on all nodes"
tb_on_nodes "sudo -n $(tb_q "$TB_DIR/stages/run-host.sh")" "${nodes[@]}" || die "host stages failed"

for stage in "$TB_DIR/stages/$TB_TOPOLOGY"/[0-9]*.sh; do
    log "$TB_TOPOLOGY stage $(basename "$stage")"
    "$stage"
done

"$TB_DIR/verify.sh"
log "testbed ready; tune with $TB_DIR/tuning.sh, deploy with $TB_DIR/deploy-workload.sh"
