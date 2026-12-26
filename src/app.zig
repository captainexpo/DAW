const std = @import("std");
const dvui = @import("dvui");
const zaudio = @import("zaudio");
const instrument = @import("instrument.zig");
const data = @import("data.zig");
const audio = @import("audio.zig");
const drawing = @import("drawing.zig");
const project_io = @import("project_io.zig");
const registry = @import("instruments/registry.zig");

const PianoRoll = @import("components/pianoroll.zig").PianoRoll;
const TrackArrange = @import("components/tracks.zig").TrackArrange;

const SineSynth = @import("instruments/sine.zig").Synth;
const TriSynth = @import("instruments/triangle.zig").Synth;
const Instrument = instrument.Instrument;

const Project = data.Project;

const Tab = enum { piano_roll, track };

var gpa: std.heap.SafeAllocator = undefined;
var gpa_alloc: std.mem.Allocator = undefined;
var io: std.Io = undefined;

var SPLIT_COLLAPSE_WIDTH: f32 = 400;

var project: Project = undefined;
var audio_device: *zaudio.Device = undefined;
var audio_thread: std.Thread = undefined;
var audio_stop: bool = false;

var piano_roll: PianoRoll = undefined;
var track_arranger: TrackArrange = undefined;

var engine: *audio.Engine = undefined;

fn tabName(n: Tab) []const u8 {
    return switch (n) {
        .piano_roll => "Piano Roll",
        .track => "Track Arrangement",
    };
}
var current_tab: Tab = .piano_roll;

fn renderTabPanel() !void {
    {
        var tabs: dvui.TabsWidget = undefined;
        tabs.init(@src(), .{ .dir = .horizontal }, .{ .background = false, .expand = .horizontal });
        defer tabs.deinit();

        inline for (@typeInfo(Tab).@"enum".field_values) |f| {
            const t: Tab = @fromBackingInt(@intCast(f));
            if (tabs.addTabLabel(current_tab == t, tabName(t), .{})) {
                current_tab = t;
            }
        }
    }

    var panel = dvui.box(@src(), .{}, .{ .expand = .both, .background = true, .border = .all(1) });
    defer panel.deinit();
    if (!engine.status.playing.load(.monotonic)) {
        // Stopped: playback will begin at the start position
        project.playhead_pos = project.startStep();
    } else {
        // samples -> steps: step = sample * bpm * steps_per_quarter / (60 * SR)
        const sample: f64 = @floatFromInt(engine.status.playhead_sample.load(.monotonic));
        const spb: f64 = @floatFromInt(project.steps_per_quarter);
        const sr: f64 = @floatFromInt(project.SR);
        project.playhead_pos = @intFromFloat(@round(sample * project.tempo * spb / (60.0 * sr)));
    }
    switch (current_tab) {
        .piano_roll => {
            _ = piano_roll.pianoRoll();
        },
        .track => {
            _ = track_arranger.trackArranger();
            if (track_arranger.instrument_request) |req| {
                track_arranger.instrument_request = null;
                changeInstrument(req.track, req.kind) catch |err| {
                    dvui.log.err("Failed to change instrument: {}", .{err});
                    dvui.toast(@src(), .{ .message = "Failed to change instrument" });
                };
            }
            if (track_arranger.remove_request) |track| {
                track_arranger.remove_request = null;
                removeTrack(track) catch |err| {
                    dvui.log.err("Failed to remove track: {}", .{err});
                    dvui.toast(@src(), .{ .message = "Failed to remove track" });
                };
            }
        },
    }
}

const numberStrings = genNumberStrings(1, 21);

fn genNumberStrings(comptime start: u32, comptime end: u32) [end - start][:0]const u8 {
    var k: [end - start][:0]const u8 = undefined;
    inline for (start..end, 0..) |n, i| {
        k[i] = std.fmt.comptimePrint("{d}", .{n});
    }
    return k;
}

