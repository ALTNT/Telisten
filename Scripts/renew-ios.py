#!/usr/bin/python3
"""Build, install and periodically renew Telisten for paired iPhones."""

import argparse
import contextlib
import datetime
import fcntl
import json
import os
import pathlib
import plistlib
import subprocess
import sys
import tempfile
import time

import ios_bridge


ROOT = pathlib.Path(__file__).resolve().parents[1]
HOME = pathlib.Path.home()
LABEL = "com.telisten.player.personal-renewal"
DATA = HOME / "Library/Application Support/Telisten/Personal"
STATE = DATA / "installation.json"
AGENT = HOME / "Library/LaunchAgents" / (LABEL + ".plist")
LAUNCHER = ROOT / "Scripts/Telisten iOS Renewal"
DOMAIN = "gui/" + str(os.getuid())
BUNDLE = "com.telisten.player"
WINDOW = 48 * 3600


def date(value):
    return datetime.datetime.fromtimestamp(value).astimezone().isoformat(timespec="seconds")


def notify(message):
    # Pass text as an argument, never as executable AppleScript.
    script = '''on run argv
        display notification (item 1 of argv) with title "Telisten · iOS 自动续签"
    end run'''
    try:
        subprocess.run(["/usr/bin/osascript", "-e", script, message], check=True, timeout=10)
    except (OSError, subprocess.SubprocessError) as error:
        print("Notification unavailable:", error, file=sys.stderr)
        return False
    return True


def label(device):
    return device.get("name") or "…" + device["udid"][-6:]


def check_path(device):
    return DATA / ("last-check-" + device["udid"] + ".json")


def report(device, result, message):
    path = check_path(device)
    message = label(device) + " · " + message
    # Keep hourly checks quiet and remind at most once per 12 hours for the same failure.
    now = time.time()
    record = {"time": now, "result": result, "message": message}
    try:
        if result == "failed" and path.exists():
            try:
                previous = json.loads(path.read_text())
            except ValueError:
                previous = {}
            if previous.get("message") == message and now - previous.get("notified", 0) < 12 * 3600:
                record["notified"] = previous["notified"]
        if result != "idle" and "notified" not in record and notify(message):
            record["notified"] = now
        temporary = path.with_suffix(".tmp")
        temporary.write_text(json.dumps(record, ensure_ascii=False))
        temporary.replace(path)
    except OSError as error:
        print("Cannot record renewal status:", error, file=sys.stderr)


def failure_message(error):
    # Device errors may include private identifiers. Keep details in the local log.
    detail = str(error)
    if "reused the old profile" in detail:
        return "Xcode 仍在使用旧描述文件，有效期未延长。下次检查会重试。"
    if "not installed" in detail:
        return "未在手机上找到 Telisten，已跳过续签。"
    if "paired iPhone" in detail or "CoreDeviceError" in detail:
        return "无法连接或安装到 iPhone。请检查设备连接和锁屏状态，稍后会重试。"
    if "Xcode" in detail or "signing team" in detail.lower():
        return "构建或签名失败。请在 Xcode 中检查账号、签名和依赖。"
    return "续签失败，请查看 renew.log。下次检查会重试。"


def run(*command, timeout=60):
    result = subprocess.run(command, cwd=ROOT, capture_output=True, timeout=timeout)
    if result.returncode:
        # Build output can contain expanded settings, including Telegram credentials.
        if command[0] == "xcodebuild":
            raise RuntimeError("Xcode build/settings failed. Run Telisten-Personal in Xcode to check signing, account and packages.")
        detail = (result.stderr or result.stdout).decode(errors="replace").strip()
        raise RuntimeError(detail[-900:] or f"{command[0]} exited with {result.returncode}")
    return result.stdout


def device_info(*args, timeout=20):
    with tempfile.TemporaryDirectory() as directory:
        output = pathlib.Path(directory) / "device.json"
        run("xcrun", "devicectl", *args, "--timeout", str(timeout),
            "--json-output", str(output), timeout=timeout + 15)
        response = json.loads(output.read_bytes())
        if response["info"]["outcome"] != "success":
            raise RuntimeError("Device command failed.")
        return response.get("result", {})


