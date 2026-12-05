const std = @import("std");
const Io = std.Io;
const mend = @import("mend");

const CountingAllocator = struct {
    child: std.mem.Allocator,
    alloc_count: usize = 0,
    total_bytes: usize = 0,
    live_bytes: usize = 0,
    peak_bytes: usize = 0,

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = allocFn,
                .resize = resizeFn,
                .remap = remapFn,
                .free = freeFn,
            },
        };
    }

    fn reset(self: *CountingAllocator) void {
        self.alloc_count = 0;
        self.total_bytes = 0;
        self.live_bytes = 0;
        self.peak_bytes = 0;
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const res = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.alloc_count += 1;
        self.total_bytes += len;
        self.live_bytes += len;
        if (self.live_bytes > self.peak_bytes) self.peak_bytes = self.live_bytes;
        return res;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (new_len > memory.len) {
            const diff = new_len - memory.len;
            self.total_bytes += diff;
            self.live_bytes += diff;
            if (self.live_bytes > self.peak_bytes) self.peak_bytes = self.live_bytes;
        } else {
            self.live_bytes -|= (memory.len - new_len);
        }
        return true;
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const res = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len > memory.len) {
            const diff = new_len - memory.len;
            self.total_bytes += diff;
            self.live_bytes += diff;
            if (self.live_bytes > self.peak_bytes) self.peak_bytes = self.live_bytes;
        } else {
            self.live_bytes -|= (memory.len - new_len);
        }
        return res;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.live_bytes -|= memory.len;
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

fn buildPayload(alloc: std.mem.Allocator, target_bytes: usize, malformed: bool) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    try buf.ensureTotalCapacity(alloc, target_bytes + 256);

    const record = if (malformed)
        "{id: 10042, name: 'Alice Johnson', active: true, score: 98.5, tags: ['zig', 'json', 'repair',],}"
    else
        "{\"id\": 10042, \"name\": \"Alice Johnson\", \"active\": true, \"score\": 98.5, \"tags\": [\"zig\", \"json\", \"repair\"]}";

    try buf.append(alloc, '[');
    var first = true;
    while (buf.items.len + record.len + 4 <= target_bytes or first) {
        if (!first) {
            try buf.appendSlice(alloc, if (malformed) ",\n" else ",");
        }
        first = false;
        try buf.appendSlice(alloc, record);
    }
    if (malformed) try buf.append(alloc, ',');
    try buf.append(alloc, ']');
    return buf.toOwnedSlice(alloc);
}

fn buildDeepNested(alloc: std.mem.Allocator, depth: usize, malformed: bool) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    for (0..depth) |_| {
        try buf.appendSlice(alloc, if (malformed) "{k:" else "{\"k\":");
    }
    try buf.appendSlice(alloc, if (malformed) "'leaf'" else "\"leaf\"");
    for (0..depth) |_| {
        try buf.append(alloc, '}');
    }
    return buf.toOwnedSlice(alloc);
}