pub fn renderProjectSettings() !dvui.App.Result {
    // Tempo (BPM)
    // Time Signature
    // Piano roll grid steps

    // Time signature entry
    {
        var vbox = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer vbox.deinit();

        dvui.label(@src(), "Time Signature", .{}, .{ .gravity_x = 0.5, .font = dvui.Font.theme(.heading) });
        // Numerator
        var numbox = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        var dd: dvui.DropdownWidget = undefined;

        dvui.label(@src(), "Beats per Measure", .{}, .{ .gravity_y = 0.5 });

        dd.init(
            @src(),
            .{ .selected_index = project.time_signature.per_measure - 1, .label = numberStrings[project.time_signature.per_measure - 1] },
            .{ .min_size_content = .{ .w = 100 }, .gravity_x = 1 },
        );
        if (dd.dropped()) {
            for (1..20, 0..) |num, i| {
                if (dd.addChoiceLabel(numberStrings[i])) {
                    project.time_signature.per_measure = @intCast(num);
                }
            }
        }
        dd.deinit();
        numbox.deinit();

        // Denominator
        var denbox = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        dvui.label(@src(), "Beat Subdivision", .{}, .{ .gravity_y = 0.5 });
        dd = undefined;
        dd.init(
            @src(),
            // Note duration always going to be a power of two, so this is fine I think
            .{ .selected_index = @ctz(project.time_signature.note), .label = numberStrings[project.time_signature.note - 1] },
            .{ .min_size_content = .{ .w = 100 }, .gravity_x = 1 },
        );

        if (dd.dropped()) {
            inline for (comptime [_]u32{ 1, 2, 4, 8, 16 }) |num| {
                if (dd.addChoiceLabel(numberStrings[num - 1])) {
                    project.time_signature.note = @intCast(num);
                }
            }
        }
        dd.deinit();
        denbox.deinit();
    }

    // Tempo entry
    {
        var hbox = dvui.box(@src(), .{ .dir = .horizontal }, .{});
        defer hbox.deinit();

        dvui.label(@src(), "Tempo (BPM)", .{}, .{ .gravity_y = 0.5 });

        const TempoType = @TypeOf(project.tempo);
        var value: TempoType = undefined;
        var cur_tempo_str: [10]u8 = undefined;
        const result = dvui.textEntryNumber(@src(), TempoType, .{ .value = &value, .min = 1, .max = 500, .show_min_max = true, .text = try std.fmt.bufPrint(cur_tempo_str[0..], "{}", .{project.tempo}) }, .{});
        if (result.changed and result.value == .Valid) {
            project.tempo = result.value.Valid;
        }
    }

    return .ok;
}

fn selectClip(clip: *data.MidiClip) void {
    track_arranger.setSelected(clip);
    piano_roll.midi_track = clip;
    piano_roll.recalculateBeats();
}

fn renderClipPanel() !void {
    var panel = dvui.box(@src(), .{}, .{
        .expand = .vertical,
        .min_size_content = .{ .w = 200 },
        .background = true,
        .border = .all(1),
        .padding = .all(6),
    });
    defer panel.deinit();

    // Header: title + add button
    {
        var header = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .margin = .{ .h = 6 } });
        defer header.deinit();

        dvui.label(@src(), "Clips", .{}, .{ .font = dvui.Font.theme(.heading), .gravity_y = 0.5, .padding = .{} });
        if (dvui.buttonIcon(@src(), "Remove Clip", dvui.entypo.minus, .{}, .{}, .{ .gravity_x = 1, .gravity_y = 0.5 })) {
            if (project.clip_map.count() > 0){
                const id = track_arranger.selected_clip.?.id;
                try project.removeClip(gpa_alloc, id);
                if(project.clip_map.count() > 0) {
                    var iter = project.clip_map.valueIterator();
                    selectClip(iter.next().?.*);
                }
            }
        }
        if (dvui.buttonIcon(@src(), "Add Clip", dvui.entypo.plus, .{}, .{}, .{ .gravity_x = 1, .gravity_y = 0.5 })) {
            const clip = try data.MidiClip.init(gpa_alloc, .{ .color = drawing.randomColor(io) });
            const id = try project.addClip(gpa_alloc, clip);
            gpa_alloc.free(clip.name);
            clip.name = try std.fmt.allocPrint(gpa_alloc, "Clip {}", .{id});
            selectClip(clip);
        }
    }

    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both, .background = false, .border = .{} });
    defer scroll.deinit();

    // Iterate by id so the list order is stable (hash map order isn't)
    var id: data.ClipId = 1;
    while (id <= project.largest_clipid) : (id += 1) {
        const clip = project.clip_map.get(id) orelse continue;
        const selected = track_arranger.selected_clip == clip;

        var bw: dvui.ButtonWidget = undefined;
        bw.init(@src(), .{ .draw_focus = false }, .{
            .id_extra = id,
            .expand = .horizontal,
            .margin = .{ .h = 2 },
            .padding = .all(6),
            .corners =  .all(0),
            .style = if (selected) .highlight else .control,
        });
        bw.processEvents();
        bw.drawBackground();
        if (bw.clicked()) selectClip(clip);

        {
            var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
            defer row.deinit();

            // Color swatch, matches the note color drawn inside clips
            _ = dvui.box(@src(), .{}, .{
                .min_size_content = .{ .w = 4, .h = 18 },
                .background = true,
                .color_fill = .{ .color = clip.style.color },
                // .corners = .all(2),
                .gravity_y = 0.5,
                .margin = .{ .w = 8 },
            }).deinit();

            dvui.label(@src(), "{s}", .{clip.name}, .{ .gravity_y = 0.5, .padding = .{} });

            const n = clip.notes.items.len;
            dvui.label(@src(), "{} note{s}", .{ n, if (n == 1) "" else "s" }, .{
                .gravity_x = 1,
                .gravity_y = 0.5,
                .padding = .{},
                .font = dvui.Font.theme(.body).larger(-2),
                .color_text = .{ .color = drawing.DAWColors.MUTED_TEXT_COLOR },
            });
        }

        bw.deinit();
    }
}

