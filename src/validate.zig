const std = @import("std");
const utf8 = @import("utf8.zig");

const Container = enum(u1) {
    object = 0,
    array = 1,
};

const Expect = enum {
    value,
    object_key_or_end,
    object_key,
    object_colon,
    object_comma_or_end,
    array_value_or_end,
    array_comma_or_end,
    eof,
};

/// Fast, allocation-free, iterative strict RFC 8259 UTF-8 JSON validator.
/// Used by the byte-preserving fast path to detect already-valid JSON in a
/// single linear scan with bounded depth and zero heap allocations.
pub fn isValidJson(input: []const u8, max_depth: usize) bool {
    return validate(input, max_depth) == .valid;
}

pub const ValidateResult = enum {
    valid,
    invalid,
    depth_exceeded,
};

/// Validates `input` as strict RFC 8259 UTF-8 JSON up to `max_depth`.
/// Uses a compact stack bitset for depths up to 4096 with zero allocations.
pub fn validate(input: []const u8, max_depth: usize) ValidateResult {
    const stack_cap: usize = 4096;
    const effective_max = @min(max_depth, stack_cap);
    var stack_bits: [stack_cap / 8]u8 = undefined;
    var depth: usize = 0;
    var expect: Expect = .value;
    var i: usize = 0;

    while (true) {
        // Skip standard RFC 8259 whitespace only.
        while (i < input.len and utf8.isJsonWhitespace(input[i])) : (i += 1) {}

        switch (expect) {
            .eof => {
                return if (i == input.len) .valid else .invalid;
            },
            .object_key_or_end => {
                if (i >= input.len) return .invalid;
                if (input[i] == '}') {
                    i += 1;
                    depth -= 1;
                    expect = afterValue(depth, &stack_bits);
                    continue;
                }
                if (input[i] != '"') return .invalid;
                i = scanString(input, i) orelse return .invalid;
                expect = .object_colon;
            },
            .object_key => {
                if (i >= input.len or input[i] != '"') return .invalid;
                i = scanString(input, i) orelse return .invalid;
                expect = .object_colon;
            },
            .object_colon => {
                if (i >= input.len or input[i] != ':') return .invalid;
                i += 1;
                expect = .value;
            },
            .object_comma_or_end => {
                if (i >= input.len) return .invalid;
                if (input[i] == ',') {
                    i += 1;
                    expect = .object_key;
                } else if (input[i] == '}') {
                    i += 1;
                    depth -= 1;
                    expect = afterValue(depth, &stack_bits);
                } else {
                    return .invalid;
                }
            },
            .array_value_or_end => {
                if (i >= input.len) return .invalid;
                if (input[i] == ']') {
                    i += 1;
                    depth -= 1;
                    expect = afterValue(depth, &stack_bits);
                    continue;
                }
                expect = .value;
            },
            .array_comma_or_end => {
                if (i >= input.len) return .invalid;
                if (input[i] == ',') {
                    i += 1;
                    expect = .value;
                } else if (input[i] == ']') {
                    i += 1;
                    depth -= 1;
                    expect = afterValue(depth, &stack_bits);
                } else {
                    return .invalid;
                }
            },
            .value => {
                if (i >= input.len) return .invalid;
                switch (input[i]) {
                    '{' => {
                        if (depth >= effective_max) {
                            return if (depth >= max_depth) .depth_exceeded else .invalid;
                        }
                        setBit(&stack_bits, depth, .object);
                        depth += 1;
                        i += 1;
                        expect = .object_key_or_end;
                    },
                    '[' => {
                        if (depth >= effective_max) {
                            return if (depth >= max_depth) .depth_exceeded else .invalid;
                        }
                        setBit(&stack_bits, depth, .array);
                        depth += 1;
                        i += 1;
                        expect = .array_value_or_end;
                    },
                    '"' => {
                        i = scanString(input, i) orelse return .invalid;
                        expect = afterValue(depth, &stack_bits);
                    },
                    't' => {
                        if (i + 4 > input.len or !std.mem.eql(u8, input[i .. i + 4], "true")) {
                            return .invalid;
                        }
                        i += 4;
                        expect = afterValue(depth, &stack_bits);
                    },
                    'f' => {
                        if (i + 5 > input.len or !std.mem.eql(u8, input[i .. i + 5], "false")) {
                            return .invalid;
                        }
                        i += 5;
                        expect = afterValue(depth, &stack_bits);
                    },
                    'n' => {
                        if (i + 4 > input.len or !std.mem.eql(u8, input[i .. i + 4], "null")) {
                            return .invalid;
                        }
                        i += 4;
                        expect = afterValue(depth, &stack_bits);
                    },
                    '-', '0'...'9' => {
                        i = scanNumber(input, i) orelse return .invalid;
                        expect = afterValue(depth, &stack_bits);
                    },
                    else => return .invalid,
                }
            },
        }
    }
}

inline fn setBit(bits: []u8, index: usize, kind: Container) void {
    const byte_idx = index >> 3;
    const mask: u8 = @as(u8, 1) << @as(u3, @intCast(index & 7));
    if (kind == .array) {
        bits[byte_idx] |= mask;
    } else {
        bits[byte_idx] &= ~mask;
    }
}