def paired_device(selector):
    matches = []
    for device in device_info("list", "devices")["devices"]:
        hardware = device["hardwareProperties"]
        connection = device["connectionProperties"]
        if connection.get("pairingState") != "paired" or not hardware.get("productType", "").startswith("iPhone"):
            continue
        name = device["deviceProperties"].get("name")
        udid = hardware.get("udid")
        if udid and selector in (name, udid):
            matches.append((udid, device["identifier"], name))
    # An ambiguous name must not trigger bridge fallback to one of the phones.
    if len(matches) > 1:
        raise ValueError("Multiple paired iPhones match. Use the full UDID.")
    if not matches:
        raise RuntimeError("No matching paired iPhone. Check Xcode > Devices and Simulators or use its UDID.")
    return matches[0]


def find_device(selector):
    return paired_device(selector)[:2]


@contextlib.contextmanager
def connected_device(selector, previous=None):
    expected = previous["udid"] if previous else None

    def connect():
        nonlocal expected
        udid, identifier = find_device(selector)
        if expected and udid != expected:
            raise ValueError("The paired device does not match the expected iPhone.")
        # Keep the same target if discovery succeeds but the reachability check fails.
        expected = udid
        # A remembered pairing alone doesn't imply that the iPhone is reachable.
        if previous:
            info = device_info("device", "info", "apps", "--device", identifier, "--bundle-id", BUNDLE)
        else:
            info = device_info("device", "info", "lockState", "--device", identifier)
        return udid, identifier, info

    with contextlib.ExitStack() as stack:
        try:
            device = connect()
        except (RuntimeError, subprocess.TimeoutExpired):
            if not expected:
                matches = [item for item in ios_bridge.installations()
                           if selector in (item["udid"], item.get("name"))]
                if len(matches) != 1:
                    raise
                expected = matches[0]["udid"]
            path = ios_bridge.config_path(expected)
            if not path.exists():
                raise
            record = json.loads(path.read_text())
            if not record.get("address") or record["udid"] != expected:
                raise
            selector = expected
            # A manual check can overlap the hourly job. Only one process may publish the proxy.
            lock = stack.enter_context(ios_bridge.CONFIG.with_suffix(".lock").open("a"))
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                raise RuntimeError("Another Tailscale bridge is active. Try again later.") from error
            print("Direct connection failed. Trying Tailscale…", flush=True)
            retry = stack.enter_context(ios_bridge.bridge(record))
            # CoreDevice updates its device list asynchronously after Bonjour registration.
            deadline = time.monotonic() + 30
            while True:
                try:
                    device = connect()
                    break
                except (RuntimeError, subprocess.TimeoutExpired):
                    if time.monotonic() >= deadline:
                        raise
                    retry()
                    time.sleep(2)
        # Never retry a build or an installation as a connection failure.
        yield device


def build(udid, expected_team):
    # Keep Xcode's default DerivedData and reuse the existing package/build cache.
    command = ["xcodebuild", "-project", "Telisten.xcodeproj", "-scheme", "Telisten-Personal",
               "-configuration", "Personal", "-destination", "platform=iOS,id=" + udid,
               "-destination-timeout", "30", "-disableAutomaticPackageResolution",
               "-skipPackageUpdates", "SWIFT_EMIT_LOC_STRINGS=NO"]
    settings = json.loads(run(*command, "-showBuildSettings", "-json", timeout=180))
    target = next(item["buildSettings"] for item in settings if item["target"] == "Telisten-iOS")
    if target["PRODUCT_BUNDLE_IDENTIFIER"] != BUNDLE or target["CONFIGURATION"] != "Personal":
        raise RuntimeError("Unexpected Personal target or bundle identifier.")
    if expected_team and target["DEVELOPMENT_TEAM"] != expected_team:
        raise RuntimeError("The project's signing team changed. Skipping automatic signing.")
    print("Building Telisten-Personal with Xcode automatic signing…", flush=True)
    run(*command, "-allowProvisioningUpdates", "-quiet", "build", timeout=2700)
    return pathlib.Path(target["TARGET_BUILD_DIR"]) / target["FULL_PRODUCT_NAME"]


