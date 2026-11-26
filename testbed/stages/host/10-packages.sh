#!/bin/bash
#
# Host stage: eBPF, tracing and measurement tools, on every node.
# bpftool and cpupower come from linux-tools for the running kernel; Ubuntu
# 22.04 has no separate bpftool package.
#
set -Eeuo pipefail
# shellcheck source=../../lib/common.sh
. "$(dirname "$(readlink -f "$0")")/../../lib/common.sh"
tb_require_root "$@"
tb_init packages "$@"

kver=$(uname -r)
pkgs=(clang llvm libbpf-dev bpftrace "linux-headers-$kver" "linux-tools-$kver" linux-tools-common
      tcpdump ethtool jq)
# The head node also builds and mirrors the workload images.
if tb_is_head; then
    pkgs+=(buildah skopeo)
fi

missing=()
for p in "${pkgs[@]}"; do
    dpkg-query -W -f '${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' || missing+=("$p")
done
if [ ${#missing[@]} -gt 0 ]; then
    log "installing: ${missing[*]}"
    tb_apt_install "${missing[@]}" || die "package installation failed;" \
        "if linux-headers-$kver or linux-tools-$kver is missing, the image's kernel is no longer in the Ubuntu archive"
fi

# The tools must actually run against this kernel.
bpftool version >/dev/null || die "bpftool does not run for kernel $kver"
cpupower --version >/dev/null || die "cpupower does not run for kernel $kver"
bpftrace --version >/dev/null
clang --version >/dev/null
llc --version >/dev/null
tcpdump --version >/dev/null 2>&1
jq --version >/dev/null

for p in "${pkgs[@]}"; do
    log "$p $(dpkg-query -W -f '${Version}' "$p")"
done
