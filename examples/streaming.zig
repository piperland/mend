const std = @import("std");
const mend = @import("mend");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    var stream = mend.StreamRepairer.init(gpa, &out.writer, .{
        .policy = .permissive,
        .allow_truncation = true,
    });
    defer stream.deinit();

    const chunks = [_][]const u8{
        "```json\n",
        "{tool: 'sear",
        "ch', args: {q: 'zig",
        "', limit: 5, active: Tr",
        "ue, items: [1, 2",
    };

    for (chunks) |chunk| {
        try stream.feed(chunk);
    }
    const summary = try stream.finish();

    std.debug.print(
        "streamed:     {s} (truncated={}, completed={}, out={d}B)\n",
        .{ out.written(), summary.truncated, summary.completed, summary.output_bytes },
    );
}