def verify(app, udid):
    run("codesign", "--verify", "--deep", "--strict", str(app))
    info = plistlib.loads((app / "Info.plist").read_bytes())
    if info["CFBundleIdentifier"] != BUNDLE:
        raise RuntimeError("Unexpected app identifier.")
    if not info.get("TelegramAPIID") or not info.get("TelegramAPIHash"):
        raise RuntimeError("Missing Telegram credentials. Run ./Scripts/generate-local-config.sh first.")
    profile = plistlib.loads(run("security", "cms", "-D", "-i", str(app / "embedded.mobileprovision")))
    signed = plistlib.loads(run("codesign", "-d", "--entitlements", "-", "--xml", str(app)))
    team = signed["com.apple.developer.team-identifier"]
    app_id = team + "." + BUNDLE
    if (not profile.get("LocalProvision") or udid not in profile.get("ProvisionedDevices", [])
            or signed["application-identifier"] != app_id
            or profile["Entitlements"]["application-identifier"] != app_id):
        raise RuntimeError("Expected a Personal Team profile for this iPhone and app.")
    expires = profile["ExpirationDate"].replace(tzinfo=datetime.timezone.utc).timestamp()
    if expires <= time.time():
        raise RuntimeError("The built provisioning profile has expired. Check Xcode > Accounts.")
    return {"udid": udid, "team": team, "expires": expires}


def registered_devices():
    devices = ios_bridge.installations()
    if not devices:
        raise RuntimeError("No recorded install. Run install DEVICE once before enabling renewal.")
    return devices


def save_devices(devices):
    # All registry writes are serialized by install.lock, including manual installs.
    legacy = DATA / "last-check.json"
    if STATE.exists() and legacy.exists():
        old = json.loads(STATE.read_text())
        if "udid" in old and not check_path(old).exists():
            check_path(old).write_bytes(legacy.read_bytes())
    temporary = STATE.with_suffix(".tmp")
    temporary.write_text(json.dumps({"devices": devices}, ensure_ascii=False))
    temporary.replace(STATE)


def track(selector):
    devices = registered_devices()
    udid, _, name = paired_device(selector)
    for device in devices:
        if device["udid"] == udid:
            device["name"] = name
            break
    else:
        teams = {item["team"] for item in devices}
        if len(teams) != 1:
            raise RuntimeError("Multiple signing teams. Use install DEVICE to register this phone.")
        # Xcode's installed apps list does not provide the embedded profile expiry.
        devices.append({"udid": udid, "name": name, "team": teams.pop(), "expires": None})
    save_devices(devices)
    print("Tracking", name, "…" + udid[-6:])


def renew_all():
    failures = []
    # An existing job can outlive the last untrack command.
    devices = ios_bridge.installations()
    if not devices:
        print("No tracked devices. Run install DEVICE to register an iPhone.")
        return
    for previous in devices:
        print("Checking", label(previous), flush=True)
        try:
            install(previous=previous)
        except Exception as error:
            report(previous, "failed", failure_message(error))
            failures.append(f"{label(previous)}: {error}")
    if failures:
        raise RuntimeError("\n".join(failures))


def install(selector=None, previous=None):
    if previous and previous["expires"] is not None and previous["expires"] - time.time() > WINDOW:
        print("Not due. Expires", date(previous["expires"]))
        report(previous, "idle", "未到续签时间，已跳过。")
        return
    with connected_device(previous["udid"] if previous else selector, previous) as (udid, identifier, info):
        if previous and not any(app.get("bundleIdentifier") == BUNDLE for app in info["apps"]):
            raise RuntimeError("Telisten is not installed. Skipping automatic installation.")
        name = previous.get("name") if previous else paired_device(udid)[2]
        install_connected(udid, identifier, previous, name)


def install_connected(udid, identifier, previous, name):
    app = build(udid, previous["team"] if previous else None)
    current = verify(app, udid)
    if previous:
        if current["team"] != previous["team"]:
            raise RuntimeError("Signing team changed. Skipping automatic installation.")
        if previous["expires"] is not None and current["expires"] <= previous["expires"]:
            raise RuntimeError("Xcode reused the old profile. No installation. Will retry on the next check.")
    device_info("device", "install", "app", "--device", identifier, str(app), timeout=180)
    # Advance the renewal clock only after devicectl confirms a successful install.
    current["name"] = name
    devices = ios_bridge.installations()
    devices = [item for item in devices if item["udid"] != udid]
    save_devices(devices + [current])
    print("Installed Telisten Personal. Profile expires", date(current["expires"]))
    if previous:
        expiry = datetime.datetime.fromtimestamp(current["expires"]).strftime("%Y-%m-%d %H:%M")
        action = "首次同步成功" if previous["expires"] is None else "续签成功"
        report(current, "success", f"{action}，已覆盖安装。新签名有效期至 {expiry}。")


