"""Assemble Etch in an empty staging area. Only verified images reach the output."""
import argparse
import hashlib
import json
import os
import platform
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

from release_version import ROOT, version

APP_ID = "com.etch.screenshot"
PREVIEW_ID = APP_ID + ".preview"
HELPER = "Contents/MacOS/EtchOCRHelper"


def run(*args, capture=False):
    result = subprocess.run(args, check=True, text=True, cwd=ROOT,
                            stdout=subprocess.PIPE if capture else None,
                            stderr=subprocess.STDOUT if capture else None)
    return result.stdout


def require(test, message):
    if not test:
        raise ValueError(message)


def developer_id(identities, identity, team):
    require(re.fullmatch(r"[A-Z0-9]{10}", team), "Set ETCH_TEAM_ID to your Apple Team ID")
    require(identity and identity != "-", "ETCH_SIGN_IDENTITY must identify a Developer ID Application")
    keys = []
    for digest, name in re.findall(r'([A-Fa-f0-9]{40}) "([^"]+)"', identities):
        if (name.startswith("Developer ID Application: ") and name.endswith(f"({team})")
                and identity in (digest, name)):
            keys.append(digest)
    require(len(keys) == 1, "Need exactly one matching Developer ID Application with a private key")
    return keys[0]


def signing_key(team):
    return developer_id(run("security", "find-identity", "-v", "-p", "codesigning", capture=True),
                        os.environ.get("ETCH_SIGN_IDENTITY", ""), team)


def check_identity(path, identifier, team, *, executable=True):
    # Ask Security.framework to evaluate the Apple chain. Never replace the default DR.
    requirement = (f'anchor apple generic and identifier "{identifier}" and '
                   'certificate 1[field.1.2.840.113635.100.6.2.6] exists and '
                   'certificate leaf[field.1.2.840.113635.100.6.1.13] exists and '
                   f'certificate leaf[subject.OU] = "{team}"')
    run("codesign", "--verify", "--strict", "--all-architectures", "-R", "=" + requirement, path)
    details = run("codesign", "-dvvv", path, capture=True)
    require(re.search(r"^Timestamp=.+", details, re.M), f"Missing secure timestamp on {path.name}")
    if executable:
        require(re.search(r"^CodeDirectory .*flags=.*\bruntime\b", details, re.M),
                f"Missing hardened runtime on {path.name}")


def check_app(app, identifier, team):
    with (app / "Contents/Info.plist").open("rb") as f:
        info = plistlib.load(f)
    require(info["CFBundleIdentifier"] == identifier, "Unexpected bundle identifier")
    run("codesign", "--verify", "--deep", "--strict", "--all-architectures", app)
    check_identity(app, identifier, team)
    check_identity(app / HELPER, identifier + ".ocr", team)
    return int(info["CFBundleVersion"])


def designated(app):
    text = run("codesign", "-d", "-r-", app, capture=True)
    match = re.search(r"^designated => (.+)$", text, re.M)
    require(match and "cdhash" not in match[1].lower(), "No stable designated requirement")
    return match[1]


def check_upgrade(previous, new, team):
    old_build = check_app(previous, APP_ID, team)
    new_build = check_app(new, APP_ID, team)
    require(new_build > old_build, "The new build number must increase")
    for source, target in [(previous, new), (new, previous)]:
        run("codesign", "--verify", "--strict", "--all-architectures",
            "-R", "=" + designated(source), target)


def sign(path, key, identifier, *, executable=True):
    args = ["codesign", "--force", "--sign", key, "--identifier", identifier]
    if key != "-":
        args += ["--timestamp"]
        if executable:
            args += ["--options", "runtime"]
    run(*args, path)


