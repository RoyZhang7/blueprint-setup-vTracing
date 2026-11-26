#!/bin/bash
#
# pre-upstream.sh: runs on every node right before upstream's setup-driver.sh
# (profile.py's startup command is pre-upstream.sh && setup-driver.sh &&
# post-install.sh).  It is the only testbed code that runs before upstream,
# and both of its jobs exist because of the /mydata blockstore:
#
#  1. Keep upstream's setup-disk-space.sh from running, by creating the
#     done-marker it checks.  CloudLab builds a local blockstore as an LV in
#     an LVM volume group named "emulab".  When that VG exists,
#     setup-disk-space.sh takes a branch that never sets VGTOTAL: its
#     lvcreate fails, yet it still appends "/dev/emulab/k8s /storage ext4"
#     to /etc/fstab, a device that does not exist at the next boot.
#  2. Bind-mount from /mydata the directories that upstream and kubespray
#     would otherwise create on the small root disk: the containerd root,
#     kubelet's root, pod logs and upstream's /storage (its NFS export).
#     They have to be in place before kubespray installs containerd.
#
set -Eeuo pipefail
# shellcheck source=lib/common.sh
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"
tb_require_root "$@"
tb_init pre-upstream "$@"

[ -d "$TB_SETUP_DIR" ] || die "$TB_SETUP_DIR does not exist (profile.py's startup command creates it)"
tb_check_mydata

marker=$TB_SETUP_DIR/disk-space-done
ours=$TB_STATE_DIR/upstream-disk-space-skipped
if [ -e "$marker" ] && [ ! -e "$ours" ]; then
    die "upstream setup-disk-space.sh already ran on this node ($marker exists);" \
        "its /storage and /var/lib/{docker,kubelet} mounts conflict with /mydata. Reload the node."
fi
install -d -m 0755 "$TB_STATE_DIR"
touch "$ours" "$marker"
log "upstream setup-disk-space.sh will be skipped ($marker)"

tb_bind "$TB_DATA/containerd" /var/lib/containerd
tb_bind "$TB_DATA/kubelet" /var/lib/kubelet
tb_bind "$TB_DATA/pod-logs" /var/log/pods
tb_bind "$TB_DATA/storage" /storage

user=$(tb_swapper)
install -d -m 2775 -o "$user" -g "$(id -gn "$user")" "$TB_RUNS"
log "run data goes to $TB_RUNS"