def enable():
    registered_devices()
    if not os.access(LAUNCHER, os.X_OK):
        raise RuntimeError(f"Missing or non-executable launcher: {LAUNCHER}")
    AGENT.parent.mkdir(parents=True, exist_ok=True)
    job = {
        "Label": LABEL,
        "ProgramArguments": [str(LAUNCHER)],
        "RunAtLoad": True,
        "StartInterval": 3600,
        "ProcessType": "Background",
        "StandardOutPath": str(DATA / "renew.log"),
        "StandardErrorPath": str(DATA / "renew.log"),
    }
    if AGENT.exists():
        raise RuntimeError("LaunchAgent already exists. Run disable before enabling it again.")
    with AGENT.open("xb") as file:
        plistlib.dump(job, file)
    try:
        run("launchctl", "bootstrap", DOMAIN, str(AGENT))
    except Exception:
        AGENT.unlink()
        raise
    print("Hourly renewal enabled. Log:", DATA / "renew.log")
    notify("已启用每小时检查。进入到期前 48 小时后才尝试续签。")


def loaded():
    return subprocess.run(["launchctl", "print", DOMAIN + "/" + LABEL],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    for action in ("install", "check", "track", "untrack"):
        commands.add_parser(action).add_argument("device", help="paired iPhone name or UDID")
    for action in ("renew", "enable", "disable", "status", "test-notification"):
        commands.add_parser(action)
    args = parser.parse_args()
    if args.action == "test-notification":
        if not notify("测试通知。续签成功或出现问题时会在这里提醒你。"):
            raise RuntimeError("Unable to send a test notification.")
        return
    if args.action == "check":
        with connected_device(args.device) as (_, _, info):
            print(info)
        print("iPhone reachable. No build or install performed.")
        return
    if args.action == "status":
        print("Hourly job:", "loaded" if loaded() else "not loaded")
        devices = ios_bridge.installations()
        if not devices:
            print("No install recorded.")
        for saved in devices:
            expiry = date(saved["expires"]) if saved["expires"] is not None else "pending first sync"
            print("Device", saved.get("name") or "", "…" + saved["udid"][-6:], "Team:", saved["team"],
                  "Last installed profile expires:", expiry)
            path = ios_bridge.config_path(saved["udid"])
            print("Tailscale:", "enabled" if path.exists() and json.loads(path.read_text()).get("address") else "off")
            path = check_path(saved)
            if path.exists():
                last = json.loads(path.read_text())
                print("Last renewal check:", date(last["time"]), last["message"])
        print("Log:", DATA / "renew.log")
        return
    if args.action == "disable":
        if loaded():
            run("launchctl", "bootout", DOMAIN + "/" + LABEL)
        AGENT.unlink(missing_ok=True)
        print("Hourly renewal disabled. App and installation record retained.")
        return
    DATA.mkdir(parents=True, exist_ok=True)
    if args.action == "enable":
        enable()
        return
    print(date(time.time()), args.action, flush=True)
    with (DATA / "install.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if args.action == "track":
            track(args.device)
        elif args.action == "untrack":
            device = ios_bridge.select_device(args.device)
            save_devices([item for item in registered_devices() if item["udid"] != device["udid"]])
            print("Stopped tracking", label(device), "App and bridge configuration retained.")
        elif args.action == "renew":
            renew_all()
        else:
            install(args.device)


if __name__ == "__main__":
    os.umask(0o077)
    try:
        main()
    except BlockingIOError:
        sys.exit("Another Telisten installation is already running.")
    except (OSError, RuntimeError, ValueError, KeyError, StopIteration, subprocess.TimeoutExpired) as error:
        sys.exit(f"{date(time.time())} {error}")
