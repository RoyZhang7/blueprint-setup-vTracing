#!/bin/bash
#
# deploy-workload.sh: fetch a Blueprint application at run time, compile a
# Kubernetes wiring spec, build (or copy) its images into the registry on the
# head node, and apply the manifests with every image pinned by digest.
# Nothing is deployed at boot; run this on the head node when you need it.
#
#   deploy-workload.sh [options]
#
#   --repo URL           Blueprint repository (default https://github.com/RoyZhang7/blueprint.git)
#   --ref REF            branch, tag or commit (default main)
#   --token-file FILE    file holding an HTTPS access token, for a private repository
#   --ssh-key FILE       SSH private key, for a private repository with an ssh URL
#   --app DIR            wiring directory in the repository (default examples/dsb_sn/wiring)
#   --spec NAME          wiring spec to compile (default kubernetes)
#   --wiring-arg ARG     extra argument for `go run main.go`, repeatable; default
#                        -registry=REGISTRY, which Blueprint's kubernetes specs take
#   --images build|pull  build every image from the compiled output (default), or
#   --pull-from PREFIX     copy prebuilt PREFIX/<image>:<tag> instead
#   --tag TAG            tag of the pushed images (default: short commit)
#   --namespace NS       Kubernetes namespace (default socialnetwork)
#   --placement FILE     lines "<deployment> <node>": nodeSelector vtracing/node=<node>
#   --fresh              delete the namespace first
#   --jobs N             parallel image builds (default 4)
#   --run-id ID          work directory /mydata/workload/ID (default: UTC time)
#
# Third-party images the manifests use (databases, caches) are mirrored into
# the registry too, so nodes pull everything over the experiment LAN and the
# run manifest can record exactly what ran.
#
set -Eeuo pipefail
# shellcheck source=lib/common.sh
. "$(dirname "$(readlink -f "$0")")/lib/common.sh"
# shellcheck source=lib/k8s.sh
. "$TB_LIB/k8s.sh"

repo=https://github.com/RoyZhang7/blueprint.git ref=main token_file='' ssh_key=''
app=examples/dsb_sn/wiring spec=kubernetes images=build pull_from='' tag=''
ns=socialnetwork placement='' fresh=0 jobs=4 run_id=$(date -u +%Y%m%dT%H%M%SZ)
wiring_args=() custom_wiring=0

usage() { awk 'NR > 2 && /^#/ {sub(/^# ?/, ""); print; next} NR > 2 {exit}' "$0"; exit "${1:-0}"; }
while [ $# -gt 0 ]; do
    case $1 in
        --repo) repo=${2:?}; shift ;;
        --ref) ref=${2:?}; shift ;;
        --token-file) token_file=${2:?}; shift ;;
        --ssh-key) ssh_key=${2:?}; shift ;;
        --app) app=${2:?}; shift ;;
        --spec) spec=${2:?}; shift ;;
        --wiring-arg) wiring_args+=("${2:?}"); custom_wiring=1; shift ;;
        --images) images=${2:?}; shift ;;
        --pull-from) pull_from=${2:?}; shift ;;
        --tag) tag=${2:?}; shift ;;
        --namespace) ns=${2:?}; shift ;;
        --placement) placement=${2:?}; shift ;;
        --fresh) fresh=1 ;;
        --jobs) jobs=${2:?}; shift ;;
        --run-id) run_id=${2:?}; shift ;;
        -h|--help) usage ;;
        *) echo "unknown argument: $1" >&2; usage 2 ;;
    esac
    shift
done
case $images in
    build) ;;
    pull) [ -n "$pull_from" ] || { echo "--images pull needs --pull-from PREFIX" >&2; exit 2; } ;;
    *) echo "--images must be build or pull" >&2; exit 2 ;;
