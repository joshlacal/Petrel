"""Verify the fixture and capture the machine and toolchain for a timed benchmark."""
import argparse
import datetime
import hashlib
import json
import os
import platform
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
FIXTURE = ROOT / "kotlin/src/benchmark/resources/sample_timeline_50_posts.json"
EXPECTED = "b1b7455e46ea2bc4bb3784061329c69b951e0d834a08b6be8844ac63eb0e37fe"
CANDIDATE = "2f56f96bf8e11eef5ef86f6ab5c6d86d026a02e8"


def cmd(*args):
    return subprocess.check_output(args, text=True).strip()


def utc():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def machine():
    host = {"architecture": platform.machine(), "platform": platform.platform(), "logical_cpus": os.cpu_count(),
            "image": os.getenv("ImageOS"), "image_version": os.getenv("ImageVersion"), "runner": os.getenv("RUNNER_LABEL")}
    if platform.system() == "Darwin":
        host.update(cpu=cmd("sysctl", "-n", "machdep.cpu.brand_string"), os=cmd("sw_vers"),
                    memory_bytes=int(cmd("sysctl", "-n", "hw.memsize")), model=cmd("sysctl", "-n", "hw.model"))
    else:
        cpu = next(x.split(":", 1)[1].strip() for x in Path("/proc/cpuinfo").read_text().splitlines() if x.startswith("model name"))
        host.update(cpu=cpu, os=platform.freedesktop_os_release()["PRETTY_NAME"],
                    memory_bytes=os.sysconf("SC_PHYS_PAGES") * os.sysconf("SC_PAGE_SIZE"))
    return host


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("language", choices=["swift", "rust"])
    cli.add_argument("binary", type=Path, nargs="?")
    cli.add_argument("directory", type=Path, nargs="?")
    cli.add_argument("--smoke", action="store_true")
    cli.add_argument("--preflight", action="store_true")
    args = cli.parse_args()
    data = FIXTURE.read_bytes()
    digest = hashlib.sha256(data).hexdigest()
    if digest != EXPECTED or len(json.loads(data)["feed"]) != 50:
        raise ValueError("unexpected timeline fixture")
    info = {"candidate": CANDIDATE, "evidence_commit": cmd("git", "-C", str(ROOT), "rev-parse", "HEAD"),
            "fixture": {"sha256": digest, "bytes": len(data), "posts": 50, "path": str(FIXTURE.relative_to(ROOT))},
            "host": machine(), "language": args.language, "run_id": os.getenv("GITHUB_RUN_ID"),
            "run_attempt": os.getenv("GITHUB_RUN_ATTEMPT"), "smoke": args.smoke}
    if args.language == "swift":
        info.update(compiler=cmd("xcrun", "swift", "--version"), xcode=cmd("xcodebuild", "-version"),
                    build="SwiftPM release --jobs 2 --only-use-versions-from-resolved-file")
    else:
        info.update(compiler=cmd("rustc", "-vV"), cargo=cmd("cargo", "--version"), build="cargo build --release --locked")
    if args.preflight:
        print(json.dumps(info, indent=2))
        return
    if not args.directory or not args.binary:
        cli.error("supply the benchmark binary and output directory")
    args.directory.mkdir(parents=True, exist_ok=True)
    raw = args.directory / "metrics.json"
    info["binary_sha256"] = hashlib.sha256(args.binary.read_bytes()).hexdigest()
    info.update(start_utc=utc(), load_average_before=os.getloadavg())
    subprocess.run([str(args.binary.resolve()), str(FIXTURE), str(raw.resolve()), *(["--smoke"] if args.smoke else [])], check=True)
    info.update(end_utc=utc(), load_average_after=os.getloadavg(), metrics_sha256=hashlib.sha256(raw.read_bytes()).hexdigest())
    (args.directory / "provenance.json").write_text(json.dumps(info, indent=2) + "\n")
    print(json.dumps(info, indent=2))


if __name__ == "__main__":
    main()
