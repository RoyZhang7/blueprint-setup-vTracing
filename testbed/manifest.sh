#!/bin/bash
#
# manifest.sh: write one JSON file per run recording what the run's latency
# can depend on: per node the kernel, hardware type, CPU, experiment NIC
# (driver, coalescing, IRQ affinity), CPU frequency and idle state,
# irqbalance and the tuning switches (requested and in effect); for the
# cluster the Kubernetes version, network plugin and kube-proxy mode; the
# profile and upstream commits and parameters; and the digests of the images
# the workload is running.  Fails without writing anything if a fact cannot
# be collected.
#
#   manifest.sh [--run-id ID] [--namespace NS] [--out FILE] [--force]
#       default output /mydata/runs/ID/manifest.json; ID defaults to the UTC time
#   manifest.sh --node-facts     this node's facts as JSON (root; used by the above)
#
set -Eeuo pipefail
# shellcheck source=lib/common.sh
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"
# shellcheck source=lib/k8s.sh
. "$TB_LIB/k8s.sh"

PKGS="clang llvm libbpf-dev bpftrace linux-tools-$(uname -r) linux-headers-$(uname -r) tcpdump ethtool"

first_line() { "$@" 2>&1 | head -n 1; }

node_facts() {
    local ifc ip cidr bus cpus irqs pkgs states coal adaptive tuning governors f irq
    ifc=$(tb_lan_iface)
    ip=$(tb_lan_ip)
    cidr=$(tb_lan_cidr)
    bus=$(ethtool -i "$ifc" | awk '/^bus-info:/ {print $2}')

    coal=$(ethtool -c "$ifc" | jq -R -n '[inputs | capture("^(?<key>[a-z-]+):\\s+(?<value>\\S+)$")?] | from_entries')
    adaptive=$(ethtool -c "$ifc" | sed -n 's/^Adaptive RX: *\([^ ]*\) *TX: *\([^ ]*\).*/{"rx":"\1","tx":"\2"}/p')
    irqs=$(for f in "/sys/class/net/$ifc/device/msi_irqs"/*; do
               [ -e "$f" ] || continue
               irq=${f##*/}
               printf '{"irq":%s,"affinity":"%s","effective":"%s"}\n' "$irq" \
                   "$(cat "/proc/irq/$irq/smp_affinity_list" 2>/dev/null)" \
                   "$(cat "/proc/irq/$irq/effective_affinity_list" 2>/dev/null)"
           done | jq -s 'sort_by(.irq)')

    governors=null
    if [ -r /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor ]; then
        governors=$(cat /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_governor | jq -R -n '[inputs] | group_by(.) | map({(.[0]): length}) | add')
    fi
    states=$(for st in /sys/devices/system/cpu/cpu0/cpuidle/state[0-9]*; do
                 [ -e "$st" ] || continue
                 i=${st##*state}
                 off=$(cat /sys/devices/system/cpu/cpu[0-9]*/cpuidle/state"$i"/disable | grep -c 1 || true)
                 printf '{"index":%s,"name":"%s","latency_us":%s,"disabled_on_cpus":%s}\n' \
                     "$i" "$(cat "$st/name")" "$(cat "$st/latency")" "$off"
             done | jq -s .)

    tuning=$(if [ -r "$TB_STATE_DIR/tuning.env" ]; then
                 grep -v '^#' "$TB_STATE_DIR/tuning.env" | jq -R -n '[inputs | capture("^(?<key>[A-Z_]+)=(?<value>.*)$")?] | from_entries'
             else
                 echo null
             fi)

    pkgs=$(for p in $PKGS; do
               printf '%s\t%s\n' "$p" "$(dpkg-query -W -f '${Version}' "$p" 2>/dev/null || echo missing)"
           done | jq -R -n '[inputs | split("\t") | {(.[0]): .[1]}] | add')

    cpus=$(lscpu -J | jq '[.lscpu[] | {(.field | rtrimstr(":")): .data}] | add')

    # shellcheck source=/dev/null
    . /etc/os-release
    jq -n \
        --arg name "$TB_SELF" \
        --arg hwtype "$(cat /var/emulab/boot/nodetype 2>/dev/null)" \
        --arg pnode "$(cat /var/emulab/boot/nodeid 2>/dev/null)" \
        --arg os "$PRETTY_NAME" \
        --arg kernel "$(uname -r)" --arg kbuild "$(uname -v)" --arg cmdline "$(cat /proc/cmdline)" \
        --argjson cpu "$cpus" \
        --arg microcode "$(awk -F': ' '/^microcode/ {print $2; exit}' /proc/cpuinfo)" \
        --arg smt "$(cat /sys/devices/system/cpu/smt/control 2>/dev/null || echo unknown)" \
        --arg thp "$(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null)" \
        --arg ifc "$ifc" --arg ip "$ip" --arg cidr "$cidr" --arg bus "$bus" \
        --arg driver "$(ethtool -i "$ifc" | awk '/^driver:/ {print $2}')" \
        --arg dversion "$(ethtool -i "$ifc" | awk '/^version:/ {print $2}')" \
        --arg firmware "$(ethtool -i "$ifc" | sed -n 's/^firmware-version: //p')" \
        --arg speed "$(cat "/sys/class/net/$ifc/speed" 2>/dev/null)" \
        --arg mtu "$(cat "/sys/class/net/$ifc/mtu")" \
        --argjson coalescing "$coal" --argjson adaptive "${adaptive:-null}" --argjson irqs "$irqs" \
        --arg channels "$(ethtool -l "$ifc" 2>/dev/null | awk '/^Current/ {c=1} c && /^Combined:/ {print $2; exit}')" \
        --arg freqdriver "$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver 2>/dev/null)" \
        --argjson governors "$governors" \
        --arg idledriver "$(cat /sys/devices/system/cpu/cpuidle/current_driver 2>/dev/null || echo none)" \
        --arg idlegov "$(cat /sys/devices/system/cpu/cpuidle/current_governor_ro 2>/dev/null)" \
        --argjson states "$states" \
        --arg irqbalance "$(systemctl is-active irqbalance 2>/dev/null || true)" \
        --argjson tuning "$tuning" \
        --arg bootid "$(cat /proc/sys/kernel/random/boot_id)" \
        --argjson packages "$pkgs" \
        --arg go "$(first_line /usr/local/go/bin/go version)" \
        --arg containerd "$(first_line containerd --version)" \
        --arg runc "$(first_line runc --version)" \
        --arg kubelet "$(first_line kubelet --version)" \
        --arg bpftool "$(first_line bpftool version)" \
        --arg mydata "$(findmnt -rn -o SOURCE,SIZE -M "$TB_DATA" 2>/dev/null)" \
        --arg ctdroot "$(containerd config dump 2>/dev/null | sed -n 's/^root = "\(.*\)"$/\1/p')" \
        '{name: $name, hardware_type: $hwtype, physical_node: $pnode, os: $os,
          kernel: {release: $kernel, build: $kbuild, cmdline: $cmdline},
          cpu: {model: $cpu["Model name"], cpus: $cpu["CPU(s)"], sockets: $cpu["Socket(s)"],
                cores_per_socket: $cpu["Core(s) per socket"], threads_per_core: $cpu["Thread(s) per core"],
                numa_nodes: $cpu["NUMA node(s)"], microcode: $microcode, smt: $smt, lscpu: $cpu},
          transparent_hugepage: $thp,
          experiment_interface: {name: $ifc, ip: $ip, subnet: $cidr, pci: $bus, driver: $driver,
                driver_version: $dversion, firmware: $firmware, speed_mbps: $speed, mtu: $mtu,
                channels: $channels, adaptive_coalescing: $adaptive, coalescing: $coalescing, irqs: $irqs},
          cpufreq: {driver: (if $freqdriver == "" then null else $freqdriver end), governors: $governors},
          cpuidle: {driver: $idledriver, governor: $idlegov, states: $states},
          irqbalance: $irqbalance,
          tuning_requested: (if $tuning == null then null
                             else $tuning + {stale: ($tuning.BOOT_ID != $bootid)} end),
          software: {packages: $packages, go: $go, containerd: $containerd, runc: $runc,
                     kubelet: $kubelet, bpftool: $bpftool},
          storage: {mydata: $mydata, containerd_root: $ctdroot}}'
}

