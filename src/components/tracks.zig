const std = @import("std");
const dvui = @import("dvui");
const data = @import("../data.zig");
const ClipHandle = data.ClipHandle;
const griddrag = @import("../griddrag.zig");
const drawing = @import("../drawing.zig");
const registry = @import("../instruments/registry.zig");

pub const InstrumentRequest = struct {
    track: data.TrackId,
    kind: []const u8,
};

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

    instrument_request: ?InstrumentRequest = null,

    // Handled by the app, which has to stop the audio thread first
    remove_request: ?data.TrackId = null,

    // Scroll state of the header column
    header_scroll_info: dvui.ScrollInfo = .{ .horizontal = .none, .vertical = .auto },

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
        var ruler_wd: dvui.WidgetData = undefined;
        {
            var top = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
            defer top.deinit();

            {
                var bar = dvui.box(@src(), .{ .dir = .horizontal }, .{ .min_size_content = .{ .w = 150 }, .padding = .{ .y = 4, .h = 4 } });
                defer bar.deinit();

                dvui.label(@src(), "Tracks", .{}, .{ .font = dvui.Font.theme(.heading), .gravity_y = 0.5, .padding = .{ .x = 4 } });
                if (dvui.buttonIcon(@src(), "Add Track", dvui.entypo.plus, .{}, .{}, .{ .gravity_x = 1, .gravity_y = 0.5 })) {
                    self.addTrack() catch |err| {
                        dvui.log.err("Failed to add track: {}", .{err});
                        dvui.toast(@src(), .{ .message = "Failed to add track" });
                    };
                }
            }

            // Drawn below, once the grid it lines up with is laid out
            var ruler = dvui.box(@src(), .{}, .{ .expand = .both });
            ruler_wd = ruler.data().*;
            ruler.deinit();
        }

        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .vertical });
        defer row.deinit();

        self.trackHeaders();

        var grid_rs: dvui.RectScale = undefined;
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
            grid_rs = rs;
        }

        self.startRuler(&ruler_wd, grid_rs);
    }

    fn startRuler(self: *TrackArrange, wd: *dvui.WidgetData, grid_rs: dvui.RectScale) void {
        const area = wd.contentRectScale();
        const rs: dvui.RectScale = .{
            .r = .{ .x = grid_rs.r.x, .y = area.r.y, .w = grid_rs.r.w, .h = area.r.h },
            .s = area.s,
        };

        for (dvui.events()) |*e| {
            if (!dvui.eventMatchSimple(e, wd)) continue;
            const me = switch (e.evt) {
                .mouse => |me| me,
                else => continue,
            };
            switch (me.action) {
                .press => if (me.button.pointer()) {
                    e.handle(@src(), wd);
                    dvui.captureMouse(wd, e.num);
                    self.setStart(rs.pointFromPhysical(me.p).x);
                },
                .motion => if (dvui.captured(wd.id)) {
                    e.handle(@src(), wd);
                    self.setStart(rs.pointFromPhysical(me.p).x);
                },
                .release => if (me.button.pointer() and dvui.captured(wd.id)) {
                    e.handle(@src(), wd);
                    dvui.captureMouse(null, e.num);
                },
                else => {},
            }
        }

        const prev_clip = dvui.clip(area.r);
        defer dvui.clipSet(prev_clip);

        const h = area.r.h / area.s;
        const font = dvui.Font.theme(.body).larger(-2);
        drawing.fillRect(rs, 0, 0, self.visualWidth(), h, drawing.DAWColors.TRACK_BG_EVEN_COLOR);

        // Number every 1, 2, 4, 8... measures, whatever leaves room for the text
        var label_every: u32 = 1;
        while (@as(f32, @floatFromInt(label_every)) * self.measure_w() < 32 and label_every < self.measures) label_every *= 2;

        for (0..self.measures) |m| {
            const x = @as(f32, @floatFromInt(m)) * self.measure_w();
            const labelled = m % label_every == 0;
            const tick_h: f32 = if (labelled) h / 2 else h / 4;
            drawing.fillRect(rs, x, h - tick_h, 1, tick_h, drawing.DAWColors.MEASURE_LINE_COLOR);
            if (labelled) {
                var buf: [16]u8 = undefined;
                const text = std.fmt.bufPrint(&buf, "{d}", .{m + 1}) catch continue;
                drawing.drawText(.{
                    .r = rs.rectToPhysical(.{ .x = x + 4, .y = 2, .w = self.measure_w(), .h = h }),
                    .s = rs.s,
                }, text, font, drawing.DAWColors.MUTED_TEXT_COLOR);
            }
        }

        // Start marker
        const start_x = @as(f32, @floatFromInt(self.project.start_measure)) * self.measure_w();
        drawing.fillRect(rs, start_x, 0, 2, h, drawing.DAWColors.START_MARKER_COLOR);
        drawing.fillRect(rs, start_x, h - 12, 10, 8, drawing.DAWColors.START_MARKER_COLOR);
    }

    fn setStart(self: *TrackArrange, x: f32) void {
        const last: f32 = @floatFromInt(self.measures - 1);
        self.project.start_measure = @intFromFloat(std.math.clamp(@round(x / self.measure_w()), 0, last));
        dvui.refresh(null, @src(), null);
    }

    fn addTrack(self: *TrackArrange) !void {
        try self.track_arrange_order.ensureUnusedCapacity(self.allocator, 1);
        const order = self.track_arrange_order.items;
        const id = if (order.len > 0)
            try self.project.addTrackLike(self.allocator, self.project.track_map.get(order[order.len - 1]).?.instrument_id)
        else blk: {
            const inst = try registry.create(self.allocator, registry.entries[0].kind, @floatFromInt(self.project.SR));
            const inst_id = self.project.addInstrument(self.allocator, inst) catch |err| {
                inst.deinit(self.allocator);
                return err;
            };
            const track = try data.Track.init(self.allocator, inst_id);
            errdefer track.deinit(self.allocator);
            break :blk try self.project.addTrack(self.allocator, track);
        };
        self.track_arrange_order.appendAssumeCapacity(id);
    }

    pub fn removeTrack(self: *TrackArrange, track: data.TrackId) void {
        const pos = self.getTrackPosition(track) orelse return;
        _ = self.track_arrange_order.orderedRemove(pos);
        self.drag.kind = .None; // the dragged clip may have been on this track
        self.project.removeTrack(self.allocator, track);
    }

    fn trackHeaders(self: *TrackArrange) void {
        var scroll = dvui.scrollArea(@src(), .{
            .scroll_info = &self.header_scroll_info,
            .vertical_bar = .hide,
            .horizontal_bar = .hide,
            .frame_viewport = .{ .y = self.scroll_info.viewport.y },
        }, .{ .expand = .vertical, .min_size_content = .{ .w = 150 } });
        defer scroll.deinit();

        var removed_idx: ?usize = null;
        var insert_before_idx: ?usize = null;

        {
            var reorder = dvui.reorder(@src(), .{}, .{ .expand = .both });
            defer reorder.deinit();

            var vbox = dvui.box(@src(), .{}, .{ .expand = .both });
            defer vbox.deinit();

            const h = self.track_h();
            for (self.track_arrange_order.items, 0..) |track, i| {
                var r = reorder.reorderable(@src(), .{}, .{
                    .id_extra = i,
                    .expand = .horizontal,
                    .min_size_content = .{ .h = h },
                    .max_size_content = .{ .w = std.math.floatMax(f32), .h = h },
                    .margin = .{},
                    .padding = .{},
                    .border = .{},
                });
                defer r.deinit();

                if (r.removed()) {
                    removed_idx = i;
                } else if (r.insertBefore()) {
                    insert_before_idx = i;
                }

                const bg = if (i % 2 == 0) drawing.DAWColors.TRACK_BG_EVEN_COLOR else drawing.DAWColors.TRACK_BG_ODD_COLOR;
                var vbox_h = dvui.box(@src(), .{}, .{
                    .expand = .both,
                    .background = true,
                    .color_fill = .{ .color = bg },
                    .border = .{ .h = 1 },
                    .color_border = .{ .color = drawing.DAWColors.WHITE_KEY_COLOR },
                    .margin = .{},
                    .padding = .all(4),
                });
                defer vbox_h.deinit();

                const trackobj = self.project.track_map.get(track) orelse continue;

                // Name + drag handle
                {
                    var top = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
                    defer top.deinit();
                    dvui.label(@src(), "Track {}", .{track}, .{ .color_text = .{ .color = drawing.DAWColors.TEXT_COLOR }, .padding = .{}, .gravity_y = 0.5 });
                    _ = dvui.ReorderWidget.draggable(@src(), .{ .reorderable = r }, .{
                        .gravity_x = 1.0,
                        .gravity_y = 0.5,
                        .min_size_content = .all(14),
                    });
                    if (dvui.buttonIcon(@src(), "Remove Track", dvui.entypo.minus, .{ .draw_focus = false }, .{}, .{
                        .gravity_x = 1.0,
                        .gravity_y = 0.5,
                        .min_size_content = .all(12),
                        .padding = .all(1),
                        .margin = .{ .w = 4 },
                    })) {
                        self.remove_request = track;
                    }
                }

                // Instrument
                {
                    const current_kind = if (self.project.instrument_map.get(trackobj.instrument_id)) |inst| inst.kind else "";
                    const current_idx = registry.indexOf(current_kind);

                    var dd: dvui.DropdownWidget = undefined;
                    dd.init(@src(), .{
                        .selected_index = current_idx,
                        .label = if (current_idx) |ci| registry.entries[ci].label else "Unknown",
                    }, .{ .expand = .horizontal, .margin = .{ .y = 4 } });
                    if (dd.dropped()) {
                        for (registry.entries, 0..) |entry, ei| {
                            if (dd.addChoiceLabel(entry.label) and current_idx != ei) {
                                self.instrument_request = .{ .track = track, .kind = entry.kind };
                            }
                        }
                    }
                    dd.deinit();
                }

                // Mute / solo
                {
                    var btns = dvui.box(@src(), .{ .dir = .horizontal }, .{ .margin = .{ .y = 4 } });
                    defer btns.deinit();
                    mixToggle(@src(), "M", &trackobj.mix.mute, drawing.DAWColors.MUTE_ACTIVE_COLOR);
                    mixToggle(@src(), "S", &trackobj.mix.solo, drawing.DAWColors.SOLO_ACTIVE_COLOR);
                }

                // Volume fader + readout
                {
                    var vol = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .margin = .{ .y = 4 } });
                    defer vol.deinit();

                    var fraction = trackobj.volume;
                    if (dvui.slider(@src(), .{ .fraction = &fraction }, .{ .expand = .horizontal, .gravity_y = 0.5, .margin = .{}, .min_size_content = .{ .w = 50, .h = 10 } })) {
                        trackobj.setVolume(fraction);
                    }

                    var buf: [16]u8 = undefined;
                    const db_text = if (fraction <= 0)
                        "-inf"
                    else
                        std.fmt.bufPrint(&buf, "{d:.1}", .{data.Track.volumeDb(fraction)}) catch "?";
                    dvui.label(@src(), "{s}", .{db_text}, .{
                        .gravity_y = 0.5,
                        .padding = .{ .x = 4 },
                        .min_size_content = .{ .w = 32 },
                        .font = dvui.Font.theme(.body).larger(-2),
                        .color_text = .{ .color = drawing.DAWColors.MUTED_TEXT_COLOR },
                    });
                }

            }

            if (reorder.finalSlot()) insert_before_idx = self.track_arrange_order.items.len;
        }

        if (removed_idx) |ri| {
            if (insert_before_idx) |ibi| {
                dvui.ReorderWidget.reorderSlice(data.TrackId, self.track_arrange_order.items, ri, ibi);
            }
        }
    }

    /// Small toggle button for mute/solo; filled with `on_color` while active.
    fn mixToggle(src: std.builtin.SourceLocation, text: []const u8, flag: *std.atomic.Value(bool), on_color: dvui.Color) void {
        const on = flag.load(.monotonic);
        var opts: dvui.Options = .{
            .min_size_content = .{ .w = 14, .h = 14 },
            .padding = .{ .x = 4, .y = 2, .w = 4, .h = 2 },
            .margin = .{ .w = 4 },
        };
        if (on) {
            opts.color_fill = .{ .color = on_color };
            opts.color_text = .{ .color = .black };
        }
        if (dvui.button(src, text, .{ .draw_focus = false }, opts)) {
            flag.store(!on, .monotonic);
        }
    }

    pub fn setSelected(self: *TrackArrange, clip: *data.MidiClip) void {
        self.selected_clip = clip;
    }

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
        const new = c.withBounds(span.start, span.len);
        const res = self.project.perform(.{ .clip_move = .{
            .clip = clip_id,
            .track = i.track,
            .from = .{ .track = i.track, .clip = clip_id, .start = c.start, .duration = c.duration, .offset = c.offset },
            .to = .{ .track = newTrack, .clip = clip_id, .start = new.start, .duration = new.duration, .offset = new.offset },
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
            .offset = instance.offset,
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
            .offset = c.offset,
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

        // Start position
        drawing.fillRect(rs, @as(f32, @floatFromInt(self.project.start_measure)) * self.measure_w(), 0, 2, H, drawing.DAWColors.START_MARKER_COLOR);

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

        const steps_per_measure = self.project.time_signature.stepsPerMeasure(self.project.steps_per_quarter);
        const step_w = self.measure_w() / @as(f32, @floatFromInt(steps_per_measure));

        // Draw note preview
        for (clip.parent.notes.items) |note| {
            const range = clip.visibleRange(note, steps_per_measure) orelse continue;
            const local_x = @as(f32, @floatFromInt(range.start)) * step_w;
            if (local_x >= content_rect.w) continue;
            var notew = @as(f32, @floatFromInt(range.end - range.start)) * step_w;
            notew = @min(notew, content_rect.w - local_x);
            const noteh = content_rect.h / pitch_range;
            const notey = y + (1 - @as(f32, @floatFromInt(note.pitch - lowest_pitch)) / pitch_range) * content_rect.h - noteh;

            drawing.fillRect(rs, x + local_x, notey, notew, noteh, clip.parent.style.color);
        }

        drawing.fillRect(rs, x, y, 4, h, clip.parent.style.color);
        drawing.fillRect(rs, x+w-2, y, 4, h, clip.parent.style.color);
    }
};
