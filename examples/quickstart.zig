const std = @import("std");
const mend = @import("mend");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    // 1. Simple conservative repair (default)
    const raw = "{name: 'Alice', items: [1, 2, 3,],}";
    const repaired = try mend.repair(gpa, raw);
    defer gpa.free(repaired);
    std.debug.print("conservative: {s}\n", .{repaired});

    // 2. Permissive + truncation + diagnostics
    const llm_raw = "```json\n{ok: True, empty: None, items: [1, 2";
    var res = try mend.repairWithOptions(gpa, llm_raw, .{
        .policy = .permissive,
        .allow_truncation = true,
        .collect_diagnostics = true,
    });
    defer res.deinit();
    std.debug.print(
        "permissive:   {s} (truncated={}, repairs={d})\n",
        .{ res.output, res.summary.truncated, res.summary.repair_count },
    );
}
