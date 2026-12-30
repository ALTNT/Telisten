#!/usr/bin/env python3
"""Refresh a development-signed Telisten.app without rebuilding it."""

import argparse
import ctypes
import datetime
import hashlib
import os
import pathlib
import plistlib
import re
import shutil
import subprocess
import tempfile


def matching_profile(entitlements, identities, device=None):
    app_id = entitlements["com.apple.application-identifier"]
    team_id = entitlements["com.apple.developer.team-identifier"]
    groups = entitlements["keychain-access-groups"]
    now = datetime.datetime.now(datetime.timezone.utc)
    profile_dirs = (
        pathlib.Path.home() / "Library/Developer/Xcode/UserData/Provisioning Profiles",
        pathlib.Path.home() / "Library/MobileDevice/Provisioning Profiles",
    )
    candidates = []
    for directory in profile_dirs:
        for path in sorted(directory.glob("*.provisionprofile")):
            result = subprocess.run(
                ["/usr/bin/security", "cms", "-D", "-i", str(path)], capture_output=True
            )
            if result.returncode:
                continue
            profile = plistlib.loads(result.stdout)
            allowed = profile.get("Entitlements", {})
            expires = profile["ExpirationDate"].replace(tzinfo=datetime.timezone.utc)
            if (
                expires <= now
                or (device and (not profile.get("LocalProvision")
                                or device not in profile.get("ProvisionedDevices", [])))
                or allowed.get("com.apple.application-identifier") != app_id
                or allowed.get("com.apple.developer.team-identifier") != team_id
            ):
                continue
            allowed_groups = allowed.get("keychain-access-groups", [])
            # Xcode may authorize the existing Keychain group with a team wildcard.
            if not all(
                any(pattern == group or (
                    pattern.endswith("*") and group.startswith(pattern[:-1])
                ) for pattern in allowed_groups)
                for group in groups
            ):
                continue
            for certificate in profile["DeveloperCertificates"]:
                fingerprint = hashlib.sha1(certificate).hexdigest().upper()
                if fingerprint in identities:
                    candidates.append((expires, path, fingerprint))

    return max(candidates, default=None)


def select_profile(entitlements, identities):
    candidate = matching_profile(entitlements, identities)
    if not candidate:
        raise SystemExit(
            "No unexpired Xcode profile matches Telisten and an available Apple Development identity.\n"
            "In Xcode, select Telisten-macOS > Signing & Capabilities, use the original team "
            "with automatic signing, and resolve any signing errors before trying again."
        )
    return candidate


def copy_app(source, destination):
    subprocess.run([
        "/usr/bin/ditto", "--norsrc", "--noextattr", str(source), str(destination)
    ], check=True)


def verify_app(app):
    subprocess.run([
        "/usr/bin/codesign", "--verify", "--deep", "--strict", "--verbose=2", str(app)
    ], check=True)


def swap_app(staged, destination):
    # RENAME_SWAP fails if the destination has been removed during renewal.
    rename_swap = 0x00000002  # RENAME_SWAP from the macOS SDK.
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
    rename.restype = ctypes.c_int
    if rename(os.fsencode(staged), os.fsencode(destination), rename_swap) != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(destination))


def install_app(source, destination):
    # Stage on the same volume so an existing app can be replaced atomically.
    staging_dir = pathlib.Path(tempfile.mkdtemp(prefix=".Telisten-install.", dir=destination.parent))
    staged = staging_dir / destination.name
    try:
        copy_app(source, staged)
        verify_app(staged)
        if destination.exists() or destination.is_symlink():
            swap_app(staged, destination)
        else:
            staged.rename(destination)
    finally:
        shutil.rmtree(staging_dir, ignore_errors=True)
        if staging_dir.exists():
            print(f"Could not remove temporary installation directory: {staging_dir}")


def signing_inputs(source):
    identity_output = subprocess.check_output(
        ["/usr/bin/security", "find-identity", "-v", "-p", "codesigning"], text=True
    )
    identities = set(re.findall(
        r'^\s*\d+\) ([A-F0-9]{40}) "Apple Development:', identity_output, re.MULTILINE
    ))
    if not identities:
        raise SystemExit(
            "No usable Apple Development identity. In Xcode > Settings > Accounts > "
            "Manage Certificates, check the original team's certificate and private key."
        )

    raw_entitlements = subprocess.check_output(
        ["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", str(source)]
    )
    entitlements = plistlib.loads(raw_entitlements)
    if not all(key in entitlements for key in (
        "com.apple.application-identifier", "com.apple.developer.team-identifier",
        "keychain-access-groups",
    )):
        raise SystemExit("Could not find Telisten's original signing identity and Keychain groups.")
    return raw_entitlements, identities


def sign_copy(source, app, raw_entitlements, profile, identity):
    work = app.parent
    framework = pathlib.Path("Contents/Frameworks/TDLibFramework.framework")
    entitlements_path = work / "entitlements.plist"
    entitlements_path.write_bytes(raw_entitlements)
    signing = ["/usr/bin/codesign", "--force", "--sign", identity, "--options", "runtime"]
    copy_app(source, app)
    (app / "Contents/embedded.provisionprofile").write_bytes(profile.read_bytes())
    # Sign the embedded framework first so the app seals its new signature.
    subprocess.run(signing + [str(app / framework)], check=True)
    subprocess.run(signing + ["--entitlements", str(entitlements_path), str(app)], check=True)
    verify_app(app)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", nargs="?", type=pathlib.Path, default="/Applications/Telisten.app")
    parser.add_argument(
        "--install", action="store_true", help="install the verified copy in /Applications"
    )
    args = parser.parse_args()
    source = args.app.expanduser().resolve()
    info_path = source / "Contents/Info.plist"
    framework = pathlib.Path("Contents/Frameworks/TDLibFramework.framework")
    if not info_path.is_file() or not (source / framework).is_dir():
        raise SystemExit(f"Telisten.app and its TDLib framework were not found at {source}")
    if plistlib.loads(info_path.read_bytes()).get("CFBundleIdentifier") != "com.telisten.player":
        raise SystemExit(f"This is not the macOS Telisten app: {source}")

    raw_entitlements, identities = signing_inputs(source)
    entitlements = plistlib.loads(raw_entitlements)
    expires, profile, identity = select_profile(entitlements, identities)

    # Keep the copy outside the Desktop and omit Finder metadata that blocks codesign.
    work = pathlib.Path(tempfile.mkdtemp(prefix="Telisten-resigned.", dir="/private/tmp"))
    app = work / "Telisten.app"
    try:
        sign_copy(source, app, raw_entitlements, profile, identity)
    except subprocess.CalledProcessError as error:
        raise SystemExit(f"Re-signing failed (exit {error.returncode}). Work directory: {work}") from None

    print(f"Verified app: {app}")
    print(f"Profile expires: {expires.astimezone():%Y-%m-%d %H:%M %Z}")
    if args.install:
        destination = pathlib.Path("/Applications/Telisten.app")
        try:
            install_app(app, destination)
        except (OSError, subprocess.CalledProcessError) as error:
            raise SystemExit(
                f"Installation failed: {error}\nThe verified copy is still at: {app}"
            ) from None
        print(f"Installed app: {destination}")
        print(f'Open the installed app with: open "{destination}"')
    else:
        print(f'Open the copy with: open "{app}"')


if __name__ == "__main__":
    main()
