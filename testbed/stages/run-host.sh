#!/bin/bash
#
# Run every host stage (stages/host/NN-*.sh) on this node, in order.
# post-install.sh runs this on all nodes in parallel.  Host stages do not
# depend on the topology.
#
set -Eeuo pipefail
# shellcheck source=../lib/common.sh
. "$(dirname "$(readlink -f "$0")")/../lib/common.sh"
tb_require_root "$@"
tb_init host-stages "$@"

for stage in "$TB_DIR"/stages/host/[0-9]*.sh; do
    log "stage $(basename "$stage")"
    "$stage"
done
