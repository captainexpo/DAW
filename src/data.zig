const std = @import("std");
const Instrument = @import("instrument.zig").Instrument;
const audio = @import("audio.zig");
const ClipStyle = @import("drawing.zig").ClipStyle;

// Project: tempo, sample rate, list of tracks
// Track: list of clips, effect chain, gain, pan, mute/solo, output routing
// Audio clip: reference to a sample buffer, timeline start, source offset, length, fades
// MIDI clip: list of note events at beat positions

// Pulses per quarter note
pub const PPQ: u32 = 960;

// Beats = ticks / PPQ

pub const MAX_START_MEASURE: u32 = 9999;

pub const ClipRef = usize;

pub const TimeSignature = struct {
    per_measure: u32 = 4, // numerator: notes per measure
    note: u32 = 4, // denominator: which note value gets counted (4 = quarter, 8 = eighth)

    // Steps in one denominator note
    pub fn stepsPerUnit(self: TimeSignature, steps_per_quarter: u32) u32 {
        return steps_per_quarter * 4 / self.note;
    }

    pub fn stepsPerMeasure(self: TimeSignature, steps_per_quarter: u32) u32 {
        return self.per_measure * self.stepsPerUnit(steps_per_quarter);
    }

    // Steps between beat lines. Compound meters (6/8, 9/8, 12/8) are felt
    // in dotted groups of three.
    pub fn stepsPerBeat(self: TimeSignature, steps_per_quarter: u32) u32 {
        const unit = self.stepsPerUnit(steps_per_quarter);
        return if (self.per_measure % 3 == 0 and self.per_measure > 3) unit * 3 else unit;
    }
};

pub const ClipId = u32;
pub const TrackId = u32;
pub const InstrumentId = u32;

pub const NoteEdit = struct { clip: ClipId, note: Note };
pub const ClipEdit = struct { track: TrackId, clip: ClipId, start: u32, duration: u32, offset: i32 };

pub const UIEvent = union(enum) {
    note_place: NoteEdit,
    note_delete: NoteEdit,
    note_move: struct { clip: ClipId, from: Note, to: Note },
    clip_place: ClipEdit,
    clip_delete: ClipEdit,
    clip_move: struct { track: TrackId, clip: ClipId, from: ClipEdit, to: ClipEdit },

    pub fn inverse(event: UIEvent) UIEvent {
        switch (event) {
            .note_place => |edit| return .{ .note_delete = edit },
            .note_delete => |edit| return .{ .note_place = edit },
            .note_move => |move| return .{ .note_move = .{ .clip = move.clip, .from = move.to, .to = move.from } },
            .clip_place => |edit| return .{ .clip_delete = edit },
            .clip_delete => |edit| return .{ .clip_place = edit },
            .clip_move => |move| return .{ .clip_move = .{ .track = move.track, .clip = move.clip, .from = move.to, .to = move.from } },
        }
    }

    pub fn usesTrack(self: UIEvent, track: TrackId) bool {
        return switch (self) {
            .note_place, .note_delete, .note_move => false,
            .clip_place, .clip_delete => |edit| edit.track == track,
            .clip_move => |move| move.from.track == track or move.to.track == track,
        };
    }

    pub fn dbgPrint(self: UIEvent) void {
        switch (self) {
            .note_place => |edit| std.debug.print("Note Place {}", .{edit}),
            .note_delete => |edit| std.debug.print("Note Delete {}", .{edit}),
            .note_move => |move| std.debug.print("Note Move {}", .{move}),
            .clip_place => |edit| std.debug.print("Clip Place {}", .{edit}),
            .clip_delete => |edit| std.debug.print("Clip Delete {}", .{edit}),
            .clip_move => |move| std.debug.print("Clip Move {}", .{move}),
        }
    }
};

pub const UIEventResult = union(enum) {
    note_place: ?usize,
    note_delete: bool,
    note_move: ?usize,
    clip_place: ?ClipHandle,
    clip_delete: bool,
    clip_move: ?ClipHandle,
};

