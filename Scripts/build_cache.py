"""Mount this checkout's optional build cache before starting Xcode."""

import fcntl
import os
import pathlib
import plistlib
import subprocess
import sys
import tempfile


CONFIG = pathlib.Path(__file__).resolve().parents[1] / ".local/build-cache-image"


def cache_root():
    if not CONFIG.exists():
        return None

    try:
        return _mounted_cache()
    except (OSError, RuntimeError, subprocess.TimeoutExpired) as error:
        raise RuntimeError(f"共享编译缓存不可用，请手动挂载共享盘并检查缓存镜像后再编译。{error}") from error


def _mounted_cache():
    # The iOS renewal job and a manual Mac build may start at the same time.
    with CONFIG.open() as config:
        fcntl.flock(config, fcntl.LOCK_EX)
        image = pathlib.Path(config.read().strip())
        if not image.is_absolute() or not image.is_dir() or image.suffix != ".sparsebundle":
            raise RuntimeError(f"Build cache unavailable. Check the mounted share: {image}")
        volume = pathlib.Path("/Volumes") / image.stem
        if not volume.exists():
            result = subprocess.run(["/usr/bin/hdiutil", "attach", "-nobrowse", "-mountpoint",
                                     str(volume), str(image)], stdout=subprocess.DEVNULL, timeout=120)
            if result.returncode:
                raise RuntimeError(f"Could not mount build cache: {image}")

        # Never write to a local directory or an unrelated volume with the same name.
        info = subprocess.run(["/usr/bin/hdiutil", "info", "-plist"], capture_output=True, timeout=30)
        if info.returncode == 0 and os.path.ismount(volume):
            for item in plistlib.loads(info.stdout)["images"]:
                if item.get("image-path") == str(image) and any(
                        entry.get("mount-point") == str(volume) for entry in item["system-entities"]):
                    # A network-backed image can stay mounted after writes start failing.
                    try:
                        with tempfile.TemporaryDirectory(dir=volume, prefix=".telisten-check-"):
                            pass
                    except OSError as error:
                        raise RuntimeError(f"Cannot create or remove a directory on {volume}: "
                                           f"{error.strerror}. Check the disk image and share.") from error
                    return volume
        raise RuntimeError(f"Expected {image} at {volume}. Check the mounted disk image.")


if __name__ == "__main__":
    try:
        print(cache_root() or "/private/tmp")
    except (OSError, RuntimeError, subprocess.TimeoutExpired) as error:
        sys.exit(str(error))
