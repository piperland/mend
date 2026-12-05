const std = @import("std");
const mend = @import("mend");

const corpus = [_][]const u8{
    "{name: 'Alice', age: 25,}",
    "{\"items\": [1, 2, 3",
    "```json\n{ok: True, empty: None}\n```",
    "// comment\n{/* block */ a: 'b\"c\\'d\\x20\\u12z'}",
    "{\"a\" 1 \"b\" [2 3 +4 .5 6. 007]}",
    "cb({\"x\": \"hello \" + \"world\"});",
    "{\"a\": 1}\n{\"b\": 2}",
    "\xEF\xBB\xBF{\xC2\xA0\xE2\x80\x9Ck\xE2\x80\x9D:\xE2\x80\x98v\xE2\x80\x99}",
    "[[[[[[[[1]]]]]]]]",
    "{\"nested\": {\"a\": [{\"b\": \"line1\nline2\"}]}}",
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var iterations: usize = 1_000_000;
    var seed: u64 = 0x4D45_4E44_2026_0001;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--iterations") and i + 1 < args.len) {
            i += 1;
            iterations = try std.fmt.parseInt(usize, args[i], 10);
        } else if (std.mem.eql(u8, args[i], "--seed") and i + 1 < args.len) {
            i += 1;
            seed = try std.fmt.parseInt(u64, args[i], 0);
        }
    }

    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    var buf: [512]u8 = undefined;
    var ok_count: usize = 0;
    var err_count: usize = 0;
    var stream_checks: usize = 0;

    for (0..iterations) |iter| {
        const mode = iter % 8;
        const len = generateInput(rng, mode, &buf);
        const input = buf[0..len];

        const opts: mend.Options = .{
            .policy = if ((iter & 1) == 0) .conservative else .permissive,
            .allow_truncation = ((iter >> 1) & 1) == 1,
            .ndjson = if ((iter >> 2) & 3 == 0) .array else .reject,
            .collect_diagnostics = (iter % 16 == 0),
            .limits = .{
                .max_input_bytes = 4096,
                .max_output_bytes = 8192,
                .max_depth = 32,
                .max_repairs = 512,
                .max_diagnostics = 32,
                .max_stream_buffer = 1024,
            },
        };

        if (mend.repairWithOptions(gpa, input, opts)) |res_val| {
            var res = res_val;
            defer res.deinit();
            ok_count += 1;

            // Invariant 1: Every successful repair MUST be strict RFC 8259 JSON.
            const valid = try std.json.Scanner.validate(gpa, res.output);
            if (!valid) {
                std.debug.print(
                    "FUZZ FAILURE (invalid JSON output) at iter={d} seed=0x{x} policy={s} trunc={} ndjson={s}\n  input ({d}B): {any}\n  output ({d}B): {s}\n",
                    .{ iter, seed, @tagName(opts.policy), opts.allow_truncation, @tagName(opts.ndjson), input.len, input, res.output.len, res.output },
                );
                std.process.exit(1);
            }

            // Invariant 2: Idempotency (repairing output must preserve bytes with repaired=false).
            var res2 = mend.repairWithOptions(gpa, res.output, opts) catch |err| {
                std.debug.print(
                    "FUZZ FAILURE (not idempotent: {s}) at iter={d} seed=0x{x}\n  input: {any}\n  output: {s}\n",
                    .{ @errorName(err), iter, seed, input, res.output },
                );
                std.process.exit(1);
            };
            defer res2.deinit();
            if (!std.mem.eql(u8, res.output, res2.output) or res2.summary.repaired) {
                std.debug.print(
                    "FUZZ FAILURE (idempotency mismatch) at iter={d} seed=0x{x}\n  out1: {s}\n  out2: {s}\n",
                    .{ iter, seed, res.output, res2.output },
                );
                std.process.exit(1);
            }
        } else |_| {
            err_count += 1;
        }

        // Streaming fuzz on 1 in 4 inputs with random chunk boundaries.
        if ((iter & 3) == 0) {
            stream_checks += 1;
            var aw: std.Io.Writer.Allocating = .init(gpa);
            defer aw.deinit();

            var sr = mend.StreamRepairer.init(gpa, &aw.writer, opts);
            defer sr.deinit();

            var failed = false;
            var pos: usize = 0;
            while (pos < input.len) {
                const step = rng.intRangeAtMost(usize, 1, 7);
                const end = @min(input.len, pos + step);
                sr.feed(input[pos..end]) catch {
                    failed = true;
                    break;
                };
                pos = end;
            }
            if (!failed) {
                if (sr.finish()) |_| {
                    const s_out = aw.written();
                    const valid = try std.json.Scanner.validate(gpa, s_out);
                    if (!valid) {
                        std.debug.print(
                            "STREAM FUZZ FAILURE (invalid JSON output) at iter={d} seed=0x{x} policy={s} trunc={} ndjson={s}\n  input ({d}B): {any}\n  stream_out ({d}B): {s}\n",
                            .{ iter, seed, @tagName(opts.policy), opts.allow_truncation, @tagName(opts.ndjson), input.len, input, s_out.len, s_out },
                        );
                        std.process.exit(1);
                    }
                } else |_| {}
            }
        }
    }

    std.debug.print(
        "FUZZ PASS: iterations={d} seed=0x{x} ok={d} err={d} stream_checks={d} failures=0\n",
        .{ iterations, seed, ok_count, err_count, stream_checks },
    );
}