pub const Project = struct {
    tempo: f64 = 100,
    clip_map: std.AutoHashMap(ClipId, *MidiClip) = undefined,
    track_map: std.AutoHashMap(TrackId, *Track) = undefined,
    instrument_map: std.AutoHashMap(InstrumentId, Instrument) = undefined,

    history: Stack(UIEvent) = undefined,

    audio_engine: *audio.Engine = undefined,

    time_signature: TimeSignature = .{ .per_measure = 4, .note = 4 },

    playhead_pos: u32 = 0, // in steps

    /// Where Play starts from and Stop returns to, in measures
    start_measure: u32 = 0,

    steps_per_quarter: u32 = 16,

    largest_clipid: ClipId = 0,
    largest_trackid: TrackId = 0,
    largest_instrumentid: InstrumentId = 0,

    SR: u32 = 48000,

    pub fn init(allocator: std.mem.Allocator) Project {
        return Project{
            .track_map = .init(allocator),
            .clip_map = .init(allocator),
            .instrument_map = .init(allocator),
            .history = .init(allocator),
        };
    }

    pub fn startStep(self: *const Project) u32 {
        return self.start_measure * self.time_signature.stepsPerMeasure(self.steps_per_quarter);
    }

    pub fn addClip(self: *Project, alloc: std.mem.Allocator, clip: *MidiClip) !ClipId {
        _ = alloc;
        self.largest_clipid += 1;
        try self.clip_map.put(self.largest_clipid, clip);
        clip.id = self.largest_clipid;
        return self.largest_clipid;
    }

    pub fn removeClip(self: *Project, alloc: std.mem.Allocator, clip: ClipId) !void {
        var trackiter = self.track_map.valueIterator();
        while (trackiter.next()) |track| {
            _ = track.*.removeAllInstances(clip);
        }
        _ = self.clip_map.remove(clip);
        _ = alloc;
    }

    pub fn addTrack(self: *Project, alloc: std.mem.Allocator, track: *Track) !TrackId {
        _ = alloc;
        self.largest_trackid += 1;
        try self.track_map.put(self.largest_trackid, track);
        track.id = self.largest_trackid;
        return self.largest_trackid;
    }

    pub fn addInstrument(self: *Project, alloc: std.mem.Allocator, instrument: Instrument) !InstrumentId {
        _ = alloc;
        self.largest_instrumentid += 1;
        try self.instrument_map.put(self.largest_instrumentid, instrument);
        return self.largest_instrumentid;
    }

    pub fn addTrackLike(self: *Project, alloc: std.mem.Allocator, template: InstrumentId) !TrackId {
        const inst = try self.instrument_map.get(template).?.clone(alloc);
        const inst_id = self.addInstrument(alloc, inst) catch |err| {
            inst.deinit(alloc);
            return err;
        };
        const track = try Track.init(alloc, inst_id);
        errdefer track.deinit(alloc);
        return self.addTrack(alloc, track);
    }


    pub fn replaceInstrument(self: *Project, alloc: std.mem.Allocator, id: InstrumentId, new: Instrument) !void {
        const slot = self.instrument_map.getPtr(id) orelse return error.InstrumentNotFound;
        slot.*.deinit(alloc);
        slot.* = new;
    }

    pub fn removeTrack(self: *Project, alloc: std.mem.Allocator, id: TrackId) void {
        const track = (self.track_map.fetchRemove(id) orelse return).value;
        if (self.instrument_map.fetchRemove(track.instrument_id)) |inst| inst.value.deinit(alloc);
        track.deinit(alloc);

        var kept: usize = 0;
        for (self.history.items.items) |event| {
            if (event.usesTrack(id)) continue;
            self.history.items.items[kept] = event;
            kept += 1;
        }
        self.history.items.shrinkRetainingCapacity(kept);
        self.history.len = kept;
    }

    pub fn deinit(self: *Project, allocator: std.mem.Allocator) void {
        {
            var iter = self.track_map.iterator();
            while (iter.next()) |next| {
                next.value_ptr.*.deinit(allocator);
            }
            self.track_map.deinit();
        }

        {
            var iter = self.clip_map.iterator();
            while (iter.next()) |next| {
                next.value_ptr.*.deinit(allocator);
            }
            self.clip_map.deinit();
        }

        {
            var iter = self.instrument_map.iterator();
            while (iter.next()) |next| {
                next.value_ptr.*.deinit(allocator);
            }
            self.instrument_map.deinit();
        }

        self.history.deinit();
    }

    pub fn dbgPrintHistory(self: *Project) void {
        std.debug.print("---------- HISTORY START ---------\n", .{});
        for (self.history.items.items, 0..) |hist, i| {
            std.debug.print("{}: ", .{i});
            hist.dbgPrint();
            std.debug.print("\n", .{});
        }
        std.debug.print("---------- HISTORY END ---------\n", .{});
    }

    pub fn perform(self: *Project, event: UIEvent, allocator: std.mem.Allocator) ?UIEventResult {
        self.history.push(event) catch return null;
        return self.applyEvent(event, allocator);
    }

    pub fn undo(self: *Project, allocator: std.mem.Allocator) bool {
        if (self.history.len <= 0) return false;
        _ = self.applyEvent(self.history.pop().?.inverse(), allocator);
        return true;
    }

    pub fn applyEvent(self: *Project, event: UIEvent, allocator: std.mem.Allocator) UIEventResult {
        switch (event) {
            .note_place => |edit| {
                return .{ .note_place = self.clip_map.get(edit.clip).?.addNote(allocator, edit.note) };
            },
            .note_delete => |edit| {
                return .{ .note_delete = self.clip_map.get(edit.clip).?.removeNote(edit.note) };
            },
            .note_move => |move| {
                _ = self.clip_map.get(move.clip).?.removeNote(move.from);
                return .{ .note_move = self.clip_map.get(move.clip).?.addNote(allocator, move.to) };
            },
            .clip_place => |edit| {
                const instance: MidiClipInstance = .{ .duration = edit.duration, .start = edit.start, .offset = edit.offset, .parent = self.clip_map.get(edit.clip).? };
                return .{ .clip_place = self.track_map.get(edit.track).?.addClipInstance(allocator, instance) catch return .{ .clip_place = null } };
            },
            .clip_delete => |edit| {
                const instance: MidiClipInstance = .{ .duration = edit.duration, .start = edit.start, .offset = edit.offset, .parent = self.clip_map.get(edit.clip).? };
                return .{ .clip_delete = self.track_map.get(edit.track).?.removeClipInstance(allocator, instance) };
            },
            .clip_move => |move| {
                _ = self.applyEvent(.{ .clip_delete = move.from }, allocator);
                return .{ .clip_move = self.applyEvent(.{ .clip_place = move.to }, allocator).clip_place };
            },
        }
    }

    pub fn stopPlaying(self: *Project) void {
        var iter = self.instrument_map.valueIterator();
        while (iter.next()) |next| {
            next.*.reset();
        }
    }
};

