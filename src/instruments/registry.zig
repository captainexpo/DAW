const std = @import("std");
const instrument = @import("../instrument.zig");
const Instrument = instrument.Instrument;

const types = .{
    @import("sine.zig").Synth,
    @import("triangle.zig").Synth,
    @import("drums.zig").Synth,
};

pub const Entry = struct {
    kind: []const u8,
    label: [:0]const u8,
};

pub const entries: [types.len]Entry = blk: {
    var e: [types.len]Entry = undefined;
    for (types, 0..) |T, i| e[i] = .{ .kind = T.kind, .label = T.label };
    break :blk e;
};

pub fn indexOf(kind: []const u8) ?usize {
    for (entries, 0..) |e, i| {
        if (std.mem.eql(u8, e.kind, kind)) return i;
    }
    return null;
}

pub fn create(alloc: std.mem.Allocator, kind: []const u8, sample_rate: f32) !Instrument {
    inline for (types) |T| {
        if (std.mem.eql(u8, kind, T.kind)) {
            const impl = try alloc.create(T);
            impl.* = T.init(sample_rate);
            return instrument.wrap(T, impl);
        }
    }
    return error.UnknownInstrument;
}