pub fn UITask() !dvui.App.Result {
    {
        const res = menu() orelse .ok;
        if (res == .close) return .close;
    }
    // Transport bar
    {
        var bar = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        defer bar.deinit();

        dvui.label(@src(), "{} BPM", .{project.tempo}, .{ .gravity_y = 0.5 });
        const playing: bool = project.audio_engine.status.playing.load(.monotonic);

        if (dvui.button(@src(), if (playing) "Stop" else "Play", .{}, .{})) {
            if (playing) {
                _ = project.audio_engine.status.playing.store(false, .monotonic);
                _ = project.audio_engine.status.seek_request.store(audio.startSample(&project), .monotonic);
                project.stopPlaying();
            } else {
                const snapshot = try audio.Snapshot.init(gpa_alloc, &project);
                if (engine.pending.swap(snapshot, .acq_rel)) |stale| {
                    stale.deinit();
                }
                engine.status.playing.store(true, .release);
            }
        }
        if (dvui.button(@src(), "Undo", .{}, .{})) {
            _ = project.undo(gpa_alloc);
        }
        const uniqId = dvui.parentGet().extendId(@src(), 0);
        const show_pop_win: *bool = dvui.dataGetPtrDefault(null, uniqId, "show_pop_win", bool, false);
        const popped: *bool = dvui.dataGetPtrDefault(null, uniqId, "popped", bool, false);

        if (dvui.button(@src(), "Project Settings", .{}, .{})) {
            show_pop_win.* = !show_pop_win.*;
        }
        if (show_pop_win.*) {
            var win = dvui.popWindow(@src(), .{ .title = "Project Settings", .open_flag = show_pop_win, .pop_flag = popped }, .{ .min_size_content = .{ .w = 300, .h = 600 } });
            defer win.deinit();
            if (try renderProjectSettings() == .close) return .close;
        }
    }
    // Step sequencer row
    {
        // var fbox = dvui.flexbox(@src(), .{ .justify_content = .center}, .{ .border = .all(1), .expand = .both});
        // defer fbox.deinit();

        var vpanel = dvui.paned(@src(), .{
            .direction = .vertical,
            .collapsed_size = SPLIT_COLLAPSE_WIDTH,
            .handle_margin = 4,
            .uncollapse_ratio = 0.2,
        }, .{ .expand = .both, .background = false, .min_size_content = .{ .h = 130 } });
        defer vpanel.deinit();

        if (dvui.firstFrame(vpanel.data().id)) vpanel.split_ratio.* = 0.2;

        if (vpanel.showFirst()) {
            var hbox = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .both, .background = true, .border = .all(1) });
            defer hbox.deinit();

            try renderClipPanel();

            {
                var instrument_box = dvui.box(@src(), .{}, .{ .background = true, .border = .all(1) });
                defer instrument_box.deinit();

                dvui.label(@src(), "Instr", .{}, .{ .gravity_x = 0.5, .font = dvui.Font.theme(.heading) });
            }
        }

        if (vpanel.showSecond()) {
            try renderTabPanel();
        }
    }

    if (project.audio_engine.status.playing.load(.monotonic))
        dvui.refresh(null, @src(), null);

    return .ok;
}

