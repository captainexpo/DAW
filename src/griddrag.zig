//! Reusable click/drag editing of spans laid out on a cell grid
//! (piano roll notes, arrangement clips, etc).
//!
//! Left-click on empty space creates a span and starts moving it,
//! left-click near a span edge resizes it, left-click inside moves it,
//! right-click (and right-drag) erases.
//!
//! The owner provides a `ctx` (passed as a pointer) with:
//!   fn itemAt(ctx, row: u32, col: u32) ?Handle
//!   fn getSpan(ctx, h: Handle) Span
//!   fn setSpan(ctx, h: Handle, span: Span) Handle  // returns h's new handle (e.g. if it moved rows/lists)
//!   fn createAt(ctx, row: u32, col: u32, len: u32) ?Handle
//!   fn remove(ctx, h: Handle) void
//!
//! `Handle` must stay valid for the duration of a drag. Do NOT use pointers
//! into an ArrayList (they dangle when the list reallocates) — use indices.

const dvui = @import("dvui");

// A horizontal run of cells on a single row.
pub const Span = struct {
    row: u32,
    start: u32,
    len: u32,

    pub inline fn end(self: Span) u32 {
        return self.start + self.len;
    }
};

// Grid geometry for the current frame.
pub const Grid = struct {
    cell_w: f32,
    cell_h: f32,
    cols: u32,
    rows: u32,
};

pub const DragKind = enum { None, Move, Resize };

pub const ScrollKind = enum { vertical, horizontal };

pub fn GridDrag(comptime Handle: type) type {
    return struct {
        const Self = @This();

        kind: DragKind = .None,
        item: Handle = undefined,
        from_end: bool = false,
        offset: u32 = 0,

        last_len: u32 = 1,

        resize_threshold: f32 = 0.25,

        right_down: bool = false,

        pub fn handleInput(self: *Self, ctx: anytype, grid: Grid, wd: *dvui.WidgetData, rs: dvui.RectScale) void {
            for (dvui.events()) |*e| {
                if (!dvui.eventMatchSimple(e, wd)) continue;
                switch (e.evt) {
                    .mouse => |me| {
                        const mp = rs.pointFromPhysical(me.p);
                        const col_flt = mp.x / grid.cell_w;
                        const row_flt = mp.y / grid.cell_h;

                        const col: u32 = @intFromFloat(@max(0, @floor(col_flt)));
                        const row: u32 = @intFromFloat(@max(0, @floor(row_flt)));
                        const in_bounds = col < grid.cols and row < grid.rows;

                        switch (me.action) {
                            .press => if (me.button.pointer()) {
                                e.handle(@src(), wd);
                                if (!in_bounds) continue;
                                self.press(ctx, row, col, col_flt);
                                if (self.kind != .None) dvui.captureMouse(wd, e.num);
                            } else if (me.button == .right) {
                                self.right_down = true;
                                e.handle(@src(), wd);
                                if (in_bounds and self.kind == .None) erase(ctx, row, col);
                            },
                            .release => {
                                if (me.button.pointer() and self.kind != .None) {
                                    e.handle(@src(), wd);
                                    dvui.captureMouse(null, e.num);
                                    self.last_len = ctx.getSpan(self.item).len;
                                    self.kind = .None;
                                }
                                if (me.button == .right) self.right_down = false;
                            },
                            .motion => {
                                if (self.kind != .None) {
                                    e.handle(@src(), wd);
                                    self.motion(ctx, grid, @min(row, grid.rows - 1), col);
                                }
                                if (self.right_down and in_bounds and self.kind == .None) erase(ctx, row, col);
                            },
                            .wheel_y => |amount| {
                                if (me.mod.control()) {
                                    e.handle(@src(), wd);
                                    ctx.handleScroll(amount, .horizontal);
                                } else if (me.mod.alt()) {
                                    e.handle(@src(), wd);
                                    ctx.handleScroll(amount, .vertical);
                                }
                            },
                            .wheel_x => |amount| { _ = amount; },

                            else => {},
                        }
                    },
                    else => {},
                }
            }
        }

        fn press(self: *Self, ctx: anytype, row: u32, col: u32, col_flt: f32) void {
            const hit = ctx.itemAt(row, col) orelse {
                // Empty cell
                self.item = ctx.createAt(row, col, self.last_len) orelse return;
                self.kind = .Move;
                self.from_end = false;
                self.offset = 0;
                return;
            };

            const span = ctx.getSpan(hit);
            const dist_end = @abs(@as(f32, @floatFromInt(span.end())) - col_flt);
            const dist_start = @abs(@as(f32, @floatFromInt(span.start)) - col_flt);

            self.item = hit;
            if (@min(dist_end, dist_start) < self.resize_threshold) {
                self.kind = .Resize;
                self.from_end = dist_end <= dist_start;
                self.offset = 0;
            } else {
                self.kind = .Move;
                self.from_end = false;
                self.offset = col - span.start;
            }
        }

        fn motion(self: *Self, ctx: anytype, grid: Grid, row: u32, col: u32) void {
            var span = ctx.getSpan(self.item);
            switch (self.kind) {
                .Resize => if (self.from_end) {
                    const new_end = @min(@max(col + 1, span.start + 1), grid.cols);
                    span.len = @max(1, new_end - span.start);
                } else {
                    const new_start = @min(col, span.end() - 1);
                    span.len = span.end() - new_start;
                    span.start = new_start;
                },
                .Move => {
                    span.start = @min(grid.cols, @max(col, self.offset) - self.offset);
                    span.row = row;
                },
                .None => return,
            }
            self.item = ctx.setSpan(self.item, span);
        }

        fn erase(ctx: anytype, row: u32, col: u32) void {
            if (ctx.itemAt(row, col)) |i| ctx.remove(i);
        }
    };
}
