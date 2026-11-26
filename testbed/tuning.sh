#!/bin/bash
#
# tuning.sh: host-noise switches, each independent, each defaulting to
# "unchanged" (leave the system setting alone).  Settings are runtime only:
# a reboot restores the defaults, and manifest.sh records what is in effect.
#
#   tuning.sh [--nodes N1,N2] SWITCH...   apply on every node (or the listed ones)
#   tuning.sh --show [--nodes N1,N2]      print every switch's current state
#   tuning.sh --local SWITCH...           apply on this node only (root)
#
# Switches:
#   --governor NAME|unchanged        cpufreq governor on every CPU, e.g. performance
#   --cstate-limit N|none|unchanged  disable cpuidle states with index > N
#                                    (state0 is POLL); "none" enables them all
#   --rx-usecs N|unchanged           interrupt coalescing on the experiment NIC
#   --rx-frames N|unchanged
#   --adaptive-rx on|off|unchanged   adaptive coalescing overrides rx-usecs and
#                                    rx-frames, so it must be off to set them
#   --irqbalance on|off|unchanged    start or stop the irqbalance service
#
# The requested values are kept in /var/lib/testbed/tuning.env on each node.
#
set -Eeuo pipefail
# shellcheck source=lib/common.sh
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"

STATE=$TB_STATE_DIR/tuning.env
SWITCHES="GOVERNOR CSTATE_LIMIT RX_USECS RX_FRAMES ADAPTIVE_RX IRQBALANCE"
GOVERNOR=unchanged CSTATE_LIMIT=unchanged RX_USECS=unchanged RX_FRAMES=unchanged
ADAPTIVE_RX=unchanged IRQBALANCE=unchanged
mode=fanout targets=

usage() { awk 'NR > 2 && /^#/ {sub(/^# ?/, ""); print; next} NR > 2 {exit}' "$0"; exit "${1:-0}"; }

forward=()
while [ $# -gt 0 ]; do
    case $1 in
        --local) mode=local ;;
        --show) mode=show ;;
        --show-local) mode=show-local ;;
        --nodes) targets=${2:?}; shift ;;
        --governor) GOVERNOR=${2:?}; forward+=("$1" "$2"); shift ;;
        --cstate-limit) CSTATE_LIMIT=${2:?}; forward+=("$1" "$2"); shift ;;
        --rx-usecs) RX_USECS=${2:?}; forward+=("$1" "$2"); shift ;;
        --rx-frames) RX_FRAMES=${2:?}; forward+=("$1" "$2"); shift ;;
        --adaptive-rx) ADAPTIVE_RX=${2:?}; forward+=("$1" "$2"); shift ;;
        --irqbalance) IRQBALANCE=${2:?}; forward+=("$1" "$2"); shift ;;
        -h|--help) usage ;;
        *) echo "unknown argument: $1" >&2; usage 2 ;;
    esac
    shift
done

[[ $GOVERNOR == unchanged || $GOVERNOR =~ ^[a-z0-9_]+$ ]] || { echo "bad --governor $GOVERNOR" >&2; exit 2; }
[[ $CSTATE_LIMIT =~ ^(unchanged|none|[0-9]+)$ ]] || { echo "bad --cstate-limit $CSTATE_LIMIT" >&2; exit 2; }
[[ $RX_USECS =~ ^(unchanged|[0-9]+)$ ]] || { echo "bad --rx-usecs $RX_USECS" >&2; exit 2; }
[[ $RX_FRAMES =~ ^(unchanged|[0-9]+)$ ]] || { echo "bad --rx-frames $RX_FRAMES" >&2; exit 2; }
[[ $ADAPTIVE_RX =~ ^(unchanged|on|off)$ ]] || { echo "bad --adaptive-rx $ADAPTIVE_RX" >&2; exit 2; }
[[ $IRQBALANCE =~ ^(unchanged|on|off)$ ]] || { echo "bad --irqbalance $IRQBALANCE" >&2; exit 2; }

cpu_sysfs=/sys/devices/system/cpu

# coalesce KEY: one value from `ethtool -c` (e.g. rx-usecs, "Adaptive RX").
coalesce() { ethtool -c "$IFACE" | awk -F': *' -v k="$1" '$1 == k {split($2, a, " "); print a[1]; exit}'; }