pub fn audioTask() !void {
    const duration = std.Io.Duration.fromMilliseconds(20);
    const clock: std.Io.Clock = .awake;

    while (!audio_stop) {
        if (engine.retired.swap(null, .acq_rel)) |old| old.deinit();
        try std.Io.sleep(io, duration, clock);
    }
}

pub fn menu() ?dvui.App.Result {
    var hbox = dvui.box(@src(), .{ .dir = .horizontal }, .{ .style = .window, .background = true, .expand = .horizontal });
    defer hbox.deinit();

    var m = dvui.menu(@src(), .horizontal, .{});
    defer m.deinit();

    if (dvui.menuItemLabel(@src(), "File", .{ .submenu = true }, .{ .tag = "first-focusable" })) |r| {
        var fw = dvui.floatingMenu(@src(), .{ .from = r }, .{});
        defer fw.deinit();

        if (dvui.menuItemLabel(@src(), "Load from File", .{}, .{ .expand = .horizontal }) != null) {
            m.close();
            fileAction(.load);
        }

        if (dvui.menuItemLabel(@src(), "Save to File", .{}, .{ .expand = .horizontal }) != null) {
            m.close();
            fileAction(.save);
        }

        if (dvui.menuItemLabel(@src(), "Export as Midi", .{}, .{ .expand = .horizontal }) != null) {
            m.close();
            fileAction(.export_midi);
        }

        if (dvui.menuItemLabel(@src(), "Import Midi", .{}, .{ .expand = .horizontal }) != null) {
            m.close();
            fileAction(.import_midi);
        }

        if (dvui.menuItemLabel(@src(), "Close Menu", .{}, .{ .expand = .horizontal }) != null) {
            m.close();
        }

        if (dvui.backend.kind != .web) {
            if (dvui.menuItemLabel(@src(), "Exit", .{}, .{ .expand = .horizontal }) != null) {
                return .close;
            }
        }
    }

    return null;
}

const FileAction = enum { load, save, export_midi, import_midi };

const PROJECT_FILTERS: []const []const u8 = &.{"*.json"};
const MIDI_FILTERS: []const []const u8 = &.{ "*.mid", "*.midi" };

/// Asks for a path with a native dialog, then runs `action` on it. Errors are shown as toasts.
fn fileAction(action: FileAction) void {
    if (dvui.backend.kind == .web or !dvui.useTinyFileDialogs) {
        dvui.toast(@src(), .{ .message = "File dialogs are not available" });
        return;
    }
    const arena = dvui.currentWindow().arena();

    const maybe_path = switch (action) {
        .load => dvui.dialogNativeFileOpen(arena, .{ .title = "Load Project", .filters = PROJECT_FILTERS, .filter_description = "Project files" }),
        .save => dvui.dialogNativeFileSave(arena, .{ .title = "Save Project", .filters = PROJECT_FILTERS, .filter_description = "Project files" }),
        .export_midi => dvui.dialogNativeFileSave(arena, .{ .title = "Export as MIDI", .filters = MIDI_FILTERS, .filter_description = "MIDI files" }),
        .import_midi => dvui.dialogNativeFileOpen(arena, .{ .title = "Import MIDI", .filters = MIDI_FILTERS, .filter_description = "MIDI files" }),
    } catch |err| {
        dvui.log.err("File dialog failed: {}", .{err});
        return;
    };
    const chosen = maybe_path orelse return; // cancelled

    const path = switch (action) {
        .load, .import_midi => chosen,
        .save => withExtension(arena, chosen, &.{".json"}),
        .export_midi => withExtension(arena, chosen, &.{ ".mid", ".midi" }),
    } catch return;

    const order = track_arranger.track_arrange_order.items;
    const result = switch (action) {
        .load => if (project_io.load(gpa_alloc, io, path, project.SR)) |l| openProject(l) else |err| err,
        .import_midi => if (project_io.importMidi(gpa_alloc, io, path, project.SR)) |l| openProject(l) else |err| err,
        .save => project_io.save(gpa_alloc, io, &project, order, path),
        .export_midi => project_io.exportMidi(gpa_alloc, io, &project, order, path),
    };

    const verb = switch (action) {
        .load => "load",
        .save => "save",
        .export_midi => "export",
        .import_midi => "import",
    };
    if (result) |_| {
        const msg = std.fmt.allocPrint(arena, "{s} {s}", .{ switch (action) {
            .load => "Loaded",
            .save => "Saved",
            .export_midi => "Exported",
            .import_midi => "Imported",
        }, std.fs.path.basename(path) }) catch return;
        dvui.toast(@src(), .{ .message = msg });
    } else |err| {
        dvui.log.err("Failed to {s} {s}: {}", .{ verb, path, err });
        const msg = std.fmt.allocPrint(arena, "Failed to {s}: {s}", .{ verb, @errorName(err) }) catch return;
        dvui.toast(@src(), .{ .message = msg });
    }
}

