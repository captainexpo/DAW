const std = @import("std");
const dvui = @import("dvui");
const data = @import("../data.zig");
const griddrag = @import("../griddrag.zig");
const drawing = @import("../drawing.zig");

pub fn noteName(pitch: u8) []const u8 {
    return switch (pitch % 12) {
        0 => "C",
        1 => "C#",
        2 => "D",
        3 => "D#",
        4 => "E",
        5 => "F",
        6 => "F#",
        7 => "G",
        8 => "G#",
        9 => "A",
        10 => "A#",
        11 => "B",
        else => unreachable,
    };
}

fn noteLessThan(_: void, a: data.Note, b: data.Note) bool {
    return a.start < b.start;
}

pub const PianoRoll = struct {
    const top_pitch: u7 = 127; // B5 (MIDI), bottom row is C3 = 48
    const bottom_pitch: u7 = 0;

    cell_start_w: f32 = 20,
    cell_start_h: f32 = 14,

    // cell_w: f32 = 20,
    // cell_h: f32 = 14,

    zoom: struct { w: f32, h: f32 } = .{ .w = 2, .h = 2},


    positions_per_quarter: u32 = 4,
    beats: u32 = 16,
    rows: u32 = @as(u32, top_pitch) - bottom_pitch + 1, // full MIDI range
    min_beats: u32 = 16,

    midi_track: *data.MidiClip,
    project: *data.Project,

    drag: griddrag.GridDrag(usize) = .{},

    allocator: std.mem.Allocator = undefined,

    scroll_info: dvui.ScrollInfo = .{ .horizontal = .auto, .vertical = .auto },

    pub fn init(project: *data.Project, track: *data.MidiClip, allocator: std.mem.Allocator) PianoRoll {
        return PianoRoll{
            .project = project,
            .midi_track = track,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *PianoRoll) void {
        _ = self;
    }

    fn isBlackKey(_: *PianoRoll, p: u8) bool {
        return switch (p % 12) {
            1, 3, 6, 8, 10 => true,
            else => false,
        };
    }

    pub inline fn cell_w(self: PianoRoll) f32 { return self.cell_start_w * self.zoom.w; }
    pub inline fn cell_h(self: PianoRoll) f32 { return self.cell_start_h * self.zoom.h; }

    fn noteAt(self: *PianoRoll, pitch: u8, step: u32) ?usize {
        for (self.midi_track.notes.items[0..self.midi_track.notes.items.len], 0..) |n, i| {
            if (n.pitch == pitch and step >= self.stepsToPositions(n.start) and step < self.stepsToPositions(n.end())) return i;
        }
        return null;
    }

    fn removeNote(self: *PianoRoll, i: usize) void {
        _ = self.project.perform(.{ .note_delete = .{ .clip = self.midi_track.id, .note = self.midi_track.notes.items[i] } }, self.allocator);

        // TODO: optimize this so that it only checks the currently added note
        self.recalculateBeats();
    }

    fn addNote(self: *PianoRoll, note: data.Note) ?usize {
        const res = self.project.perform(.{ .note_place = .{
            .clip = self.midi_track.id,
            .note = note,
        } }, self.allocator) orelse return null;
        self.project.dbgPrintHistory();
        // TODO: optimize this so that it only checks the currently added note
        self.recalculateBeats();

        return res.note_place;
    }

    fn moveNote(self: *PianoRoll, i: usize, new: data.Note) ?usize {
        if (std.meta.eql(self.midi_track.notes.items[i], new)) return i;

        const res = self.project.perform(.{ .note_move = .{
            .clip = self.midi_track.id,
            .from = self.midi_track.notes.items[i],
            .to = new,
        } }, self.allocator) orelse return null;
        self.project.dbgPrintHistory();
        // TODO: optimize this so that it only checks the currently added note
        self.recalculateBeats();
        return res.note_move;
    }

    pub inline fn visualWidth(self: *PianoRoll) f32 {
        return @as(f32, @floatFromInt(self.beats * self.positions_per_quarter)) * self.cell_w();
    }
    pub inline fn visualHeight(self: *PianoRoll) f32 {
        return @as(f32, @floatFromInt(self.rows)) * self.cell_h();
    }

    pub fn recalculateBeats(self: *PianoRoll) void {
        var longest: u32 = 0;
        for (self.midi_track.notes.items) |*note| {
            const e = note.end() / self.project.steps_per_quarter;
            if (e > longest) longest = e;
        }
        self.beats = @max(self.min_beats, longest + 4);
    }

    pub fn pianoRoll(self: *PianoRoll) void {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .vertical });
        defer row.deinit();

        var keys_rs: dvui.RectScale = undefined;
        {
            var left = dvui.box(@src(), .{}, .{
                .expand = .vertical,
                .background = true,
                .border = .all(1),
                .min_size_content = .{ .w = 40 },
            });
            defer left.deinit();
            keys_rs = left.data().contentRectScale();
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

        self.drawNoteNames(keys_rs);
    }

    fn rowToPitch(self: *PianoRoll, row: u32) u7 {
        _ = self;
        return top_pitch - @as(u7, @intCast(row));
    }

    pub fn itemAt(self: *PianoRoll, row: u32, col: u32) ?usize {
        return self.noteAt(self.rowToPitch(row), col);
    }

    pub fn getSpan(self: *PianoRoll, i: usize) griddrag.Span {
        const note = &self.midi_track.notes.items[i];
        return .{ .row = top_pitch - note.pitch, .start = self.stepsToPositions(note.start), .len = self.stepsToPositions(note.duration) };
    }


    pub fn handleScroll(self: *PianoRoll, amount: f32, scrollType: griddrag.ScrollKind) void {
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

    pub fn positionsToSteps(self: *PianoRoll, positions: u32) u32 {
        return positions * self.project.steps_per_quarter / self.positions_per_quarter;
    }

    pub fn stepsToPositions(self: *PianoRoll, steps: u32) u32 {
        return steps * self.positions_per_quarter / self.project.steps_per_quarter;
    }

    pub fn setSpan(self: *PianoRoll, i: usize, span: griddrag.Span) usize {
        // var note = self.midi_track.notes.orderedRemove(i);

        const newNote: data.Note = .{
            .pitch = self.rowToPitch(span.row),
            .start = self.positionsToSteps(span.start),
            .duration = self.positionsToSteps(span.len),
            .velocity = self.midi_track.notes.items[i].velocity,
        };
        // self.recalculateBeats();
        return self.moveNote(i, newNote).?;
    }

    pub fn createAt(self: *PianoRoll, row: u32, col: u32, len: u32) ?usize {
        return self.addNote(.{
            .pitch = self.rowToPitch(row),
            .start = self.positionsToSteps(col),
            .duration = self.positionsToSteps(len),
            .velocity = 1,
        });
    }

    pub fn remove(self: *PianoRoll, i: usize) void {
        self.removeNote(i);
    }

    fn handleInput(self: *PianoRoll, wd: *dvui.WidgetData, rs: dvui.RectScale) void {
        const grid: griddrag.Grid = .{
            .cell_w = self.cell_w(),
            .cell_h = self.cell_h(),
            .cols = self.beats * self.positions_per_quarter,
            .rows = self.rows,
        };
        self.drag.handleInput(self, grid, wd, rs);
    }

    fn draw(self: *PianoRoll, grid: *dvui.BoxWidget, rs: dvui.RectScale) void {
        // TODO: Have this not completely override the cursor. Make it more modular/extensible or whatever
        if (self.drag.kind == .Resize) {
            dvui.cursorSet(.arrow_w_e);
        } else if (self.drag.kind == .Move) {
            dvui.cursorSet(.arrow_all);
        } else {
            dvui.cursorSet(.arrow);
        }

        const W = self.visualWidth();
        const H = self.visualHeight();

        // Row backgrounds: darker for black keys, a line under each C
        for (0..self.rows) |r| {
            const pitch = top_pitch - @as(u8, @intCast(r));
            const y = @as(f32, @floatFromInt(r)) * self.cell_h();
            const bg: dvui.Color = if (self.isBlackKey(pitch)) drawing.DAWColors.BLACK_KEY_COLOR else drawing.DAWColors.WHITE_KEY_COLOR;

            drawing.fillRect(rs, 0, y, W, self.cell_h(), bg);
            if (pitch % 12 == 0) drawing.fillRect(rs, 0, y + self.cell_h() - 1, W, 1, drawing.DAWColors.OCTAVE_LINE_COLOR);
        }

        // Vertical grid lines: bright on beats, faint on 16ths
        // Brighter on measures
        const steps_per_measure = self.project.time_signature.stepsPerMeasure(self.project.steps_per_quarter);
        const steps_per_beat = self.project.time_signature.stepsPerBeat(self.project.steps_per_quarter);

        for (0..self.beats * self.positions_per_quarter + 1) |s| {
            const x = @as(f32, @floatFromInt(s)) * self.cell_w();
            const step = self.positionsToSteps(@intCast(s));
            var c: dvui.Color = undefined;
            if (step % steps_per_measure == 0) {
                c = drawing.DAWColors.MEASURE_LINE_COLOR;
            } else if (step % steps_per_beat == 0) {
                c = drawing.DAWColors.BEAT_LINE_COLOR;
            } else {
                c = drawing.DAWColors.STEP_LINE_COLOR;
            }
            drawing.fillRect(rs, x, 0, 1, H, c);
        }

        // Notes
        for (self.midi_track.notes.items[0..self.midi_track.notes.items.len]) |n| {
            const x = @as(f32, @floatFromInt(self.stepsToPositions(n.start))) * self.cell_w();
            const y = @as(f32, @floatFromInt(top_pitch - n.pitch)) * self.cell_h();
            const w = @as(f32, @floatFromInt(self.stepsToPositions(n.duration))) * self.cell_w();
            drawing.fillRect(rs, x + 1, y + 1, w - 2, self.cell_h() - 2, self.midi_track.style.color);
        }

        // HACK: slow as shit, but optimize later

        var clip_origin: i64 = 0; // timeline step where the clip's contents begin
        var do_draw_playhead = false;
        var trackiter = self.project.track_map.iterator();
        for1: while (trackiter.next()) |val| {
            const track = val.value_ptr.*;
            for (track.clips.items) |clip| {
                if (clip.parent == self.midi_track and clip.start * steps_per_measure <= self.project.playhead_pos) {
                    do_draw_playhead = true;
                    clip_origin = (@as(i64, clip.start) - clip.offset) * steps_per_measure;
                    break :for1;
                }
            }
        }

        // Playhead
        if (do_draw_playhead)
            drawing.fillRect(rs, @as(f32, @floatFromInt(@max(0, @as(i64, self.project.playhead_pos) - clip_origin))) / @as(f32, @floatFromInt(self.project.steps_per_quarter)) * @as(f32, @floatFromInt(self.positions_per_quarter)) * self.cell_w(), 0, 2, H, drawing.DAWColors.PLAYHEAD_COLOR);
        _ = grid;
    }

    fn drawNoteNames(self: *PianoRoll, rs: dvui.RectScale) void {
        const prev_clip = dvui.clip(rs.r);
        defer dvui.clipSet(prev_clip);

        const scroll_y = self.scroll_info.viewport.y;
        const font = dvui.themeGet().font_mono;

        for (0..self.rows) |r| {
            const pitch = top_pitch - @as(u8, @intCast(r));
            if (self.cell_h() <= font.size * 2 and pitch % 12 != 0) {
                continue;
            }
            const y = @as(f32, @floatFromInt(r)) * self.cell_h() - scroll_y;

            const name_rs = dvui.RectScale{
                .r = rs.rectToPhysical(.{ .x = 2, .y = y + self.cell_h() / 2 - font.size / 2, .w = 30, .h = self.cell_h() }),
                .s = rs.s,
            };
            var text_buf: [32]u8 = undefined;
            const written = std.fmt.bufPrint(&text_buf, "{s}{}", .{ noteName(pitch), @divFloor(pitch, 12) }) catch blk: {
                @memcpy(text_buf[0..5], "error");
                break :blk &text_buf;
            };
            drawing.drawText(name_rs, written, font, drawing.DAWColors.TEXT_COLOR);
        }
    }
};
