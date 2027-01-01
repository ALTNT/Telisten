#!/usr/bin/python3
"""Build Telisten and ask LiveContainer to import it over a trusted LAN."""

import argparse
import http.server
import ipaddress
import os
import pathlib
import plistlib
import runpy
import secrets
import subprocess
import sys
import threading
import time
import zipfile

import build_cache


ROOT = pathlib.Path(__file__).resolve().parents[1]
IPA = ROOT / "Telisten-LiveContainer.ipa"
# Load the existing pairing and bridge helpers without running the renewal CLI.
renew = runpy.run_path(str(ROOT / "Scripts/renew-ios.py"))


def lan_address(address):
    if not address:
        route = subprocess.check_output(["/sbin/route", "-n", "get", "default"], text=True)
        interface = next((line.split()[-1] for line in route.splitlines() if "interface:" in line), "")
        address = subprocess.run(["/usr/sbin/ipconfig", "getifaddr", interface],
                                 capture_output=True, text=True).stdout.strip()
    if not address or not any(ipaddress.IPv4Address(address) in ipaddress.IPv4Network(network)
                              for network in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")):
        raise ValueError("请用 --host 指定手机可访问的 Mac 局域网 IPv4 地址。")
    return address


def livecontainer(identifier):
    result = renew["device_info"]("device", "info", "apps", "--device", identifier)
    # SideStore adds a team suffix. Never pick LiveContainer2/3 by substring.
    matches = [app["bundleIdentifier"] for app in result["apps"]
               if app.get("name") == "LiveContainer"
               and app["bundleIdentifier"].lower().split(".")[:3] == ["com", "kdt", "livecontainer"]]
    if len(matches) != 1:
        raise RuntimeError("未找到唯一的 LiveContainer 主应用。请检查手机上的安装情况。")
    return matches[0]


def show_qr(url):
    # Core Image is built into macOS. Keep the temporary URL out of files and command arguments.
    script = '''
ObjC.import("CoreImage")
ObjC.import("AppKit")
var f = $.CIFilter.filterWithName("CIQRCodeGenerator")
f.setValueForKey($.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile, "inputMessage")
var image = $.NSBitmapImageRep.alloc.initWithCIImage(f.outputImage)
var rows = []
for (var y = 0; y < image.pixelsHigh; y++) {
    var row = ""
    for (var x = 0; x < image.pixelsWide; x++) {
        row += image.colorAtXY(x, y).redComponent > 0.5 ? "1" : "0"
    }
    rows.push(row)
}
rows.join("\\n")
'''
    print("可用手机相机扫码，或在手机上打开此临时链接：", url, flush=True)
    if not sys.stdout.isatty():
        return
    try:
        output = subprocess.check_output(["/usr/bin/osascript", "-l", "JavaScript", "-e", script],
                                         input=url, text=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return
    rows = ["111" + row + "111" for row in output.splitlines()]
    border = "1" * len(rows[0])
    rows = [border] * 3 + rows + [border] * 4
    for top, bottom in zip(rows[::2], rows[1::2]):
        print("\033[30;47m" + "".join({"00": "█", "01": "▀", "10": "▄", "11": " "}[a+b]
                                     for a, b in zip(top, bottom)) + "\033[0m")


class Download(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass  # The request path contains a one-time token.

    def do_HEAD(self):
        self.send_ipa(False)

    def do_GET(self):
        self.send_ipa(True)

    def send_ipa(self, body):
        server = self.server
        if self.path != server.path or server.finished.is_set():
            self.send_error(404)
            return
        if not server.sending.acquire(blocking=False):
            self.send_error(409)
            return
        try:
            if server.finished.is_set():
                self.send_error(410)
                return
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(len(server.data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            if body:
                self.wfile.write(server.data)
                server.finished.set()
        except OSError:
            # A cancelled transfer may be retried until the deadline.
            pass
        finally:
            server.sending.release()


def transfer(address, data, launch, timeout):
    with http.server.ThreadingHTTPServer((address, 0), Download) as server:
        server.path = "/" + secrets.token_urlsafe(24) + "/" + IPA.name
        server.data = data
        server.finished = threading.Event()
        server.sending = threading.Lock()
        url = f"livecontainer://install?url=http://{address}:{server.server_port}{server.path}"
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            deadline = time.monotonic() + timeout
            print(f"临时下载服务已启动（{address}，{timeout} 秒）。请保持手机解锁并确认导入。", flush=True)
            if launch:
                try:
                    launch(url)
                except (RuntimeError, subprocess.TimeoutExpired):
                    print("自动唤起失败，请扫码。")
                else:
                    server.finished.wait(min(8, max(0, deadline - time.monotonic())))
            if not server.finished.is_set() and time.monotonic() < deadline:
                show_qr(url)
            if not server.finished.wait(max(0, deadline - time.monotonic())):
                raise RuntimeError("IPA 传输超时。请检查同一局域网、本地网络权限和 Mac 防火墙。")
        finally:
            server.shutdown()
            worker.join()
    print("IPA 已发送，临时服务已关闭。请在 LiveContainer 中确认安装或覆盖结果。")


def main():
    parser = argparse.ArgumentParser(description="在可信局域网内发送 Telisten IPA 到 LiveContainer。")
    parser.add_argument("device", nargs="?", help="已配对的 iPhone 名称或 UDID，例如 AL14")
    parser.add_argument("--skip-build", action="store_true", help="直接使用已有的 Telisten-LiveContainer.ipa")
    parser.add_argument("--qr", action="store_true", help="仅扫码安装，无需连接已配对设备")
    parser.add_argument("--host", help="Mac 的局域网 IPv4 地址，默认使用主网络接口")
    parser.add_argument("--timeout", type=int, default=180, help="下载服务有效秒数，默认 180")
    args = parser.parse_args()
    if bool(args.device) == args.qr or args.timeout < 1:
        parser.error("请指定设备或单独使用 --qr，并设置正数超时时间。")
    address = lan_address(args.host)
    if not args.skip_build:
        if not build_cache.cache_root():
            raise RuntimeError("请先配置 .local/build-cache-image 并手动挂载共享盘。")
        subprocess.run([str(ROOT / "Scripts/build-ios-ipa.sh")], cwd=ROOT, check=True)
    # Check and serve the same file even if another build replaces the IPA later.
    with IPA.open("rb") as file:
        with zipfile.ZipFile(file) as package:
            info = plistlib.loads(package.read("Payload/Telisten.app/Info.plist"))
            if info.get("CFBundleIdentifier") != renew["BUNDLE"] or package.testzip():
                raise ValueError("IPA 标识或内容异常，请重新编译。")
        file.seek(0)
        data = file.read()
    if args.qr:
        transfer(address, data, None, args.timeout)
        return
    with renew["connected_device"](args.device) as (_, identifier, _):
        bundle = livecontainer(identifier)

        def launch(url):
            renew["device_info"]("device", "process", "launch", "--device", identifier,
                                 "--payload-url", url, bundle, timeout=min(15, args.timeout))

        transfer(address, data, launch, args.timeout)


if __name__ == "__main__":
    os.umask(0o077)
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, RuntimeError, ValueError, KeyError, subprocess.SubprocessError,
            zipfile.BadZipFile, plistlib.InvalidFileException) as error:
        sys.exit(str(error))
