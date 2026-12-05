#!/usr/bin/env node
// Cross-language benchmark for josdejong/jsonrepair (Node.js)
// Run with NODE_PATH pointing to where `jsonrepair` is installed.
import { performance } from "node:perf_hooks";
import { createHash } from "node:crypto";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const { jsonrepair } = require("jsonrepair");

function buildPayload(targetBytes, malformed) {
  const record = malformed
    ? "{id: 10042, name: 'Alice Johnson', active: true, score: 98.5, tags: ['zig', 'json', 'repair',],}"
    : '{"id": 10042, "name": "Alice Johnson", "active": true, "score": 98.5, "tags": ["zig", "json", "repair"]}';
  const parts = ["["];
  let len = 1;
  let first = true;
  while (len + record.length + 4 <= targetBytes || first) {
    if (!first) {
      const sep = malformed ? ",\n" : ",";
      parts.push(sep);
      len += sep.length;
    }
    first = false;
    parts.push(record);
    len += record.length;
  }
  if (malformed) parts.push(",");
  parts.push("]");
  return parts.join("");
}

const sizes = [
  ["128B", 128, 1000],
  ["1KiB", 1024, 1000],
  ["10KiB", 10 * 1024, 200],
  ["100KiB", 100 * 1024, 30],
  ["1MiB", 1024 * 1024, 5],
];

console.log("impl,workload,size,actual_bytes,sha256_prefix,iters,avg_us,mib_per_sec");
for (const [label, bytes, iters] of sizes) {
  for (const [wlabel, mal] of [["valid", false], ["malformed", true]]) {
    const payload = buildPayload(bytes, mal);
    const sha = createHash("sha256").update(payload).digest("hex").slice(0, 12);
    // Warmup
    jsonrepair(payload);
    const t0 = performance.now();
    for (let i = 0; i < iters; i++) {
      jsonrepair(payload);
    }
    const elapsedMs = performance.now() - t0;
    const avgUs = (elapsedMs * 1000) / iters;
    const mibS = (Buffer.byteLength(payload) * iters) / (1024 * 1024) / (elapsedMs / 1000);
    console.log(`js_jsonrepair,${wlabel},${label},${Buffer.byteLength(payload)},${sha},${iters},${avgUs.toFixed(2)},${mibS.toFixed(1)}`);
  }
}