show_local() {
    local g=n/a d s
    [ -r "$cpu_sysfs"/cpu0/cpufreq/scaling_governor ] \
        && g=$(sort "$cpu_sysfs"/cpu[0-9]*/cpufreq/scaling_governor | uniq -c | awk '{printf "%s%s(x%s)", sep, $2, $1; sep=","}')
    d=$(cat "$cpu_sysfs"/cpuidle/current_driver 2>/dev/null || echo none)
    s=$(for st in "$cpu_sysfs"/cpu0/cpuidle/state[0-9]*; do
            [ -e "$st" ] || continue
            printf '%s:%s%s ' "${st##*state}" "$(cat "$st/name")" "$([ "$(cat "$st/disable")" = 1 ] && echo '(off)')"
        done)
    echo "governor=$g cpuidle=$d states=[${s% }]"
    echo "nic=$IFACE driver=$(ethtool -i "$IFACE" | awk '/^driver:/ {print $2}') adaptive-rx=$(coalesce 'Adaptive RX') rx-usecs=$(coalesce rx-usecs) rx-frames=$(coalesce rx-frames)"
    echo "irqbalance=$(systemctl is-active irqbalance 2>/dev/null || true)"
    if [ -r "$STATE" ]; then
        echo "requested: $(grep -v '^#' "$STATE" | tr '\n' ' ')"
    else
        echo "requested: nothing (tuning.sh never applied here)"
    fi
}

apply_governor() {
    local f avail
    [ -e "$cpu_sysfs"/cpu0/cpufreq/scaling_governor ] \
        || die "--governor: $TB_SELF has no cpufreq driver; CPU frequency is not under OS control here (typically a BIOS setting)"
    avail=$(cat "$cpu_sysfs"/cpu0/cpufreq/scaling_available_governors)
    [[ " $avail " == *" $GOVERNOR "* ]] || die "--governor: '$GOVERNOR' is not available on $TB_SELF (available: $avail)"
    for f in "$cpu_sysfs"/cpu[0-9]*/cpufreq/scaling_governor; do
        echo "$GOVERNOR" > "$f"
    done
    for f in "$cpu_sysfs"/cpu[0-9]*/cpufreq/scaling_governor; do
        [ "$(cat "$f")" = "$GOVERNOR" ] || die "--governor: $f reads $(cat "$f") after writing $GOVERNOR"
    done
    log "governor $GOVERNOR on all CPUs"
}

