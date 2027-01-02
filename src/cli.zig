//! Command-line parsing for `a`.

const std = @import("std");
const core = @import("core/config.zig");

pub const usage_text =
    \\usage: a [options] [-- command [args...]]
    \\  --version              print version
    \\  --help                 show this help
    \\  --print-terminfo       print the xterm-ghostty terminfo source (for tic -x)
    \\  --backend <drm|headless> override config backend
    \\  --headless            force headless backend
    \\  --dump <path.ppm>     render one frame to a PPM file and exit
    \\  --cols <N>            columns for headless dump (default 80)
    \\  --rows <N>            rows for headless dump (default 24)
    \\  --font <family>       override configured font family
    \\  --size <pt>           override configured font size in points
    \\  --theme <name>        override theme for this run
    \\  --no-system-fonts     use built-in bitmap font (testing)
    \\  --login               legacy root getty mode (spawn/respawn `/bin/login -p`)
    \\  --broker              root console broker (spawn unprivileged greeter/session)
    \\  --greeter             unprivileged login gate renderer (talks to --broker)
    \\  --session             unprivileged user session renderer
    \\  --vt <ttyN>           VT to drive when using the direct DRM backend
    \\Options may also appear after --dump; command after `--` is run in a PTY.
;

pub fn parseBackend(s: []const u8) ?core.Backend {
    if (std.mem.eql(u8, s, "drm")) return .drm;
    if (std.mem.eql(u8, s, "headless")) return .headless;
    return null;
}

pub const Cli = struct {
    backend: ?core.Backend = null,
    dump_path: ?[]const u8 = null,
    cols: u32 = 80,
    rows: u32 = 24,
    font_family: ?[]const u8 = null,
    font_size: ?f32 = null,
    theme_name: ?[]const u8 = null,
    use_system_fonts: bool = true,
    login: bool = false,
    broker: bool = false,
    greeter: bool = false,
    session: bool = false,
    vt: ?[]const u8 = null,
    command: []const []const u8 = &.{},
    show_help: bool = false,
    show_version: bool = false,
    print_terminfo: bool = false,
};

/// Validate a VT name used for /dev/<name> (tty1 .. tty63).
pub fn validVtName(s: []const u8) bool {
    if (!std.mem.startsWith(u8, s, "tty") or s.len <= 3 or s.len > 5) return false;
    const digits = s[3..];
    for (digits) |ch| if (ch < '0' or ch > '9') return false;
    if (digits.len > 1 and digits[0] == '0') return false;
    const n = std.fmt.parseInt(u16, digits, 10) catch return false;
    return n >= 1 and n <= 63;
}

pub fn parseCli(args: []const []const u8) !Cli {
    var cli: Cli = .{};
    var i: usize = 0;
    var cmd_start: ?usize = null;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--")) {
            cmd_start = i + 1;
            break;
        }
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            cli.show_help = true;
        } else if (std.mem.eql(u8, arg, "--version")) {
            cli.show_version = true;
        } else if (std.mem.eql(u8, arg, "--print-terminfo")) {
            cli.print_terminfo = true;
        } else if (std.mem.eql(u8, arg, "--headless")) {
            cli.backend = .headless;
        } else if (std.mem.eql(u8, arg, "--no-system-fonts")) {
            cli.use_system_fonts = false;
        } else if (std.mem.startsWith(u8, arg, "--backend=")) {
            const v = arg["--backend=".len..];
            cli.backend = if (parseBackend(v)) |b| b else return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--backend")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            cli.backend = parseBackend(args[i]) orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--dump")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            cli.dump_path = args[i];
            cli.backend = .headless;
        } else if (std.mem.eql(u8, arg, "--cols")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            cli.cols = std.fmt.parseInt(u32, args[i], 10) catch return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--rows")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            cli.rows = std.fmt.parseInt(u32, args[i], 10) catch return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--font")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            cli.font_family = args[i];
        } else if (std.mem.eql(u8, arg, "--size")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            cli.font_size = std.fmt.parseFloat(f32, args[i]) catch return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--theme")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            cli.theme_name = args[i];
        } else if (std.mem.eql(u8, arg, "--login")) {
            cli.login = true;
        } else if (std.mem.eql(u8, arg, "--broker")) {
            cli.broker = true;
        } else if (std.mem.eql(u8, arg, "--greeter")) {
            cli.greeter = true;
        } else if (std.mem.eql(u8, arg, "--session")) {
            cli.session = true;
        } else if (std.mem.eql(u8, arg, "--vt")) {
            i += 1;
            if (i >= args.len or !validVtName(args[i])) return error.InvalidArguments;
            cli.vt = args[i];
        } else if (std.mem.startsWith(u8, arg, "--vt=")) {
            const v = arg["--vt=".len..];
            if (!validVtName(v)) return error.InvalidArguments;
            cli.vt = v;
        } else {
            return error.InvalidArguments;
        }
    }
    if (cmd_start) |start| cli.command = args[start..];
    if (cli.cols == 0 or cli.rows == 0) return error.InvalidArguments;
    const modes = @as(u8, @intFromBool(cli.login)) + @intFromBool(cli.broker) +
        @intFromBool(cli.greeter) + @intFromBool(cli.session);
    if (modes > 1) return error.InvalidArguments;
    if (cli.login or cli.broker or cli.greeter or cli.session) {
        if (cli.command.len != 0 or cli.backend == .headless or cli.dump_path != null)
            return error.InvalidArguments;
    }
    if ((cli.broker or cli.greeter or cli.session) and cli.vt == null) return error.InvalidArguments;
    return cli;
}