def assemble(directory, binaries, name, identifier, key, number, build):
    app = directory / (name + ".app")
    executable = "EtchPreview" if identifier.startswith(PREVIEW_ID) else name
    files = app / "Contents"
    (files / "MacOS").mkdir(parents=True)
    (files / "Resources").mkdir()
    shutil.copy2(binaries / "etch-desktop", files / "MacOS" / executable)
    shutil.copy2(binaries / "EtchOCRHelper", app / HELPER)
    for resource in ("native/Resources/AppIcon.icns", "LICENSE", "docs/THIRD-PARTY-NOTICES.md"):
        shutil.copy2(ROOT / resource, files / "Resources")
    with (ROOT / "native/Info.plist").open("rb") as source:
        info = plistlib.load(source)
    info.update(CFBundleIdentifier=identifier, CFBundleName=name, CFBundleDisplayName=name,
                CFBundleExecutable=executable, CFBundleShortVersionString=number.split("-")[0],
                CFBundleVersion=str(build), LSUIElement=False,
                NSScreenCaptureUsageDescription="Etch 仅在你发起截图时读取所选屏幕，供你在本地框选、标注和复制。")
    with (files / "Info.plist").open("wb") as output:
        plistlib.dump(info, output)
    sign(app / HELPER, key, identifier + ".ocr")
    sign(app, key, identifier)
    run("codesign", "--verify", "--deep", "--strict", app)
    return app


def notarize(artifact, staple_target, profile):
    result = json.loads(run("xcrun", "notarytool", "submit", artifact, "--keychain-profile",
                            profile, "--wait", "--output-format", "json", capture=True))
    ticket = result.get("id")
    print(f"Notary submission {ticket}: {result.get('status')}", flush=True)
    require(ticket and result.get("status") == "Accepted", "Notarization not accepted. Check notarytool log")
    run("xcrun", "stapler", "staple", staple_target)
    run("xcrun", "stapler", "validate", staple_target)
    return ticket


def make_image(stage, app, name, key, identifier):
    volume = stage / "volume"
    volume.mkdir()
    run("ditto", app, volume / app.name)
    (volume / "Applications").symlink_to("/Applications")
    dmg = stage / "image.dmg"
    run("hdiutil", "create", "-format", "UDZO", "-volname", name, "-srcfolder", volume, dmg)
    if key != "-":
        sign(dmg, key, identifier + ".dmg", executable=False)
    run("hdiutil", "verify", dmg)
    return dmg