apply_cstate_limit() {
    local st i want n=0
    if [ "$(cat "$cpu_sysfs"/cpuidle/current_driver 2>/dev/null || echo none)" = none ] \
        || [ ! -e "$cpu_sysfs"/cpu0/cpuidle/state0 ]; then
        die "--cstate-limit: $TB_SELF has no cpuidle driver; C-states are not under OS control here (typically a BIOS setting)"
    fi
    for st in "$cpu_sysfs"/cpu[0-9]*/cpuidle/state[0-9]*; do
        i=${st##*state} want=0
        [ "$CSTATE_LIMIT" != none ] && [ "$i" -gt "$CSTATE_LIMIT" ] && want=1
        echo "$want" > "$st/disable"
        [ "$(cat "$st/disable")" = "$want" ] || die "--cstate-limit: $st/disable did not take $want"
        n=$((n + want))
    done
    log "C-state limit $CSTATE_LIMIT: $n per-CPU states disabled"
}

apply_coalescing() {
    local args=() driver adaptive
    driver=$(ethtool -i "$IFACE" | awk '/^driver:/ {print $2}')
    adaptive=$ADAPTIVE_RX
    [ "$adaptive" != unchanged ] || adaptive=$(coalesce 'Adaptive RX')
    if { [ "$RX_USECS" != unchanged ] || [ "$RX_FRAMES" != unchanged ]; } && [ "$adaptive" = on ]; then
        die "$IFACE: adaptive-rx is on, so the driver would override rx-usecs/rx-frames; add --adaptive-rx off"
    fi
    # Switch adaptive-rx in a call of its own: drivers such as mlx5 reset
    # rx-usecs/rx-frames to a default profile when it changes, discarding
    # values passed in the same call.
    if [ "$ADAPTIVE_RX" != unchanged ] && [ "$(coalesce 'Adaptive RX')" != "$ADAPTIVE_RX" ]; then
        ethtool -C "$IFACE" adaptive-rx "$ADAPTIVE_RX" || die "$driver on $IFACE rejected: ethtool -C $IFACE adaptive-rx $ADAPTIVE_RX"
    fi
    [ "$RX_USECS" = unchanged ] || [ "$(coalesce rx-usecs)" = "$RX_USECS" ] || args+=(rx-usecs "$RX_USECS")
    [ "$RX_FRAMES" = unchanged ] || [ "$(coalesce rx-frames)" = "$RX_FRAMES" ] || args+=(rx-frames "$RX_FRAMES")
    if [ ${#args[@]} -gt 0 ]; then
        ethtool -C "$IFACE" "${args[@]}" || die "$driver on $IFACE rejected: ethtool -C $IFACE ${args[*]}"
    fi
    [ "$ADAPTIVE_RX" = unchanged ] || [ "$(coalesce 'Adaptive RX')" = "$ADAPTIVE_RX" ] \
        || die "$IFACE: adaptive-rx reads $(coalesce 'Adaptive RX') after setting $ADAPTIVE_RX"
    [ "$RX_USECS" = unchanged ] || [ "$(coalesce rx-usecs)" = "$RX_USECS" ] \
        || die "$IFACE: $driver set rx-usecs $(coalesce rx-usecs), not $RX_USECS"
    [ "$RX_FRAMES" = unchanged ] || [ "$(coalesce rx-frames)" = "$RX_FRAMES" ] \
        || die "$IFACE: $driver set rx-frames $(coalesce rx-frames), not $RX_FRAMES"
    log "$IFACE ($driver): adaptive-rx=$(coalesce 'Adaptive RX') rx-usecs=$(coalesce rx-usecs) rx-frames=$(coalesce rx-frames)"
}

apply_irqbalance() {
    if [ "$IRQBALANCE" = on ]; then
        systemctl start irqbalance
        systemctl is-active -q irqbalance || die "irqbalance did not start"
    else
        systemctl stop irqbalance
        ! systemctl is-active -q irqbalance || die "irqbalance did not stop"
    fi
    log "irqbalance $IRQBALANCE"
}

record_state() {
    local k v tmp
    install -d -m 0755 "$TB_STATE_DIR"
    tmp=$(mktemp "$TB_STATE_DIR/tuning.env.XXXXXX")
    {
        echo "# requested by testbed/tuning.sh; values reset at reboot"
        for k in $SWITCHES; do
            v=${!k}
            [ "$v" = unchanged ] && v=$(tb_kv "$STATE" "$k")
            # With adaptive-rx on, the driver chooses rx-usecs/rx-frames.
            if [ "$ADAPTIVE_RX" = on ] && [ "${!k}" = unchanged ] && { [ "$k" = RX_USECS ] || [ "$k" = RX_FRAMES ]; }; then
                v=unchanged
            fi
            echo "$k=${v:-unchanged}"
        done
        echo "UPDATED=$(date -u +%FT%TZ)"
        echo "BOOT_ID=$(cat /proc/sys/kernel/random/boot_id)"
    } > "$tmp"
    chmod 0644 "$tmp"
    mv "$tmp" "$STATE"
}

case $mode in
    local)
        tb_require_root --local "${forward[@]}"
        tb_init tuning --local "${forward[@]}"
        IFACE=$(tb_lan_iface)
        [ "$GOVERNOR" = unchanged ] || apply_governor
        [ "$CSTATE_LIMIT" = unchanged ] || apply_cstate_limit
        if [ "$ADAPTIVE_RX$RX_USECS$RX_FRAMES" != unchangedunchangedunchanged ]; then apply_coalescing; fi
        [ "$IRQBALANCE" = unchanged ] || apply_irqbalance
        record_state
        show_local
        ;;
    show-local)
        tb_load_config
        IFACE=$(tb_lan_iface)
        show_local
        ;;
    show|fanout)
        if [ "$mode" = show ]; then name=tuning-show; else name=tuning; fi
        tb_init "$name" "${forward[@]}"
        if [ -n "$targets" ]; then
            IFS=, read -r -a nodes <<<"$targets"
            for n in "${nodes[@]}"; do
                [ -n "$(tb_node_ip "$n")" ] || die "unknown node '$n' (nodes: $(tb_nodes | tr '\n' ' '))"
            done
        else
            mapfile -t nodes < <(tb_nodes)
        fi
        if [ "$mode" = show ]; then
            cmd="sudo -n $(tb_q "$(readlink -f "$0")") --show-local"
        else
            cmd="sudo -n $(tb_q "$(readlink -f "$0")" --local "${forward[@]}")"
        fi
        tb_on_nodes "$cmd" "${nodes[@]}" || die "tuning failed on some nodes"
        ;;
esac
