const dvui = @import("dvui");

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
    pub const NOTE_COLOR:      dvui.Color = .{ .r = 110, .g = 190, .b = 255, .a = 255 };
    pub const PLAYHEAD_COLOR:  dvui.Color = .{ .r = 255, .g = 90,  .b = 90,  .a = 255 };
    pub const BLACK_KEY_COLOR: dvui.Color = .{ .r = 36,  .g = 36,  .b = 42,  .a = 255 };
    pub const WHITE_KEY_COLOR: dvui.Color = .{ .r = 50,  .g = 50,  .b = 58,  .a = 255 };
    // c = .{ .r = 140, .g = 140, .b = 145, .a = 255 };
    // c = .{ .r = 90, .g = 90, .b = 105, .a = 255 };
    // c = .{ .r = 62, .g = 62, .b = 72, .a = 255 };
};