def verify_image(stage, dmg, team, build):
    check_identity(dmg, APP_ID + ".dmg", team, executable=False)
    run("spctl", "--assess", "--type", "open", "--context", "context:primary-signature", dmg)
    mount = stage / "mount"
    mount.mkdir()
    run("hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount, dmg)
    try:
        app = mount / "Etch.app"
        require(check_app(app, APP_ID, team) == build, "Unexpected build inside disk image")
        run("xcrun", "stapler", "validate", app)
        run("spctl", "--assess", "--type", "execute", app)
        if shutil.which("syspolicy_check"):
            run("syspolicy_check", "distribution", app)
    finally:
        run("hdiutil", "detach", mount)


def preflight(team, profile, previous, first, build):
    require(bool(previous) != first,
            "Supply --previous-app from the last signed build or --first-signed-release for the initial transition")
    key = signing_key(team)
    require(profile, "Set ETCH_NOTARY_PROFILE to the notarytool keychain profile name")
    if previous:
        require(check_app(previous, APP_ID, team) < build, "Refusing a downgrade or reused build")
    run("xcrun", "notarytool", "history", "--keychain-profile", profile,
        "--output-format", "json", capture=True)
    return key


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["release", "debug", "package", "check", "upgrade"])
    parser.add_argument("--distribution", action="store_true")
    parser.add_argument("--previous-app", type=Path)
    parser.add_argument("--new-app", type=Path)
    parser.add_argument("--first-signed-release", action="store_true")
    args = parser.parse_args()
    team = os.environ.get("ETCH_TEAM_ID", "")
    profile = os.environ.get("ETCH_NOTARY_PROFILE", "")
    if args.command == "upgrade":
        require(args.previous_app and args.new_app and re.fullmatch(r"[A-Z0-9]{10}", team),
                "Need --previous-app, --new-app and ETCH_TEAM_ID")
        check_upgrade(args.previous_app.resolve(), args.new_app.resolve(), team)
        print("Compatible Developer ID upgrade")
        return
    number, build = version()
    dist = args.distribution or args.command == "check"
    debug = args.command == "debug"
    require(not args.new_app, "--new-app is only valid for upgrade")
    require(dist or not (args.previous_app or args.first_signed_release), "Missing --distribution")
    previous = args.previous_app.resolve() if args.previous_app else None
    if dist:
        require(args.command in ("package", "check"), "Use the package command for signed distribution")
        key = preflight(team, profile, previous, args.first_signed_release, build)
        if args.command == "check":
            print("Signing identity, baseline and notary profile are available")
            return
        name, identifier = "Etch", APP_ID
    else:
        name = "Etch Preview Debug" if debug else "Etch Preview"
        identifier = PREVIEW_ID + (".debug" if debug else "")
        key = signing_key(team) if "ETCH_SIGN_IDENTITY" in os.environ else "-"
        if key == "-":
            print("Local ad hoc preview only. Do not replace a signed installation.", file=sys.stderr)
    os.environ.setdefault("MACOSX_DEPLOYMENT_TARGET", "13.0")
    target = Path(os.environ.get("CARGO_TARGET_DIR", "target")).resolve()
    binaries = target / ("debug" if debug else "release")
    output = (target / "distribution" / number if dist else
              Path(os.environ.get("ETCH_PACKAGE_DIRECTORY", binaries)).resolve())
    for applications in (Path("/Applications"), Path.home() / "Applications"):
        require(not output.resolve().is_relative_to(applications), "Build outside the Applications directory")
    output.mkdir(parents=True, exist_ok=True)
    arch = platform.machine()
    filename = f"{name.replace(' ', '-')}-{number}-{arch}.dmg"
    final = output / filename
    if dist:
        require(not final.exists(), f"Refusing to replace {final}")
    run("cargo", "build", "--locked", "-p", "etch-desktop",
        *([] if debug else ["--release"]), *(["--features", "distribution"] if dist else []))
    with tempfile.TemporaryDirectory(dir=output, prefix=".etch-") as work:
        stage = Path(work)
        app = assemble(stage, binaries, name, identifier, key, number, build)
        if key != "-":
            check_app(app, identifier, team)
        if args.command != "package":
            destination = output / app.name
            if destination.exists():
                require(not destination.is_symlink(), "Refusing to replace a symlink")
                with (destination / "Contents/Info.plist").open("rb") as source:
                    old = plistlib.load(source)
                require(old["CFBundleIdentifier"] == identifier and
                        old["CFBundleExecutable"] == "EtchPreview", "Unrecognized bundle")
                existing = run("codesign", "-dvv", destination, capture=True)
                if "Signature=adhoc" not in existing:
                    require(key != "-" and f"TeamIdentifier={team}" in existing,
                            "Will not replace a signed preview with a different identity")
                destination.rename(stage / "old.app")
            try:
                app.rename(destination)
            except OSError:
                if (stage / "old.app").exists():
                    (stage / "old.app").rename(destination)
                raise
            print(destination)
            return

        if dist:
            designated(app)
            if previous:
                check_upgrade(previous, app, team)
            for file in (app / HELPER, app / "Contents/MacOS/Etch"):
                run("lipo", "-verify_arch", arch, file)
            archive = stage / "Etch.zip"
            run("ditto", "-c", "-k", "--keepParent", app, archive)
            app_ticket = notarize(archive, app, profile)
        dmg = make_image(stage, app, name, key, identifier)
        if dist:
            check_identity(dmg, identifier + ".dmg", team, executable=False)
            dmg_ticket = notarize(dmg, dmg, profile)
            verify_image(stage, dmg, team, build)
            run("hdiutil", "verify", dmg)
        digest = hashlib.sha256(dmg.read_bytes()).hexdigest()
        if dist:
            report = dict(version=number, build=build, team=team, identifier=identifier,
                          app_submission=app_ticket, dmg_submission=dmg_ticket, sha256=digest,
                          upgrade_checked=bool(previous), architecture=arch)
            (output / (filename + ".json")).write_text(json.dumps(report, indent=2) + "\n")
            os.link(dmg, final)
        else:
            dmg.replace(final)
        print(f"{digest}  {final}")


if __name__ == "__main__":
    try:
        main()
    except (subprocess.CalledProcessError, OSError, ValueError, KeyError) as exc:
        sys.exit(f"macOS packaging stopped: {exc}")
