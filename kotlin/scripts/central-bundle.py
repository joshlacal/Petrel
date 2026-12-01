#!/usr/bin/env python3
"""Stage, check and upload the Maven Central bundle for petrel-kotlin.

    central-bundle.py stage [--version V] [--allow-unsigned]
    central-bundle.py upload BUNDLE.zip
    central-bundle.py status DEPLOYMENT_ID

`stage` publishes the SDK to a local staging repository, checks it against the
Maven Central requirements and writes build/central-bundle-<version>.zip.
`upload` sends a signed bundle to the Central Publisher Portal for validation.
It always uses publishingType=USER_MANAGED, so nothing becomes public until a
person presses Publish in the Portal. This script never calls the publish API.

Requirements checked here come from
https://central.sonatype.org/publish/requirements/ and
https://central.sonatype.org/publish/publish-portal-upload/.
"""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from xml.etree import ElementTree
from zipfile import ZIP_DEFLATED, ZipFile

SDK = Path(__file__).resolve().parents[1]
STAGING = SDK / "build" / "central-staging"
ARTIFACT_DIR = Path("blue/catbird/petrel-kotlin")
PORTAL = "https://central.sonatype.com"
CHECKSUMS = {".md5": "md5", ".sha1": "sha1", ".sha256": "sha256", ".sha512": "sha512"}
REQUIRED_CHECKSUMS = (".md5", ".sha1")
REQUIRED_POM_ELEMENTS = (
    "name", "description", "url",
    "licenses/license/name", "licenses/license/url",
    "developers/developer/name",
    "scm/connection", "scm/developerConnection", "scm/url",
)


class BundleError(Exception):
    pass


def payload_files(version_dir):
    """Files Central validates: everything except signatures and checksums."""
    return sorted(
        path for path in version_dir.iterdir()
        if path.is_file() and path.suffix != ".asc" and path.suffix not in CHECKSUMS
    )


def check_pom(pom):
    model = ElementTree.parse(pom).getroot()
    version = model.findtext("{*}version") or ""
    if not version or version.endswith("-SNAPSHOT"):
        raise BundleError(f"Maven Central rejects version {version!r}")
    missing = [
        path for path in REQUIRED_POM_ELEMENTS
        if not (model.findtext("/".join("{*}" + part for part in path.split("/"))) or "").strip()
    ]
    if missing:
        raise BundleError(f"POM is missing required elements: {', '.join(missing)}")
    return version


def check_version_dir(version_dir, signed):
    """Returns the files to bundle, after verifying checksums and signatures."""
    pom, = version_dir.glob("*.pom")
    version = check_pom(pom)
    stem = f"petrel-kotlin-{version}"
    expected = {f"{stem}{suffix}" for suffix in (".jar", "-sources.jar", "-javadoc.jar", ".pom", ".module")}
    payload = payload_files(version_dir)
    names = {path.name for path in payload}
    if names != expected:
        raise BundleError(f"Unexpected staged artifacts: {sorted(names ^ expected)}")
    bundle = []
    for path in payload:
        bundle.append(path)
        data = path.read_bytes()
        for suffix, algorithm in CHECKSUMS.items():
            checksum = path.with_name(path.name + suffix)
            if not checksum.exists():
                if suffix in REQUIRED_CHECKSUMS:
                    raise BundleError(f"Missing required checksum {checksum.name}")
                continue
            if checksum.read_text().strip() != hashlib.new(algorithm, data).hexdigest():
                raise BundleError(f"Checksum mismatch in {checksum.name}")
            bundle.append(checksum)
        signature = path.with_name(path.name + ".asc")
        if signature.exists():
            if b"BEGIN PGP SIGNATURE" not in signature.read_bytes():
                raise BundleError(f"{signature.name} is not an armored PGP signature")
            bundle.append(signature)
        elif signed:
            raise BundleError(f"Missing signature {signature.name}")
    return version, bundle


def stage(version, allow_unsigned):
    if STAGING.exists():
        shutil.rmtree(STAGING)
    command = [str(SDK / "gradlew"), "--console=plain", "publishMavenPublicationToCentralStagingRepository"]
    if version:
        command.append(f"-Pversion={version}")
    subprocess.run(command, cwd=SDK, check=True)
    version_dirs = [path for path in (STAGING / ARTIFACT_DIR).iterdir() if path.is_dir()]
    if len(version_dirs) != 1:
        raise BundleError(f"Expected one staged version, found {[p.name for p in version_dirs]}")
    staged_version, files = check_version_dir(version_dirs[0], signed=not allow_unsigned)
    if version and staged_version != version:
        raise BundleError(f"Staged version {staged_version} does not match requested {version}")
    signed = any(path.suffix == ".asc" for path in files)
    suffix = "" if signed else "-unsigned"
    bundle = SDK / "build" / f"central-bundle-{staged_version}{suffix}.zip"
    with ZipFile(bundle, "w", ZIP_DEFLATED) as archive:
        for path in files:
            archive.write(path, path.relative_to(STAGING).as_posix())
    print(f"Bundle: {bundle} ({len(files)} files, {'signed' if signed else 'UNSIGNED, not uploadable'})")
    return bundle


