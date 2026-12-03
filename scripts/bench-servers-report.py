#!/usr/bin/env python3
"""Combine scripts/bench-servers.sh results from several machines into one Markdown report.

    scripts/bench-servers-report.py "Mac mini=mac.tsv" "Raspberry Pi 5=pi.tsv" ... > report.md

Several files may be given for one machine, joined with "+" ("Mac mini=mac-h2c.tsv+mac-nosf.tsv");
a file name may carry a server rename after "@" ("mac-nosf.tsv@nginx=nginx-sfoff") so a second
configuration of one server gets its own row. Cases and servers come from the files, in order.
"""
import sys

ORDER = ["photon", "vapor4", "vapor5", "nginx", "nginx-sfoff", "apache"]
NAMES = {"photon": "Photon", "vapor4": "Vapor 4", "vapor5": "Vapor 5", "nginx": "nginx",
         "nginx-sfoff": "nginx, sendfile off", "apache": "Apache"}
SIZE = {"small": "14 B", "page": "626 B", "large": "100 KiB"}


def label(case):
    size, conn, c = case
    if conn == "keepalive":
        return f"{SIZE[size]} c={c}"
    if conn == "close":
        return f"{SIZE[size]} new conn c={c}"
    streams = int(conn[1:])
    return f"{SIZE[size]} c={c}" if streams == 1 else f"{SIZE[size]} c={c}×{streams} streams"


def load(spec, meta, rows, cases):
    path, _, rename = spec.partition("@")
    old, _, new = rename.partition("=")
    for line in open(path):
        line = line.rstrip("\n")
        if not line:
            continue
        if line.startswith("# "):
            key, _, value = line[2:].partition("\t")
            meta.setdefault(key, value)
        elif not line.startswith("server\t"):
            f = line.split("\t")
            server = new if rename and f[0] == old else f[0]
            case = (f[1], f[2], f[3])
            if case not in cases:
                cases.append(case)
            rows[(server, *case)] = dict(
                rps=int(f[4]), p50=float(f[5]), p99=float(f[6]), p999=float(f[7]),
                spread=f[8], errors=f[9], rss=f[10], procs=f[11])


def main():
    out = []
    for arg in sys.argv[1:]:
        name, _, paths = arg.partition("=")
        meta, rows, cases = {}, {}, []
        for spec in paths.split("+"):
            load(spec, meta, rows, cases)
        present = {k[0] for k in rows}
        servers = [s for s in ORDER if s in present]
        out.append(f"## {name}\n")
        out.append(f"- Machine: {meta.get('machine', '?')}")
        out.append(f"- Versions: {meta.get('versions', '?')}")
        out.append(f"- Load average before / after: {meta.get('load_before', '?')} / {meta.get('load_after', '?')}")
        out.append(f"- Runs: {meta.get('run', '?')}, median by req/s\n")
        out.append("Requests per second (higher is better); the fastest server in each column is in bold.\n")
        out.append("| Server | " + " | ".join(label(c) for c in cases) + " | RSS MB |")
        out.append("|---|" + "---:|" * (len(cases) + 1))
        best = {c: max(rows.get((s, *c), {}).get("rps", 0) for s in servers) for c in cases}
        for s in servers:
            cells = []
            for c in cases:
                r = rows.get((s, *c))
                if r is None:
                    cells.append("–")
                    continue
                text = f"{r['rps']:,}"
                cells.append(f"**{text}**" if r["rps"] == best[c] else text)
            have = [c for c in cases if (s, *c) in rows]
            rss = max(float(rows[(s, *c)]["rss"]) for c in have)
            procs = max(int(rows[(s, *c)]["procs"]) for c in have)
            suffix = f" ({procs} procs)" if procs > 1 else ""
            out.append(f"| {NAMES.get(s, s)} | " + " | ".join(cells) + f" | {rss:.1f}{suffix} |")
        out.append("")
        first, last = cases[0], cases[-1]
        out.append(f"Latency in ms, {label(first)} and {label(last)}:\n")
        out.append(f"| Server | {label(first)} p50 | p99 | p99.9 | {label(last)} p50 | p99 | p99.9 |")
        out.append("|---|---:|---:|---:|---:|---:|---:|")
        for s in servers:
            a, b = rows.get((s, *first)), rows.get((s, *last))
            if not a or not b:
                continue
            out.append(f"| {NAMES.get(s, s)} | {a['p50']:.3f} | {a['p99']:.3f} | {a['p999']:.3f} | "
                       f"{b['p50']:.3f} | {b['p99']:.3f} | {b['p999']:.3f} |")
        out.append("")
        noisy = [f"{NAMES.get(k[0], k[0])} {label(k[1:])} ({v['spread']}%)"
                 for k, v in rows.items() if int(v["spread"]) > 10]
        if noisy:
            out.append("Spread over 10% between runs: " + ", ".join(noisy) + ".\n")
    print("\n".join(out))


main()
