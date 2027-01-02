#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause
# NativeXe desktop performance telemetry collector & baseline comparator.
# Reads sysctl, ioreg NMXAccel stats, WindowServer CPU/RSS, and /usr/bin/log.

import argparse
import json
import re
import subprocess
import sys
import time
from collections import defaultdict
from datetime import datetime


SYSCTL_KEYS = [
    "debug.xegfx_stage",
    "debug.nvaccel_iop_ok",
    "debug.nvaccel_iop_zcflip",
    "debug.nvaccel_iop_zc_flips",
    "debug.nvaccel_iop_zc_cache_hit",
    "debug.nvaccel_iop_zc_cache_miss",
    "debug.nvaccel_iop_zc_fail",
    "debug.nvaccel_iop_zc_fallback",
    "debug.nvaccel_iop_zc_latch_miss",
    "debug.nvaccel_iop_fail",
    "debug.nvaccel_iop_late",
    "debug.nvaccel_iop_async_drop",
    "debug.nvaccel_iop_empty",
]

RE_PROC = re.compile(r"^\S+\s+\S+\s+\S+\s+(\S+?)\[(\d+):")
RE_FRAME = re.compile(
    r"frame-stat: n=(\d+) period\(p50=(\d+) p95=(\d+) max=(\d+)\)us "
    r"upd\(avg=(\d+) max=(\d+)\)us triple=(\d+)"
)
RE_BATCH = re.compile(
    r"batch-stat: n=(\d+) d=([\d.]+) bo=([\d.]+) "
    r"avg=(\d+)\(enc=(\d+) exec=(\d+) q=(\d+) wait=(\d+)\) max=(\d+) "
    r"urb=([\d.]+)% px=([\d.]+)/([\d.]+)M cp=([\d.]+)\(([\d.]+)M sk=([\d.]+) dir=([\d.]+)\)"
)
RE_WAIT = re.compile(
    r"wait-top: n=(\d+) avg_wait=(\d+)us px=([\d.]+)/([\d.]+)M "
    r"cp=([\d.]+)\(([\d.]+)M sk=([\d.]+) dir=([\d.]+)"
)
RE_STAGE = re.compile(
    r"stage-cache-stat: hits=(\d+) misses=(\d+) \(([\d.]+)%\) entries=(\d+)"
)
RE_SHM = re.compile(
    r"shm-stat: hits=(\d+)\(skip=(\d+) recopy=(\d+) flink=(\d+)/(\d+) "
    r"fmiss=(\d+)/(\d+)/(\d+) zp=(\d+)\) miss=(\d+) reuse=(\d+) byp=(\d+)"
)
RE_RT = re.compile(
    r"rt-surf-stat: hits=(\d+) misses=(\d+) \(([\d.]+)%\) held=(\d+) bytes=(\d+)MB"
)
RE_SLOW_COMPILE = re.compile(
    r"slow-compile: '([^']*)' spec=(\S*) stage=(\d+) ret=(-?\d+) took=(\d+)ms sz=(\d+)"
)
RE_SLOW_EB = re.compile(
    r"slow-eb: #(\d+) us=(\d+) n_bos=(\d+) batch=(\d+)B ring=(\d+) ret=(-?\d+)"
)


def run(cmd):
    return subprocess.run(cmd, capture_output=True, text=True, check=False).stdout


def read_sysctls():
    out = {}
    text = run(["sysctl", *SYSCTL_KEYS])
    for line in text.splitlines():
        if ": " in line:
            k, v = line.split(": ", 1)
            try:
                out[k.strip()] = int(v.strip())
            except ValueError:
                out[k.strip()] = v.strip()
    return out


def read_ioreg_accel():
    text = run(["ioreg", "-r", "-c", "NMXAccel", "-d", "1"])
    stats = {}
    m = re.search(r'"PerformanceStatisticsAccum"\s*=\s*\{([^}]*)\}', text)
    if m:
        for kv in re.finditer(r'"([^"]+)"=(-?\d+)', m.group(1)):
            stats[kv.group(1)] = int(kv.group(2))
    return stats