def check_bundle_is_uploadable(bundle):
    with ZipFile(bundle) as archive:
        names = set(archive.namelist())
    payload = [n for n in names if not n.endswith(".asc") and Path(n).suffix not in CHECKSUMS]
    if not payload or any(not n.startswith(ARTIFACT_DIR.as_posix() + "/") for n in names):
        raise BundleError("Bundle does not follow the Maven repository layout for blue.catbird:petrel-kotlin")
    for name in payload:
        missing = [name + s for s in (".asc",) + REQUIRED_CHECKSUMS if name + s not in names]
        if missing:
            raise BundleError(f"Bundle is not uploadable, missing {missing}")


def authorization():
    username = os.environ.get("CENTRAL_TOKEN_USERNAME")
    password = os.environ.get("CENTRAL_TOKEN_PASSWORD")
    if not username or not password:
        raise BundleError("Set CENTRAL_TOKEN_USERNAME and CENTRAL_TOKEN_PASSWORD to a Central Portal user token")
    return "Bearer " + base64.b64encode(f"{username}:{password}".encode()).decode()


def portal(method, path, body=None, content_type=None):
    request = urllib.request.Request(PORTAL + path, data=body, method=method)
    request.add_header("Authorization", authorization())
    if content_type:
        request.add_header("Content-Type", content_type)
    try:
        with urllib.request.urlopen(request, timeout=300) as response:
            return response.read().decode()
    except urllib.error.HTTPError as error:
        raise BundleError(f"Central Portal returned HTTP {error.code}: {error.read().decode(errors='replace')[:2000]}")


def status(deployment_id):
    return json.loads(portal("POST", "/api/v1/publisher/status?" + urllib.parse.urlencode({"id": deployment_id})))


def upload(bundle, wait_seconds):
    check_bundle_is_uploadable(bundle)
    boundary = uuid.uuid4().hex
    body = b"".join([
        f"--{boundary}\r\n".encode(),
        f'Content-Disposition: form-data; name="bundle"; filename="{bundle.name}"\r\n'.encode(),
        b"Content-Type: application/octet-stream\r\n\r\n",
        bundle.read_bytes(),
        f"\r\n--{boundary}--\r\n".encode(),
    ])
    # USER_MANAGED: the Portal validates the bundle and waits for a person to publish it.
    query = urllib.parse.urlencode({"name": bundle.stem, "publishingType": "USER_MANAGED"})
    deployment_id = portal("POST", "/api/v1/publisher/upload?" + query, body,
                           f"multipart/form-data; boundary={boundary}").strip()
    print(f"Deployment: {deployment_id}")
    deadline = time.monotonic() + wait_seconds
    while True:
        report = status(deployment_id)
        state = report.get("deploymentState")
        print(f"State: {state}")
        if state == "FAILED":
            raise BundleError("Validation failed: " + json.dumps(report.get("errors"), indent=2))
        if state in ("VALIDATED", "PUBLISHING", "PUBLISHED"):
            print(f"Validated. Review and publish at {PORTAL}/publishing/deployments")
            return
        if time.monotonic() > deadline:
            raise BundleError(f"Still {state} after {wait_seconds}s; check `status {deployment_id}` later")
        time.sleep(10)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    stage_parser = commands.add_parser("stage")
    stage_parser.add_argument("--version")
    stage_parser.add_argument("--allow-unsigned", action="store_true",
                              help="check the layout without a signing key; the result cannot be uploaded")
    upload_parser = commands.add_parser("upload")
    upload_parser.add_argument("bundle", type=Path)
    upload_parser.add_argument("--wait-seconds", type=int, default=900)
    commands.add_parser("status").add_argument("deployment_id")
    args = parser.parse_args()
    try:
        if args.command == "stage":
            stage(args.version, args.allow_unsigned)
        elif args.command == "upload":
            upload(args.bundle, args.wait_seconds)
        else:
            print(json.dumps(status(args.deployment_id), indent=2))
    except BundleError as error:
        sys.exit(f"error: {error}")


if __name__ == "__main__":
    main()