if [ "${1:-}" = --node-facts ]; then
    tb_require_root "$@"
    tb_load_config      # no tb_init: stdout must be nothing but the JSON
    node_facts
    exit 0
fi

run_id=$(date -u +%Y%m%dT%H%M%SZ) out='' ns='' force=0
while [ $# -gt 0 ]; do
    case $1 in
        --run-id) run_id=${2:?}; shift ;;
        --out) out=${2:?}; shift ;;
        --namespace) ns=${2:?}; shift ;;
        --force) force=1 ;;
        -h|--help) awk 'NR > 2 && /^#/ {sub(/^# ?/, ""); print; next} NR > 2 {exit}' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done
[[ $run_id =~ ^[A-Za-z0-9._-]+$ ]] || { echo "bad --run-id '$run_id'" >&2; exit 2; }

tb_init manifest --run-id "$run_id"
tb_is_head || die "run manifest.sh on the head node ($TB_HEAD)"
out=${out:-$TB_RUNS/$run_id/manifest.json}
if [ -e "$out" ] && [ "$force" = 0 ]; then
    die "$out exists; one manifest per run (use a new --run-id, or --force)"
fi

tb_tmpdir
mapfile -t nodes < <(tb_nodes)
self=$(readlink -f "$0")
pids=()
for n in "${nodes[@]}"; do
    tb_on "$n" "sudo -n $(tb_q "$self") --node-facts" > "$TB_TMP/$n.json" 2> "$TB_TMP/$n.err" &
    pids+=($!)
