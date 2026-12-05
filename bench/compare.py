#!/usr/bin/env python3
"""Cross-language benchmark for mangiucugna/json_repair (Python)."""
import hashlib
import time
import json_repair


def build_payload(target_bytes: int, malformed: bool) -> str:
    record = (
        "{id: 10042, name: 'Alice Johnson', active: true, score: 98.5, tags: ['zig', 'json', 'repair',],}"
        if malformed
        else '{"id": 10042, "name": "Alice Johnson", "active": true, "score": 98.5, "tags": ["zig", "json", "repair"]}'
    )
    parts = ["["]
    length = 1
    first = True
    while length + len(record) + 4 <= target_bytes or first:
        if not first:
            sep = ",\n" if malformed else ","
            parts.append(sep)
            length += len(sep)
        first = False
        parts.append(record)
        length += len(record)
    if malformed:
        parts.append(",")
    parts.append("]")
    return "".join(parts)


sizes = [
    ("128B", 128, 500),
    ("1KiB", 1024, 200),
    ("10KiB", 10 * 1024, 30),
    ("100KiB", 100 * 1024, 5),
    ("1MiB", 1024 * 1024, 1),
]

print("impl,workload,size,actual_bytes,sha256_prefix,iters,avg_us,mib_per_sec")
for label, size_bytes, iters in sizes:
    for wlabel, mal in [("valid", False), ("malformed", True)]:
        payload = build_payload(size_bytes, mal)
        raw_bytes = payload.encode("utf-8")
        sha = hashlib.sha256(raw_bytes).hexdigest()[:12]
        # Warmup
        json_repair.repair_json(payload)
        t0 = time.perf_counter()
        for _ in range(iters):
            json_repair.repair_json(payload)
        elapsed = time.perf_counter() - t0
        avg_us = (elapsed * 1e6) / iters
        mib_s = (len(raw_bytes) * iters) / (1024 * 1024) / elapsed
        print(f"py_json_repair,{wlabel},{label},{len(raw_bytes)},{sha},{iters},{avg_us:.2f},{mib_s:.1f}")
