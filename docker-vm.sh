#!/usr/bin/env bash
# Rootless QEMU microVMs running dockerd for the agent, one per workdir.
#
# Each VM has no internet egress: its only paths out are fixed guestfwd endpoints
# (one per configured registry) that reach the pull-through caches running in
# that workdir's OpenShell sandbox (via OpenShell port forwards). The host
# Docker socket is never
# exposed to the VM or the sandbox. The host workdir is shared into the VM at
# the same absolute path the sandbox sees, and Docker state is kept per workdir,
# keyed like the claude-projects-<name>-<hash> volume.
set -euo pipefail
umask 077

STATE="${AGENT_DOCKER_VM_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-docker-vm}"
BUILD="$STATE/build"
ROOTFS="$STATE/rootfs"
RUNTIME="$STATE/runtime"
WORKDIRS="$STATE/workdirs"

KREL="$(uname -r)"
MODDIR="${AGENT_DOCKER_VM_MODDIR:-/lib/modules/$KREL}"
KERNEL="${AGENT_DOCKER_VM_KERNEL:-/boot/vmlinuz-$KREL}"
# WSL2's kernel ships neither an image nor a module tree. Unless either is set
# explicitly, fall back to the newest installed distro kernel that has both.
if [ -z "${AGENT_DOCKER_VM_MODDIR:-}${AGENT_DOCKER_VM_KERNEL:-}" ] &&
    { [ ! -f "$MODDIR/modules.dep" ] || [ ! -r "$KERNEL" ]; }; then
    for ver in $(ls -1 /lib/modules 2>/dev/null | sort -Vr); do
        if [ -f "/lib/modules/$ver/modules.dep" ] && [ -r "/boot/vmlinuz-$ver" ]; then
            echo "[docker-vm] no image/modules for $KREL; using installed kernel $ver" >&2
            KREL="$ver" MODDIR="/lib/modules/$ver" KERNEL="/boot/vmlinuz-$ver"
            break
        fi
    done
fi
GUEST_IMAGE="agent-docker-vm-guest"
API_GUEST_PORT=2376
# Guest ports for the per-registry pull-through caches, 5001, 5002, ...
REGISTRY_GUEST_PORT_BASE=5001
REGISTRY_GUEST_IP=10.0.2.100
# The VM's own address: published container ports are reachable here, and the
# SOCKS proxy that serves them runs in this network namespace.
GUEST_ADDR=10.0.2.15
# SOCKS5 for published container ports. One hostfwd reaches it, so the sandbox
# names the destination port instead of needing a forward per port.
SOCKS_GUEST_PORT=1080
# Interactive `exec` shell. Also a literal in the guest init, which starts the
# socat listener; change both together.
EXEC_GUEST_PORT=4242
PORT_BASE=20000
PORT_SPAN=10000

# Order matters only in that modprobe resolves dependencies itself. The xt_*
# / nft_* entries are loaded by the iptables binaries when dockerd installs
# its rules, so they must be present in the guest even without a hard dep.
MODULES=(
    virtio_mmio virtio_blk virtio_net
    9p 9pnet_virtio
    overlay ext4
    bridge veth br_netfilter
    ip_tables iptable_nat iptable_filter iptable_mangle iptable_raw
    nf_conntrack nf_nat nf_defrag_ipv4
    xt_addrtype xt_conntrack xt_comment xt_mark xt_multiport xt_set xt_MASQUERADE
    xt_tcpudp xt_nat
    ip_set ip_set_hash_ip ip_set_hash_net
    nf_tables nfnetlink nft_compat nft_counter nft_masq nft_chain_nat nft_nat
)

die() { echo "Error: $*" >&2; exit 1; }
log() { echo "[docker-vm] $*"; }

need() {
    local cmd
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 ||
            die "required command not found: $cmd (host side; see the Docker VM prerequisites in Readme.md)"
    done
}

canon() {
    (cd "$1" && pwd -P)
}

workdir_name() {
    # Same shape as claude.sh's WORKDIR_NAME: <basename>-<8-char hash>.
    printf '%s-%s\n' "$(basename "$1")" "$(printf '%s\n' "$1" | sha256sum | cut -c1-8)"
}

wd_dir() {
    printf '%s/%s' "$WORKDIRS" "$(workdir_name "$1")"
}

ensure_state_dirs() {
    mkdir -p "$BUILD" "$RUNTIME" "$WORKDIRS"
    chmod 700 "$STATE" "$BUILD" "$RUNTIME" "$WORKDIRS"
}

# ---------------------------------------------------------------- certificates

certs_complete() {
    local d="$1" f
    for f in ca.pem ca-key.pem server-cert.pem server-key.pem cert.pem key.pem; do
        [ -f "$d/$f" ] || return 1
    done
}

