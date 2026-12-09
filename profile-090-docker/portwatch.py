import asyncio, json, os, socket, subprocess, sys

socks_port = int(os.environ["AGENT_DOCKER_VM_SOCKS_PORT"])
guest_addr = os.environ.get("AGENT_DOCKER_VM_GUEST_ADDR", "10.0.2.15")
servers = {}
container_ports = {}


def log(msg):
    print(f"[portwatch] {msg}", file=sys.stderr, flush=True)


def published(container):
    # Docker reports one entry per "port/proto", null when nothing is bound.
    try:
        out = subprocess.run(
            ["docker", "inspect", "--format", "{{json .NetworkSettings.Ports}}", container],
            capture_output=True, text=True, timeout=15)
        ports = (json.loads(out.stdout) or {}) if out.returncode == 0 else {}
    except (OSError, ValueError):
        return []
    found = []
    for spec, binds in ports.items():
        if not spec.endswith("/tcp"):
            continue
        for bind in binds or []:
            if bind.get("HostPort"):
                found.append(int(bind["HostPort"]))
                break
    return found


async def socks_open(port):
    reader, writer = await asyncio.open_connection("host.docker.internal", socks_port)
    writer.write(b"\x05\x01\x00")
    await writer.drain()
    if await reader.readexactly(2) != b"\x05\x00":
        raise OSError("SOCKS5 method rejected")
    writer.write(b"\x05\x01\x00\x01" + socket.inet_aton(guest_addr) + port.to_bytes(2, "big"))
    await writer.drain()
    _, reply, _, atyp = await reader.readexactly(4)
    if reply != 0:
        raise OSError(f"SOCKS5 connect failed ({reply})")
    if atyp == 1:
        await reader.readexactly(6)
    elif atyp == 4:
        await reader.readexactly(18)
    elif atyp == 3:
        await reader.readexactly((await reader.readexactly(1))[0] + 2)
    return reader, writer


async def pipe(src, dst):
    # Half-close: an EOF one way must not tear down the other direction, so
    # shut our write side instead of closing the socket.
    try:
        while data := await src.read(65536):
            dst.write(data)
            await dst.drain()
    except ConnectionError:
        pass
    finally:
        try:
            await dst.drain()
            sock = dst.transport.get_extra_info("socket")
            if sock is not None:
                sock.shutdown(socket.SHUT_WR)
        except (OSError, RuntimeError):
            pass


async def handle(local_r, local_w, port):
    try:
        remote_r, remote_w = await socks_open(port)
    except (OSError, asyncio.IncompleteReadError) as exc:
        log(f"{port}: {exc}")
        local_w.close()
        return
    await asyncio.gather(pipe(local_r, remote_w), pipe(remote_r, local_w))
    local_w.close()
    remote_w.close()


async def add(container):
    ports = published(container)
    container_ports[container] = ports
    for port in ports:
        if port in servers:
            continue
        try:
            servers[port] = await asyncio.start_server(
                lambda r, w, p=port: handle(r, w, p), "127.0.0.1", port)
        except OSError as exc:
            log(f"{port}: cannot listen: {exc}")
            continue
        log(f"{container[:12]}: 127.0.0.1:{port} -> {guest_addr}:{port}")


def drop(container):
    for port in container_ports.pop(container, []):
        server = servers.pop(port, None)
        if server is not None:
            server.close()
            log(f"{container[:12]}: stopped 127.0.0.1:{port}")


async def watch():
    proc = await asyncio.create_subprocess_exec(
        "docker", "events", "--filter", "type=container",
        "--filter", "event=start", "--filter", "event=die", "--filter", "event=destroy",
        "--format", "{{.Action}} {{.Actor.ID}}",
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL)
    async for line in proc.stdout:
        fields = line.decode().split()
        if len(fields) < 2:
            continue
        action, container = fields[0], fields[1]
        if action in ("start", "restart"):
            await add(container)
        elif action in ("die", "destroy"):
            drop(container)


async def main():
    # Full IDs: the events stream reports full IDs, so a short ID here would
    # never match its own destroy event.
    out = subprocess.run(["docker", "ps", "--no-trunc", "-q"], capture_output=True, text=True, timeout=15)
    for container in out.stdout.split():
        await add(container)
    await watch()


asyncio.run(main())
