const std = @import("std");
const dvui = @import("dvui");
const zaudio = @import("zaudio");
const PianoRoll = @import("components/pianoroll.zig").PianoRoll;
const Synth = @import("instrument.zig").Synth;
const App = @import("app.zig");

pub const dvui_app: dvui.App = .{
    .config = .{
        .options = .{
            .size = .{ .w = 800.0, .h = 600.0 },
            .min_size = .{ .w = 250.0, .h = 350.0 },
            .title = "Simp DAW",
            .app = "DAW",
            .org = "com.captainexpo.daw",
            .window_init_options = .{
                .keybinds_zoom = true,
            },
        },
    },
    .frameFn = appFrame,
    .initFn = App.appInit,
    .deinitFn = App.appDeinit,
};

pub const main = dvui.App.main;
pub const panic = dvui.App.panic;

pub fn appFrame() !dvui.App.Result {
    return try App.UITask();

    // return .ok;
}

