#!/usr/bin/python3
"""Replay a paired iPhone's RemotePairing service on this Mac only."""

import argparse
import asyncio
import contextlib
import errno
import ipaddress
import json
import os
import pathlib
import re
import socket
import subprocess
import sys
import tempfile
import threading
import time
import uuid


DATA = pathlib.Path.home() / "Library/Application Support/Telisten/Personal"
CONFIG = DATA / "ios-bridge.json"
SERVICE = "_remotepairing._tcp"
DNS_SD = "/usr/bin/dns-sd"


def installations():
    state = DATA / "installation.json"
    if not state.exists():
        return []
    saved = json.loads(state.read_text())
    # Read the old single-device record until the next atomic registry update.
    return saved["devices"] if "devices" in saved else [saved]


def select_device(selector):
    devices = installations()
    matches = [item for item in devices if selector is None or selector in (item["udid"], item.get("name"))]
    if len(matches) != 1:
        raise RuntimeError("Select one registered iPhone by name or UDID. Use --device for bridge commands.")
    return matches[0]


def config_path(udid):
    # Keep the original phone's existing bridge file intact.
    path = DATA / ("ios-bridge-" + udid + ".json")
    if path.exists():
        return path
    if CONFIG.exists() and json.loads(CONFIG.read_text())["udid"] == udid:
        return CONFIG
    return path


def save(record):
    # Keep the phone's Bonjour identity out of the repository and other users' logs.
    with tempfile.NamedTemporaryFile(dir=DATA, delete=False, mode="w") as file:
        json.dump(record, file)
    os.replace(file.name, config_path(record["udid"]))


def lookup(instance, local_only=False):
    options = ["-i", "lo0"] if local_only else []
    result = subprocess.run([DNS_SD, *options, "-t", "3", "-L", instance, SERVICE, "local."],
                            capture_output=True, text=True, timeout=8)
    if result.returncode:
        raise RuntimeError(result.stderr.strip() or "Bonjour lookup failed.")
    # dns-sd prints the SRV target and then the space-separated RemotePairing TXT fields.
    return re.search(r"can be reached at (\S+):(\d+) \(interface (-?\d+)\)[^\n]*\n[ \t]+([^\n]+)",
                     result.stdout)


def capture(instance, device):
    udid = device["udid"]
    instance = str(uuid.UUID(instance)).upper()
    match = lookup(instance)
    if (not match or int(match[3]) <= 0 or int(match[3]) == socket.if_nametoindex("lo0")
            or match[1].startswith("telisten-")):
        raise RuntimeError("No LAN record. Keep the iPhone awake on the same Wi-Fi and retry.")
    txt = match[4].split()
    if "identifier=" + instance not in txt or any("\\" in item or "=" not in item for item in txt):
        raise RuntimeError("Unexpected RemotePairing TXT record.")
    for other in installations():
        path = config_path(other["udid"])
        if other["udid"] != udid and path.exists() and json.loads(path.read_text())["instance"] == instance:
            raise RuntimeError("This Bonjour instance belongs to another registered iPhone.")
    save({"instance": instance, "port": int(match[2]), "txt": txt, "udid": udid})
    print("Captured", match[1], "port", match[2], "for device …" + udid[-6:])
    print("Fallback disabled. Run ios_bridge.py enable IP with this phone's Tailscale address.")


def probe(address, port):
    ip = ipaddress.ip_address(address)
    if ip not in ipaddress.ip_network("100.64.0.0/10") and ip not in ipaddress.ip_network("fd7a:115c:a1e0::/48"):
        raise ValueError("Expected a Tailscale IPv4 or IPv6 address.")
    # launchd's PATH omits common Tailscale installs. Ping is only a warm-up,
    # the RemotePairing TCP connection below is the actual reachability test.
    for cli in ("/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale",
                "/Applications/Tailscale.app/Contents/MacOS/tailscale"):
        if os.access(cli, os.X_OK):
            try:
                subprocess.run([cli, "ping", "--c", "2", "--timeout", "2s", str(ip)],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=6)
            except (OSError, subprocess.TimeoutExpired):
                pass
            break
    for attempt in range(2):
        try:
            with socket.create_connection((str(ip), port), timeout=5):
                return
        except OSError as error:
            if attempt:
                raise RuntimeError(f"RemotePairing TCP {port} unreachable. Check Wi-Fi, Tailscale and the saved port: {error}") from error


async def copy_data(reader, writer):
    while data := await reader.read(65536):
        writer.write(data)
        await writer.drain()
    writer.write_eof()


def pairing_client(peer, local):
    # Never forward unrelated localhost traffic that happens to use a candidate port.
    result = subprocess.run(["/usr/sbin/lsof", "-nP", "-a", "-c", "remotepairingd",
                             "-iTCP:" + str(peer), "-Fn"], capture_output=True, text=True, timeout=4)
    return f"n[::1]:{peer}->[::1]:{local}" in result.stdout.splitlines()