fn generateInput(rng: std.Random, mode: usize, buf: *[512]u8) usize {
    switch (mode) {
        0 => {
            // Pure arbitrary random bytes (tests invalid UTF-8, control chars, random states).
            const len = rng.intRangeAtMost(usize, 0, 64);
            rng.bytes(buf[0..len]);
            return len;
        },
        1 => {
            // Mutate a corpus seed (insert, delete, flip, truncate).
            const base = corpus[rng.uintLessThan(usize, corpus.len)];
            @memcpy(buf[0..base.len], base);
            var len = base.len;
            const ops = rng.intRangeAtMost(usize, 1, 6);
            for (0..ops) |_| {
                const op = rng.uintLessThan(u8, 4);
                if (op == 0 and len > 0) {
                    // Replace byte
                    buf[rng.uintLessThan(usize, len)] = interestingByte(rng);
                } else if (op == 1 and len > 1) {
                    // Truncate
                    len = rng.intRangeAtMost(usize, 1, len);
                } else if (op == 2 and len < buf.len) {
                    // Append interesting byte
                    buf[len] = interestingByte(rng);
                    len += 1;
                } else if (op == 3 and len > 1) {
                    // Delete byte
                    const idx = rng.uintLessThan(usize, len);
                    std.mem.copyForwards(u8, buf[idx .. len - 1], buf[idx + 1 .. len]);
                    len -= 1;
                }
            }
            return len;
        },
        2 => {
            // Deeply nested containers (mixed [ and {).
            const depth = rng.intRangeAtMost(usize, 1, 80);
            var len: usize = 0;
            for (0..depth) |_| {
                if (len + 4 >= buf.len) break;
                if (rng.boolean()) {
                    buf[len] = '[';
                    len += 1;
                } else {
                    @memcpy(buf[len .. len + 3], "{a:");
                    len += 3;
                }
            }
            if (len < buf.len) {
                buf[len] = '1';
                len += 1;
            }
            return len;
        },
        3 => {
            // Broken escapes & control chars inside strings.
            buf[0] = if (rng.boolean()) '"' else '\'';
            var len: usize = 1;
            const n = rng.intRangeAtMost(usize, 1, 48);
            for (0..n) |_| {
                if (len + 2 >= buf.len) break;
                const pick = rng.uintLessThan(u8, 6);
                switch (pick) {
                    0 => {
                        buf[len] = '\\';
                        len += 1;
                    },
                    1 => {
                        buf[len] = 'u';
                        len += 1;
                    },
                    2 => {
                        buf[len] = 'x';
                        len += 1;
                    },
                    3 => {
                        buf[len] = rng.uintLessThan(u8, 32);
                        len += 1;
                    },
                    4 => {
                        buf[len] = rng.intRangeAtMost(u8, 0x80, 0xFF);
                        len += 1;
                    },
                    else => {
                        buf[len] = 'a' + rng.uintLessThan(u8, 26);
                        len += 1;
                    },
                }
            }
            if (rng.boolean() and len < buf.len) {
                buf[len] = buf[0];
                len += 1;
            }
            return len;
        },
        4 => {
            // Malformed numbers.
            const alphabet = "0123456789+-eE., \t[]{}a";
            const len = rng.intRangeAtMost(usize, 1, 32);
            for (0..len) |j| {
                buf[j] = alphabet[rng.uintLessThan(usize, alphabet.len)];
            }
            return len;
        },
        5 => {
            // Pathological delimiters & comments.
            const alphabet = "{},:[]\"'/*\n\r\t`+() ";
            const len = rng.intRangeAtMost(usize, 1, 64);
            for (0..len) |j| {
                buf[j] = alphabet[rng.uintLessThan(usize, alphabet.len)];
            }
            return len;
        },
        6 => {
            // Random UTF-8 + smart quotes + NBSP + BOM.
            const pieces = [_][]const u8{
                "\xEF\xBB\xBF",
                "\xC2\xA0",
                "\xE2\x80\x9C",
                "\xE2\x80\x9D",
                "\xE2\x80\x98",
                "\xE2\x80\x99",
                "\xF0\x9F\x98\x80",
                "\xED\xA0\x80",
                "\xC0\xAF",
                "{",
                "}",
                "[",
                "]",
                ":",
                ",",
                "a",
                "1",
            };
            var len: usize = 0;
            const count = rng.intRangeAtMost(usize, 1, 20);
            for (0..count) |_| {
                const p = pieces[rng.uintLessThan(usize, pieces.len)];
                if (len + p.len > buf.len) break;
                @memcpy(buf[len .. len + p.len], p);
                len += p.len;
            }
            return len;
        },
        else => {
            // JSON-like random token soup.
            const toks = [_][]const u8{
                "{",    "}",     "[",    "]",   ":",  ",",  "\"a\"", "'b'",   "key",   "True",      "False", "None",
                "true", "false", "null", "123", "+4", ".5", "1e",    "//c\n", "/*c*/", "```json\n", "```",   "\n",
                " ",
            };
            var len: usize = 0;
            const count = rng.intRangeAtMost(usize, 1, 18);
            for (0..count) |_| {
                const t = toks[rng.uintLessThan(usize, toks.len)];
                if (len + t.len > buf.len) break;
                @memcpy(buf[len .. len + t.len], t);
                len += t.len;
            }
            return len;
        },
    }
}

fn interestingByte(rng: std.Random) u8 {
    const special = "{},:[]\"'\\/\n\r\t+-eE.`()01aT \x00\x7F\x80\xC0\xED\xEF\xFF";
    return special[rng.uintLessThan(usize, special.len)];
}
