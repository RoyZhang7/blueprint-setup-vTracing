# shellcheck shell=bash
# shellcheck disable=SC2034  # variables here are used by the scripts that source this file
#
# Shared helpers for the testbed stage (everything under testbed/).
# Source it; do not execute it.  Callers use `set -Eeuo pipefail`.
#
# Nothing in here depends on Kubernetes; topology-specific helpers live in
# their own files (lib/k8s.sh) so a second topology can reuse this one.
#

TB_LIB=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TB_DIR=$(dirname "$TB_LIB")      # .../testbed
TB_REPO=$(dirname "$TB_DIR")     # repository root; upstream's files live here

TB_LOG_DIR=/local/logs
TB_SETUP_DIR=/local/setup        # upstream's $OURDIR
TB_STATE_DIR=/var/lib/testbed    # root-owned state, e.g. requested tuning switches
TB_DATA=/mydata                  # the per-node CloudLab blockstore
TB_RUNS=$TB_DATA/runs            # run data (manifests, results)
TB_CONF=$TB_SETUP_DIR/testbed.conf

# Variables that may be overridden from the environment or $TB_CONF.  Only a
# test harness should need to; on a profile instance the defaults are right.
TB_OVERRIDABLE="TB_HEAD TB_LAN TB_LOADGEN"

log()  { printf '%s [%s] %s\n' "$(date -u +%FT%TZ)" "${TB_NAME:-testbed}" "$*"; }
warn() { log "WARNING: $*" >&2; }
die()  { log "ERROR: $*" >&2; exit 1; }

tb__on_err() {
    log "ERROR: command failed (exit $1) at ${BASH_SOURCE[1]:-?}:$2: $3" >&2
}

TB_TMP=

# tb_tmpdir: create $TB_TMP, a private temporary directory removed on exit.
tb_tmpdir() {
    [ -n "$TB_TMP" ] || TB_TMP=$(mktemp -d "${TMPDIR:-/tmp}/testbed.XXXXXX")
}

tb__on_exit() {
    local rc=$?
    [ -z "$TB_TMP" ] || rm -rf "$TB_TMP"
    if [ "$rc" -eq 0 ]; then
        log "done"
    else
        log "FAILED (exit $rc); full log: ${TB_LOG:-stderr}" >&2
    fi
}

# tb_init NAME [ARGS...]: start logging to /local/logs/testbed-NAME.log (and
# the terminal), and make every failure print where it happened.
tb_init() {
    TB_NAME=$1
    shift
    TB_LOG=$TB_LOG_DIR/testbed-$TB_NAME.log
    if [ ! -d "$TB_LOG_DIR" ]; then
        sudo -n mkdir -p "$TB_LOG_DIR" || { echo "ERROR: cannot create $TB_LOG_DIR" >&2; exit 1; }
    fi
    local tee=(tee -a "$TB_LOG")
    if ! { [ -w "$TB_LOG" ] || { [ ! -e "$TB_LOG" ] && [ -w "$TB_LOG_DIR" ]; }; }; then
        tee=(sudo -n tee -a "$TB_LOG")
    fi
    exec > >("${tee[@]}") 2>&1
    trap 'tb__on_err $? $LINENO "$BASH_COMMAND"' ERR
    trap tb__on_exit EXIT
    log "start: user=$(id -un) host=$(hostname -s) cmd=$0 $*"
    tb_load_config
}

# tb_require_root "$@": re-run the calling script under sudo, keeping overrides.
tb_require_root() {
    [ "$(id -u)" -eq 0 ] && return 0
    local v envs=()
    for v in $TB_OVERRIDABLE; do
        [ -n "${!v:-}" ] && envs+=("$v=${!v}")
    done
    exec sudo -n env "${envs[@]}" "$0" "$@"
}

# tb_kv FILE KEY: print the value of KEY=VALUE in FILE without sourcing it
# (upstream's parameters file is generated from user input).
tb_kv() {
    [ -r "$1" ] || return 0
    sed -n "s/^$2=//p" "$1" | tail -n 1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/"
}

# tb_param KEY [DEFAULT]: a profile parameter, as upstream recorded it in
# /local/setup/parameters (names upper-cased, booleans as 1/0).
tb_param() {
    local v
    v=$(tb_kv "$TB_SETUP_DIR/parameters" "$1")
    printf '%s\n' "${v:-${2-}}"
}

tb_load_config() {
    local v val
    for v in $TB_OVERRIDABLE; do
        if [ -z "${!v:-}" ]; then
            val=$(tb_kv "$TB_CONF" "$v")
            [ -n "$val" ] && printf -v "$v" '%s' "$val"
        fi
    done
    # Upstream's own names: the head runs kubespray, the LAN carries the cluster.
    TB_HEAD=${TB_HEAD:-$(tb_param HEAD node-0)}
    TB_LAN=${TB_LAN:-$(tb_param DATALAN datalan-1)}
    TB_LOADGEN=${TB_LOADGEN:-node-loadgen}
    TB_SELF=$(cut -d. -f1 /var/emulab/boot/nickname 2>/dev/null || hostname -s)
    TB_TOPOLOGY=k8s
}

tb_is_head() { [ "$TB_SELF" = "$TB_HEAD" ]; }

# Experiment nodes and their LAN addresses, from the /etc/hosts entries
# CloudLab writes for every interface ("10.10.1.2 node-1-datalan-1 ...").
tb_node_ips() {
    awk -v sfx="-$TB_LAN" '
        $1 ~ /^[0-9.]+$/ { for (i = 2; i <= NF; i++)
            if (length($i) > length(sfx) && substr($i, length($i) - length(sfx) + 1) == sfx)
                print substr($i, 1, length($i) - length(sfx)), $1 }' /etc/hosts | sort -u -V
}
tb_nodes()   { tb_node_ips | awk '{print $1}'; }
tb_node_ip() { tb_node_ips | awk -v n="$1" '$1 == n {print $2}'; }