pub const ClipHandle = struct {
    track: TrackId,
    clip: u32,
};

// Mixer state shared with the audio thread
pub const TrackMix = struct {
    gain: std.atomic.Value(f32) = .init(1.0), // linear
    mute: std.atomic.Value(bool) = .init(false),
    solo: std.atomic.Value(bool) = .init(false),
};

pub const Track = struct {
    clips: std.ArrayList(MidiClipInstance),

    pan: f32 = 0.0, // -1 = L, 1 = R

    /// Volume fader position 0..1 (UI side); mix.gain is derived from it
    volume: f32 = volumeFromDb(0),
    mix: TrackMix = .{},

    instrument_id: InstrumentId = 0,

    id: TrackId = 0,

    pub const MIN_DB: f32 = -60;
    pub const MAX_DB: f32 = 6;

    /// Fader position -> dB. 0 is treated as -inf (silent).
    pub fn volumeDb(fraction: f32) f32 {
        return MIN_DB + fraction * (MAX_DB - MIN_DB);
    }

    pub fn volumeFromDb(db: f32) f32 {
        return (db - MIN_DB) / (MAX_DB - MIN_DB);
    }

    pub fn setVolume(self: *Track, fraction: f32) void {
        self.volume = std.math.clamp(fraction, 0, 1);
        const gain: f32 = if (self.volume <= 0) 0 else std.math.pow(f32, 10, volumeDb(self.volume) / 20);
        self.mix.gain.store(gain, .monotonic);
    }

    pub fn init(alloc: std.mem.Allocator, instrument_id: InstrumentId) !*Track {
        const track = try alloc.create(Track);
        track.* = .{
            .clips = .empty,
            .instrument_id = instrument_id,
        };
        return track;
    }

    // Returns position in clip list
    pub fn addClip(self: *Track, alloc: std.mem.Allocator, parent: *MidiClip) !u32 {
        try self.clips.append(alloc, .{ .parent = parent, .duration = 10, .start = 0 });
        return @intCast(self.clips.items.len - 1);
    }

    pub fn addClipInstance(self: *Track, alloc: std.mem.Allocator, instance: MidiClipInstance) !ClipHandle {
        var i: usize = 0;
        while (i < self.clips.items.len and self.clips.items[i].start <= instance.start) : (i += 1) {}
        try self.clips.insert(alloc, i, instance);

        // try self.clips.append(alloc, instance);
        return .{ .clip = @intCast(i), .track = self.id };
    }

    pub fn removeClipInstance(self: *Track, alloc: std.mem.Allocator, instance: MidiClipInstance) bool {
        _ = alloc;
        // Fuck it, just linear search over it
        for (self.clips.items, 0..) |c, i| {
            if (c.start > instance.start) return false;
            if (std.meta.eql(c, instance)) {
                _ = self.clips.orderedRemove(i);
                break;
            }
        }

        return true;
    }

    pub fn removeAllInstances(self: *Track, clip_id: ClipId) bool {
        for (self.clips.items, 0..) |c, i| {
            if (c.parent.id == clip_id){
                _ = self.clips.orderedRemove(i);
                break;
            }
        }
        return true;
    }

    pub fn deinit(self: *Track, alloc: std.mem.Allocator) void {
        self.clips.deinit(alloc);
        alloc.destroy(self);
    }
};