make_certs() {
    local dir="$1"
    certs_complete "$dir" && return 0

    log "generating TLS material in $dir"
    mkdir -p "$dir"
    chmod 700 "$dir"
    rm -f "$dir"/*.pem "$dir"/*.srl "$dir"/*.csr "$dir"/*.ext

    openssl req -x509 -newkey rsa:4096 -nodes -sha256 -days 3650 \
        -keyout "$dir/ca-key.pem" -out "$dir/ca.pem" \
        -subj "/CN=agent-docker-vm-ca" >/dev/null 2>&1

    openssl req -newkey rsa:4096 -nodes -sha256 \
        -keyout "$dir/server-key.pem" -out "$dir/server.csr" \
        -subj "/CN=host.docker.internal" >/dev/null 2>&1
    printf 'subjectAltName=DNS:host.docker.internal,DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth\n' \
        > "$dir/server.ext"
    openssl x509 -req -in "$dir/server.csr" -CA "$dir/ca.pem" \
        -CAkey "$dir/ca-key.pem" -CAcreateserial -days 3650 -sha256 \
        -extfile "$dir/server.ext" -out "$dir/server-cert.pem" >/dev/null 2>&1

    openssl req -newkey rsa:4096 -nodes -sha256 \
        -keyout "$dir/key.pem" -out "$dir/client.csr" \
        -subj "/CN=agent-docker-vm-client" >/dev/null 2>&1
    printf 'extendedKeyUsage=clientAuth\n' > "$dir/client.ext"
    openssl x509 -req -in "$dir/client.csr" -CA "$dir/ca.pem" \
        -CAkey "$dir/ca-key.pem" -CAcreateserial -days 3650 -sha256 \
        -extfile "$dir/client.ext" -out "$dir/cert.pem" >/dev/null 2>&1

    rm -f "$dir"/*.csr "$dir"/*.ext
    chmod 644 "$dir"/*.pem
    chmod 600 "$dir"/*-key.pem "$dir/key.pem"
}

# ------------------------------------------------------------------ guest files

write_guest_init() {
    local dir="$1"
    cat > "$dir/init" <<'EOF'
#!/bin/sh
# PID 1 of the agent Docker microVM. Everything it needs is either in this
# initramfs or passed at boot; there is no internet, only the registry bridge.
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH

# PID 1 starts with the kernel's INIT_RLIMITS (nofile hard 4096) and no
# init system raises it, so dockerd and every container inherit that hard cap.
ulimit -H -n 65536 && ulimit -S -n 65536 ||
    echo "WARN: cannot raise nofile limit to 65536" >&2

mkdir -p /dev /proc /sys /run /tmp
mount -t proc proc /proc || true
mount -t sysfs sysfs /sys || true
mount -t devtmpfs devtmpfs /dev || true
mkdir -p /dev/pts /dev/shm
mount -t devpts devpts /dev/pts || true
mount -t tmpfs tmpfs /dev/shm || true
mkdir -p /run /tmp
mount -t tmpfs tmpfs /run || true
mount -t tmpfs tmpfs /tmp || true
mkdir -p /sys/fs/cgroup
mount -t cgroup2 none /sys/fs/cgroup || true
hostname dockervm || true

for m in virtio_mmio virtio_blk virtio_net 9p 9pnet_virtio \
         overlay ext4 bridge veth br_netfilter \
         ip_tables iptable_nat iptable_filter iptable_mangle iptable_raw \
         nf_conntrack nf_nat nf_defrag_ipv4 \
         xt_addrtype xt_conntrack xt_comment xt_mark xt_multiport xt_set xt_MASQUERADE \
         xt_tcpudp xt_nat \
         ip_set ip_set_hash_ip ip_set_hash_net \
         nf_tables nfnetlink nft_compat nft_counter nft_masq nft_chain_nat nft_nat; do
    modprobe "$m" 2>/dev/null || echo "WARN: modprobe $m failed (may be built in)" >&2
done

i=0
while [ ! -e /sys/class/net/eth0 ] && [ "$i" -lt 50 ]; do
    sleep 1
    i=$((i + 1))
done
ip link set lo up || true
ip link set eth0 up || true
ip addr add 10.0.2.15/24 dev eth0 || true
# No default route on purpose: the VM must not reach anything but the
# explicitly forwarded registry endpoint.

# SOCKS5 for published container ports. Started after eth0 because dante binds
# its external interface at startup.
sockd -f /etc/sockd.conf 2>&1 | sed 's/^/[sockd] /' >&2 &

i=0
while [ ! -b /dev/vda ] && [ "$i" -lt 50 ]; do
    sleep 1
    i=$((i + 1))
done
mkdir -p /var/lib/docker
if ! mount -t ext4 -o noatime /dev/vda /var/lib/docker; then
    echo "FATAL: cannot mount the Docker data disk" >&2
    exec sh
fi

SHARE_PATH="$(cat /etc/agent-docker-vm-share)"
mkdir -p "$SHARE_PATH"
if ! mount -t 9p -o trans=virtio,version=9p2000.L,msize=512000 workdir "$SHARE_PATH"; then
    echo "WARN: cannot mount the shared workdir at $SHARE_PATH" >&2
fi

# Extra host paths configured through config.yaml `mounts:`: tag, target, and
# the file's basename (empty for a directory). A file cannot be a 9p root, so
# its parent directory is shared and the file bind-mounted in place.
IFS="$(printf '\t')"
while read -r tag tgt rel; do
    [ -n "$tag" ] || continue
    if [ -n "$rel" ]; then
        share_mnt="/run/agent-docker-vm-shares/$tag"
    else
        share_mnt="$tgt"
    fi
    mkdir -p "$share_mnt"
    if ! mount -t 9p -o trans=virtio,version=9p2000.L,msize=512000 "$tag" "$share_mnt"; then
        echo "WARN: cannot mount shared path $tag at $share_mnt" >&2
        continue
    fi
    [ -n "$rel" ] || continue
    mkdir -p "$(dirname "$tgt")"
    : > "$tgt"
    mount -o bind "$share_mnt/$rel" "$tgt" ||
        echo "WARN: cannot bind $tgt" >&2
done < /etc/agent-docker-vm-mounts
unset IFS

# No resolver on purpose; only the registry mirror is reachable, by IP.
printf '# no egress from this VM\n' > /etc/resolv.conf
printf '127.0.0.1 localhost dockervm\n' > /etc/hosts

# Per-registry pull-through: each registry hostname resolves to its own
# loopback address, where a TLS endpoint (certificate signed by the VM's CA,
# trusted via ca-certificates.crt) forwards to that registry's guestfwd port.
# dockerd just sees an ordinary HTTPS registry; its own mirror settings are
# not involved (they are ignored for non-Hub registries).
while IFS="$(printf '\t')" read -r ip port hosts; do
    [ -n "$ip" ] || continue
    printf '%s %s\n' "$ip" "$(echo "$hosts" | tr ',' ' ')" >> /etc/hosts
    socat "OPENSSL-LISTEN:${port%%:*},bind=$ip,reuseaddr,fork,cert=/etc/registry-tls/server.pem,verify=0" \
        "TCP:10.0.2.100:${port#*:}" &
done < /etc/agent-docker-vm-registries

# Interactive shell for `docker-vm.sh exec`: a pty served on a dedicated
# forwarded port, kept off the serial console so kernel/dockerd output (ttyS0,
# what `log` shows) never interleaves with it. A fresh shell per connection.
TERM=vt100
export TERM
socat "TCP-LISTEN:4242,reuseaddr,fork" \
    "EXEC:/bin/sh,pty,stderr,setsid,sigint,sane,ctty" &

# The root is the initramfs (rootfs), where pivot_root is refused with EINVAL;
# DOCKER_RAMDISK makes runc use MS_MOVE + chroot instead.
export DOCKER_RAMDISK=1
exec dockerd \
    --host=unix:///var/run/docker.sock \
    --host=tcp://0.0.0.0:2376 \
    --tlsverify \
    --tlscacert=/etc/docker/tls/ca.pem \
    --tlscert=/etc/docker/tls/server-cert.pem \
    --tlskey=/etc/docker/tls/server-key.pem \
    --data-root=/var/lib/docker
EOF
    chmod 755 "$dir/init"
}

write_guest_dockerfile() {
    cat > "$BUILD/sockd.conf.tmp" <<'EOF'
# SOCKS5 for the sandbox's port-forward watcher. No auth: it is reachable only
# through the QEMU hostfwd, and CONNECT-only keeps it to the published TCP
# ports the watcher asks for.
internal: 0.0.0.0 port = 1080
external: eth0
logoutput: stderr
user.notprivileged: sockd
clientmethod: none
socksmethod: none
client pass {
    from: 0.0.0.0/0 to: 0.0.0.0/0
}
socks pass {
    from: 0.0.0.0/0 to: 0.0.0.0/0
    command: connect
}
EOF
    mv "$BUILD/sockd.conf.tmp" "$BUILD/sockd.conf"
    cat > "$BUILD/guest.Dockerfile.tmp" <<'EOF'
FROM alpine:3.21
# dante-server's pre-install creates the unprivileged `sockd` user its config uses.
RUN apk add --no-cache docker iptables iproute2 kmod socat ca-certificates dante-server
COPY sockd.conf /etc/sockd.conf
EOF
    mv "$BUILD/guest.Dockerfile.tmp" "$BUILD/guest.Dockerfile"
}

ensure_rootfs() {
    write_guest_dockerfile
    local stamp="$BUILD/rootfs.stamp" want cid
    want="$(sha256sum "$BUILD/guest.Dockerfile" "$BUILD/sockd.conf" | cut -d' ' -f1 | paste -sd,)"
    if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$want" ] && [ -x "$ROOTFS/bin/sh" ]; then
        return 0
    fi

    exec 8> "$RUNTIME/build.lock"
    flock 8
    if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$want" ] && [ -x "$ROOTFS/bin/sh" ]; then
        flock -u 8
        return 0
    fi

    log "building guest rootfs (host Docker)"
    if ! docker build -q -f "$BUILD/guest.Dockerfile" -t "$GUEST_IMAGE" "$BUILD" >/dev/null; then
        # -q hides the failing step; replay with output so the error is visible.
        docker build -f "$BUILD/guest.Dockerfile" -t "$GUEST_IMAGE" "$BUILD" >&2 || true
        die "guest rootfs build failed"
    fi
    cid="$(docker create "$GUEST_IMAGE")"
    rm -rf "$ROOTFS"
    mkdir -p "$ROOTFS"
    # dev/proc/sys are mounted by /init; excluding them also avoids tar's
    # mknod failures when extracting an export as an unprivileged user.
    docker export "$cid" | tar -xp --exclude=dev --exclude=proc --exclude=sys -C "$ROOTFS" || true
    docker rm "$cid" >/dev/null
    [ -x "$ROOTFS/bin/sh" ] || die "guest rootfs export did not produce /bin/sh"
    printf '%s\n' "$want" > "$stamp"
    flock -u 8
}

stage_modules() {
    # module list comes from the kernel being booted, not the running one, and
    # "insmod <path> " has a trailing space (module params slot) to strip.
    local dst="$1" m line f rel krelease
    krelease="$(basename "$MODDIR")"
    for m in "${MODULES[@]}"; do
        while IFS= read -r line; do
            case "$line" in
                "insmod "*) read -r _ f _ <<< "$line" ;;
                *) continue ;;
            esac
            rel="${f#"$MODDIR"/}"
            mkdir -p "$dst$MODDIR/$(dirname "$rel")"
            # The guest's (Alpine) kmod cannot load Ubuntu's .ko.zst, so ship plain .ko.
            case "$f" in
                *.zst) zstd -dqf "$f" -o "$dst$MODDIR/${rel%.zst}" ;;
                *) cp -f "$f" "$dst$MODDIR/$rel" ;;
            esac
        done < <(modprobe -S "$krelease" --show-depends "$m" 2>/dev/null || true)
    done
    for f in modules.order modules.builtin modules.builtin.modinfo; do
        [ -f "$MODDIR/$f" ] && cp -f "$MODDIR/$f" "$dst$MODDIR/$f"
    done
    # Regenerate the index for the staged plain .ko files only.
    depmod -b "$dst" "$krelease" 2>/dev/null || die "depmod failed for the staged modules"
}

registry_guest_hosts() {
    # Hostnames dockerd may dial for registry $1 (upstream $2, aliases $3).
    local name="${1%:*}" up
    up="$(registry_host_port "$2")"; up="${up%%$'\t'*}"
    printf '%s\n%s\n' "$name" "$up"
    [ "$3" = - ] || tr ',' '\n' <<< "$3"
}

stage_registry_tls() {
    # Table for the guest init (loopback ip, "listen:forward" ports, hostnames),
    # plus one CA-signed certificate covering every registry hostname.
    local dir="$1" tmp="$2" i=0 rname rupstream rport raliases _rh hosts listen san="" h
    mkdir -p "$tmp/etc/registry-tls" "$tmp/etc/ssl/certs"
    : > "$tmp/etc/agent-docker-vm-registries"
    while IFS=$'\t' read -r rname rupstream rport raliases _rh; do
        [ -n "$rname" ] || continue
        hosts="$(registry_guest_hosts "$rname" "$rupstream" "$raliases" | sort -u | paste -sd,)"
        listen=443; [[ "$rname" == *:* ]] && listen="${rname##*:}"
        printf '127.0.1.%s\t%s:%s\t%s\n' "$((i + 1))" "$listen" "$rport" "$hosts" \
            >> "$tmp/etc/agent-docker-vm-registries"
        for h in ${hosts//,/ }; do san+="${san:+,}DNS:$h"; done
        i=$((i + 1))
    done < "$dir/runtime/registries"

    openssl req -newkey rsa:2048 -nodes -sha256 -keyout "$tmp/reg.key" \
        -out "$tmp/reg.csr" -subj "/CN=agent-docker-vm-registry" >/dev/null 2>&1
    printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth\n' "$san" > "$tmp/reg.ext"
    openssl x509 -req -in "$tmp/reg.csr" -CA "$dir/certs/ca.pem" \
        -CAkey "$dir/certs/ca-key.pem" -CAcreateserial -days 3650 -sha256 \
        -extfile "$tmp/reg.ext" -out "$tmp/reg.pem" >/dev/null 2>&1 ||
        die "could not sign the registry endpoint certificate"
    cat "$tmp/reg.pem" "$tmp/reg.key" > "$tmp/etc/registry-tls/server.pem"
    chmod 0600 "$tmp/etc/registry-tls/server.pem"
    rm -f "$tmp"/reg.* "$dir"/certs/ca.srl
    # The guest's Go TLS stack reads this bundle; trust the VM's own CA for it.
    cat "$dir/certs/ca.pem" >> "$tmp/etc/ssl/certs/ca-certificates.crt"
    chmod 0644 "$tmp/etc/agent-docker-vm-registries" "$tmp/etc/ssl/certs/ca-certificates.crt"
}

build_initramfs() {
    local dir="$1" share="$2"
    local stamp="$dir/initramfs.stamp" want tmp n=0 src tgt rel
    local rname rupstream rport cbase
    write_guest_init "$dir"
    want="$({
        cat "$dir/init" "$BUILD/guest.Dockerfile" "$dir/runtime/mounts" "$dir/runtime/registries"
        echo "$KREL"
        echo "$share"
        sha256sum "$dir/certs/ca.pem" "$dir/certs/server-cert.pem" "$dir/certs/server-key.pem"
    } | sha256sum | cut -d' ' -f1)"
    if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$want" ] && [ -f "$dir/initramfs.cpio.gz" ]; then
        return 0
    fi

    log "building initramfs for $(basename "$dir")"
    tmp="$(mktemp -d)"
    cp -a "$ROOTFS/." "$tmp/"
    install -m 0755 "$dir/init" "$tmp/init"
    stage_modules "$tmp"
    mkdir -p "$tmp/etc/docker/tls"
    install -m 0644 "$dir/certs/ca.pem" "$tmp/etc/docker/tls/ca.pem"
    install -m 0600 "$dir/certs/server-cert.pem" "$tmp/etc/docker/tls/server-cert.pem"
    install -m 0600 "$dir/certs/server-key.pem" "$tmp/etc/docker/tls/server-key.pem"
    printf '%s\n' "$share" > "$tmp/etc/agent-docker-vm-share"
    chmod 0644 "$tmp/etc/agent-docker-vm-share"

    mkdir -p "$tmp/etc/docker"
    printf '{"features":{"containerd-snapshotter":true}}\n' > "$tmp/etc/docker/daemon.json"
    chmod 0644 "$tmp/etc/docker/daemon.json"
    stage_registry_tls "$dir" "$tmp"

    # Guest mount list; tag numbering must match start_qemu's fsdev order.
    : > "$tmp/etc/agent-docker-vm-mounts"
    while IFS=$'\t' read -r src tgt rel; do
        [ -n "$src" ] || continue
        printf 'vshare%s\t%s\t%s\n' "$n" "$tgt" "$rel" >> "$tmp/etc/agent-docker-vm-mounts"
        n=$((n + 1))
    done < "$dir/runtime/mounts"
    chmod 0644 "$tmp/etc/agent-docker-vm-mounts"

    # -R 0:0: docker export loses ownership for a non-root extractor, and the
    # kernel's initramfs unpacker applies the archive's uid/gid instead.
    (cd "$tmp" && find . -print0 | cpio --null -o -H newc -R 0:0 --quiet | gzip -1) > "$dir/initramfs.cpio.gz.tmp"
    mv "$dir/initramfs.cpio.gz.tmp" "$dir/initramfs.cpio.gz"
    printf '%s\n' "$want" > "$stamp"
    rm -rf "$tmp"
}

# --------------------------------------------------------------- runtime pieces

read_pid() {
    local dir="$1"
    [ -f "$dir/runtime/qemu.pid" ] && cat "$dir/runtime/qemu.pid" 2>/dev/null || true
}

pid_alive() {
    local pid="$1"
    [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && [ -r "/proc/$pid/cmdline" ]
}

is_our_qemu() {
    local pid="$1" dir="$2"
    tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -qF -- "$dir/runtime/"
}

port_free() {
    ! ss -Hltn "sport = :$1" 2>/dev/null | grep -q .
}

pick_free() {
    # Prints a free TCP port in [PORT_BASE, PORT_BASE+PORT_SPAN), excluding
    # every port passed as an argument.
    local -a excludes=("$@")
    local ex i p
    for ((i = 0; i < 200; i++)); do
        p=$((PORT_BASE + RANDOM % PORT_SPAN))
        for ex in "${excludes[@]}"; do
            [ "$p" = "$ex" ] && continue 2
        done
        port_free "$p" && { printf '%s' "$p"; return 0; }
    done
    return 1
}

ping_ok() {
    local dir="$1"
    [ -f "$dir/meta.env" ] || return 1
    load_meta "$dir/meta.env"
    [ -n "${API_PORT:-}" ] || return 1
    curl -fsS --max-time 2 \
        --cacert "$dir/certs/ca.pem" --cert "$dir/certs/cert.pem" --key "$dir/certs/key.pem" \
        "https://127.0.0.1:$API_PORT/_ping" >/dev/null 2>&1
}

wait_ready() {
    local dir="$1" timeout="$2" i pid
    pid="$(read_pid "$dir")"
    for ((i = 0; i < timeout; i++)); do
        ping_ok "$dir" && return 0
        if [ -n "$pid" ] && ! pid_alive "$pid"; then
            return 1
        fi
        sleep 1
    done
    return 1
}

load_meta() {
    # shellcheck disable=SC1090
    . "$1"
}

save_meta() {
    local file="$1" share="$2" disk="$3" api="$4"
    printf 'OWNER_WORKDIR=%q\nSHARE=%q\nDISK=%q\nAPI_PORT=%q\n' "$share" "$share" "$disk" "$api" > "$file"
    chmod 600 "$file"
}

ensure_disk() {
    local dir="$1"
    if [ ! -f "$dir/data.img" ]; then
        log "creating 50G sparse Docker disk for $(basename "$dir")"
        qemu-img create -f raw "$dir/data.img" 50G >/dev/null
        mkfs.ext4 -F -q -L docker-data "$dir/data.img"
    fi
}

write_registry_wrappers() {
    # QEMU spawns one of these per guest connection, one wrapper per registry.
    # All of them connect to the single forwarded port of the sandbox that most
    # recently ran 'up' for this workdir (so the VM never needs a restart to
    # follow a new sandbox) and first send "REG <name>", which the sandbox-side
    # demultiplexer uses to pick that registry's cache.
    local dir="$1" fwd="$2" i=0 rname _rest socat_bin
    socat_bin="$(command -v socat)" || die "required command not found: socat"
    rm -f "$dir/runtime/guestfwd.sh" "$dir"/runtime/guestfwd-*.sh
    while IFS=$'\t' read -r rname _rest; do
        [ -n "$rname" ] || continue
        printf '#!/bin/sh\n{ printf "REG %%s\\n" %q; cat; } | exec %q - TCP:127.0.0.1:%s\n' \
            "$rname" "$socat_bin" "$fwd" > "$dir/runtime/guestfwd-$i.sh.tmp"
        chmod 700 "$dir/runtime/guestfwd-$i.sh.tmp"
        mv "$dir/runtime/guestfwd-$i.sh.tmp" "$dir/runtime/guestfwd-$i.sh"
        i=$((i + 1))
    done < "$dir/runtime/registries"
}

registries_file_specs() {
    # registries.yaml -> spec TSV: name, upstream, aliases, hosts ("-" = none;
    # tabs would otherwise collapse empty fields when read back).
    local f="$1"
    [ -r "$f" ] || die "registries file not readable: $f"
    yq -r '.registries // {} | to_entries | .[] | [.key,
        (.value.upstream // "-"),
        (((.value.aliases // []) | join(",")) | (select(length > 0) // "-")),
        (((.value.hosts // []) | join(",")) | (select(length > 0) // "-"))] | @tsv' "$f" ||
        die "cannot parse registries file: $f"
}

resolve_registries() {
    # Spec TSV on stdin -> registry table: name, upstream URL, guest port,
    # aliases, hosts. Later duplicates are ignored. The guest port is fixed
    # because the initramfs's TLS endpoints forward to it at boot.
    local rname rupstream raliases rhosts seen=$'\n' i=0
    while IFS=$'\t' read -r rname rupstream raliases rhosts; do
        [ -n "$rname" ] || continue
        [[ "$rname" =~ ^[A-Za-z0-9][A-Za-z0-9.:-]*$ ]] || die "invalid registry name: $rname"
        [ "${rupstream:--}" != - ] || rupstream="https://$rname"
        [[ "$rupstream" == https://* ]] || die "registry $rname: upstream must be an https:// URL: $rupstream"
        [[ "${raliases:--}" =~ ^(-|[A-Za-z0-9.,:-]+)$ ]] || die "registry $rname: invalid aliases: $raliases"
        [[ "${rhosts:--}" =~ ^(-|[A-Za-z0-9.,*-]+)$ ]] || die "registry $rname: invalid hosts: $rhosts"
        [[ "$seen" == *$'\n'"$rname"$'\n'* ]] && continue
        seen+="$rname"$'\n'
        printf '%s\t%s\t%s\t%s\t%s\n' "$rname" "$rupstream" \
            "$((REGISTRY_GUEST_PORT_BASE + i))" "${raliases:--}" "${rhosts:--}"
        i=$((i + 1))
    done
}

registry_host_port() {
    # https://host[:port][/path] -> "host<TAB>port"
    local url="${1#https://}" host port
    host="${url%%/*}"
    if [[ "$host" == *:* ]]; then
        port="${host##*:}"
        host="${host%:*}"
    else
        port=443
    fi
    printf '%s\t%s' "$host" "$port"
}

registry_endpoint() {
    # $1 is the "host<TAB>port" output of registry_host_port.
    local host port
    IFS=$'\t' read -r host port <<< "$1"
    [[ "$host" == *'*'* ]] && host="\"$host\""
    printf '      - host: %s\n        port: %s\n        protocol: rest\n        enforcement: enforce\n        access: read-only\n' \
        "$host" "$port"
}

emit_run_profile() {
    # Per-run profile overlay consumed by claude.sh: env values (including the
    # policy's $AGENT_DOCKER_VM_API_PORT), the single forwarded registry port,
    # the registry map pre-entrypoint.sh uses to start the caches, that
    # workdir's client certs, and the registry -> upstream network policy.
    local dir="$1" out="$2" api="$3" f q name upstream port h socks=""
    socks="$(cat "$dir/runtime/socks-fwd" 2>/dev/null || true)"
    mkdir -p "$out"
    chmod 700 "$out"

    {
        printf 'DOCKER_HOST=tcp://host.docker.internal:%s\n' "$api"
        printf 'DOCKER_TLS_VERIFY=1\n'
        printf 'DOCKER_CERT_PATH=/sandbox/.docker\n'
        printf 'AGENT_DOCKER_VM_API_PORT=%s\n' "$api"
        [ -z "$socks" ] || printf 'AGENT_DOCKER_VM_SOCKS_PORT=%s\nAGENT_DOCKER_VM_GUEST_ADDR=%s\n' \
            "$socks" "$GUEST_ADDR"
    } > "$out/env.tmp"
    mv "$out/env.tmp" "$out/env"

    yaml_quote() {
        local s="${1//\'/\'\'}"
        printf "'%s'" "$s"
    }
    {
        printf 'ports:\n  - %s\n' "$(cat "$dir/runtime/registry-fwd")"
        printf 'upload:\n'
        for f in ca.pem cert.pem key.pem; do
            q="$(yaml_quote "$dir/certs/$f")"
            printf '  - source: %s\n    target: /sandbox/.docker/%s\n' "$q" "$f"
        done
        q="$(yaml_quote "$dir/runtime/registry-map")"
        printf '  - source: %s\n    target: /sandbox/.registry/registries\n' "$q"
        q="$(yaml_quote "$dir/runtime/registry-fwd")"
        printf '  - source: %s\n    target: /sandbox/.registry/forward-port\n' "$q"
    } > "$out/config.yaml.tmp"
    mv "$out/config.yaml.tmp" "$out/config.yaml"

    {
        printf 'network_policies:\n  docker_vm_registry_upstreams:\n    name: docker_vm_registry_upstreams\n    endpoints:\n'
        local raliases rhosts
        while IFS=$'\t' read -r name upstream port raliases rhosts; do
            [ -n "$name" ] || continue
            registry_endpoint "$(registry_host_port "$upstream")"
            [ "$rhosts" = - ] && continue
            while IFS= read -r h; do
                [ -n "$h" ] && registry_endpoint "$(printf '%s\t443' "$h")"
            done < <(tr ',' '\n' <<< "$rhosts")
        done < "$dir/runtime/registry-map"
        printf '    binaries:\n      - path: /usr/local/bin/registry\n'
        # The watcher opens one raw SOCKS5 stream per forwarded port, so this
        # endpoint is shared by every published port rather than one per port.
        # Endpoints match only listed binaries; the watcher runs as this
        # interpreter (the same resolved path the base policy pins).
        [ -z "$socks" ] || printf '  docker_vm_published_ports:\n    name: docker_vm_published_ports\n    endpoints:\n      - host: host.docker.internal\n        port: %s\n        tls: skip\n        enforcement: enforce\n    binaries:\n      - path: /sandbox/.uv/python/cpython-3.14.3-linux-x86_64-gnu/bin/python3.14\n' "$socks"
    } > "$out/policy.yaml.tmp"
    mv "$out/policy.yaml.tmp" "$out/policy.yaml"

    chmod 600 "$out/env" "$out/config.yaml" "$out/policy.yaml"
}

start_qemu() {
    local dir="$1" share="$2" api="$3" socks="$4" execport="$5"
    local -a extra_shares=()
    local n=0 src tgt rel
    while IFS=$'\t' read -r src tgt rel; do
        [ -n "$src" ] || continue
        extra_shares+=(
            -fsdev "local,id=vshare$n,path=$src,security_model=none"
            -device "virtio-9p-device,fsdev=vshare$n,mount_tag=vshare$n"
        )
        n=$((n + 1))
    done < "$dir/runtime/mounts"
    # One guestfwd per registry, at the fixed guest port baked into the
    # initramfs's TLS endpoints.
    local netdev="user,id=net0,restrict=on,ipv6=off,hostfwd=tcp:0.0.0.0:$api-:$API_GUEST_PORT"
    [ -z "$socks" ] || netdev+=",hostfwd=tcp:0.0.0.0:$socks-:$SOCKS_GUEST_PORT"
    # Host-loopback only: the exec shell is for the host CLI, not the sandbox.
    [ -z "$execport" ] || netdev+=",hostfwd=tcp:127.0.0.1:$execport-:$EXEC_GUEST_PORT"
    local i=0 rname rupstream rport _r
    while IFS=$'\t' read -r rname rupstream rport _r; do
        [ -n "$rname" ] || continue
        netdev+=",guestfwd=tcp:$REGISTRY_GUEST_IP:$rport-cmd:$dir/runtime/guestfwd-$i.sh"
        i=$((i + 1))
    done < "$dir/runtime/registries"
    [ "${#dir}" -le 90 ] || die "state path too long for a Unix socket (sun_path limit): $dir"
    log "booting microVM for $share"
    # Plain microvm: with pit/pic/rtc=off the Ubuntu 6.8 kernel prints nothing
    # at all (not even earlycon) under QEMU 11 on WSL2.
    qemu-system-x86_64 -M microvm \
        -accel kvm -cpu host -smp 2 -m 8192 \
        -name agent-docker-vm \
        -kernel "$KERNEL" -initrd "$dir/initramfs.cpio.gz" \
        -append "console=ttyS0 earlycon=uart8250,io,0x3f8 rdinit=/init panic=1" \
        -drive "id=data,file=$dir/data.img,format=raw,if=none" \
        -device virtio-blk-device,drive=data \
        -netdev "$netdev" \
        -device virtio-net-device,netdev=net0 \
        -fsdev "local,id=fsdev0,path=$share,security_model=none" \
        -device virtio-9p-device,fsdev=fsdev0,mount_tag=workdir \
        "${extra_shares[@]}" \
        -nodefaults -no-user-config -display none -monitor none \
        -chardev "socket,id=con0,path=$dir/runtime/console.sock,server=on,wait=off,logfile=$dir/runtime/console.log" \
        -serial chardev:con0 \
        -daemonize -pidfile "$dir/runtime/qemu.pid" -no-reboot \
        8>&- 9>&-  # the daemon must not inherit the flocks, or down/up would block on it forever
}

stop_qemu() {
    local dir="$1" pid i
    pid="$(read_pid "$dir")"
    if pid_alive "$pid" && is_our_qemu "$pid" "$dir"; then
        kill "$pid" 2>/dev/null || true
        for ((i = 0; i < 50; i++)); do
            pid_alive "$pid" || break
            sleep 0.2
        done
        pid_alive "$pid" && kill -9 "$pid" 2>/dev/null || true
    fi
    rm -f "$dir/runtime/qemu.pid"
}

stop_dir() {
    local dir="$1"
    [ -d "$dir/runtime" ] || return 0
    exec 9> "$dir/runtime/lock"
    flock 9
    if [ -n "$(read_pid "$dir")" ]; then
        log "stopping microVM $(basename "$dir")"
        stop_qemu "$dir"
    fi
    rm -f "$dir/runtime/qemu.pid"
    flock -u 9
}

preflight() {
    [ ! -f /.dockerenv ] ||
        die "this is a container (the OpenShell sandbox); the microVM runs on the Docker host — run 'claude.sh --docker' there"
    [ "$(uname -m)" = "x86_64" ] || die "the microVM requires x86_64"
    [ "$(id -u)" -ne 0 ] || die "run as your user, not root"
    need docker qemu-system-x86_64 qemu-img mkfs.ext4 cpio gzip openssl curl flock socat modprobe depmod zstd ss
    [ -r /dev/kvm ] && [ -w /dev/kvm ] || die "/dev/kvm is not readable/writable (add your user to the kvm group)"
    [ -f "$MODDIR/modules.dep" ] || die "kernel modules not found under $MODDIR (no installed kernel has a kernel image + module tree; set AGENT_DOCKER_VM_MODDIR/AGENT_DOCKER_VM_KERNEL)"
    if [ ! -r "$KERNEL" ]; then
        [ -e "$KERNEL" ] &&
            die "$KERNEL exists but is not readable (root-only permissions? try: sudo chmod 644 $KERNEL)"
        die "kernel image not found at $KERNEL (set AGENT_DOCKER_VM_KERNEL)"
    fi
}

# -------------------------------------------------------------------- commands

cmd_up() {
    local share="$PWD" profile_dir=""
    local registries_file=""
    local -a mount_args=() mount_entries=() registry_args=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --share) share="${2:?--share needs a path}"; shift 2 ;;
            --mount)
                [ $# -ge 3 ] || die "--mount needs SOURCE and TARGET"
                mount_args+=("$2"$'\t'"$3"); shift 3 ;;
            --registries) registries_file="${2:?--registries needs a YAML file}"; shift 2 ;;
            --registry) registry_args+=("${2:?--registry needs NAME[=UPSTREAM]}"); shift 2 ;;
            --run-profile-dir) profile_dir="${2:?--run-profile-dir needs a path}"; shift 2 ;;
            *) die "unknown option: $1" ;;
        esac
    done
    share="$(canon "$share")" || die "cannot access share path"
    case "$share" in *,*) die "QEMU -fsdev cannot take a path containing a comma: $share" ;; esac

    # Extra host mounts (config.yaml `mounts:` passed by claude.sh): share each
    # at the same absolute path the sandbox sees, so compose bind mounts
    # resolve. Entries are TSV: 9p export path, guest target, file basename
    # (empty for a directory). 9p can only export directories, so a file mount
    # exports its parent and bind-mounts the file in the guest.
    local m src tgt share_src
    for m in "${mount_args[@]}"; do
        src="${m%%$'\t'*}"; tgt="${m#*$'\t'}"
        [ -e "$src" ] || die "mount source not found: $src"
        [[ "$tgt" = /* ]] || die "mount target must be absolute: $tgt"
        share_src="$(realpath -m "$src")"
        case "$share_src" in *,*) die "QEMU -fsdev cannot take a path containing a comma: $share_src" ;; esac
        if [ -d "$share_src" ]; then
            mount_entries+=("$(printf '%s\t%s\t' "$share_src" "$tgt")")
        else
            mount_entries+=("$(printf '%s\t%s\t%s' "$(dirname "$share_src")" "$tgt" "$(basename "$share_src")")")
        fi
    done

    local -a registry_entries=()
    local registry_tsv r
    # Sources: --registries FILE and/or --registry NAME[=UPSTREAM]; with
    # neither, the profile's own registries.yaml.
    if [ -z "$registries_file" ] && [ ${#registry_args[@]} -eq 0 ]; then
        registries_file="$(dirname "$0")/profile-090-docker/registries.yaml"
    fi
    registry_tsv="$({
        [ -z "$registries_file" ] || registries_file_specs "$registries_file"
        for r in "${registry_args[@]}"; do
            printf '%s\t%s\t-\t-\n' "${r%%=*}" "$([[ "$r" == *=* ]] && echo "${r#*=}" || echo -)"
        done
    } | resolve_registries)" || exit 1
    [ -n "$registry_tsv" ] || die "no registries configured"
    mapfile -t registry_entries <<< "$registry_tsv"

    ensure_state_dirs

    local dir; dir="$(wd_dir "$share")"
    mkdir -p "$dir/runtime"
    chmod 700 "$dir" "$dir/runtime"

    exec 9> "$dir/runtime/lock"
    flock 9

    preflight

    local pid running=0 existing="" api="" execport=""
    pid="$(read_pid "$dir")"
    if pid_alive "$pid" && is_our_qemu "$pid" "$dir"; then
        running=1
    else
        rm -f "$dir/runtime/qemu.pid"
    fi

    # The guest's 9p shares, registry caches and QEMU args are fixed at boot,
    # so restart the VM when this run's mount or registry set differs from the
    # one it was started with.
    : > "$dir/runtime/mounts.want"
    if [ ${#mount_entries[@]} -gt 0 ]; then
        printf '%s\n' "${mount_entries[@]}" |
            sort -t $'\t' -k2,2 > "$dir/runtime/mounts.want"
    fi
    printf '%s\n' "${registry_entries[@]}" > "$dir/runtime/registries.want"
    if [ "$running" = 1 ] && { ! cmp -s "$dir/runtime/mounts.want" "$dir/runtime/mounts" ||
        ! cmp -s "$dir/runtime/registries.want" "$dir/runtime/registries"; }; then
        log "bind mounts or registries changed; restarting the microVM"
        stop_qemu "$dir"
        running=0
    fi

    if [ "$running" = 1 ]; then
        [ -f "$dir/meta.env" ] || die "VM is running but $dir/meta.env is missing; run 'down' first"
        load_meta "$dir/meta.env"
        api="${API_PORT:-}"
        [ -n "$api" ] || die "VM is running but its API port is unknown; run 'down' first"
        certs_complete "$dir/certs" || die "VM is running but its client certs are missing; run 'down' first"
    else
        make_certs "$dir/certs"
        ensure_disk "$dir"
        if [ -f "$dir/meta.env" ]; then
            load_meta "$dir/meta.env"
            existing="${API_PORT:-}"
        fi
        mv -f "$dir/runtime/mounts.want" "$dir/runtime/mounts"
        mv -f "$dir/runtime/registries.want" "$dir/runtime/registries"
        ensure_rootfs
        build_initramfs "$dir" "$share"
    fi
    rm -f "$dir/runtime/mounts.want" "$dir/runtime/registries.want"

    local fwd socks="" rname rupstream registry_list=""
    exec 8> "$RUNTIME/ports.lock"
    flock 8
    if [ "$running" = 0 ]; then
        if [ -n "$existing" ] && port_free "$existing"; then
            api="$existing"
        else
            api="$(pick_free "")" || die "no free TCP port for the Docker API"
        fi
        save_meta "$dir/meta.env" "$share" "$dir/data.img" "$api"
    fi
    # The port proxy's host port is baked into the QEMU args, so it only exists
    # in a VM started with this feature; an older one has none.
    if [ "$running" = 1 ]; then
        socks="$(cat "$dir/runtime/socks-fwd" 2>/dev/null || true)"
        [ -n "$socks" ] || log "warning: this VM was started without the port proxy; run 'down' then 'up' to enable it"
        execport="$(cat "$dir/runtime/exec-fwd" 2>/dev/null || true)"
        [ -n "$execport" ] || log "warning: this VM was started without an exec port; run 'down' then 'up' to enable it"
    fi
    # One sandbox-forwarded port for every registry (openshell accepts a single
    # --forward); the caches themselves listen on their fixed guest ports.
    fwd="$(pick_free "$api")" || die "no free TCP port for the registry forward"
    printf '%s\n' "$fwd" > "$dir/runtime/registry-fwd"
    write_registry_wrappers "$dir" "$fwd"
    cp -f "$dir/runtime/registries" "$dir/runtime/registry-map"
    while IFS=$'\t' read -r rname _; do
        [ -n "$rname" ] && registry_list="${registry_list:+$registry_list,}$rname"
    done < "$dir/runtime/registries"
    if [ "$running" = 0 ]; then
        socks="$(pick_free "$api" "$fwd")" || die "no free TCP port for the port proxy"
        printf '%s\n' "$socks" > "$dir/runtime/socks-fwd"
        execport="$(pick_free "$api" "$fwd" "$socks")" || die "no free TCP port for the exec shell"
        printf '%s\n' "$execport" > "$dir/runtime/exec-fwd"
        start_qemu "$dir" "$share" "$api" "$socks" "$execport" ||
            die "QEMU failed to start (is port $api in use?)"
    fi
    flock -u 8

    if [ "$running" = 1 ]; then
        wait_ready "$dir" 30 || die "VM process is up but the API is not ready; see $dir/runtime/console.log"
    elif ! wait_ready "$dir" 90; then
        echo "Error: Docker API did not become ready; last console output:" >&2
        tail -n 40 "$dir/runtime/console.log" >&2 2>/dev/null || true
        stop_qemu "$dir"
        exit 1
    fi

    if [ -n "$profile_dir" ]; then
        emit_run_profile "$dir" "$profile_dir" "$api"
    fi
    log "ready for $share at tcp://host.docker.internal:$api (registries: $registry_list${socks:+; port proxy: $socks})"
}

cmd_down() {
    local workdir=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --workdir) workdir="${2:?--workdir needs a path}"; shift 2 ;;
            --all) shift ;;
            *) die "unknown option: $1" ;;
        esac
    done

    if [ -n "$workdir" ]; then
        workdir="$(canon "$workdir")" || die "cannot access workdir"
        stop_dir "$(wd_dir "$workdir")"
        return 0
    fi

    local d
    for d in "$WORKDIRS"/*/; do
        [ -d "$d" ] || continue
        stop_dir "${d%/}"
    done
}