fn iterationsForSize(size: usize) usize {
    if (size <= 1024) return 2000;
    if (size <= 10 * 1024) return 500;
    if (size <= 100 * 1024) return 80;
    if (size <= 1024 * 1024) return 15;
    if (size <= 10 * 1024 * 1024) return 3;
    return 1;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    const sizes = [_]struct { label: []const u8, bytes: usize }{
        .{ .label = "128B", .bytes = 128 },
        .{ .label = "1KiB", .bytes = 1024 },
        .{ .label = "10KiB", .bytes = 10 * 1024 },
        .{ .label = "100KiB", .bytes = 100 * 1024 },
        .{ .label = "1MiB", .bytes = 1024 * 1024 },
        .{ .label = "10MiB", .bytes = 10 * 1024 * 1024 },
        .{ .label = "100MiB", .bytes = 100 * 1024 * 1024 },
    };

    var out_buf: [8192]u8 = undefined;
    var out_w: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const stdout = &out_w.interface;

    try stdout.writeAll("benchmark,size,actual_bytes,iters,avg_us,mib_per_sec,allocs_per_op,total_alloc_bytes,peak_bytes\n");

    const big_limits: mend.Limits = .{
        .max_input_bytes = 256 * 1024 * 1024,
        .max_output_bytes = 256 * 1024 * 1024,
        .max_depth = 256,
        .max_repairs = 50_000_000,
    };

    for (sizes) |sz| {
        const iters = iterationsForSize(sz.bytes);

        // 1. Valid JSON fast-path (mend.repairWithOptions)
        {
            const payload = try buildPayload(gpa, sz.bytes, false);
            defer gpa.free(payload);

            var ca = CountingAllocator{ .child = gpa };
            const t0 = Io.Clock.awake.now(io);
            for (0..iters) |_| {
                var res = try mend.repairWithOptions(ca.allocator(), payload, .{ .limits = big_limits });
                res.deinit();
            }
            const t1 = Io.Clock.awake.now(io);
            const ns: u64 = @intCast(t0.durationTo(t1).nanoseconds);
            const avg_us = @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iters)) / 1000.0;
            const total_mb = (@as(f64, @floatFromInt(payload.len * iters))) / (1024.0 * 1024.0);
            const secs = @as(f64, @floatFromInt(ns)) / 1e9;
            const mib_s = if (secs > 0) total_mb / secs else 0;
            try stdout.print("mend_valid_fastpath,{s},{d},{d},{d:.2},{d:.1},{d},{d},{d}\n", .{
                sz.label, payload.len, iters, avg_us, mib_s, ca.alloc_count / iters, ca.total_bytes / iters, ca.peak_bytes,
            });
        }

        // 2. std.json.Scanner.validate baseline
        {
            const payload = try buildPayload(gpa, sz.bytes, false);
            defer gpa.free(payload);

            var ca = CountingAllocator{ .child = gpa };
            const t0 = Io.Clock.awake.now(io);
            for (0..iters) |_| {
                const ok = try std.json.Scanner.validate(ca.allocator(), payload);
                std.mem.doNotOptimizeAway(ok);
            }
            const t1 = Io.Clock.awake.now(io);
            const ns: u64 = @intCast(t0.durationTo(t1).nanoseconds);
            const avg_us = @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iters)) / 1000.0;
            const total_mb = (@as(f64, @floatFromInt(payload.len * iters))) / (1024.0 * 1024.0);
            const secs = @as(f64, @floatFromInt(ns)) / 1e9;
            const mib_s = if (secs > 0) total_mb / secs else 0;
            try stdout.print("std_json_validate,{s},{d},{d},{d:.2},{d:.1},{d},{d},{d}\n", .{
                sz.label, payload.len, iters, avg_us, mib_s, ca.alloc_count / iters, ca.total_bytes / iters, ca.peak_bytes,
            });
        }

        // 3. Malformed JSON repair (mend.repairWithOptions)
        {
            const payload = try buildPayload(gpa, sz.bytes, true);
            defer gpa.free(payload);

            var ca = CountingAllocator{ .child = gpa };
            const t0 = Io.Clock.awake.now(io);
            for (0..iters) |_| {
                var res = try mend.repairWithOptions(ca.allocator(), payload, .{ .limits = big_limits });
                res.deinit();
            }
            const t1 = Io.Clock.awake.now(io);
            const ns: u64 = @intCast(t0.durationTo(t1).nanoseconds);
            const avg_us = @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iters)) / 1000.0;
            const total_mb = (@as(f64, @floatFromInt(payload.len * iters))) / (1024.0 * 1024.0);
            const secs = @as(f64, @floatFromInt(ns)) / 1e9;
            const mib_s = if (secs > 0) total_mb / secs else 0;
            try stdout.print("mend_malformed_repair,{s},{d},{d},{d:.2},{d:.1},{d},{d},{d}\n", .{
                sz.label, payload.len, iters, avg_us, mib_s, ca.alloc_count / iters, ca.total_bytes / iters, ca.peak_bytes,
            });
        }

        // 4. Streaming repair (4 KiB chunks into discarding writer -> measures true streaming memory!)
        {
            const payload = try buildPayload(gpa, sz.bytes, true);
            defer gpa.free(payload);

            var ca = CountingAllocator{ .child = gpa };
            const t0 = Io.Clock.awake.now(io);
            for (0..iters) |_| {
                var discard_buf: [4096]u8 = undefined;
                var dw: Io.Writer.Discarding = .init(&discard_buf);
                var sr = mend.StreamRepairer.init(ca.allocator(), &dw.writer, .{ .limits = big_limits });
                defer sr.deinit();

                var pos: usize = 0;
                while (pos < payload.len) {
                    const end = @min(payload.len, pos + 4096);
                    try sr.feed(payload[pos..end]);
                    pos = end;
                }
                _ = try sr.finish();
            }
            const t1 = Io.Clock.awake.now(io);
            const ns: u64 = @intCast(t0.durationTo(t1).nanoseconds);
            const avg_us = @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iters)) / 1000.0;
            const total_mb = (@as(f64, @floatFromInt(payload.len * iters))) / (1024.0 * 1024.0);
            const secs = @as(f64, @floatFromInt(ns)) / 1e9;
            const mib_s = if (secs > 0) total_mb / secs else 0;
            try stdout.print("mend_stream_4k,{s},{d},{d},{d:.2},{d:.1},{d},{d},{d}\n", .{
                sz.label, payload.len, iters, avg_us, mib_s, ca.alloc_count / iters, ca.total_bytes / iters, ca.peak_bytes,
            });
        }
    }

    // 5. Deep nesting (depth 100)
    {
        const payload = try buildDeepNested(gpa, 100, true);
        defer gpa.free(payload);
        const iters: usize = 5000;
        var ca = CountingAllocator{ .child = gpa };
        const t0 = Io.Clock.awake.now(io);
        for (0..iters) |_| {
            var res = try mend.repairWithOptions(ca.allocator(), payload, .{ .limits = big_limits });
            res.deinit();
        }
        const t1 = Io.Clock.awake.now(io);
        const ns: u64 = @intCast(t0.durationTo(t1).nanoseconds);
        const avg_us = @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iters)) / 1000.0;
        const total_mb = (@as(f64, @floatFromInt(payload.len * iters))) / (1024.0 * 1024.0);
        const secs = @as(f64, @floatFromInt(ns)) / 1e9;
        const mib_s = if (secs > 0) total_mb / secs else 0;
        try stdout.print("mend_deep_nested_100,depth100,{d},{d},{d:.2},{d:.1},{d},{d},{d}\n", .{
            payload.len, iters, avg_us, mib_s, ca.alloc_count / iters, ca.total_bytes / iters, ca.peak_bytes,
        });
    }

    // 6. Adversarial malformed input (10 KiB invalid garbage)
    {
        var adv: [10 * 1024]u8 = undefined;
        for (&adv, 0..) |*b, idx| {
            b.* = if (idx % 3 == 0) '{' else if (idx % 3 == 1) ':' else '!';
        }
        const iters: usize = 5000;
        var ca = CountingAllocator{ .child = gpa };
        const t0 = Io.Clock.awake.now(io);
        for (0..iters) |_| {
            const res = mend.repairWithOptions(ca.allocator(), &adv, .{ .limits = big_limits });
            std.mem.doNotOptimizeAway(res);
        }
        const t1 = Io.Clock.awake.now(io);
        const ns: u64 = @intCast(t0.durationTo(t1).nanoseconds);
        const avg_us = @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(iters)) / 1000.0;
        try stdout.print("mend_adversarial_reject,10KiB,{d},{d},{d:.2},0.0,{d},{d},{d}\n", .{
            adv.len, iters, avg_us, ca.alloc_count / iters, ca.total_bytes / iters, ca.peak_bytes,
        });
    }

    try stdout.flush();
}
