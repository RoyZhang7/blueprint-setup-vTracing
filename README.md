# vTracing testbed profile for CloudLab

A CloudLab repository-based profile for latency experiments on Go microservices
(Blueprint's SocialNetwork) running on Kubernetes, measured with eBPF programs at
pod network interfaces and scheduler tracepoints.

It is CloudLab's `k8s` profile ([johnsond/k8s-profile][upstream], which builds
the cluster with Kubespray), unmodified, plus a separate testbed stage. The
testbed stage adds:

- a load-generator node;
- a local blockstore on every node;
- the eBPF and measurement toolchain;
- host-noise switches;
- per-run manifests;
- a verifier.

Every setting that can move latency is either a parameter or a switch, and
`manifest.sh` records it for each run.

[upstream]: https://gitlab.flux.utah.edu/johnsond/k8s-profile

## What an experiment looks like

| | |
|---|---|
| Cluster nodes | `node-0` … `node-<N-1>` (`nodeCount`, default 3). As in upstream, `node-0` is the head node: it runs Kubespray and this stage. Upstream also keeps it as a tainted control-plane node. `node-1` is the second control-plane node, and `node-0..2` are the etcd members. |
| Load generator | `node-loadgen`: a Kubernetes node tainted `vtracing/role=loadgen:NoSchedule`, so no workload pod is scheduled there. Pods the add-ons had already placed there are evicted. |
| Hardware | Every node, the load generator included, is the same `nodeType` (default `r6615`). |
| Network | One experiment LAN, `datalan-1`. Node IPs, kubelet, and the CNI's tunnel endpoints are all on it, and verified to be. |
| OS / runtime | Ubuntu 22.04 (`UBUNTU22-64-STD`), containerd, Calico (VXLAN, iptables dataplane) by default, kube-proxy in ipvs mode (upstream default). |
| Storage | A local blockstore mounted at `/mydata` on every node. It holds the containerd root, kubelet data, pod logs, upstream's `/storage` (the NFS export on `node-0`), the image registry and builds, and run data (`/mydata/runs`). |
| Labels | `vtracing/node=<name>` and `vtracing/role=worker\|loadgen` on every node. |
| Tools | On every node: `clang`/`llvm` 14, `libbpf-dev`, `bpftool` and `cpupower` (from `linux-tools-$(uname -r)`), `bpftrace`, kernel headers, `tcpdump`, `ethtool`, `jq`, and Go (`goVersion`, default 1.26.4) in `/usr/local/go`. `node-0` also has `buildah` and `skopeo`. |
| Registry | Image registry on `node-0` at `https://<node-0 LAN IP>:1500`, using TLS with a testbed CA that every node trusts. |

Nothing is deployed at boot. `deploy-workload.sh` deploys the workload when you ask it to.

## Parameters

Parameters added or changed by this profile:

| Parameter | Default | Meaning |
|---|---|---|
| `nodeCount` | 3 | Kubernetes nodes for the workload. `node-loadgen` is added on top. Must be ≥ 3, because upstream assigns the control-plane role to the first two nodes and etcd to the first three, in name order, and the load generator must be neither. |
| `nodeType` | `r6615` | Hardware type of every node. Required; an empty value lets CloudLab mix types. Pick a type with `nodeCount`+1 free machines. |
| `blockstoreSize` | 0 | Size of the `/mydata` blockstore in GB. 0 means all free disk space. The data is lost when the experiment ends. |
| `goVersion` | 1.26.4 | Go release in `/usr/local/go`. The default is checked against a pinned checksum, any other version against the one go.dev publishes. Newer patches (1.26.11, 1.27.x) exist; 1.26.4 matches blueprint-setup-slobgt. |
| `containerManager` | containerd | containerd is the only choice (upstream defaults to docker). |
| `doLocalRegistry` | off | Upstream's registry needs docker; the testbed runs its own. |
| `kubeNetworkPlugin` | calico | `calico`, `flannel` or `weave`. All are non-eBPF; eBPF plugins are deliberately not offered. |

The other parameters are upstream's, with upstream's defaults: `kubesprayVersion` (release-2.25), `kubeProxyMode` (ipvs), `kubeAllWorkers` (off), `doNFS` (on), `kubeDoMetalLB` (on, with 1 public IP), and the rest. See their descriptions in the CloudLab UI. The values in effect are recorded in each run manifest.

## Instantiating