inline fn getBit(bits: []const u8, index: usize) Container {
    const byte_idx = index >> 3;
    const mask: u8 = @as(u8, 1) << @as(u3, @intCast(index & 7));
    return if ((bits[byte_idx] & mask) != 0) .array else .object;
}

inline fn afterValue(depth: usize, bits: []const u8) Expect {
    if (depth == 0) return .eof;
    return switch (getBit(bits, depth - 1)) {
        .object => .object_comma_or_end,
        .array => .array_comma_or_end,
    };
}

/// Scans a strict RFC 8259 string starting at `start` (which must be '"').
/// Returns the byte index immediately after the closing '"', or null if invalid.
fn scanString(input: []const u8, start: usize) ?usize {
    var i = start + 1;
    while (i < input.len) {
        const b = input[i];
        if (b == '"') return i + 1;
        if (b == '\\') {
            i += 1;
            if (i >= input.len) return null;
            switch (input[i]) {
                '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => i += 1,
                'u' => {
                    if (i + 5 > input.len) return null;
                    const cu = parseHex4(input[i + 1 .. i + 5]) orelse return null;
                    i += 5;
                    if (cu >= 0xD800 and cu <= 0xDBFF) {
                        // High surrogate must be followed immediately by \uDC00..\uDFFF
                        if (i + 6 > input.len or input[i] != '\\' or input[i + 1] != 'u') return null;
                        const low = parseHex4(input[i + 2 .. i + 6]) orelse return null;
                        if (low < 0xDC00 or low > 0xDFFF) return null;
                        i += 6;
                    } else if (cu >= 0xDC00 and cu <= 0xDFFF) {
                        // Unpaired low surrogate
                        return null;
                    }
                },
                else => return null,
            }
        } else if (b < 0x20) {
            return null;
        } else if (b < 0x80) {
            i += 1;
        } else {
            const dec = utf8.decode(input[i..]) catch return null;
            i += dec.len;
        }
    }
    return null;
}

/// Scans a strict RFC 8259 number starting at `start`.
/// Returns index immediately after the number, or null if invalid.
fn scanNumber(input: []const u8, start: usize) ?usize {
    var i = start;
    if (i < input.len and input[i] == '-') i += 1;
    if (i >= input.len) return null;

    if (input[i] == '0') {
        i += 1;
        if (i < input.len and input[i] >= '0' and input[i] <= '9') return null;
    } else if (input[i] >= '1' and input[i] <= '9') {
        i += 1;
        while (i < input.len and input[i] >= '0' and input[i] <= '9') : (i += 1) {}
    } else {
        return null;
    }

    if (i < input.len and input[i] == '.') {
        i += 1;
        if (i >= input.len or input[i] < '0' or input[i] > '9') return null;
        while (i < input.len and input[i] >= '0' and input[i] <= '9') : (i += 1) {}
    }

    if (i < input.len and (input[i] == 'e' or input[i] == 'E')) {
        i += 1;
        if (i < input.len and (input[i] == '+' or input[i] == '-')) i += 1;
        if (i >= input.len or input[i] < '0' or input[i] > '9') return null;
        while (i < input.len and input[i] >= '0' and input[i] <= '9') : (i += 1) {}
    }

    return i;
}

inline fn hexVal(b: u8) ?u16 {
    if (b >= '0' and b <= '9') return b - '0';
    if (b >= 'a' and b <= 'f') return b - 'a' + 10;
    if (b >= 'A' and b <= 'F') return b - 'A' + 10;
    return null;
}

inline fn parseHex4(s: []const u8) ?u16 {
    const a = hexVal(s[0]) orelse return null;
    const b = hexVal(s[1]) orelse return null;
    const c = hexVal(s[2]) orelse return null;
    const d = hexVal(s[3]) orelse return null;
    return (a << 12) | (b << 8) | (c << 4) | d;
}

test "validate accepts valid RFC 8259 JSON" {
    const cases = [_][]const u8{
        "null",
        "true",
        "false",
        "0",
        "-0",
        "42",
        "-12.34e+56",
        "\"\"",
        "\"hello\\nworld\\u0041\"",
        "\"utf8: café 😀\"",
        "[]",
        "{}",
        "[1, 2, 3]",
        "{\"a\": 1, \"a\": 2}",
        " \t\r\n{\"nested\": [true, false, null, {\"k\": \"v\"}]}\n",
    };
    for (cases) |c| {
        try std.testing.expect(isValidJson(c, 128));
        try std.testing.expect(try std.json.Scanner.validate(std.testing.allocator, c));
    }
}

test "validate rejects malformed JSON and enforces max_depth" {
    const invalid_cases = [_][]const u8{
        "",
        "   ",
        "{a: 1}",
        "{'a': 1}",
        "[1, 2,]",
        "{\"a\": 1,}",
        "01",
        "+1",
        ".5",
        "5.",
        "1e",
        "\"unterminated",
        "\"raw\nnewline\"",
        "\"bad\\x20escape\"",
        "\"bad\\u123\"",
        "// comment\n{}",
        "\xEF\xBB\xBF{}",
        "{} {}",
        "{\"a\": 1",
        "\"\xFF\"",
    };
    for (invalid_cases) |c| {
        try std.testing.expect(!isValidJson(c, 128));
    }

    try std.testing.expectEqual(ValidateResult.depth_exceeded, validate("[[[1]]]", 2));
    try std.testing.expectEqual(ValidateResult.valid, validate("[[[1]]]", 3));
}
