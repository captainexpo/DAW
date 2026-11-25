const std = @import("std");
const dvui = @import("dvui");
const zaudio = @import("zaudio");
const PianoRoll = @import("components/pianoroll.zig").PianoRoll;
const TrackArrange = @import("components/tracks.zig").TrackArrange;
const Synth = @import("instrument.zig").Synth;
const data = @import("data.zig");
const Project = data.Project;
const Tab = enum { piano_roll, track };
const audio = @import("audio.zig");

var gpa: std.heap.SafeAllocator = undefined;
var gpa_alloc = gpa.allocator();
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
    {
        // samples -> steps: step = sample * bpm * steps_per_quarter / (60 * SR)
        const sample: f64 = @floatFromInt(engine.status.playhead_sample.load(.monotonic));
        const spb: f64 = @floatFromInt(project.steps_per_quarter);
        const sr: f64 = @floatFromInt(project.SR);
        project.playhead_pos = @intFromFloat(sample * project.tempo * spb / (60.0 * sr));
    }
    switch (current_tab) {
        .piano_roll => {
            _ = piano_roll.pianoRoll();
        },
        .track => {
            _ = track_arranger.trackArranger();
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
        var vbox = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal});
        defer vbox.deinit();

        dvui.label(@src(), "Key Signature", .{}, .{ .gravity_x = 0.5, .font = dvui.Font.theme(.heading)});
        // Numerator
        var numbox = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal});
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
        const result = dvui.textEntryNumber(@src(), TempoType, .{ .value = &value, .min = 0, .max = 500, .show_min_max = true, .text = try std.fmt.bufPrint(cur_tempo_str[0..], "{}", .{project.tempo}) }, .{});
        if (result.changed and result.value == .Valid) {
            project.tempo = result.value.Valid;
        }
    }

    return .ok;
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
                _ = project.audio_engine.status.seek_request.store(0, .monotonic);
            } else {
                const list = try audio.buildEventList(&project, project.track_map.get(1).?, gpa_alloc);
                std.debug.print("Built and swapped event list: {any}\n", .{list.items});
                if (engine.pending.swap(list, .acq_rel)) |stale| {
                    audio.freeEventList(stale, gpa_alloc);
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
            if (try renderProjectSettings() == .close) return .close;
            defer win.deinit();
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
            var vbox = dvui.box(@src(), .{}, .{ .expand = .both, .background = true, .border = .all(1) });
            defer vbox.deinit();

            dvui.label(@src(), "Top", .{}, .{});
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
        if (engine.retired.swap(null, .acq_rel)) |old| audio.freeEventList(old, gpa_alloc);
        try std.Io.sleep(io, duration, clock);
    }
}

pub fn menu() ?dvui.App.Result {
    dvui.Examples.demo(.full);
    var hbox = dvui.box(@src(), .{ .dir = .horizontal }, .{ .style = .window, .background = true, .expand = .horizontal });
    defer hbox.deinit();

    var m = dvui.menu(@src(), .horizontal, .{});
    defer m.deinit();

    if (dvui.menuItemLabel(@src(), "File", .{ .submenu = true }, .{ .tag = "first-focusable" })) |r| {
        var fw = dvui.floatingMenu(@src(), .{ .from = r }, .{});
        defer fw.deinit();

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

pub fn appInit(win: *dvui.Window) !void {
    _ = win;

    gpa = .init(std.heap.page_allocator, .{});
    gpa_alloc = gpa.allocator();

    project = .init(gpa_alloc);

    audio.synth = Synth.init(@floatFromInt(project.SR));

    zaudio.init(gpa_alloc);

    var config = zaudio.Device.Config.init(.playback);
    config.playback.format = .float32;
    config.playback.channels = 2;
    config.sample_rate = project.SR;
    config.data_callback = audio.audioCallback;

    engine = try gpa_alloc.create(audio.Engine);
    engine.* = .{};

    project.audio_engine = engine;

    config.user_data = engine;

    audio_device = try zaudio.Device.create(null, config);
    try audio_device.start();

    const trackid = try project.addTrack(gpa_alloc, try .init(gpa_alloc, &audio.synth));
    _ = try project.addTrack(gpa_alloc, try .init(gpa_alloc, &audio.synth));
    const clip = try project.addClip(gpa_alloc, try .init(gpa_alloc));
    const clipPtr = project.clip_map.get(clip) orelse return error.ClipNotFound;
    _ = try project.track_map.get(trackid).?.addClip(gpa_alloc, clipPtr);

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
