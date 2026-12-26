const dvui = @import("dvui");
const std = @import("std");

pub fn fillRect(rs: dvui.RectScale, x: f32, y: f32, w: f32, h: f32, c: dvui.Color) void {
    rs.rectToPhysical(.{ .x = x, .y = y, .w = w, .h = h })
        .fill(.round(0), .{ .color = .{ .color = c }, .fade = 1.0 });
}

pub fn fillRectStruct(rs: dvui.RectScale, rect: dvui.Rect, color: dvui.Color) void {
    fillRect(rs, rect.x, rect.y, rect.w, rect.h, color);
}

pub fn drawText(rs: dvui.RectScale, text: []const u8, font: dvui.Font, color: dvui.Color) void {
    dvui.renderText(.{
        .font = font,
        .text = text,
        .rs = rs,
        .color = color,
    }) catch |err| {
        dvui.log.err("drawText failed: {}", .{err});
    };
}

pub const DAWColors = struct {
    pub const NOTE_COLOR: dvui.Color = .{ .r = 110, .g = 190, .b = 255, .a = 255 };
    pub const PLAYHEAD_COLOR: dvui.Color = .{ .r = 255, .g = 90, .b = 90, .a = 255 };
    pub const START_MARKER_COLOR: dvui.Color = .{ .r = 100, .g = 220, .b = 120, .a = 255 };
    pub const BLACK_KEY_COLOR: dvui.Color = .{ .r = 36, .g = 36, .b = 42, .a = 255 };
    pub const WHITE_KEY_COLOR: dvui.Color = .{ .r = 50, .g = 50, .b = 58, .a = 255 };
    pub const SEPARATOR_COLOR: dvui.Color = .{ .r = 0x7e, .g = 0xaa, .b = 0xb1, .a = 255 };
    pub const TEXT_COLOR: dvui.Color = .white;
    pub const MUTED_TEXT_COLOR: dvui.Color = .{ .r = 150, .g = 150, .b = 160, .a = 255 };

    // Piano roll grid
    pub const OCTAVE_LINE_COLOR: dvui.Color = .{ .r = 95, .g = 95, .b = 110, .a = 255 };
    pub const MEASURE_LINE_COLOR: dvui.Color = .{ .r = 140, .g = 140, .b = 145, .a = 255 };
    pub const BEAT_LINE_COLOR: dvui.Color = .{ .r = 90, .g = 90, .b = 105, .a = 255 };
    pub const STEP_LINE_COLOR: dvui.Color = .{ .r = 62, .g = 62, .b = 72, .a = 255 };

    // Track arranger
    pub const TRACK_BG_EVEN_COLOR: dvui.Color = .{ .r = 36, .g = 36, .b = 42, .a = 255 };
    pub const TRACK_BG_ODD_COLOR: dvui.Color = .{ .r = 50, .g = 50, .b = 58, .a = 255 };
    pub const MUTE_ACTIVE_COLOR:       dvui.Color = .{ .r = 230, .g = 150, .b = 50,  .a = 255 };
    pub const SOLO_ACTIVE_COLOR:       dvui.Color = .{ .r = 230, .g = 210, .b = 60,  .a = 255 };
    pub const CLIP_BG_COLOR: dvui.Color = .{ .r = 15, .g = 15, .b = 15, .a = 160 };

    pub const DEFAULT_CLIP_COLOR: dvui.Color = .{ .r = 110, .g = 190, .b = 255, .a = 255 };
};

pub const ClipStyle = struct {
    color: dvui.Color = DAWColors.DEFAULT_CLIP_COLOR,
};

pub fn randomColor(io: std.Io) dvui.Color {
    var prng: std.Random.DefaultPrng = .init(blk: {
        var buf: [8]u8 = undefined;
        io.random(&buf);
        const seed = std.mem.readInt(u64, &buf, .big);

        break :blk seed;
    });
    const rand = prng.random();

    return .{ .r = rand.int(u8), .g = rand.int(u8), .b = rand.int(u8) };
}