1. CloudLab clones the repository without credentials, so it must be public, and it must contain no research code, tokens or keys. Private code is fetched only at run time, by `deploy-workload.sh`.
2. In CloudLab, go to *Experiments → Create Experiment Profile*, choose *Git Repo*, and enter this repository's URL. CloudLab runs `profile.py` from the repository and clones the repository into `/local/repository` on every node.
3. Instantiate. Choose `nodeType` and `nodeCount`, and a cluster that has `nodeCount`+1 free machines of that type.
4. Wait for the experiment state to read *ready*. The startup command on every node runs, as the experiment creator:
   ```
   testbed/pre-upstream.sh  &&  setup-driver.sh (upstream)  &&  testbed/post-install.sh
   ```
   That ends with `verify.sh`, so a node whose startup command succeeded has passed it. Kubespray takes about 10 minutes, and the testbed stage about one more.

Logs are in `/local/logs`:

- upstream's: `setup.log`, and one `setup-*.sh.log` per upstream script;
- ours: `testbed-startup.log` for the startup chain, plus one `testbed-<stage>.log` per stage and script.

## Checking the testbed: `verify.sh`

Run it on `node-0`, as any user who can ssh to the other nodes. The experiment creator always can; for other users, `ssh -A` to `node-0` with your CloudLab key loaded is enough.

```
/local/repository/testbed/verify.sh
```

It prints one `PASS`/`FAIL` line per check, and if anything failed it exits 1 with a summary of every failure. Per node, it checks:

- the kernel is ≥ 5.15;
- `/sys/kernel/btf/vmlinux` exists;
- `bpftool prog list` runs;
- cgroup v2 is mounted on `/sys/fs/cgroup`;
- `/mydata` is a mounted block device;
- containerd's root, `/var/lib/kubelet` and `/var/log/pods` live on `/mydata`;
- the OS is Ubuntu 22.04.

For the cluster, it checks:

- every experiment node is a Kubernetes node and `Ready`, and there are no others;
- every node's InternalIP is on the experiment LAN;
- for Calico and Flannel, every node's tunnel endpoint is on the LAN too;
- every node runs containerd;
- every node carries `vtracing/node=<name>`;
- the load generator is tainted;
- no eBPF-based network plugin or dataplane is active.

`verify.sh --local` runs only the per-node checks, on the node you are on, as root.

## Host-noise switches: `tuning.sh`

Every switch defaults to `unchanged`, which leaves the system setting alone. They are independent of each other and apply to every node unless you pass `--nodes`:

```
testbed/tuning.sh --show                          # current state of every switch on every node
testbed/tuning.sh --governor performance          # cpufreq governor on all CPUs
testbed/tuning.sh --cstate-limit 1                # disable cpuidle states deeper than state1 (state0 = POLL); "none" re-enables all
testbed/tuning.sh --adaptive-rx off --rx-usecs 0 --rx-frames 1   # interrupt coalescing on the experiment NIC
testbed/tuning.sh --irqbalance off --nodes node-1,node-2
```

- Every applied value is read back. If the hardware rejects a value or adjusts it, the script fails loudly instead of reporting a setting that is not in effect.
- `rx-usecs`/`rx-frames` are refused while adaptive coalescing is on, because the driver would override them. Pass `--adaptive-rx off`.
- The requested values are kept in `/var/lib/testbed/tuning.env` on each node, and `manifest.sh` records them next to the observed state.
- Settings are runtime only; a reboot restores the defaults. The manifest marks requests made before the last boot as `stale`.

## Deploying the workload: `deploy-workload.sh`

Run it on `node-0`:

```
testbed/deploy-workload.sh                                  # RoyZhang7/blueprint@main, examples/dsb_sn/wiring, spec "kubernetes"
testbed/deploy-workload.sh --repo https://github.com/ORG/PRIVATE.git --ref my-branch \
    --token-file ~/gh-token --placement placement.txt --fresh
```

It works in these steps:

1. **Fetch.** It clones the repository at run time. For a private repository, pass a credential as a file: `--token-file` (an HTTPS token) or `--ssh-key`. The token reaches git only through an askpass helper. It never appears on a command line or in `.git/config`, and is not recorded anywhere.
2. **Compile.** It runs `go run main.go -w SPEC -o OUT -registry=REGISTRY/blueprint` in `--app`, using Blueprint's Kubernetes plugin.
3. **Images.** It builds every generated image with buildah, or with `--images pull --pull-from PREFIX` copies prebuilt images. It pushes them to the `node-0` registry. Third-party images (databases, caches) are mirrored too, so nodes pull everything over the LAN.
4. **Apply.** It rewrites every image reference to `registry/...@sha256:<digest>`, adds `nodeSelector: {vtracing/node: ...}` for each line `<deployment> <node>` of `--placement`, and applies everything to `--namespace` (default `socialnetwork`). It then waits for every Deployment to roll out.
5. **Record.** It writes `/mydata/workload/<run-id>/deploy.json` (repository, commit, spec, images and digests, placement) and points `/mydata/workload/current` at it.