def read_ws_ps():
    text = run(["ps", "-Ao", "pid,pcpu,rss,comm"])
    for line in text.splitlines():
        parts = line.split(None, 3)
        if len(parts) == 4 and parts[3].endswith("/WindowServer"):
            return {
                "pid": int(parts[0]),
                "cpu_pct": float(parts[1]),
                "rss_mb": round(int(parts[2]) / 1024.0, 1),
            }
    return {}


def read_plugin_sha():
    path = "/Library/GPUBundles/NXMTLDriver.bundle/Contents/MacOS/NXMTLDriver"
    out = run(["shasum", "-a", "256", path]).strip()
    return out.split()[0] if out else ""


def collect_logs(last_window, excludes):
    pred = 'eventMessage CONTAINS "NativeXe:"'
    out = run([
        "/usr/bin/log", "show", "--last", last_window,
        "--predicate", pred, "--info", "--style", "compact",
    ])
    procs = defaultdict(lambda: {
        "frame_stat": [],
        "batch_stat": [],
        "wait_top": [],
        "stage_cache": None,
        "shm_stat": None,
        "rt_surf": None,
        "slow_compile": [],
        "slow_eb": [],
    })
    for line in out.splitlines():
        mp = RE_PROC.match(line)
        if not mp:
            continue
        pname = mp.group(1)
        if pname in excludes:
            continue
        p = procs[pname]

        if m := RE_FRAME.search(line):
            p["frame_stat"].append({
                "p50_us": int(m.group(2)),
                "p95_us": int(m.group(3)),
                "max_us": int(m.group(4)),
                "upd_avg_us": int(m.group(5)),
                "upd_max_us": int(m.group(6)),
                "triple": int(m.group(7)),
            })
        elif m := RE_BATCH.search(line):
            p["batch_stat"].append({
                "n": int(m.group(1)),
                "draws": float(m.group(2)),
                "bos": float(m.group(3)),
                "avg_us": int(m.group(4)),
                "enc_us": int(m.group(5)),
                "exec_us": int(m.group(6)),
                "q_us": int(m.group(7)),
                "wait_us": int(m.group(8)),
                "max_us": int(m.group(9)),
                "urb_pct": float(m.group(10)),
                "lin_mpx": float(m.group(11)),
                "tile_mpx": float(m.group(12)),
                "cp": float(m.group(13)),
                "cp_mpx": float(m.group(14)),
                "sk": float(m.group(15)),
                "dir": float(m.group(16)),
            })
        elif m := RE_WAIT.search(line):
            p["wait_top"].append({
                "n": int(m.group(1)),
                "avg_wait_us": int(m.group(2)),
                "lin_mpx": float(m.group(3)),
                "tile_mpx": float(m.group(4)),
                "cp": float(m.group(5)),
                "dir": float(m.group(8)),
            })
        elif m := RE_STAGE.search(line):
            p["stage_cache"] = {
                "hits": int(m.group(1)),
                "misses": int(m.group(2)),
                "hit_pct": float(m.group(3)),
                "entries": int(m.group(4)),
            }
        elif m := RE_SHM.search(line):
            p["shm_stat"] = {
                "hits": int(m.group(1)),
                "skip": int(m.group(2)),
                "recopy": int(m.group(3)),
                "flink_hit": int(m.group(4)),
                "zp": int(m.group(9)),
                "miss": int(m.group(10)),
                "byp": int(m.group(12)),
            }
        elif m := RE_RT.search(line):
            p["rt_surf"] = {
                "hits": int(m.group(1)),
                "misses": int(m.group(2)),
                "hit_pct": float(m.group(3)),
                "held": int(m.group(4)),
                "bytes_mb": int(m.group(5)),
            }
        elif m := RE_SLOW_COMPILE.search(line):
            p["slow_compile"].append({
                "fn": m.group(1),
                "stage": int(m.group(3)),
                "took_ms": int(m.group(5)),
                "sz": int(m.group(6)),
            })
        elif m := RE_SLOW_EB.search(line):
            p["slow_eb"].append({
                "seq": int(m.group(1)),
                "us": int(m.group(2)),
                "n_bos": int(m.group(3)),
                "batch_b": int(m.group(4)),
                "ring": int(m.group(5)),
                "ret": int(m.group(6)),
            })
    return dict(procs)


