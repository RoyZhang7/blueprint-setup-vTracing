#!/bin/bash
#
# validate.sh: static checks for this repository, run on a Linux host (for
# example a CloudLab node) from anywhere inside the checkout:
#
#   1. bash -n and shellcheck on every testbed script (must be clean)
#   2. shellcheck on upstream's scripts, reported only (they are not ours to change)
#   3. the vendored upstream files still match UPSTREAM.sha256
#   4. profile.py generates an RSpec with geni-lib (CloudLab's Python 3 fork,
#      installed into a private virtualenv), and rejects bad parameters
#
#   tools/validate.sh [--genilib-venv DIR]     (default /tmp/genilib-venv)
#
set -Eeuo pipefail
cd "$(dirname "$(readlink -f "$0")")/.."
venv=/tmp/genilib-venv
[ "${1:-}" = --genilib-venv ] && venv=${2:?}
failed=0
ok()  { echo "ok:   $*"; }
bad() { echo "FAIL: $*"; failed=1; }

command -v shellcheck >/dev/null || { echo "install shellcheck first (apt-get install shellcheck)" >&2; exit 2; }
mapfile -t ours < <(find testbed tools -name '*.sh' | sort)
for f in "${ours[@]}"; do
    bash -n "$f" || bad "bash -n $f"
done
if shellcheck -x "${ours[@]}"; then ok "shellcheck: ${#ours[@]} testbed scripts clean"; else bad "shellcheck on testbed scripts"; fi

theirs=(setup-*.sh)
n=$(shellcheck -f gcc "${theirs[@]}" 2>/dev/null | grep -c ': \(error\|warning\):' || true)
echo "info: shellcheck reports $n errors/warnings in ${#theirs[@]} upstream scripts (vendored unmodified)"

if grep -v '^#' UPSTREAM.sha256 | sha256sum -c --quiet -; then
    ok "vendored upstream files match UPSTREAM.sha256 ($(grep -vc '^#' UPSTREAM.sha256) files)"
else
    bad "vendored upstream files differ from UPSTREAM.sha256"
fi

if [ ! -x "$venv/bin/python" ]; then
    python3 -m venv "$venv" 2>/dev/null || virtualenv -q -p python3 "$venv"
    "$venv/bin/pip" install -q six lxml future "git+https://gitlab.flux.utah.edu/emulab/geni-lib.git"
fi
py() { "$venv/bin/python" -W ignore profile.py "$@"; }
out=$(mktemp)
trap 'rm -f "$out"' EXIT
if py > "$out" && [ "$(grep -c '<node ' "$out")" -eq 4 ] && [ "$(grep -c '<emulab:blockstore ' "$out")" -eq 4 ]; then
    ok "default RSpec: 4 nodes (3 + load generator), each with a /mydata blockstore"
else
    bad "default RSpec"
fi
if py --nodeCount 6 > "$out" && grep -q 'client_id="node-loadgen"' "$out" && [ "$(grep -c '<node ' "$out")" -eq 7 ]; then
    ok "nodeCount=6 RSpec: 7 nodes"
else
    bad "nodeCount=6 RSpec"
fi
for args in "--nodeCount 2" "--nodeType=" "--goVersion latest" "--blockstoreSize -1" \
            "--containerManager docker" "--kubeNetworkPlugin cilium"; do
    # shellcheck disable=SC2086  # $args is a list of arguments
    if py $args > /dev/null 2>&1; then bad "profile.py accepted $args"; else ok "profile.py rejects $args"; fi
done

if [ "$failed" != 0 ]; then
    echo "some checks FAILED"
    exit 1
fi
echo "all checks passed"
