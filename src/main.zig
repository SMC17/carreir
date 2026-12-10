// carreir CLI — three-hull substrate: psychrometric / refrigerant / coldchain.
//
// Usage:
//   carreir psychro <T_db_c> <T_wb_c>     — moist-air state at standard pressure
//   carreir refrigerant <name> T=<c>      — saturation pressure for T (Celsius)
//   carreir refrigerant <name> P=<kPa>    — saturation temperature for P (kPa)
//   carreir coldchain replay <path>       — verify HMAC chain on a .ccl log
//
// Each hull is independently importable; the CLI is a thin shell over the libraries.
//
// Zig 0.16 conventions:
//   `pub fn main` takes `std.process.Init` by value. CLI args come from
//   `init.minimal.args`; stdio comes from `init.io`. The arena allocator
//   owns args + scratch buffers for the lifetime of the process.

const std = @import("std");
const psychrometric = @import("psychrometric");
const refrigerant = @import("refrigerant");
const coldchain = @import("coldchain");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    var err_buf: [1024]u8 = undefined;
    var err_w = std.Io.File.stderr().writerStreaming(init.io, &err_buf);
    const out = &out_w.interface;
    const err = &err_w.interface;
    defer out.flush() catch {};
    defer err.flush() catch {};

    if (args.len < 2) {
        try printUsage(out);
        return;
    }

    const cmd = args[1];

    if (std.mem.eql(u8, cmd, "psychro")) {
        try runPsychro(out, err, args);
    } else if (std.mem.eql(u8, cmd, "refrigerant")) {
        try runRefrigerant(out, err, args);
    } else if (std.mem.eql(u8, cmd, "coldchain")) {
        try runColdchain(init.io, arena, out, err, args);
    } else if (std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        try printUsage(out);
    } else {
        try printUsage(err);
        die(err, 2);
    }
}

// std.process.exit skips deferred flushes; every error exit goes through here so the
// message written to `err` is not lost.
fn die(err: *std.Io.Writer, code: u8) noreturn {
    err.flush() catch {};
    std.process.exit(code);
}

fn printUsage(w: *std.Io.Writer) !void {
    try w.writeAll(
        \\carreir — three-hull HVAC / cold-chain substrate
        \\
        \\Commands:
        \\  psychro <T_db_c> <T_wb_c>
        \\      Compute moist-air state at standard pressure (101.325 kPa).
        \\      Prints humidity ratio, enthalpy, dewpoint.
        \\
        \\  refrigerant <name> T=<celsius>
        \\      Saturation pressure (kPa) for the given temperature.
        \\      Supported names: R-134a R-410A R-32 R-1234yf R-744 R-22 R-290
        \\      R-404A R-407C R-448A R-449A R-454B R-454C. Zeotropic blends print
        \\      bubble (liquid) and dew (vapour) lines and the glide.
        \\
        \\  refrigerant <name> P=<kPa>
        \\      Saturation temperature (Celsius) for the given pressure.
        \\
        \\  coldchain replay <path> [--key-file <path>]
        \\      Verify the HMAC chain on an append-only reefer log.
        \\      The key file holds the raw key bytes or 64 hex characters.
        \\      Without --key-file the all-zero DEMO key is used and a warning
        \\      is printed; an all-zero key in a key file is refused.
        \\
        \\Examples:
        \\  carreir psychro 30 20
        \\  carreir refrigerant R-410A T=5
        \\  carreir coldchain replay /tmp/reefer.ccl
        \\
    );
}

fn runPsychro(out: *std.Io.Writer, err: *std.Io.Writer, args: []const [:0]const u8) !void {
    if (args.len < 4) {
        try printUsage(err);
        die(err, 2);
    }
    const t_db = try std.fmt.parseFloat(f64, args[2]);
    const t_wb = try std.fmt.parseFloat(f64, args[3]);

    const w = try psychrometric.humidityRatioFromWetBulb(t_db, t_wb, psychrometric.standard_pressure_kpa);
    const h = psychrometric.enthalpy(t_db, w);
    const p_w = psychrometric.partialPressureFromHumidityRatio(w, psychrometric.standard_pressure_kpa);
    const p_ws = psychrometric.saturationPressureWaterKPa(t_db);
    const rh = p_w / p_ws;
    const td = psychrometric.dewpoint(t_db, rh);

    try out.print(
        \\T_db    = {d:.3} C
        \\T_wb    = {d:.3} C
        \\W       = {d:.6} kg/kg dry air
        \\h       = {d:.3} kJ/kg dry air
        \\RH      = {d:.3} (fraction)
        \\T_dew   = {d:.3} C
        \\
    , .{ t_db, t_wb, w, h, rh, td });
}

