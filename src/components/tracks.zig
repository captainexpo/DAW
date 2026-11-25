const std = @import("std");
const dvui = @import("dvui");
const data = @import("../data.zig");
const ClipHandle = data.ClipHandle;
const griddrag = @import("../griddrag.zig");
const drawing = @import("../drawing.zig");

pub const TrackArrange = struct {
    project: *data.Project,

    track_arrange_order: std.ArrayList(data.TrackId) = undefined,

    drag: griddrag.GridDrag(ClipHandle) = .{},

    allocator: std.mem.Allocator = undefined,

    scroll_info: dvui.ScrollInfo = .{ .horizontal = .auto, .vertical = .auto },


    track_h_start: f32 = 100,
    measure_w_start: f32 = 50,

    zoom: struct {w: f32, h: f32} = .{ .w = 1, .h = 1},

    measures: u32 = 100,

    selected_clip: ?*data.MidiClip = null,

    // Row (index into track_arrange_order) of the track header being dragged
    header_drag: ?usize = null,

    pub fn init(project: *data.Project, allocator: std.mem.Allocator) TrackArrange {
        var order = std.ArrayList(data.TrackId).empty;
        var iter = project.track_map.keyIterator();
        while (iter.next()) |key| {
            order.append(allocator, key.*) catch break;
        }
        return TrackArrange{
            .project = project,
            .allocator = allocator,
            .track_arrange_order = order,
        };
    }

    pub fn deinit(self: *TrackArrange) void {
        _ = self;
    }

    pub inline fn visualWidth(self: *TrackArrange) f32 {
        return @as(f32, @floatFromInt(self.measures)) * self.measure_w();
    }

    pub inline fn visualHeight(self: *TrackArrange) f32 {
        return @as(f32, @floatFromInt(self.project.track_map.count())) * self.track_h();
    }

    pub inline fn track_h(self: TrackArrange) f32 { return self.track_h_start * self.zoom.h; }
    pub inline fn measure_w(self: TrackArrange) f32 { return self.measure_w_start * self.zoom.w; }

    pub fn trackArranger(self: *TrackArrange) void {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .vertical });
        defer row.deinit();

        var keys_rs: dvui.RectScale = undefined;
        {
            var left = dvui.box(@src(), .{}, .{
                .expand = .vertical,
                .background = true,
                .border = .all(1),
                .min_size_content = .{ .w = 100 },
            });
            defer left.deinit();
            keys_rs = left.data().contentRectScale();
            self.handleHeaderInput(left.data(), keys_rs);
        }

        {
            var scroll = dvui.scrollArea(@src(), .{ .scroll_info = &self.scroll_info }, .{ .expand = .both });
            defer scroll.deinit();

            var grid = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .min_size_content = .{ .w = self.visualWidth(), .h = self.visualHeight() },
                .expand = .both,
            });

            defer grid.deinit();

            const rs = grid.data().contentRectScale();
            self.handleInput(grid.data(), rs);
            self.draw(grid, rs);
        }

        self.drawHeaders(keys_rs);
    }

    // Header row under a y coordinate local to the header panel (accounts for vertical scroll)
    fn headerRowAt(self: *TrackArrange, y: f32) ?usize {
        const content_y = y + self.scroll_info.viewport.y;
        if (content_y < 0) return null;
        const row: usize = @intFromFloat(@floor(content_y / self.track_h()));
        if (row >= self.track_arrange_order.items.len) return null;
        return row;
    }

    fn handleHeaderInput(self: *TrackArrange, wd: *dvui.WidgetData, rs: dvui.RectScale) void {
        for (dvui.events()) |*e| {
            if (!dvui.eventMatchSimple(e, wd)) continue;
            switch (e.evt) {
                .mouse => |me| {
                    const mp = rs.pointFromPhysical(me.p);
                    switch (me.action) {
                        .press => if (me.button.pointer()) {
                            e.handle(@src(), wd);
                            self.header_drag = self.headerRowAt(mp.y) orelse continue;
                            dvui.captureMouse(wd, e.num);
                        },
                        .release => if (me.button.pointer() and self.header_drag != null) {
                            e.handle(@src(), wd);
                            dvui.captureMouse(null, e.num);
                            self.header_drag = null;
                        },
                        .motion => if (self.header_drag) |from| {
                            e.handle(@src(), wd);
                            const items = self.track_arrange_order.items;
                            const content_y = mp.y + self.scroll_info.viewport.y;
                            const to: usize = if (content_y <= 0)
                                0
                            else
                                @min(items.len - 1, @as(usize, @intFromFloat(@floor(content_y / self.track_h()))));
                            if (to == from) continue;

                            // Shift the rows in between and drop the dragged track at `to`
                            const moved = items[from];
                            if (to < from) {
                                std.mem.copyBackwards(data.TrackId, items[to + 1 .. from + 1], items[to..from]);
                            } else {
                                std.mem.copyForwards(data.TrackId, items[from..to], items[from + 1 .. to + 1]);
                            }
                            items[to] = moved;
                            self.header_drag = to;
                        },
                        else => {},
                    }
                },
                else => {},
            }
        }

        if (self.header_drag != null) dvui.cursorSet(.arrow_n_s);
    }

    fn drawHeaders(self: *TrackArrange, rs: dvui.RectScale) void {
        const prev_clip = dvui.clip(rs.r);
        defer dvui.clipSet(prev_clip);

        const scroll_y = self.scroll_info.viewport.y;
        const font = dvui.themeGet().font_body;
        const w = rs.r.w / rs.s;

        for (self.track_arrange_order.items, 0..) |track, row| {
            const y = @as(f32, @floatFromInt(row)) * self.track_h() - scroll_y;
            const dragging = self.header_drag == row;
            const bg: dvui.Color = if (dragging)
                drawing.DAWColors.TRACK_HEADER_DRAG_COLOR
            else if (row % 2 == 0)
                drawing.DAWColors.TRACK_BG_EVEN_COLOR
            else
                drawing.DAWColors.TRACK_BG_ODD_COLOR;
            drawing.fillRect(rs, 0, y, w, self.track_h(), bg);
            drawing.fillRect(rs, 0, y + self.track_h() - 1, w, 1, drawing.DAWColors.WHITE_KEY_COLOR);

            var buf: [32]u8 = undefined;
            const label = std.fmt.bufPrint(&buf, "Track {}", .{track}) catch "Track";
            const label_rs = dvui.RectScale{
                .r = rs.rectToPhysical(.{ .x = 6, .y = y + 4, .w = w - 8, .h = font.size + 4 }),
                .s = rs.s,
            };
            drawing.drawText(label_rs, label, font, drawing.DAWColors.TEXT_COLOR);
        }
    }

    pub fn setSelected(self: *TrackArrange, clip: *data.MidiClip) void {
        self.selected_clip = clip;
    }

    //   fn itemAt(ctx, row: u32, col: u32) ?Handle
    //   fn getSpan(ctx, h: Handle) Span
    //   fn setSpan(ctx, h: Handle, span: Span) Handle  // returns h's new handle (e.g. if it moved rows/lists)
    //   fn createAt(ctx, row: u32, col: u32, len: u32) ?Handle
    //   fn remove(ctx, h: Handle) void

    fn clipAt(self: *TrackArrange, track: data.TrackId, measure: u32) ?ClipHandle {
        const trackobj = self.project.track_map.get(track) orelse return null;
        for (trackobj.clips.items, 0..) |*n, i| {
            if (measure >= n.start and measure < n.end()) return .{ .track = track, .clip = @intCast(i) };
        }
        return null;
    }

    pub fn getTrackPosition(self: *TrackArrange, track: data.TrackId) ?u32 {
        for (self.track_arrange_order.items, 0..) |t, i| {
            if (t == track) return @intCast(i);
        }
        return null;
    }

    pub fn getClipFromRef(self: *TrackArrange, ref: ClipHandle) data.MidiClipInstance {
        return self.project.track_map.get(ref.track).?.clips.items[ref.clip];
    }

    pub fn itemAt(self: *TrackArrange, row: u32, col: u32) ?ClipHandle {
        if (row >= self.track_arrange_order.items.len) return null;
        return self.clipAt(self.track_arrange_order.items[row], col);
    }

    pub fn getSpan(self: *TrackArrange, i: ClipHandle) griddrag.Span {
        const clip = self.getClipFromRef(i);
        return .{ .row = self.getTrackPosition(i.track) orelse 0, .start = clip.start, .len = clip.duration };
    }

    pub fn setSpan(self: *TrackArrange, i: ClipHandle, span: griddrag.Span) ClipHandle {
        const c = self.project.track_map.get(i.track).?.clips.items[i.clip];
        const newTrack = self.track_arrange_order.items[span.row];

        if (c.start == span.start and c.duration == span.len and newTrack == i.track) return i;

        const clip_id = c.parent.id;
        const res = self.project.perform(.{ .clip_move = .{
            .clip = clip_id,
            .track = i.track,
            .from = .{ .track = i.track, .clip = clip_id, .start = c.start, .duration = c.duration },
            .to = .{ .track = newTrack, .clip = clip_id, .start = span.start, .duration = span.len },
        } }, self.allocator) orelse return i;

        return res.clip_move orelse i;
    }

    pub fn handleScroll(self: *TrackArrange, amount: f32, scrollType: griddrag.ScrollKind) void {
        const notches = amount / dvui.scroll_speed;
        const factor = std.math.pow(f32, 1.1, notches);
        switch (scrollType) {
            .horizontal => {
                self.zoom.w *= factor;
            },
            .vertical => {
                self.zoom.h *= factor;
            }
        }
    }

    pub fn createAt(self: *TrackArrange, row: u32, col: u32, len: u32) ?ClipHandle {
        if (self.selected_clip == null) return null;

        return self.addInstance(self.track_arrange_order.items[row], .{ .duration = len, .start = col, .parent = self.selected_clip.? });
    }

    fn addInstance(self: *TrackArrange, track: data.TrackId, instance: data.MidiClipInstance) ?ClipHandle {
        // const handle = track.addClipInstance(self.allocator, instance) catch return null;
        const res = self.project.perform(.{ .clip_place = .{
            .clip = instance.parent.id,
            .track = track,
            .start = instance.start,
            .duration = instance.duration,
        } }, self.allocator);

        return res.?.clip_place;
    }

    fn removeClip(self: *TrackArrange, i: ClipHandle) void {
        // _ = i.track.clips.swapRemove(i.clip);
        const c = self.project.track_map.get(i.track).?.clips.items[i.clip];
        _ = self.project.perform(.{ .clip_delete = .{
            .clip = c.parent.id,
            .track = i.track,
            .start = c.start,
            .duration = c.duration,
        } }, self.allocator);

        // TODO: optimize this so that it only checks the currently added note
        // self.recalculateSteps();
    }

    pub fn remove(self: *TrackArrange, i: ClipHandle) void {
        self.removeClip(i);
    }

    fn handleInput(self: *TrackArrange, wd: *dvui.WidgetData, rs: dvui.RectScale) void {
        const grid: griddrag.Grid = .{
            .cell_w = self.measure_w(),
            .cell_h = self.track_h(),
            .cols = self.measures,
            .rows = @truncate(self.project.track_map.count()),
        };
        self.drag.handleInput(self, grid, wd, rs);
    }

    fn draw(self: *TrackArrange, grid: *dvui.BoxWidget, rs: dvui.RectScale) void {
        // TODO: Have this not completely override the cursor. Make it more modular/extensible or whatever
        if (self.drag.kind == .Resize) {
            dvui.cursorSet(.arrow_w_e);
        } else if (self.drag.kind == .Move) {
            dvui.cursorSet(.arrow_all);
        } else {
            dvui.cursorSet(.arrow);
        }

        const H = self.visualHeight();
        const W = self.visualWidth();

        // Track backgrounds
        for (self.track_arrange_order.items, 0..) |track, row| {
            _ = track;
            const y = @as(f32, @floatFromInt(row)) * self.track_h();
            const bg: dvui.Color = if (row % 2 == 0)
                drawing.DAWColors.TRACK_BG_EVEN_COLOR
            else
                drawing.DAWColors.TRACK_BG_ODD_COLOR;
            drawing.fillRect(rs, 0, y, W, self.track_h(), bg);
            drawing.fillRect(rs, 0, y, W, 1, drawing.DAWColors.WHITE_KEY_COLOR);
            drawing.fillRect(rs, 0, y + self.track_h(), W, 1, drawing.DAWColors.WHITE_KEY_COLOR);
        }

        // Measure lines
        for (0..self.measures + 1) |measure| {
            const x = @as(f32, @floatFromInt(measure)) * self.measure_w();
            drawing.fillRect(rs, x, 0, 1, H, drawing.DAWColors.SEPARATOR_COLOR);
        }

        // Clips
        for (self.track_arrange_order.items, 0..) |track, i| {
            const trackobj = self.project.track_map.get(track).?;
            for (trackobj.clips.items) |*clip| {
                const x = @as(f32, @floatFromInt(clip.start)) * self.measure_w();
                const y = @as(f32, @floatFromInt(i)) * self.track_h();
                const w = @as(f32, @floatFromInt(clip.duration)) * self.measure_w();

                self.drawClip(rs, trackobj, clip, i, x + 1, y + 1, w - 2, self.track_h() - 2);
            }
        }

        // Playhead
        drawing.fillRect(rs, @as(f32, @floatFromInt(self.project.playhead_pos)) / @as(f32, @floatFromInt(self.project.time_signature.stepsPerMeasure(self.project.steps_per_quarter))) * self.measure_w(), 0, 2, H, drawing.DAWColors.PLAYHEAD_COLOR);

        _ = grid;
    }

    const CLIP_BORDER_WIDTH: f32 = 3;

    fn drawClip(self: *TrackArrange, rs: dvui.RectScale, track: *data.Track, clip: *data.MidiClipInstance, idx: usize, x: f32, y: f32, w: f32, h: f32) void {
        _ = track;
        _ = idx;

        // Background
        const content_rect: dvui.Rect = .{ .x = x, .y = y, .w = w, .h = h };
        drawing.fillRectStruct(rs, content_rect, drawing.DAWColors.CLIP_BG_COLOR);

        var highest_pitch: u7 = 0;
        var lowest_pitch: u7 = 127;

        for (clip.parent.notes.items) |note| {
            highest_pitch = @max(note.pitch, highest_pitch);
            lowest_pitch = @min(note.pitch, lowest_pitch);
        }

        if (highest_pitch == 0) highest_pitch = 127;
        if (lowest_pitch == 127) lowest_pitch = 0;

        if (highest_pitch - lowest_pitch < 10) {
            const ov = @addWithOverflow(highest_pitch, 20);
            if (ov[1] == 1) {
                highest_pitch = 127;
                lowest_pitch = lowest_pitch - 10;
            } else {
                highest_pitch = ov[0];
            }
        }
        highest_pitch +|= 5;

        const pitch_range = highest_pitch - lowest_pitch;

        const steps_per_measure: f32 = @floatFromInt(self.project.time_signature.stepsPerMeasure(self.project.steps_per_quarter));

        // Draw note preview
        for (clip.parent.notes.items, 0..) |note, i| {
            _ = i;
            const local_x = @as(f32, @floatFromInt(note.start)) / steps_per_measure * self.measure_w();
            if (local_x >= content_rect.w) break; // sorted, so the rest are past the edge too
            var notew = @as(f32, @floatFromInt(note.duration)) / steps_per_measure * self.measure_w();
            notew = @min(notew, content_rect.w - local_x);
            const noteh = content_rect.h / pitch_range;
            const notey = y + (1 - @as(f32, @floatFromInt(note.pitch - lowest_pitch)) / pitch_range) * content_rect.h - noteh;

            drawing.fillRect(rs, x + local_x, notey, notew, noteh, drawing.DAWColors.NOTE_COLOR);
        }
    }
};