## Recording a run: `manifest.sh`

```
testbed/manifest.sh --run-id exp42           # writes /mydata/runs/exp42/manifest.json (refuses to overwrite)
```

The manifest is one JSON file per run. Per node it records:

- hardware type and physical node;
- kernel release, build and command line;
- CPU model and topology, microcode, SMT, and transparent hugepages;
- the experiment interface: name, driver and version, firmware, speed, MTU, channels, full coalescing settings, and IRQ affinities;
- cpufreq driver and governors;
- cpuidle driver and per-state disable counts;
- irqbalance;
- tuning switches, as requested and as observed;
- tool versions.

For the cluster it records:

- the Kubernetes version, plus kubelet and runtime versions per node;
- node roles, labels and taints;
- the network plugin, both the parameter and the images actually running;
- the kube-proxy mode;
- the Kubespray commit.

It also records:

- the profile commit, and whether the checkout was dirty;
- the upstream commit;
- every profile parameter, without upstream's admin password;
- the workload's pods, and the image digest of every container (`workload.image_digests`).

If a fact cannot be collected, `manifest.sh` fails without writing anything.

## How the stage hooks into upstream

Upstream's files are vendored unmodified at the repository root; `UPSTREAM` records the commit and `UPSTREAM.sha256` the checksums. Only `profile.py` is changed, and every change is marked `testbed:`.

Upstream's setup runs on every node at every boot, as the experiment creator, through `setup-driver.sh`:

- **All nodes:** `setup-ssh.sh` (one key pair for every node) and `setup-disk-space.sh`.
- **`node-0`:** `setup-nfs-server.sh`, `setup-nginx.sh`, `setup-ssl.sh`, `setup-kubespray.sh` (inventory, then `ansible-playbook cluster.yml`), `setup-kubernetes-extra.sh` and `setup-end.sh`.
- **Other nodes:** `setup-nfs-client.sh`.

Each script skips itself once its `/local/setup/*-done` marker exists. Parameters reach the scripts through `/local/setup/parameters`, which upstream generates from the manifest. Kubespray is told to use the LAN IP for every node, Calico to autodetect the interface that reaches `node-0`'s LAN address, and Flannel to use the LAN regex.

The testbed hooks in through the startup command in `profile.py`. It is the only place where upstream's sequencing is visible, and changing it leaves every upstream script untouched:

- **`testbed/pre-upstream.sh` (every node, before upstream).** This is needed because of the blockstore. CloudLab builds a local blockstore as an LV in an LVM volume group named `emulab`. When that VG exists, upstream's `setup-disk-space.sh` takes a branch that never sets `VGTOTAL`: its `lvcreate` fails, yet it still appends `/dev/emulab/k8s /storage ext4 defaults 0 0` to `/etc/fstab`. That device does not exist at the next boot. So the pre-step:
  - creates upstream's own done-marker for that script, so it never runs;
  - bind-mounts `/mydata/{containerd,kubelet,pod-logs,storage}` onto `/var/lib/containerd`, `/var/lib/kubelet`, `/var/log/pods` and `/storage`, before Kubespray installs anything.
- **`testbed/post-install.sh` (after upstream).** On `node-0` it drives every node over ssh, as upstream drives Kubespray. Workers would otherwise start apt while Kubespray is still installing them. It runs:
  1. the host stages on all nodes in parallel (`stages/host/`: packages, Go);
  2. the Kubernetes stages in order (`stages/k8s/`: registry, registry trust, labels and taint);
  3. `verify.sh`.

  On the other nodes it returns at once.
- **Registry trust.** Kubespray configures containerd with the legacy `registry.mirrors` table, so containerd ignores `certs.d` and there is no place to mark a plain-HTTP registry without editing Kubespray's `config.toml`. The registry therefore serves TLS, and its CA goes into each node's system trust store. Each node's containerd is restarted once to load it. containerd runs with `KillMode=process`, so running containers are kept.

Every stage is idempotent: rerunning `post-install.sh`, or rebooting, changes nothing that is already in place.

## Layout