esac
[[ $run_id =~ ^[A-Za-z0-9._-]+$ ]] || { echo "bad --run-id '$run_id'" >&2; exit 2; }
[[ $ns =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || { echo "bad --namespace '$ns'" >&2; exit 2; }
[[ $jobs =~ ^[1-9][0-9]*$ ]] || { echo "bad --jobs '$jobs'" >&2; exit 2; }
for f in "$token_file" "$ssh_key" "$placement"; do
    [ -z "$f" ] || [ -r "$f" ] || { echo "cannot read $f" >&2; exit 2; }
done

# Log the request, but never a credential (only whether one was given).
tb_init deploy-workload --repo "$repo" --ref "$ref" --app "$app" --spec "$spec" --images "$images" \
    --namespace "$ns" --run-id "$run_id" ${token_file:+--token-file <given>} ${ssh_key:+--ssh-key <given>}
tb_is_head || die "run deploy-workload.sh on the head node ($TB_HEAD): it hosts the registry"
for t in git buildah skopeo jq kubectl /usr/local/go/bin/go; do
    command -v "$t" >/dev/null || die "$t is missing; did post-install.sh finish?"
done
reg=$(tb_registry)
curl -fsS -o /dev/null "https://$reg/v2/" || die "registry https://$reg is not answering"

work=$TB_DATA/workload/$run_id
[ ! -e "$work" ] || die "$work already exists; pick another --run-id"
sudo -n install -d -o "$(id -u)" -g "$(id -g)" "$TB_DATA/workload" "$work"
mkdir -p "$work/build" "$work/digests"     # Blueprint creates $work/out itself
tb_tmpdir

# 1. Fetch.  A token reaches git through GIT_ASKPASS, so it is never on a
#    command line, in the environment, or in .git/config.
export GIT_TERMINAL_PROMPT=0
credential=none
if [ -n "$token_file" ]; then
    credential=token-file
    TB_GIT_TOKEN_FILE=$(readlink -f "$token_file")
    export TB_GIT_TOKEN_FILE
    # shellcheck disable=SC2016  # expanded when git runs the helper
    printf '#!/bin/sh\ncase "$1" in Username*) echo x-access-token ;; *) cat "$TB_GIT_TOKEN_FILE" ;; esac\n' > "$TB_TMP/askpass"
    chmod 0700 "$TB_TMP/askpass"
    export GIT_ASKPASS=$TB_TMP/askpass
fi
if [ -n "$ssh_key" ]; then
    credential=ssh-key
    GIT_SSH_COMMAND="ssh -i $(printf '%q' "$(readlink -f "$ssh_key")") -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new"
    export GIT_SSH_COMMAND
fi
log "fetching $repo at $ref"
if ! git clone -q --filter=blob:none --no-checkout "$repo" "$work/src"; then
    if [ "$credential" = none ]; then
        die "cannot clone $repo (private? pass --token-file or --ssh-key)"
    fi
    die "cannot clone $repo with the given $credential (does it grant read access to this repository?)"
fi
git -C "$work/src" checkout -q --detach "$ref" 2>/dev/null \
    || git -C "$work/src" checkout -q --detach "origin/$ref" || die "no ref '$ref' in $repo"
commit=$(git -C "$work/src" rev-parse HEAD)
tag=${tag:-${commit:0:12}}
log "commit $commit; image tag $tag"

# 2. Compile the wiring spec.  Go caches live on /mydata.
export PATH=/usr/local/go/bin:$PATH GOPATH=$TB_DATA/workload/go GOFLAGS=-modcacherw
export GOCACHE=$GOPATH/cache
host=$(sed -E 's#^(https://|ssh://)?([^@/]*@)?##; s#:#/#; s#\.git$##' <<<"$repo")
[ "$credential" = none ] || export GOPRIVATE=$host
[ -d "$work/src/$app" ] || die "no directory $app in $repo@$ref"
[ "$custom_wiring" = 1 ] || wiring_args=("-registry=$reg/blueprint")
log "compiling $app spec $spec: go run main.go -w $spec -o $work/out ${wiring_args[*]}"
if ! (cd "$work/src/$app" && go run main.go -w "$spec" -o "$work/out" "${wiring_args[@]}") > "$work/compile.log" 2>&1; then
    tail -n 30 "$work/compile.log"
    log "specs offered by $app:"
    (cd "$work/src/$app" && go run main.go -h 2>&1 | sed -n '/-w string/,/^  -[a-z]/p') || true
    die "compiling spec '$spec' failed (full output: $work/compile.log)"
fi
mapfile -t yamls < <(find "$work/out" -name '*.yaml' -exec grep -l '^kind:' {} + | sort)
if [ ${#yamls[@]} -eq 0 ] || ! grep -l '^kind: Deployment' "${yamls[@]}" >/dev/null; then
    die "spec '$spec' produced no Kubernetes Deployments in $work/out; is it a kubernetes spec?"
fi

# 3. One List with every object, as JSON.
for y in "${yamls[@]}"; do
    tb_kubectl create --dry-run=client -o json -f "$y"
done | jq -s '{apiVersion: "v1", kind: "List", items: [.[] | if .kind == "List" then .items[] else . end]}' > "$work/objects.json"

# 4. Images.  A container whose image is ours (its last path component, or
#    its container name, names a directory with a Dockerfile) is built or
#    copied; any other image is mirrored.  Each gets a digest-pinned reference.
declare -A dirs=()
while IFS= read -r df; do
    d=$(dirname "$df")
    dirs[$(basename "$d")]=$d
done < <(find "$work/out" -name Dockerfile)
jq -r '.items[] | select(.spec.template.spec?) | .spec.template.spec | (.initContainers // []) + .containers | .[]
        | [.name, (.image // "")] | @tsv' "$work/objects.json" | sort -u > "$work/containers.tsv"
declare -A source=()
while IFS=$'\t' read -r cname image; do
    base=${image##*/}
    base=${base%%[:@]*}
    if [ -n "$base" ] && [ -n "${dirs[$base]:-}" ]; then
        source["$cname|$image"]=build:$base
    elif [ -n "${dirs[${cname//-/_}]:-}" ]; then
        source["$cname|$image"]=build:${cname//-/_}
    elif [ -n "$image" ]; then
        source["$cname|$image"]=mirror:$image
    else
        die "container $cname has no image and no build directory"
    fi
done < "$work/containers.tsv"

# shellcheck disable=SC2024  # the build logs belong to the user's work directory
build_one() { # NAME DIR
    if [ "$images" = build ]; then
        # Host networking for RUN steps: the node's CNI config belongs to Calico.
        sudo -n buildah bud -q --layers --network host -f "$2/Dockerfile" -t "$reg/blueprint/$1:$tag" "$2" > "$work/build/$1.log" 2>&1 \
            && sudo -n buildah push --digestfile "$work/digests/$1" "$reg/blueprint/$1:$tag" >> "$work/build/$1.log" 2>&1
    else
        skopeo copy --digestfile "$work/digests/$1" "docker://$pull_from/$1:$tag" "docker://$reg/blueprint/$1:$tag" \
            > "$work/build/$1.log" 2>&1
    fi
}
names=()
for k in "${!source[@]}"; do
    [[ ${source[$k]} == build:* ]] && names+=("${source[$k]#build:}")
done
mapfile -t names < <(printf '%s\n' "${names[@]}" | sort -u)
log "$images ${#names[@]} images (${names[*]}), $jobs at a time"
running=0 failed=()
declare -A pids=()
for n in "${names[@]}"; do
    build_one "$n" "${dirs[$n]}" &
    pids[$n]=$!
    running=$((running + 1))
    if [ "$running" -ge "$jobs" ]; then wait -n || true; running=$((running - 1)); fi
done
for n in "${names[@]}"; do
    wait "${pids[$n]}" 2>/dev/null || true
    [ -s "$work/digests/$n" ] || failed+=("$n")
done
for n in "${failed[@]}"; do
    tail -n 20 "$work/build/$n.log" | sed "s/^/[$n] /" >&2
done
[ ${#failed[@]} -eq 0 ] || die "images failed: ${failed[*]} (logs in $work/build)"

declare -A newref=()
for k in "${!source[@]}"; do
    s=${source[$k]}
    if [[ $s == build:* ]]; then
        newref[$k]=$reg/blueprint/${s#build:}@$(cat "$work/digests/${s#build:}")
    else
        img=${s#mirror:}
        m=${img##*/}
        m=${m%%@*}
        [[ $m == *:* ]] || m=$m:latest
        f=$work/digests/mirror-${m//[:\/]/_}
        if [ ! -s "$f" ]; then
            log "mirroring $img"
            skopeo copy -q --digestfile "$f" "docker://$img" "docker://$reg/mirror/$m" || die "cannot mirror $img"
        fi
        newref[$k]=$reg/mirror/${m%:*}@$(cat "$f")
    fi
done
for k in "${!newref[@]}"; do
    jq -n --arg k "$k" --arg v "${newref[$k]}" '{($k): $v}'
done | jq -s 'add // {}' > "$work/images.json"

# 5. Placement.
echo '{}' > "$work/placement.json"
if [ -n "$placement" ]; then
    while read -r d node _; do
        if [ -z "$d" ] || [ "${d:0:1}" = '#' ]; then continue; fi
        tb_kubectl get node "$node" >/dev/null 2>&1 || die "placement: $node is not a Kubernetes node"
        [ "$node" != "$TB_LOADGEN" ] || die "placement: $node is the load generator; workload pods cannot run there"
        jq --arg d "$d" --arg n "$node" '. + {($d): $n}' "$work/placement.json" > "$TB_TMP/p" && mv "$TB_TMP/p" "$work/placement.json"
    done < "$placement"
fi

# 6. Render: namespace, digest-pinned images, nodeSelectors.
jq --arg ns "$ns" --arg key "$TB_LABEL_NODE" --slurpfile img "$work/images.json" --slurpfile pl "$work/placement.json" '
    def pin: .image = $img[0]["\(.name)|\(.image // "")"];
    .items |= map(
        .metadata.namespace = $ns
        | if .spec.template.spec? then
            .spec.template.spec.containers |= map(pin)
            | if .spec.template.spec.initContainers then .spec.template.spec.initContainers |= map(pin) else . end
            | if $pl[0][.metadata.name] then .spec.template.spec.nodeSelector[$key] = $pl[0][.metadata.name] else . end
          else . end)' "$work/objects.json" > "$work/rendered.json"
bad=$(jq -r --arg reg "$reg/" '.items[] | select(.spec.template.spec?) | .spec.template.spec | (.initContainers // []) + .containers
        | .[] | select((.image // "") | (startswith($reg) and contains("@sha256:")) | not) | .name' "$work/rendered.json")
[ -z "$bad" ] || die "containers left without a digest-pinned registry image: $bad"
for d in $(jq -r 'keys[]' "$work/placement.json"); do
    jq -e --arg d "$d" '.items[] | select(.kind == "Deployment" and .metadata.name == $d)' "$work/rendered.json" >/dev/null \
        || die "placement names $d, which is not a Deployment of this spec"
done

# 7. Apply and wait.
if [ "$fresh" = 1 ]; then
    log "deleting namespace $ns"
    tb_kubectl delete namespace "$ns" --ignore-not-found --wait=true
fi
tb_kubectl create namespace "$ns" --dry-run=client -o yaml | tb_kubectl apply -f - >/dev/null
tb_kubectl apply -f "$work/rendered.json"
for d in $(jq -r '.items[] | select(.kind == "Deployment") | .metadata.name' "$work/rendered.json"); do
    if ! tb_kubectl -n "$ns" rollout status "deployment/$d" --timeout=10m; then
        tb_kubectl -n "$ns" get pods -o wide || true
        tb_kubectl -n "$ns" get events --sort-by=.lastTimestamp | tail -n 20 || true
        die "deployment $d did not become ready"
    fi
done

# 8. Record what was deployed (no credentials) for manifest.sh.
jq -n --arg run "$run_id" --arg at "$(date -u +%FT%TZ)" --arg by "$(id -un)" \
    --arg repo "$repo" --arg ref "$ref" --arg commit "$commit" --arg app "$app" --arg spec "$spec" \
    --arg images "$images" --arg pull "$pull_from" --arg tag "$tag" --arg ns "$ns" --arg reg "$reg" \
    --arg cred "$credential" --slurpfile img "$work/images.json" --slurpfile pl "$work/placement.json" \
    --argjson wargs "$(printf '%s\n' "${wiring_args[@]}" | jq -R . | jq -s .)" \
    '{run_id: $run, deployed_at: $at, deployed_by: $by, repo: $repo, ref: $ref, commit: $commit,
      app: $app, spec: $spec, wiring_args: $wargs, images_mode: $images,
      pull_from: (if $pull == "" then null else $pull end), tag: $tag, credential: $cred,
      namespace: $ns, registry: $reg, placement: $pl[0], images: $img[0]}' > "$work/deploy.json"
ln -sfn "$work" "$TB_DATA/workload/current"
log "deployed $spec from $repo@${commit:0:12} into namespace $ns ($work/deploy.json)"