async def relay(reader, writer, address, port):
    remote = None
    try:
        peer = writer.get_extra_info("peername")[1]
        local = writer.get_extra_info("sockname")[1]
        if not await asyncio.to_thread(pairing_client, peer, local):
            print("Could not verify local remotepairingd connection.", file=sys.stderr, flush=True)
            return
        upstream, remote = await asyncio.wait_for(asyncio.open_connection(address, port), 8)
        await asyncio.gather(copy_data(reader, remote), copy_data(upstream, writer))
    except (OSError, asyncio.TimeoutError, subprocess.TimeoutExpired) as error:
        print(f"Tailscale relay TCP {port}: {error}", file=sys.stderr, flush=True)
    finally:
        writer.close()
        if remote:
            remote.close()


def tunnel_port(start):
    # CoreDevice logs the negotiated TCP port before connecting to the loopback relay.
    predicate = 'process == "remotepairingd" AND eventMessage CONTAINS "Got tunnel address"'
    result = subprocess.run(["/usr/bin/log", "show", "--start", start, "--style", "compact",
                             "--predicate", predicate], capture_output=True, text=True, timeout=8)
    if result.returncode:
        raise RuntimeError("Cannot read CoreDevice tunnel events: " + result.stderr.strip())
    ports = re.findall(r"Got tunnel address: '::1%lo0', port: (\d+)", result.stdout)
    return int(ports[-1]) if ports else None


async def listen(address, port, local_port):
    return await asyncio.start_server(lambda r, w: relay(r, w, address, port), "::1", local_port)


@contextlib.contextmanager
def bridge(record):
    address = record["address"]
    probe(address, record["port"])
    loop = asyncio.new_event_loop()
    worker = threading.Thread(target=loop.run_forever, daemon=True)
    worker.start()
    control = None
    tunnels = []
    start = time.strftime("%Y-%m-%d %H:%M:%S")

    def submit(coroutine):
        return asyncio.run_coroutine_threadsafe(coroutine, loop).result(timeout=10)

    async def refresh(port):
        for server in tunnels:
            server.close()
        tunnels.clear()
        # iOS allocates consecutive ephemeral ports. Skip occupied ports, never take them over.
        for offset in range(1, 9):
            candidate = 49152 + (port + offset - 49152) % 16384
            try:
                tunnels.append(await listen(address, candidate, candidate))
            except OSError as error:
                if error.errno != errno.EADDRINUSE:
                    raise

    def retry():
        port = tunnel_port(start)
        if port and 49152 <= port <= 65535:
            submit(refresh(port))

    async def shutdown():
        for server in tunnels:
            server.close()
        tasks = asyncio.all_tasks() - {asyncio.current_task()}
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        await loop.shutdown_default_executor()

    try:
        control = submit(listen(address, record["port"], 0))
        port = control.sockets[0].getsockname()[1]
        # Network.framework scopes connections to the discovery interface. Keep both
        # the proxy record and its TCP listeners on the Mac's loopback interface.
        host = "telisten-" + record["instance"].lower() + ".local."
        command = [DNS_SD, "-i", "lo0", "-t", "3600", "-P", record["instance"], SERVICE,
                   "local.", str(port), host, "::1", *record["txt"]]
        with subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as process:
            try:
                time.sleep(1)
                match = lookup(record["instance"], local_only=True)
                if process.poll() is not None or not match or match[1].lower() != host or int(match[2]) != port:
                    raise RuntimeError("Local Bonjour registration failed. Check for a conflicting service.")
                print("Local RemotePairing record active via Tailscale.", flush=True)
                yield retry
            finally:
                process.terminate()
    finally:
        if control:
            loop.call_soon_threadsafe(control.close)
        submit(shutdown())
        loop.call_soon_threadsafe(loop.stop)
        worker.join()
        loop.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    commands.add_parser("capture").add_argument("instance", help="RemotePairing UUID on the local Wi-Fi")
    commands.add_parser("enable").add_argument("address", help="iPhone Tailscale IP")
    commands.add_parser("disable")
    for command in commands.choices.values():
        command.add_argument("--device", help="registered iPhone name or UDID")
    args = parser.parse_args()
    device = select_device(args.device)
    if args.action == "capture":
        capture(args.instance, device)
        return
    path = config_path(device["udid"])
    if not path.exists():
        raise RuntimeError("Run ios_bridge.py capture INSTANCE first.")
    record = json.loads(path.read_text())
    if record["udid"] != device["udid"]:
        raise RuntimeError("Bridge device mismatch.")
    if args.action == "disable":
        record.pop("address", None)
        save(record)
        print("Tailscale fallback disabled.")
    elif args.action == "enable":
        probe(args.address, record["port"])
        record["address"] = args.address
        save(record)
        print("Tailscale fallback enabled. Test with renew-ios.py check DEVICE off the local Wi-Fi.")


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
    except (OSError, RuntimeError, ValueError, KeyError, subprocess.TimeoutExpired) as error:
        sys.exit(str(error))
