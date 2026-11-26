#!/bin/bash
#
# k8s stage: the workload image registry on the head node.  A pinned
# distribution/distribution release run by systemd, storing images on
# /mydata and listening only on the head's experiment-LAN address.
# (Upstream's doLocalRegistry option needs docker, so it is off.)
#
# It serves TLS with a certificate from a testbed CA, because kubespray
# configures containerd with the legacy registry.mirrors table, which leaves
# no place to mark a plain-HTTP registry without editing kubespray's
# config.toml.  20-registry-trust.sh adds the CA to every node's trust store.
#
set -Eeuo pipefail
# shellcheck source=../../lib/common.sh
. "$(dirname "$(readlink -f "$0")")/../../lib/common.sh"
# shellcheck source=../../lib/k8s.sh
. "$TB_LIB/k8s.sh"
tb_require_root "$@"
tb_init registry "$@"
tb_is_head || die "the registry runs on the head node ($TB_HEAD), not on $TB_SELF"

version=3.1.2
case $(dpkg --print-architecture) in
    amd64) arch=amd64 sum=40df2224d410f72ae425c3371873b078bbdbda3b8b612be9571f0e6751f3acc8 ;;
    arm64) arch=arm64 sum=09d26f88d2c0f161bd1b8bfc6c123571cc3d291dcca8af5477b3cacc4ec95e73 ;;
    *) die "no registry build pinned for $(dpkg --print-architecture)" ;;
esac
bin=/usr/local/bin/testbed-registry
if [ "$("$bin" --version 2>/dev/null | awk '{print $NF}')" != "$version" ]; then
    tb_tmpdir
    url=https://github.com/distribution/distribution/releases/download/v$version/registry_${version}_linux_$arch.tar.gz
    log "downloading $url"
    curl -fsSL --retry 5 -o "$TB_TMP/registry.tgz" "$url"
    echo "$sum  $TB_TMP/registry.tgz" | sha256sum -c --quiet - || die "checksum mismatch for $url"
    tar -C "$TB_TMP" -xzf "$TB_TMP/registry.tgz" registry
    install -m 0755 "$TB_TMP/registry" "$bin"
fi

addr=$(tb_registry)
ip=${addr%:*}
pki=/etc/testbed/registry
install -d -m 0755 /etc/testbed "$TB_DATA/registry"
install -d -m 0700 "$pki"
if [ ! -s "$pki/ca.crt" ]; then
    openssl req -x509 -newkey rsa:3072 -nodes -sha256 -days 3650 -subj "/CN=vtracing testbed registry CA $TB_SELF" \
        -keyout "$pki/ca.key" -out "$pki/ca.crt" 2>/dev/null
fi
if ! openssl x509 -in "$pki/server.crt" -noout -checkend 86400 >/dev/null 2>&1 \
    || ! openssl x509 -in "$pki/server.crt" -noout -ext subjectAltName 2>/dev/null | grep -qF "IP Address:$ip"; then
    openssl req -newkey rsa:3072 -nodes -sha256 -subj "/CN=$ip" -keyout "$pki/server.key" -out "$pki/server.csr" 2>/dev/null
    openssl x509 -req -sha256 -days 825 -in "$pki/server.csr" -CA "$pki/ca.crt" -CAkey "$pki/ca.key" -CAcreateserial \
        -extfile <(printf 'subjectAltName=IP:%s\nextendedKeyUsage=serverAuth\n' "$ip") -out "$pki/server.crt" 2>/dev/null
    rm -f "$pki/server.csr"
fi
install -m 0644 "$pki/ca.crt" /etc/testbed/registry-ca.crt
# buildah and skopeo on this node verify the registry through the system store.
if ! cmp -s "$pki/ca.crt" /usr/local/share/ca-certificates/testbed-registry-ca.crt; then
    install -m 0644 "$pki/ca.crt" /usr/local/share/ca-certificates/testbed-registry-ca.crt
    update-ca-certificates >/dev/null
fi

conf=/etc/testbed/registry.yml
cat > "$conf.new" <<EOF
version: 0.1
log:
  level: info
storage:
  filesystem:
    rootdirectory: $TB_DATA/registry
  delete:
    enabled: true
http:
  addr: $addr
  tls:
    certificate: $pki/server.crt
    key: $pki/server.key
EOF
changed=0
if [ "$pki/server.crt" -nt "$conf" ] || ! cmp -s "$conf.new" "$conf"; then
    mv "$conf.new" "$conf"
    changed=1
else
    rm -f "$conf.new"
fi

cat > /etc/systemd/system/testbed-registry.service <<EOF
[Unit]
Description=Testbed workload image registry (distribution v$version)
After=network-online.target
Wants=network-online.target
RequiresMountsFor=$TB_DATA

[Service]
ExecStart=$bin serve $conf
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable testbed-registry
if [ "$changed" = 1 ] || ! systemctl is-active -q testbed-registry; then
    systemctl restart testbed-registry
fi
for _ in $(seq 1 30); do
    curl -fsS --cacert "$pki/ca.crt" -o /dev/null "https://$addr/v2/" && break
    sleep 1
done
curl -fsS --cacert "$pki/ca.crt" -o /dev/null "https://$addr/v2/" || die "registry does not answer on https://$addr/v2/"

# buildah and skopeo on this node: resolve short names (Blueprint's Dockerfiles
# say "golang:1.25-bookworm") on Docker Hub as docker does, and keep images on /mydata.
install -d /etc/containers/registries.conf.d
cat > /etc/containers/registries.conf.d/50-testbed.conf <<EOF
# written by testbed/stages/k8s/10-registry.sh
unqualified-search-registries = ["docker.io"]
short-name-mode = "permissive"
EOF
cat > /etc/containers/storage.conf <<EOF
# written by testbed/stages/k8s/10-registry.sh: image builds go to /mydata
[storage]
driver = "overlay"
runroot = "/run/containers/storage"
graphroot = "$TB_DATA/containers/storage"
EOF
log "registry v$version serving https://$addr (CA /etc/testbed/registry-ca.crt, data in $TB_DATA/registry)"