```
profile.py                  upstream's profile + "testbed:" changes (topology, blockstore, parameters, startup chain)
setup-*.sh, *.py            upstream, unmodified (UPSTREAM, UPSTREAM.sha256)
testbed/
  pre-upstream.sh           every node, before upstream: skip its disk stage, bind data dirs onto /mydata
  post-install.sh           after upstream: host stages everywhere, then topology stages, then verify
  verify.sh tuning.sh manifest.sh deploy-workload.sh
  lib/common.sh             logging, failure traps, config, nodes and LAN, fan-out, bind mounts (topology-independent)
  lib/k8s.sh                Kubernetes names: labels, taint, registry, kubectl
  stages/run-host.sh        runs stages/host/NN-*.sh in order on one node
  stages/host/              10-packages.sh 20-go.sh                               (every node; any topology)
  stages/k8s/               10-registry.sh 20-registry-trust.sh 30-node-labels.sh (head; Kubernetes topology)
tools/validate.sh           shellcheck, upstream checksums, RSpec generation with geni-lib
```

### Adding a second, non-Kubernetes topology

The topology-independent parts are already separate:

- `lib/common.sh` (nodes, LAN, logging, fan-out);
- `stages/host/` (packages, Go);
- `pre-upstream.sh` (storage);
- the host half of `verify.sh` and `manifest.sh` (`--local` / `--node-facts`).

To add a topology:

1. In `profile.py`, select it with a parameter. For example, skip upstream's `setup-driver.sh` for it.
2. Set `TB_TOPOLOGY` from that parameter in `tb_load_config`.
3. Add `stages/<topology>/` and a branch in `post-install.sh` for its preconditions.
4. Give `verify.sh`'s and `manifest.sh`'s cluster halves a case for it.

Kubernetes-only code lives in `lib/k8s.sh` and `stages/k8s/`.

## Known limits

- **Tuning on BIOS-controlled hosts.** On machines whose BIOS owns P- and C-states (the Clemson `r6615`, for one) there is no cpufreq or cpuidle driver. `--governor` and `--cstate-limit` then fail with that explanation, and the manifest records them as unavailable. Coalescing and irqbalance still work.
- **mlx5 coalescing.** mlx5 resets coalescing to its default profile whenever adaptive-rx changes. `tuning.sh` therefore switches adaptive-rx first and verifies the values it reads back.
- **No SocialNetwork Kubernetes spec yet.** `RoyZhang7/blueprint@main` has only a `docker` wiring spec for `examples/dsb_sn`, so the default `deploy-workload.sh` run stops with "compiling spec 'kubernetes' failed" and lists the specs that exist. Deploying SocialNetwork on Kubernetes needs a `kubernetes` spec for dsb_sn, like `examples/leaf/wiring/specs/kubernetes.go`, which `deploy-workload.sh --app examples/leaf/wiring` deploys. Blueprint's Kubernetes plugin sets no CPU requests and uses one replica per service.
- **Floating image tags.** Blueprint's generated Dockerfiles and plugins use floating tags: `golang:1.25-bookworm`, distroless, `busybox`, and `mongo` with no tag. A rebuild on another day can therefore produce different images. The digests that actually ran are in the deploy record and the run manifest; keep the registry contents (`/mydata/registry`) if you need the exact images again.
- **Reboots.** Tuning switches are runtime only. Upstream also re-runs `setup-end.sh` at every boot, which emails the experiment creator.
- **Packages for the image's kernel.** `linux-tools-$(uname -r)` and `linux-headers-$(uname -r)` must still be in the Ubuntu archive for the image's kernel; otherwise the packages stage fails and names them. jammy's `libbpf-dev` is 0.5 and `bpftrace` 0.14. Vendor newer versions if your tools need them.
- **Fan-out SSH.** The scripts that fan out to every node need passwordless ssh to them. The experiment creator has it; other users can `ssh -A`.
- **NFS and the LAN.** Upstream's NFS (`doNFS`, on by default) makes `nfs-client` the default StorageClass, served from `node-0` over the experiment LAN. A workload that claims PVCs puts NFS traffic on the measured network. Blueprint's Kubernetes plugin does not.
- **Weave.** For Weave, `verify.sh` checks node IPs but has no per-node tunnel address to check.
- **Registry CA.** The registry CA and key live in `/etc/testbed/registry` on `node-0`. The CA is trusted system-wide on every node of the experiment.

## Validation

`tools/validate.sh` runs on a Linux host, for example a CloudLab node. It runs:

- `bash -n` and shellcheck on every testbed script;
- shellcheck on upstream's scripts, reported but not fixed;
- a check that the vendored files still match `UPSTREAM.sha256`;
- RSpec generation from `profile.py` with CloudLab's geni-lib, covering the defaults and a set of invalid parameters.