done
# Wait for these jobs only: a bare `wait` would also wait for the logging tee.
for p in "${pids[@]}"; do
    wait "$p" || true
done
failed=() files=()
for n in "${nodes[@]}"; do
    files+=("$TB_TMP/$n.json")
    if ! jq -e .name "$TB_TMP/$n.json" >/dev/null 2>&1; then
        failed+=("$n")
        sed "s/^/[$n] /" "$TB_TMP/$n.err" >&2
    fi
done
[ ${#failed[@]} -eq 0 ] || die "could not collect facts from: ${failed[*]}"
jq -s . "${files[@]}" > "$TB_TMP/nodes.json"

git_facts() { # DIR
    local c d
    c=$(git -c safe.directory='*' -C "$1" rev-parse HEAD 2>/dev/null) || { echo null; return; }
    d=$(git -c safe.directory='*' -C "$1" status --porcelain 2>/dev/null | head -c1)
    jq -n --arg dir "$1" --arg commit "$c" --argjson dirty "$([ -n "$d" ] && echo true || echo false)" \
        --arg remote "$(git -c safe.directory='*' -C "$1" remote get-url origin 2>/dev/null || true)" \
        '{dir: $dir, commit: $commit, dirty: $dirty, remote: $remote}'
}
profile=$(git_facts "$TB_REPO")
[ "$profile" != null ] || die "$TB_REPO is not a git checkout; cannot record the profile commit"
upstream=$(jq -R -n '[inputs | capture("^(?<key>[a-z_]+): *(?<value>.*)$")?] | from_entries' < "$TB_REPO/UPSTREAM")

params=$(grep -E '^[A-Z0-9_]+=' "$TB_SETUP_DIR/parameters" | grep -Ev '^[A-Z0-9_]*(PASS|SECRET|TOKEN|KEY)[A-Z0-9_]*=' \
         | jq -R -n '[inputs | capture("^(?<key>[A-Z0-9_]+)=(?<value>.*)$") | .value |= sub("^\"(?<v>.*)\"$"; "\(.v)")] | from_entries')

knodes=$(tb_kubectl get nodes -o json | jq '[.items[] | {name: .metadata.name,
          kubelet: .status.nodeInfo.kubeletVersion, runtime: .status.nodeInfo.containerRuntimeVersion,
          internal_ip: ([.status.addresses[] | select(.type == "InternalIP") | .address][0]),
          roles: [.metadata.labels | keys[] | select(startswith("node-role.kubernetes.io/")) | ltrimstr("node-role.kubernetes.io/")],
          labels: (.metadata.labels | with_entries(select(.key | startswith("vtracing/")))),
          taints: [.spec.taints[]? | "\(.key)=\(.value // ""):\(.effect)"]}]')
server=$(tb_kubectl version -o json | jq -r .serverVersion.gitVersion)
cni=$(tb_kubectl -n kube-system get daemonsets -o json | jq '[.items[]
        | select(.metadata.name | test("^(calico-node|kube-flannel|weave-net|cilium)"))
        | {daemonset: .metadata.name, images: [.spec.template.spec.containers[].image]}]')
proxy_mode=$(tb_kubectl -n kube-system get configmap kube-proxy -o jsonpath='{.data.config\.conf}' | sed -n 's/^mode: *//p')
kubespray=$(git_facts "$TB_SETUP_DIR/kubespray")

# The workload: namespace from --namespace, else from the last deploy-workload.sh run.
deploy=null
if [ -r "$TB_DATA/workload/current/deploy.json" ]; then
    deploy=$(cat "$TB_DATA/workload/current/deploy.json")
    ns=${ns:-$(jq -r .namespace <<<"$deploy")}
fi
workload=null
if [ -n "$ns" ]; then
    # "image" is the reference in the pod spec; "image_id" is what containerd resolved and ran.
    pods=$(tb_kubectl -n "$ns" get pods -o json | jq '[.items[] | . as $p | {pod: .metadata.name, node: .spec.nodeName,
             phase: .status.phase, node_selector: .spec.nodeSelector,
             containers: [.status.containerStatuses[]? | . as $s | {name, ready, restarts: .restartCount,
                 image: ([$p.spec.containers[] | select(.name == $s.name) | .image][0]), image_id: .imageID}]}]')
    [ "$(jq length <<<"$pods")" -gt 0 ] || die "namespace $ns has no pods; deploy the workload first or pass --namespace"
    workload=$(jq -n --arg ns "$ns" --argjson pods "$pods" --argjson deploy "$deploy" \
        '{namespace: $ns, deploy: $deploy, pods: $pods,
          image_digests: ([$pods[].containers[] | {(.image): .image_id}] | add)}')