fn runRefrigerant(out: *std.Io.Writer, err: *std.Io.Writer, args: []const [:0]const u8) !void {
    if (args.len < 4) {
        try printUsage(err);
        die(err, 2);
    }
    const name = args[2];
    const fluid = refrigerant.byName(name) orelse {
        try err.writeAll("unknown refrigerant: ");
        try err.writeAll(name);
        try err.writeAll("\nsupported:");
        for (refrigerant.names) |n| try err.print(" {s}", .{n});
        try err.writeAll("\n");
        die(err, 2);
    };

    const spec = args[3];
    if (std.mem.startsWith(u8, spec, "T=")) {
        const t = try std.fmt.parseFloat(f64, spec[2..]);
        const p = try refrigerant.saturationPressureKPa(fluid, t);
        if (refrigerant.isZeotropic(fluid)) {
            const pb = try refrigerant.pressureKPa(fluid, .bubble, t);
            try out.print("{s} T={d:.3} C  =>  P_sat = {d:.3} kPa (dew line)\n", .{ name, t, p });
            try out.print("  P_bubble = {d:.3} kPa\n  P_dew    = {d:.3} kPa\n", .{ pb, p });
        } else {
            try out.print("{s} T={d:.3} C  =>  P_sat = {d:.3} kPa\n", .{ name, t, p });
        }
    } else if (std.mem.startsWith(u8, spec, "P=")) {
        const p = try std.fmt.parseFloat(f64, spec[2..]);
        const t = try refrigerant.saturationTemperatureCelsius(fluid, p);
        if (refrigerant.isZeotropic(fluid)) {
            const tb = try refrigerant.temperatureCelsius(fluid, .bubble, p);
            try out.print("{s} P={d:.3} kPa  =>  T_sat = {d:.3} C (dew line)\n", .{ name, p, t });
            try out.print("  T_bubble = {d:.3} C\n  T_dew    = {d:.3} C\n  glide    = {d:.3} K\n", .{ tb, t, t - tb });
        } else {
            try out.print("{s} P={d:.3} kPa  =>  T_sat = {d:.3} C\n", .{ name, p, t });
        }
    } else {
        try printUsage(err);
        die(err, 2);
    }
}

fn runColdchain(io: std.Io, arena: std.mem.Allocator, out: *std.Io.Writer, err: *std.Io.Writer, args: []const [:0]const u8) !void {
    if (args.len < 4 or !std.mem.eql(u8, args[2], "replay")) {
        try printUsage(err);
        die(err, 2);
    }
    const path = args[3];

    var key: []const u8 = &([_]u8{0} ** 32);
    if (args.len == 6 and std.mem.eql(u8, args[4], "--key-file")) {
        key = loadKey(io, arena, args[5]) catch |e| {
            try err.print("key file rejected: {s}\n", .{@errorName(e)});
            die(err, 2);
        };
    } else if (args.len != 4) {
        try printUsage(err);
        die(err, 2);
    } else {
        try err.writeAll("warning: verifying with the all-zero DEMO key; pass --key-file for real logs\n");
    }

    var verified: usize = 0;
    coldchain.replayFile(io, arena, path, key, &verified) catch |e| {
        try err.print("replay FAILED: {s}\n", .{@errorName(e)});
        die(err, 1);
    };

    try out.print("replay OK: {d} entries verified\n", .{verified});
}

/// Read a key file: 64 hex characters (optionally newline-terminated) or raw bytes.
/// Refuses empty and all-zero keys, so a demo key can never pass as a real one.
fn loadKey(io: std.Io, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4096));
    const trimmed = std.mem.trim(u8, raw, " \r\n\t");
    var key: []const u8 = raw;
    if (trimmed.len == 64) {
        const buf = try arena.alloc(u8, 32);
        if (std.fmt.hexToBytes(buf, trimmed)) |k| key = k else |_| {}
    }
    if (key.len == 0) return error.EmptyKey;
    for (key) |b| {
        if (b != 0) return key;
    }
    return error.ZeroKey;
}