pub const MidiClipInstance = struct {
    start: u32, // in measures
    duration: u32, // in measures
    /// Where the left edge sits within the parent clip, in measures. Positive
    /// trims the clip's beginning, negative leaves empty space before it.
    offset: i32 = 0,
    parent: *MidiClip,

    pub fn init(parent_track: *Track, instanceof: *MidiClip) !MidiClipInstance {
        _ = parent_track;
        return .{
            .start = 0,
            .duration = 10,
            .parent = instanceof,
        };
    }

    pub inline fn end(self: MidiClipInstance) u32 {
        return self.start + self.duration;
    }

    /// This instance with new bounds. Moving carries the contents along;
    /// resizing (from either edge) keeps them in place on the timeline.
    pub fn withBounds(self: MidiClipInstance, start: u32, duration: u32) MidiClipInstance {
        var new = self;
        new.start = start;
        new.duration = duration;
        if (duration != self.duration) new.offset += @as(i32, @intCast(start)) - @as(i32, @intCast(self.start));
        return new;
    }

    pub const StepRange = struct { start: u32, end: u32 };

    /// The part of `note` inside this instance, in steps from the instance's
    /// left edge, or null if it's entirely outside.
    pub fn visibleRange(self: MidiClipInstance, note: Note, steps_per_measure: u32) ?StepRange {
        const shift = @as(i64, self.offset) * steps_per_measure;
        const start = @max(0, @as(i64, note.start) - shift);
        const stop = @min(@as(i64, self.duration) * steps_per_measure, @as(i64, note.end()) - shift);
        if (start >= stop) return null;
        return .{ .start = @intCast(start), .end = @intCast(stop) };
    }
};

pub const MidiClip = struct {
    notes: std.ArrayList(Note),

    name: []u8,

    style: ClipStyle = undefined,

    id: ClipId = 0,

    pub fn init(alloc: std.mem.Allocator, style: ClipStyle) !*MidiClip {
        const clip = try alloc.create(MidiClip);
        clip.* = .{
            .notes = .empty,
            .name = try std.fmt.allocPrint(alloc, "{s}", .{"Unnamed Clip"}),
            .style = style,
        };
        return clip;
    }

    pub fn addNote(self: *MidiClip, allocator: std.mem.Allocator, note: Note) ?usize {
        var i: usize = 0;
        while (i < self.notes.items.len and self.notes.items[i].start <= note.start) : (i += 1) {}
        _ = self.notes.insert(allocator, i, note) catch null;
        return i;
    }

    // True if successful remove, false if not
    pub fn removeNote(self: *MidiClip, note: Note) bool {
        // Fuck it, just linear search over it
        for (self.notes.items, 0..) |n, i| {
            if (n.start > note.start) return false;
            if (std.meta.eql(n, note)) {
                _ = self.notes.orderedRemove(i);
                break;
            }
        }

        return true;
    }

    pub fn deinit(self: *MidiClip, allocator: std.mem.Allocator) void {
        self.notes.deinit(allocator);
        allocator.free(self.name);
        allocator.destroy(self);
    }
};

pub const Note = struct {
    start: u32, // In ticks
    duration: u32,
    pitch: u7, // Semitones (60 = middle C)
    velocity: f32, // 0 to 1

    pub inline fn end(self: Note) u32 {
        return self.start + self.duration;
    }
};

pub fn Stack(comptime T: type) type {
    return struct {
        const Self = @This();
        items: std.ArrayList(T),
        allocator: std.mem.Allocator,
        len: usize = 0,

        pub fn init(allocator: std.mem.Allocator) Self {
            return Self{ .items = .empty, .allocator = allocator };
        }

        pub fn deinit(self: *Self) void {
            self.items.deinit(self.allocator);
        }

        pub fn push(self: *Self, val: T) !void {
            self.len += 1;
            try self.items.append(self.allocator, val);
        }

        pub fn pop(self: *Self) ?T {
            self.len -= 1;
            return self.items.pop();
        }
    };
}