else
    warn "no workload deployed (no $TB_DATA/workload/current); the manifest records the testbed only"
fi

install -d "$(dirname "$out")"
jq -n \
    --arg run_id "$run_id" --arg created "$(date -u +%FT%TZ)" --arg by "$(id -un)" \
    --argjson profile "$profile" --argjson upstream "$upstream" --argjson params "$params" \
    --slurpfile nodes "$TB_TMP/nodes.json" \
    --arg server "$server" --argjson knodes "$knodes" \
    --arg plugin "$(tb_param KUBENETWORKPLUGIN calico)" --argjson cni "$cni" \
    --arg proxy "$proxy_mode" --argjson kubespray "$kubespray" \
    --arg kversion "$(tb_param KUBESPRAYVERSION)" --arg registry "$(tb_registry)" \
    --argjson workload "$workload" \
    '{schema: "vtracing-run-manifest/1", run_id: $run_id, created_at: $created, created_by: $by,
      topology: "k8s",
      profile: ($profile + {upstream: $upstream}), parameters: $params,
      nodes: $nodes[0],
      kubernetes: {server_version: $server, nodes: $knodes,
                   network_plugin: {parameter: $plugin, daemonsets: $cni},
                   kube_proxy_mode: $proxy, kubespray: ($kubespray + {version_parameter: $kversion}),
                   registry: $registry},
      workload: $workload}' > "$TB_TMP/manifest.json"
mv "$TB_TMP/manifest.json" "$out"
log "wrote $out"
