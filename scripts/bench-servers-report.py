#!/usr/bin/env python3
"""Combine scripts/bench-servers.sh results from several machines into one Markdown report.

    scripts/bench-servers-report.py "Mac mini=mac.tsv" "Raspberry Pi 5=pi.tsv" ... > report.md
"""
import sys

SERVERS = ["photon", "vapor4", "vapor5", "nginx", "apache"]
NAMES = {"photon": "Photon", "vapor4": "Vapor 4", "vapor5": "Vapor 5", "nginx": "nginx", "apache": "Apache"}
CASES = [("small", "keepalive", "16"), ("small", "keepalive", "64"), ("page", "keepalive", "16"),
         ("large", "keepalive", "16"), ("page", "close", "16")]
LABEL = {("small", "keepalive", "16"): "14 B c=16", ("small", "keepalive", "64"): "14 B c=64",
         ("page", "keepalive", "16"): "626 B c=16", ("large", "keepalive", "16"): "100 KiB c=16",
         ("page", "close", "16"): "626 B new conn c=16"}


def load(path):
    meta, rows = {}, {}
    for line in open(path):
        line = line.rstrip("\n")
        if not line:
            continue
        if line.startswith("# "):
            key, _, value = line[2:].partition("\t")
            meta[key] = value
        elif not line.startswith("server\t"):
            f = line.split("\t")
            rows[(f[0], f[1], f[2], f[3])] = dict(
                rps=int(f[4]), p50=float(f[5]), p99=float(f[6]), p999=float(f[7]),
                spread=f[8], errors=f[9], rss=f[10], procs=f[11])
    return meta, rows


def main():
    machines = []
    for arg in sys.argv[1:]:
        name, _, path = arg.partition("=")
        machines.append((name, *load(path)))
    out = []
    for name, meta, rows in machines:
        out.append(f"## {name}\n")
        out.append(f"- Machine: {meta.get('machine', '?')}")
        out.append(f"- Versions: {meta.get('versions', '?')}")
        out.append(f"- Load average before / after: {meta.get('load_before', '?')} / {meta.get('load_after', '?')}")
        out.append(f"- Runs: {meta.get('run', '?')}, median by req/s\n")
        out.append("Requests per second (higher is better); the fastest server in each column is in bold.\n")
        out.append("| Server | " + " | ".join(LABEL[c] for c in CASES) + " | RSS MB |")
        out.append("|---|" + "---:|" * (len(CASES) + 1))
        best = {c: max((rows.get((s, *c), {}).get("rps", 0) for s in SERVERS)) for c in CASES}
        for s in SERVERS:
            cells = []
            for c in CASES:
                r = rows.get((s, *c))
                if r is None:
                    cells.append("–")
                    continue
                text = f"{r['rps']:,}"
                cells.append(f"**{text}**" if r["rps"] == best[c] else text)
            rss = max((float(rows[(s, *c)]["rss"]) for c in CASES if (s, *c) in rows), default=0)
            procs = max((int(rows[(s, *c)]["procs"]) for c in CASES if (s, *c) in rows), default=1)
            suffix = f" ({procs} procs)" if procs > 1 else ""
            out.append(f"| {NAMES[s]} | " + " | ".join(cells) + f" | {rss:.1f}{suffix} |")
        out.append("")
        out.append("Latency p50 / p99 in ms, 14 B c=16 and 626 B new conn c=16:\n")
        out.append("| Server | 14 B c=16 p50 | p99 | p99.9 | new conn p50 | p99 | p99.9 |")
        out.append("|---|---:|---:|---:|---:|---:|---:|")
        for s in SERVERS:
            a = rows.get((s, "small", "keepalive", "16"))
            b = rows.get((s, "page", "close", "16"))
            if not a or not b:
                continue
            out.append(f"| {NAMES[s]} | {a['p50']:.3f} | {a['p99']:.3f} | {a['p999']:.3f} | "
                       f"{b['p50']:.3f} | {b['p99']:.3f} | {b['p999']:.3f} |")
        out.append("")
        noisy = [f"{NAMES[k[0]]} {LABEL[(k[1], k[2], k[3])]} ({v['spread']}%)"
                 for k, v in rows.items() if int(v["spread"]) > 10]
        if noisy:
            out.append("Spread over 10% between runs: " + ", ".join(noisy) + ".\n")
    print("\n".join(out))


main()
