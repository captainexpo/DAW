const std = @import("std");

pub const Event = struct {
    sample: u64,   // absolute position
    kind: enum { off, on },
    pitch: u7,
    velocity: f32,
};

pub const Instrument = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        noteOn: *const fn (*anyopaque, pitch: u7, velocity: f32) void,
        noteOff: *const fn (*anyopaque, pitch: u7) void,
        allNotesOff: *const fn (*anyopaque) void,
        render: *const fn (*anyopaque, out: []f32, channels: u32) void,
        deinit: *const fn (*anyopaque, std.mem.Allocator) void,
        clone: *const fn (*anyopaque, std.mem.Allocator) anyerror!Instrument,
        reset: *const fn (*anyopaque) void,
    };

    pub inline fn noteOn(self: Instrument, pitch: u7, velocity: f32) void {
        self.vtable.noteOn(self.ptr, pitch, velocity);
    }

    pub fn noteOff(self: Instrument, pitch: u7) void {
        self.vtable.noteOff(self.ptr, pitch);
    }

    pub fn allNotesOff(self: Instrument) void {
        self.vtable.allNotesOff(self.ptr);
    }

    /// Renders into an interleaved buffer of `out.len / channels` frames.
    pub fn render(self: Instrument, out: []f32, channels: u32) void {
        self.vtable.render(self.ptr,out, channels);
    }

    /// Frees the instrument. It must have been allocated with `alloc`.
    pub fn deinit(self: Instrument, alloc: std.mem.Allocator) void {
        self.vtable.deinit(self.ptr, alloc);
    }

    /// A fresh, independent instance of the same kind of instrument
    /// (same settings, no sounding voices).
    pub fn clone(self: Instrument, alloc: std.mem.Allocator) anyerror!Instrument {
        return self.vtable.clone(self.ptr, alloc);
    }

    pub fn reset(self: Instrument) void {
        return self.vtable.reset(self.ptr);
    }
};

pub fn wrap(comptime T: type, impl: *T) Instrument {
    const gen = struct {
        fn cast(p: *anyopaque) *T { return @ptrCast(@alignCast(p)); }
        fn noteOn(p: *anyopaque, pitch: u7, vel: f32) void { cast(p).noteOn(pitch, vel); }
        fn noteOff(p: *anyopaque, pitch: u7) void { cast(p).noteOff(pitch); }
        fn allNotesOff(p: *anyopaque) void { cast(p).allNotesOff(); }
        fn render(p: *anyopaque, out: []f32, ch: u32) void { cast(p).render(out, ch); }
        fn reset(p: *anyopaque) void { cast(p).reset(); }
        fn deinit(p: *anyopaque, a: std.mem.Allocator) void {
            cast(p).deinit(a);
            a.destroy(cast(p));
        }
        fn clone(p: *anyopaque, a: std.mem.Allocator) anyerror!Instrument {
            // Types that own external resources (e.g. a VST plugin instance)
            // provide their own clone; simple synths are rebuilt from init.
            if (@hasDecl(T, "clone")) return wrap(T, try cast(p).clone(a));
            const new = try a.create(T);
            new.* = T.init(cast(p).sample_rate);
            return wrap(T, new);
        }

        const vtable: Instrument.VTable = .{
            .noteOn = noteOn, .noteOff = noteOff, .allNotesOff = allNotesOff,
            .render = render, .deinit = deinit, .clone = clone, .reset = reset,
        };
    };
    return .{ .ptr = impl, .vtable = &gen.vtable };
}
