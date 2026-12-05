const std = @import("std");
const Io = std.Io;
const mend = @import("mend");

const usage =
    \\mend — native Zig JSON repair tool
    \\
    \\Usage:
    \\  mend [options] [file]
    \\
    \\Options:
    \\  --permissive        Enable permissive policy (Markdown fences, Python literals, unquoted values)
    \\  --allow-truncation  Close unterminated strings and containers at EOF
    \\  --ndjson            Wrap multiple top-level JSON values into an array
    \\  --stream            Process input incrementally via StreamRepairer
    \\  --diagnostics       Print repair summary and diagnostics to stderr
    \\  --validate          Validate strict RFC 8259 JSON (exit 0 if valid, 1 if invalid)
    \\  -h, --help          Show this help message
    \\
;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;

    const args = try init.minimal.args.toSlice(arena);

    var opts: mend.Options = .{};
    var use_stream = false;
    var show_diags = false;
    var validate_only = false;
    var input_path: ?[]const u8 = null;

    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            var out_buf: [1024]u8 = undefined;
            var out_w: Io.File.Writer = .init(.stdout(), io, &out_buf);
            try out_w.interface.writeAll(usage);
            try out_w.interface.flush();
            return;
        } else if (std.mem.eql(u8, arg, "--permissive")) {
            opts.policy = .permissive;
        } else if (std.mem.eql(u8, arg, "--allow-truncation")) {
            opts.allow_truncation = true;
        } else if (std.mem.eql(u8, arg, "--ndjson")) {
            opts.ndjson = .array;
        } else if (std.mem.eql(u8, arg, "--stream")) {
            use_stream = true;
        } else if (std.mem.eql(u8, arg, "--diagnostics")) {
            show_diags = true;
            opts.collect_diagnostics = true;
        } else if (std.mem.eql(u8, arg, "--validate")) {
            validate_only = true;
        } else if (arg.len > 0 and arg[0] == '-') {
            std.debug.print("mend: unknown option '{s}'\n", .{arg});
            std.process.exit(2);
        } else {
            input_path = arg;
        }
    }

    var opened_file: ?Io.File = null;
    defer if (opened_file) |f| f.close(io);

    const in_file: Io.File = if (input_path) |path| blk: {
        const f = Io.Dir.cwd().openFile(io, path, .{}) catch |err| {
            std.debug.print("mend: cannot open '{s}': {s}\n", .{ path, @errorName(err) });
            std.process.exit(1);
        };
        opened_file = f;
        break :blk f;
    } else Io.File.stdin();

    var out_buf: [8192]u8 = undefined;
    var out_w: Io.File.Writer = .init(.stdout(), io, &out_buf);
    const stdout = &out_w.interface;

    if (use_stream and !validate_only) {
        var read_buf: [4096]u8 = undefined;
        var file_reader = in_file.readerStreaming(io, &read_buf);
        const reader = &file_reader.interface;

        var sr = mend.StreamRepairer.init(gpa, stdout, opts);
        defer sr.deinit();

        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = reader.readSliceShort(&chunk) catch |err| {
                std.debug.print("mend: read error: {s}\n", .{@errorName(err)});
                std.process.exit(1);
            };
            if (n == 0) break;
            sr.feed(chunk[0..n]) catch |err| {
                std.debug.print("mend: repair error: {s}\n", .{@errorName(err)});
                std.process.exit(1);
            };
        }
        const summary = sr.finish() catch |err| {
            std.debug.print("mend: repair error: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        try stdout.flush();

        if (show_diags) {
            printDiagnostics(summary, sr.diagnostics());
        }
        return;
    }

    var read_buf: [8192]u8 = undefined;
    var file_reader = in_file.readerStreaming(io, &read_buf);
    const input = file_reader.interface.allocRemaining(gpa, .limited(opts.limits.max_input_bytes + 1)) catch |err| {
        std.debug.print("mend: read error: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    defer gpa.free(input);

    if (validate_only) {
        if (mend.isValidJson(input, opts.limits.max_depth)) {
            return;
        } else {
            std.process.exit(1);
        }
    }

    var res = mend.repairWithOptions(gpa, input, opts) catch |err| {
        std.debug.print("mend: repair error: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    defer res.deinit();

    try stdout.writeAll(res.output);
    try stdout.flush();

    if (show_diags) {
        printDiagnostics(res.summary, res.diagnostics);
    }
}

fn printDiagnostics(summary: mend.Summary, diags: []const mend.Diagnostic) void {
    std.debug.print(
        "repaired={} truncated={} completed={} repairs={} in={}B out={}B\n",
        .{
            summary.repaired,
            summary.truncated,
            summary.completed,
            summary.repair_count,
            summary.input_bytes,
            summary.output_bytes,
        },
    );
    for (diags) |d| {
        std.debug.print("  [{d}..{d}] {s}\n", .{ d.span.start, d.span.end, @tagName(d.kind) });
    }
}