status_one() {
    local dir="$1" pid owner="" disk="" api="" used total
    pid="$(read_pid "$dir")"
    if [ -f "$dir/meta.env" ]; then
        load_meta "$dir/meta.env"
        owner="$OWNER_WORKDIR"
        disk="$DISK"
        api="${API_PORT:-}"
    fi

    echo "workdir: ${owner:-$dir}"
    if [ -n "$disk" ] && [ -f "$disk" ]; then
        used="$(du -h "$disk" | cut -f1)"
        total="$(du -h --apparent-size "$disk" | cut -f1)"
        echo "  disk:    $disk ($used used of $total)"
    else
        echo "  disk:    none"
    fi
    echo "  console: $dir/runtime/console.log"
    if ! pid_alive "$pid" || ! is_our_qemu "$pid" "$dir"; then
        echo "  pid:     not running"
        echo "  api:     not running"
        return 1
    fi
    echo "  pid:     $pid"
    if ping_ok "$dir"; then
        echo "  api:     ready at 127.0.0.1:$api"
        return 0
    fi
    echo "  api:     not responding"
    return 1
}

cmd_status() {
    local workdir=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --workdir) workdir="${2:?--workdir needs a path}"; shift 2 ;;
            *) die "unknown option: $1" ;;
        esac
    done

    echo "state:   $STATE"
    if [ -n "$workdir" ]; then
        workdir="$(canon "$workdir")" || die "cannot access workdir"
        status_one "$(wd_dir "$workdir")"
        return $?
    fi

    local rc=0 found=0 d
    for d in "$WORKDIRS"/*/; do
        [ -d "$d" ] || continue
        found=1
        status_one "${d%/}" || rc=1
    done
    if [ "$found" = 0 ]; then
        echo "vms:     none"
        return 1
    fi
    return "$rc"
}

cmd_exec() {
    local workdir="$PWD"
    while [ $# -gt 0 ]; do
        case "$1" in
            --workdir) workdir="${2:?--workdir needs a path}"; shift 2 ;;
            *) die "unknown option: $1" ;;
        esac
    done
    workdir="$(canon "$workdir")" || die "cannot access workdir"

    local dir pid; dir="$(wd_dir "$workdir")"
    pid="$(read_pid "$dir")"
    pid_alive "$pid" && is_our_qemu "$pid" "$dir" ||
        die "no running Docker VM for $workdir (run 'up' first)"
    local execport
    execport="$(cat "$dir/runtime/exec-fwd" 2>/dev/null || true)"
    [ -n "$execport" ] ||
        die "this VM was started without an exec port; run 'down' and 'up' once"
    command -v socat >/dev/null || die "socat is required"

    # The guest serves each connection a fresh pty shell, so `exit` ends this
    # session only; detaching is the host-side Ctrl-Q escape.
    log "root shell in the microVM; Ctrl-Q detaches (exit ends this session)"
    exec socat -,raw,echo=0,escape=0x11 "TCP:127.0.0.1:$execport"
}

cmd_log() {
    local workdir="$PWD" follow=0 f
    while [ $# -gt 0 ]; do
        case "$1" in
            --workdir) workdir="${2:?--workdir needs a path}"; shift 2 ;;
            -f|--follow) follow=1; shift ;;
            *) die "unknown option: $1" ;;
        esac
    done
    workdir="$(canon "$workdir")" || die "cannot access workdir"
    f="$(wd_dir "$workdir")/runtime/console.log"
    [ -f "$f" ] || die "no console log for $workdir (run 'up' first)"

    if [ "$follow" = 1 ]; then
        exec tail -n 200 -f "$f"
    elif [ -t 1 ] && command -v less >/dev/null; then
        exec less -R +G "$f"
    else
        exec cat "$f"
    fi
}

cmd_purge() {
    local workdir="$PWD"
    while [ $# -gt 0 ]; do
        case "$1" in
            --workdir) workdir="${2:?--workdir needs a path}"; shift 2 ;;
            *) die "unknown option: $1" ;;
        esac
    done
    workdir="$(canon "$workdir")" || die "cannot access workdir"

    local dir; dir="$(wd_dir "$workdir")"
    stop_dir "$dir"
    if [ -d "$dir" ]; then
        log "deleting Docker state for $workdir"
        rm -rf "$dir"
    fi
}

cmd_disk() {
    local op="" size="" workdir="$PWD"
    [ $# -gt 0 ] || die "usage: $0 disk increase --size SIZE [--workdir PATH]"
    op="$1"; shift
    [ "$op" = increase ] || die "unknown disk operation: $op (only 'increase' is supported)"
    while [ $# -gt 0 ]; do
        case "$1" in
            --size) size="${2:?--size needs a value}"; shift 2 ;;
            --workdir) workdir="${2:?--workdir needs a path}"; shift 2 ;;
            *) die "unknown option: $1" ;;
        esac
    done
    [ -n "$size" ] || die "usage: $0 disk increase --size SIZE [--workdir PATH]"
    # numfmt wants 50G, not 50GB/50GiB; qemu-img accepts any of them.
    local want_raw="${size%[Bb]}"
    local want
    want="$(numfmt --from=iec "${want_raw%[iI]}" 2>/dev/null)" ||
        die "invalid size: $size (try e.g. 50G)"
    workdir="$(canon "$workdir")" || die "cannot access workdir"

    local dir; dir="$(wd_dir "$workdir")"
    local img="$dir/data.img"
    [ -f "$img" ] || die "no Docker disk for $workdir (run 'up' first)"
    need qemu-img e2fsck resize2fs numfmt flock

    exec 9> "$dir/runtime/lock"
    flock 9
    local cur; cur="$(stat -c %s "$img")"
    [ "$want" -gt "$cur" ] ||
        die "new size ($size) must be larger than current ($(numfmt --to=iec --suffix=B "$cur"))"
    # A raw ext4 image can't be grown under a running guest, so stop the VM.
    # The next 'up' (any claude.sh run) boots it again with the larger disk.
    [ -z "$(read_pid "$dir")" ] || log "stopping microVM to resize its disk"
    stop_qemu "$dir"
    log "growing $img to $size"
    qemu-img resize "$img" "$size" >/dev/null
    local rc=0
    e2fsck -f -y "$img" || rc=$?
    [ "$rc" -le 1 ] || die "e2fsck failed (exit $rc); disk grown but filesystem not resized"
    resize2fs "$img"
    flock -u 9
    log "disk is now $size; the next claude.sh run boots the VM with it"
}

cmd_load_image() {
    local workdir="$PWD"
    while [ $# -gt 0 ]; do
        case "$1" in
            --workdir) workdir="${2:?--workdir needs a path}"; shift 2 ;;
            *) break ;;
        esac
    done
    [ $# -gt 0 ] || die "usage: $0 load-image [--workdir PATH] IMAGE..."
    workdir="$(canon "$workdir")" || die "cannot access workdir"

    local dir; dir="$(wd_dir "$workdir")"
    [ -f "$dir/meta.env" ] || die "no Docker VM for $workdir (run 'up' first)"
    load_meta "$dir/meta.env"
    ping_ok "$dir" || die "Docker VM is not running (run 'up' first)"

    local img
    for img in "$@"; do
        log "pulling $img on the host and loading it into the VM"
        docker pull "$img" >/dev/null
        docker save "$img" |
            DOCKER_HOST="tcp://127.0.0.1:$API_PORT" \
            DOCKER_TLS_VERIFY=1 \
            DOCKER_CERT_PATH="$dir/certs" \
            docker load
    done
}

usage() {
    cat <<EOF
Usage: $(basename "$0") <command>

  up [--share PATH] [--mount SRC TGT]... [--registries FILE] [--registry NAME[=UPSTREAM]]...
     [--run-profile-dir DIR]                  start this workdir's VM (idempotent)
  down [--workdir PATH] [--all]               stop one VM, or all (default)
  status [--workdir PATH]                     list VMs; exit 0 when all ready
  exec [--workdir PATH]                       root shell inside the VM (Ctrl-Q detaches)
  log [--workdir PATH] [-f]                   VM console log in less (-f: follow)
  purge [--workdir PATH]                      stop and delete that workdir's disk
  disk increase --size SIZE [--workdir PATH]  grow that workdir's disk (stops the VM)
  load-image [--workdir PATH] IMAGE...        host pull + docker load into the VM

State: $STATE
EOF
}

case "${1:-}" in
    up) shift; cmd_up "$@" ;;
    down) shift; cmd_down "$@" ;;
    status) shift; cmd_status "$@" ;;
    exec) shift; cmd_exec "$@" ;;
    log) shift; cmd_log "$@" ;;
    purge) shift; cmd_purge "$@" ;;
    disk) shift; cmd_disk "$@" ;;
    load-image) shift; cmd_load_image "$@" ;;
    ""|-h|--help|help) usage ;;
    *) usage >&2; exit 2 ;;
esac
