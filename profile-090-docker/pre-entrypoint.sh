#!/usr/bin/env bash
# Runs INSIDE the sandbox before Claude starts. Keep the client certs private
# and start one pull-through registry per configured upstream on loopback;
# everything the VM pulls is fetched by these processes, so it goes through the
# sandbox network policy.
set -euo pipefail

mkdir -p /sandbox/.docker /sandbox/.registry/data
chmod 700 /sandbox/.docker
chmod 600 /sandbox/.docker/key.pem 2>/dev/null || true
chmod 644 /sandbox/.docker/ca.pem /sandbox/.docker/cert.pem 2>/dev/null || true

MAP=/sandbox/.registry/registries
[ -r "$MAP" ] || { echo "[docker-vm] warning: no registry map uploaded" >&2; exit 0; }

registry_up() { curl -s --max-time 1 -o /dev/null "http://127.0.0.1:$1/v2/"; }

# TSV from the host: registry name, upstream URL, loopback listen port.
while IFS=$'\t' read -r name upstream port _; do
    [ -n "$name" ] || continue
    cfg="/sandbox/.registry/config-$name.yml"
    {
        printf 'version: 0.1\n'
        printf 'log:\n  level: error\n'
        printf 'storage:\n  filesystem:\n    rootdirectory: /sandbox/.registry/data/%s\n' "$name"
        printf 'http:\n  addr: 127.0.0.1:%s\n' "$port"
        printf 'proxy:\n  remoteurl: %s\n' "$upstream"
    } > "$cfg"

    if ! registry_up "$port"; then
        nohup /usr/local/bin/registry serve "$cfg" \
            > "/sandbox/.registry/$name.log" 2>&1 &
    fi
done < "$MAP"

# One forwarded port serves every registry (openshell takes a single
# --forward): the host sends "REG <name>\n" first and this routes the rest of
# the byte stream to that registry's loopback cache.
FWD="$(cat /sandbox/.registry/forward-port 2>/dev/null || true)"
if [ -n "$FWD" ]; then
    cat > /sandbox/.registry/demux.py <<'PY'
import asyncio, sys

fwd = int(sys.argv[1])
ports = {}
for line in open("/sandbox/.registry/registries"):
    f = line.rstrip("\n").split("\t")
    if len(f) >= 3:
        ports[f[0]] = int(f[2])

async def pipe(r, w):
    try:
        while data := await r.read(65536):
            w.write(data)
            await w.drain()
    except (ConnectionError, asyncio.CancelledError):
        pass
    finally:
        w.close()

async def handle(r, w):
    try:
        head = (await asyncio.wait_for(r.readline(), 10)).decode().split()
        if len(head) != 2 or head[0] != "REG" or head[1] not in ports:
            w.close(); return
        ur, uw = await asyncio.open_connection("127.0.0.1", ports[head[1]])
    except (OSError, asyncio.TimeoutError):
        w.close(); return
    await asyncio.gather(pipe(r, uw), pipe(ur, w))

async def main():
    srv = await asyncio.start_server(handle, "127.0.0.1", fwd)
    async with srv:
        await srv.serve_forever()

asyncio.run(main())
PY
    if ! (exec 3<>"/dev/tcp/127.0.0.1/$FWD") 2>/dev/null; then
        nohup python3 /sandbox/.registry/demux.py "$FWD" \
            > /sandbox/.registry/demux.log 2>&1 &
    fi
else
    echo "[docker-vm] warning: no forward port uploaded; the VM cannot reach the registries" >&2
fi

# Published container ports: watch the VM's daemon and mirror every published
# TCP port on sandbox loopback, through the VM's SOCKS proxy. `docker run -p
# 8080:80` is then reachable as 127.0.0.1:8080 in here, with no per-port
# forward and no host port. The proxy connects in the VM, so the target is the
# published port on the VM's own address.
if [ -n "${AGENT_DOCKER_VM_SOCKS_PORT:-}" ]; then
    nohup python3 /sandbox/portwatch.py \
        > /sandbox/.registry/portwatch.log 2>&1 &
else
    echo "[docker-vm] warning: no port proxy; container ports are not forwarded" >&2
fi

for _ in $(seq 1 50); do
    all_up=1
    while IFS=$'\t' read -r name upstream port _; do
        [ -n "$name" ] || continue
        registry_up "$port" || { all_up=0; break; }
    done < "$MAP"
    [ "$all_up" = 1 ] && exit 0
    sleep 0.2
done
echo "[docker-vm] warning: not every registry started; see /sandbox/.registry/*.log" >&2