/// `path`, with `exts[0]` appended unless it already ends in one of `exts`.
fn withExtension(alloc: std.mem.Allocator, path: []const u8, exts: []const []const u8) ![]const u8 {
    for (exts) |ext| {
        if (std.ascii.endsWithIgnoreCase(path, ext)) return path;
    }
    return std.mem.concat(alloc, u8, &.{ path, exts[0] });
}

/// Stops the audio callback and frees every playback snapshot, so tracks and
/// instruments can be freed or replaced safely. Follow with `resumeAudio`.
fn haltAudio() !void {
    try audio_device.stop(); // blocks until the callback has returned
    if (engine.pending.swap(null, .acq_rel)) |s| s.deinit();
    if (engine.retired.swap(null, .acq_rel)) |s| s.deinit();
    if (engine.current) |s| s.deinit();
    engine.current = null;
}

fn resumeAudio() void {
    audio_device.start() catch |err| dvui.log.err("Failed to restart audio: {}", .{err});
}

/// Gives a track a new instrument of `kind`. Playback carries on from the
/// same position if it was running.
fn changeInstrument(track_id: data.TrackId, kind: []const u8) !void {
    const track = project.track_map.get(track_id) orelse return error.TrackNotFound;
    const new = try registry.create(gpa_alloc, kind, @floatFromInt(project.SR));

    const was_playing = engine.status.playing.load(.acquire);
    const playhead = engine.status.playhead_sample.load(.monotonic);

    haltAudio() catch |err| {
        new.deinit(gpa_alloc);
        return err;
    };
    defer resumeAudio();

    project.replaceInstrument(gpa_alloc, track.instrument_id, new) catch |err| {
        new.deinit(gpa_alloc);
        return err;
    };

    if (was_playing) try restorePlayback(playhead);
}

/// Removes a track. Playback of the others carries on if it was running.
fn removeTrack(track_id: data.TrackId) !void {
    const was_playing = engine.status.playing.load(.acquire);
    const playhead = engine.status.playhead_sample.load(.monotonic);

    try haltAudio();
    defer resumeAudio();

    track_arranger.removeTrack(track_id);

    if (was_playing) try restorePlayback(playhead);
}

/// Rebuilds the snapshot freed by `haltAudio` and seeks back to `playhead`.
/// Stops playback on failure.
fn restorePlayback(playhead: u64) !void {
    const snapshot = audio.Snapshot.init(gpa_alloc, &project) catch |err| {
        engine.status.playing.store(false, .release);
        project.stopPlaying();
        return err;
    };
    engine.pending.store(snapshot, .release);
    engine.status.seek_request.store(playhead, .monotonic);
}