def avg(items, key):
    return sum(x[key] for x in items) / len(items) if items else 0.0


def main():
    ap = argparse.ArgumentParser(description="NativeXe desktop performance telemetry collector")
    ap.add_argument("--last", default="5m", help="log show --last window (default: 5m)")
    ap.add_argument("--sample-sec", type=int, default=0, help="sleep N seconds to measure sysctl flip delta")
    ap.add_argument("--exclude", action="append", default=["Trae CN Helper (GPU)"],
                    help="process name to exclude from log aggregation (default: Trae CN Helper (GPU))")
    ap.add_argument("--json", help="write structured JSON report to path")
    ap.add_argument("--compare", help="compare against previous JSON report")
    args = ap.parse_args()

    s0 = read_sysctls()
    delta = {}
    if args.sample_sec > 0:
        time.sleep(args.sample_sec)
        s1 = read_sysctls()
        for k in ["debug.nvaccel_iop_ok", "debug.nvaccel_iop_zc_flips",
                  "debug.nvaccel_iop_fail", "debug.nvaccel_iop_late",
                  "debug.nvaccel_iop_async_drop"]:
            delta[k] = s1.get(k, 0) - s0.get(k, 0)
        s0 = s1

    accel = read_ioreg_accel()
    ws_ps = read_ws_ps()
    procs = collect_logs(args.last, set(args.exclude))
    sha = read_plugin_sha()

    iop_ok = s0.get("debug.nvaccel_iop_ok", 0)
    zc_flips = s0.get("debug.nvaccel_iop_zc_flips", 0)
    zc_pct = (100.0 * zc_flips / iop_ok) if iop_ok > 0 else 0.0

    report = {
        "schema": "nativexe-desktop-perf-v1",
        "timestamp": datetime.now().isoformat(timespec="seconds"),
        "plugin_sha256": sha,
        "window": args.last,
        "sample_sec": args.sample_sec,
        "sysctl": s0,
        "sysctl_delta": delta,
        "zc_flip_pct": round(zc_pct, 2),
        "accel": {
            "recoveryCount": accel.get("recoveryCount", 0),
            "inUseVidMemoryMB": round(accel.get("inUseVidMemoryBytes", 0) / (1024 * 1024), 1),
            "surfaceCount": accel.get("surfaceCount", 0),
            "textureCount": accel.get("textureCount", 0),
        },
        "windowserver_ps": ws_ps,
        "processes": procs,
    }

    print(f"NativeXe Desktop Telemetry — {report['timestamp']} | plugin: {sha[:16]}")
    print(f"Window: --last {args.last} | zcflip: {zc_flips}/{iop_ok} ({zc_pct:.1f}%) "
          f"| fail={s0.get('debug.nvaccel_iop_fail', 0)} late={s0.get('debug.nvaccel_iop_late', 0)} "
          f"drop={s0.get('debug.nvaccel_iop_async_drop', 0)} recovery={report['accel']['recoveryCount']}")
    if delta:
        fps = delta.get("debug.nvaccel_iop_ok", 0) / max(args.sample_sec, 1)
        print(f"Live {args.sample_sec}s delta: +{delta.get('debug.nvaccel_iop_ok', 0)} frames ({fps:.1f} fps), "
              f"zc=+{delta.get('debug.nvaccel_iop_zc_flips', 0)}, "
              f"fail=+{delta.get('debug.nvaccel_iop_fail', 0)}, late=+{delta.get('debug.nvaccel_iop_late', 0)}")
    if ws_ps:
        print(f"WindowServer[{ws_ps['pid']}]: CPU={ws_ps['cpu_pct']:.1f}% RSS={ws_ps['rss_mb']:.1f}MB "
              f"| VidMem={report['accel']['inUseVidMemoryMB']:.1f}MB surf={report['accel']['surfaceCount']} tex={report['accel']['textureCount']}")

    if not procs:
        print("\n(no NativeXe telemetry lines matched in log window)")
    else:
        print("\nPer-process telemetry:")
        for pname, d in sorted(procs.items()):
            parts = []
            if d["frame_stat"]:
                parts.append(
                    f"frame(p50={avg(d['frame_stat'], 'p50_us')/1000:.2f}ms "
                    f"p95={avg(d['frame_stat'], 'p95_us')/1000:.2f}ms "
                    f"max={max(x['max_us'] for x in d['frame_stat'])/1000:.2f}ms)"
                )
            if d["batch_stat"]:
                bs = d["batch_stat"]
                parts.append(
                    f"batch(n={len(bs)} avg={avg(bs, 'avg_us')/1000:.2f}ms "
                    f"[enc={avg(bs, 'enc_us')/1000:.2f} exec={avg(bs, 'exec_us')/1000:.2f} "
                    f"q={avg(bs, 'q_us')/1000:.2f} w={avg(bs, 'wait_us')/1000:.2f}] "
                    f"max={max(x['max_us'] for x in bs)/1000:.2f}ms "
                    f"cp={avg(bs, 'cp'):.1f} dir={avg(bs, 'dir'):.1f})"
                )
            if d["wait_top"]:
                wt = d["wait_top"]
                parts.append(
                    f"wait-top(avg={avg(wt, 'avg_wait_us')/1000:.2f}ms "
                    f"tile={avg(wt, 'tile_mpx'):.1f}Mpx)"
                )
            if d["rt_surf"]:
                rt = d["rt_surf"]
                parts.append(f"rt-cache={rt['hit_pct']:.1f}%({rt['bytes_mb']}MB)")
            if d["stage_cache"]:
                sc = d["stage_cache"]
                parts.append(f"stage-cache={sc['hit_pct']:.1f}%({sc['entries']})")
            if d["shm_stat"]:
                sh = d["shm_stat"]
                parts.append(f"shm(h={sh['hits']} skip={sh['skip']} recopy={sh['recopy']} fl={sh['flink_hit']} zp={sh['zp']})")
            if d["slow_compile"]:
                mx = max(d["slow_compile"], key=lambda x: x["took_ms"])
                parts.append(f"slow-compile={len(d['slow_compile'])}(max={mx['took_ms']}ms {mx['fn']})")
            if d["slow_eb"]:
                mx = max(d["slow_eb"], key=lambda x: x["us"])
                parts.append(f"slow-eb={len(d['slow_eb'])}(max={mx['us']/1000:.1f}ms n_bos={mx['n_bos']})")
            if parts:
                print(f"  - {pname}: " + " | ".join(parts))

    if args.compare:
        try:
            with open(args.compare, "r", encoding="utf-8") as f:
                base = json.load(f)
            print(f"\nCompare vs {args.compare} ({base.get('timestamp', '?')}):")
            bws = base.get("processes", {}).get("WindowServer", {}).get("batch_stat", [])
            cws = procs.get("WindowServer", {}).get("batch_stat", [])
            if bws and cws:
                ba, ca = avg(bws, "avg_us"), avg(cws, "avg_us")
                pct = ((ca - ba) / ba * 100.0) if ba else 0.0
                print(f"  WindowServer batch avg: {ba/1000:.2f}ms -> {ca/1000:.2f}ms ({pct:+.1f}%)")
        except Exception as e:
            print(f"compare failed: {e}", file=sys.stderr)

    if args.json:
        with open(args.json, "w", encoding="utf-8") as f:
            json.dump(report, f, indent=2, sort_keys=True)
        print(f"\nSaved JSON report: {args.json}")


if __name__ == "__main__":
    main()
