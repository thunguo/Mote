"""Build the loopback-only relay experiment outside the Cargo workspace."""
import argparse
import json
import os
import re
import statistics
from pathlib import Path
import shutil
import subprocess
import tempfile


def repeat(binary, mode, runs, lab, env):
    samples = {}
    successes = 0
    for i in range(1, runs + 1):
        print(f"trial {i}/{runs}", flush=True)
        run = subprocess.run([binary, mode], cwd=lab, env=env, stdout=subprocess.PIPE, text=True)
        print(run.stdout, end="", flush=True)
        if run.returncode:
            print(f"failed trial {i} exit={run.returncode}", flush=True)
            continue
        row = dict(re.findall(r"(\w+_ms)=(\d+)", run.stdout))
        if not {"both_home_ms", "first_fresh_pong_ms", "verified_ms", "video_ms"} <= row.keys():
            print(f"missing data in trial {i}", flush=True)
            continue
        successes += 1
        for name, value in row.items():
            samples.setdefault(name, []).append(int(value))
    print(f"passed={successes}/{runs} failed={runs - successes}")
    for name, values in samples.items():
        p95 = sorted(values)[(95 * len(values) - 1) // 100] if len(values) >= 20 else "n/a"
        print(f"{name} median={statistics.median(values)} p95={p95} max={max(values)} "
              f"within_2s={sum(t <= 2000 for t in values)}/{runs}")
    return int(successes != runs)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--compare", action="store_true", help="alternate loopback IP and relay paths")
    modes.add_argument("--legacy-watch", action="store_true", help="old raw QUIC harness with a 2 s post-registration wait")
    modes.add_argument("--notify-only", action="store_true", help="omit the relay map refresh")
    modes.add_argument("--session", "--watch", dest="session", action="store_const", const="--session",
                       help="verify authenticated Mote relay failover")
    for suffix, description in (
        ("bounce", "restore the original relay after a brief loss"),
        ("blackout", "stop both relays for 850 ms, then allow B"),
        ("split", "exercise different home relays"),
        ("phone", "interrupt the phone relay socket"),
        ("host", "interrupt the host relay socket"),
        ("silent", "silently drop forwarded traffic in both directions"),
        ("up", "silently drop phone-to-host traffic"),
        ("down", "silently drop host-to-phone traffic"),
        ("idle", "drop all forwarded traffic during quiet reading"),
        ("cycle", "recover a brief outage before a second sustained failure"),
        ("spare", "lose the unselected home without dropping the active route"),
        ("pause", "temporarily pause forwarded traffic"),
        ("no-backup", "exercise loss without a backup relay"),
    ):
        flag = f"--session-{suffix}"
        modes.add_argument(flag, dest="session", action="store_const", const=flag, help=description)
    parser.add_argument("--runs", type=int, default=1, help="independent session trials, with all failures counted")
    args = parser.parse_args()
    if args.runs < 1 or (args.runs > 1 and not args.session):
        parser.error("--runs needs a positive count and repeats only Mote session tests")
    here = Path(__file__).resolve().parent
    repo = here.parent.parent
    with tempfile.TemporaryDirectory(prefix="relay-lab-") as temporary:
        lab = Path(temporary)
        shutil.copy(repo / "Cargo.lock", lab)
        shutil.copy(here / "relay.rs", lab)
        shutil.copy(here / "session.rs", lab)
        proto = json.dumps(str(repo / "crates" / "mote-proto"), ensure_ascii=False)
        core = json.dumps(str(repo / "crates" / "mote-core"), ensure_ascii=False)
        (lab / "Cargo.toml").write_text(f"""
[workspace]

[package]
name = "mote-relay-loopback"
version = "0.1.0"
edition = "2024"
publish = false

[dependencies]
iroh = "=1.7.0"
mote-core = {{ path = {core}, features = ["relay-lab"] }}
mote-proto = {{ path = {proto} }}
tokio = {{ version = "1.55", features = ["macros", "net", "sync", "time", "rt-multi-thread", "io-util"] }}
futures-util = {{ version = "0.3", features = ["sink"] }}
tokio-websockets = {{ version = "=0.13.4", features = ["server"] }}
blake3 = "1.8"
rand = "0.9"

[profile.dev]
debug = 0
incremental = false

[[bin]]
name = "mote-relay-loopback"
path = "relay.rs"
""", encoding="utf-8")
        command = ["cargo", "run", "--offline", "--quiet", "-j", "2"]
        if args.session:
            command += ["--", args.session]
        elif args.notify_only:
            command += ["--", "--notify-only"]
        elif args.legacy_watch:
            command += ["--", "--legacy-watch"]
        elif args.compare:
            command += ["--", "--compare"]
        env = dict(os.environ, TMPDIR=temporary, CARGO_NET_OFFLINE="true")
        env["CARGO_TARGET_DIR"] = env.get("MOTE_LAB_CACHE", str(lab / "target"))
        if args.runs == 1:
            return subprocess.run(command, cwd=lab, env=env).returncode

        # Build once, then use a separate process and fresh keys for every trial.
        subprocess.run(["cargo", "build", "--offline", "--quiet", "-j", "2"], cwd=lab, env=env, check=True)
        binary = Path(env["CARGO_TARGET_DIR"]) / "debug" / "mote-relay-loopback"
        return repeat(binary, args.session, args.runs, lab, env)


if __name__ == "__main__":
    raise SystemExit(main())