# This node's experiment-LAN address, interface and subnet.
tb_lan_ip() {
    local ip
    ip=$(tb_node_ip "$TB_SELF")
    [ -n "$ip" ] || die "no /etc/hosts entry for $TB_SELF-$TB_LAN; is this node on LAN $TB_LAN?"
    printf '%s\n' "$ip"
}
tb_lan_iface() {
    local ip ifc
    ip=$(tb_lan_ip)
    ifc=$(ip -o -4 addr show | awk -v ip="$ip" '{split($4, a, "/"); if (a[1] == ip) print $2}')
    [ -n "$ifc" ] || die "no interface holds this node's LAN address $ip"
    printf '%s\n' "$ifc"
}
tb_lan_cidr() {
    local cidr
    cidr=$(ip -o -4 route show dev "$(tb_lan_iface)" scope link proto kernel | awk '{print $1; exit}')
    [ -n "$cidr" ] || die "no connected route on the LAN interface"
    printf '%s\n' "$cidr"
}

# tb_in_cidr IP CIDR: true if IPv4 address IP lies inside CIDR.
tb_in_cidr() {
    local ip=$1 net=${2%/*} bits=${2#*/} a b c d
    IFS=. read -r a b c d <<<"$ip";  local x=$(( (a << 24) | (b << 16) | (c << 8) | d ))
    IFS=. read -r a b c d <<<"$net"; local y=$(( (a << 24) | (b << 16) | (c << 8) | d ))
    local mask=$(( bits == 0 ? 0 : (0xffffffff << (32 - bits)) & 0xffffffff ))
    [ $(( x & mask )) -eq $(( y & mask )) ]
}

# The experiment creator: upstream runs everything as this user.
tb_swapper() { geni-get user_urn | cut -f4 -d+; }

# tb_q ARGS...: quote ARGS for a remote shell.
tb_q() { printf '%q ' "$@"; }

# tb_on NODE CMD: run the shell command string CMD on NODE (here if NODE is
# this node).  Uses the invoking user's ssh setup; upstream gives the
# experiment creator passwordless ssh to every node.
tb_on() {
    if [ "$1" = "$TB_SELF" ]; then
        bash -c "$2"
    else
        ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20 \
            -o ServerAliveInterval=30 -o LogLevel=ERROR "$1" "$2"
    fi
}

# tb_on_nodes CMD NODE...: run CMD on every NODE in parallel, prefixing output
# with the node name.  Returns non-zero, naming the nodes, if it failed anywhere.
tb_on_nodes() {
    local cmd=$1 node i=0 pids=() failed=()
    shift
    for node in "$@"; do
        ( tb_on "$node" "$cmd" 2>&1 | sed -u "s/^/[$node] /" ) &
        pids+=($!)
    done
    for node in "$@"; do
        wait "${pids[$i]}" || failed+=("$node")
        i=$((i + 1))
    done
    [ ${#failed[@]} -eq 0 ] || { log "failed on: ${failed[*]}" >&2; return 1; }
}

# Package installation that waits out unattended-upgrades instead of failing.
tb_apt() {
    DEBIAN_FRONTEND=noninteractive apt-get -q -o DPkg::Lock::Timeout=900 \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"
}
tb_apt_install() {
    local try
    if [ -z "${TB__APT_UPDATED:-}" ]; then
        for try in $(seq 1 30); do
            tb_apt update && break
            [ "$try" -lt 30 ] || die "apt-get update kept failing"
            warn "apt-get update failed (attempt $try); retrying in 20s"
            sleep 20
        done
        TB__APT_UPDATED=1
    fi
    tb_apt install -y --no-install-recommends "$@"
}

# tb_check_mydata: the blockstore must be mounted at /mydata.
tb_check_mydata() {
    local src
    src=$(findmnt -rn -o SOURCE -M "$TB_DATA" 2>/dev/null) \
        || die "$TB_DATA is not a mount point; the profile puts a local blockstore there on every node"
    case $src in
        /dev/*) ;;
        *) die "$TB_DATA is mounted from '$src', not from a block device" ;;
    esac
}

# tb_same_fs PATH: true if PATH lives on the /mydata filesystem.
tb_same_fs() {
    [ -e "$1" ] && [ "$(stat -c %d "$1")" = "$(stat -c %d "$TB_DATA")" ]
}

# tb_bind SRC DST: persistently bind-mount SRC (under /mydata) onto DST.
# Refuses to hide existing data in DST.
tb_bind() {
    local src=$1 dst=$2 line
    line="$src $dst none bind,x-systemd.requires-mounts-for=$TB_DATA 0 0"
    install -d "$src"
    if findmnt -rn -M "$dst" >/dev/null 2>&1; then
        if ! { [ "$(findmnt -rn -o FSROOT -M "$dst")" = "${src#"$TB_DATA"}" ] && tb_same_fs "$dst"; }; then
            die "$dst is already a mount point, but not a bind of $src"
        fi
        return 0
    fi
    if [ -d "$dst" ] && [ -n "$(ls -A "$dst")" ]; then
        die "$dst already has content; refusing to hide it under a bind mount of $src"
    fi
    install -d "$dst"
    if ! grep -qxF "$line" /etc/fstab; then
        [ -e /etc/fstab.testbed-orig ] || cp -p /etc/fstab /etc/fstab.testbed-orig
        printf '# added by testbed (%s)\n%s\n' "$(basename "$0")" "$line" >> /etc/fstab
        systemctl daemon-reload
    fi
    mount "$dst"
    log "bound $src on $dst"
}