/// Replaces the open project with `loaded`, taking ownership of it.
fn openProject(loaded_project: project_io.Loaded) !void {
    var loaded = loaded_project;
    errdefer {
        loaded.project.deinit(gpa_alloc);
        gpa_alloc.free(loaded.order);
    }

    // Make sure there's a clip for the piano roll to show
    if (loaded.project.clip_map.count() == 0) {
        const clip = try data.MidiClip.init(gpa_alloc, .{});
        const id = loaded.project.addClip(gpa_alloc, clip) catch |err| {
            clip.deinit(gpa_alloc);
            return err;
        };
        gpa_alloc.free(clip.name);
        clip.name = try std.fmt.allocPrint(gpa_alloc, "Clip {}", .{id});
    }

    // Halt the audio callback so it can't touch the old project's tracks or instruments
    engine.status.playing.store(false, .release);
    try haltAudio();
    defer resumeAudio();

    engine.n0 = 0;
    engine.status.playhead_sample.store(0, .monotonic);
    engine.status.seek_request.store(audio.AudioStatus.no_seek, .monotonic);

    // Nothing below can fail, so the swap is all-or-nothing
    project.deinit(gpa_alloc);
    project = loaded.project;
    project.audio_engine = engine;

    track_arranger.track_arrange_order.deinit(gpa_alloc);
    track_arranger.track_arrange_order = .fromOwnedSlice(loaded.order);
    track_arranger.drag = .{};
    piano_roll.drag = .{};

    var id: data.ClipId = 1;
    while (id <= project.largest_clipid) : (id += 1) {
        if (project.clip_map.get(id)) |clip| {
            selectClip(clip);
            break;
        }
    }
}

pub fn appInit(win: *dvui.Window) !void {
    _ = win;

    // Allocator setup
    gpa = .init(std.heap.page_allocator, .{});
    gpa_alloc = gpa.allocator();

    // Init project
    project = .init(gpa_alloc);

    // Setup synth
    const tri_synth = try gpa_alloc.create(TriSynth);
    tri_synth.* = TriSynth.init(@floatFromInt(project.SR));

    const sine_synth = try gpa_alloc.create(SineSynth);
    sine_synth.* = SineSynth.init(@floatFromInt(project.SR));

    const sine_id = try project.addInstrument(gpa_alloc, instrument.wrap(SineSynth, sine_synth));
    const tri_id = try project.addInstrument(gpa_alloc, instrument.wrap(TriSynth, tri_synth));

    // Create audio engine
    engine = try gpa_alloc.create(audio.Engine);
    engine.* = .{ .sample_rate = project.SR };

    project.audio_engine = engine;

    // Setup zaudio
    zaudio.init(gpa_alloc);

    // Configure zaudio device
    var config = zaudio.Device.Config.init(.playback);
    config.playback.format = .float32;
    config.playback.channels = 2;
    config.sample_rate = project.SR;
    config.data_callback = audio.audioCallback;
    config.user_data = engine;

    audio_device = try zaudio.Device.create(null, config);
    try audio_device.start();

    // Create first track
    const trackid = try project.addTrack(gpa_alloc, try .init(gpa_alloc, tri_id));
    _ = try project.addTrack(gpa_alloc, try .init(gpa_alloc, sine_id));

    // Create first clip
    const clip = try project.addClip(gpa_alloc, try .init(gpa_alloc, .{}));
    const clipPtr = project.clip_map.get(clip) orelse return error.ClipNotFound;
    gpa_alloc.free(clipPtr.name);
    clipPtr.name = try std.fmt.allocPrint(gpa_alloc, "Clip {}", .{clip});
    _ = try project.track_map.get(trackid).?.addClip(gpa_alloc, clipPtr);

    // Init components
    piano_roll = PianoRoll.init(&project, clipPtr, gpa_alloc);
    track_arranger = TrackArrange.init(&project, gpa_alloc);
    track_arranger.setSelected(clipPtr);

    io = dvui.io;

    // start backend on separate thread
    audio_thread = try std.Thread.spawn(.{}, audioTask, .{});
}

pub fn appDeinit(win: *dvui.Window) void {
    // stop audio first so the callback can't touch freed state
    audio_stop = true;
    audio_thread.join();
    audio_device.destroy();
    zaudio.deinit();
    piano_roll.deinit();
    track_arranger.deinit();
    project.deinit(gpa_alloc);
    _ = gpa.deinit(); // reports leaks in debug builds
    _ = win;
}
