// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

const std = @import("std");

const auxv = @import("auxv.zig");
const config = @import("config.zig");
const elf = @import("elf.zig");
const print = @import("print.zig");
const proc = @import("proc.zig");
const types = @import("types.zig");
const test_util = @import("test_util.zig");

const testing = std.testing;

pub const rubyopt_env_var_name = "RUBYOPT";
pub const ruby_additional_gem_path_env_var_name = "OTEL_RUBY_ADDITIONAL_GEM_PATH";

// Packaging contract: within the libc-specific directory (e.g. <prefix>/glibc) the package must provide a
// stable, version-independent entry file at this relative path (a real file or a symlink to the versioned gem).
// The injector requires this absolute path via `RUBYOPT=-r ...`; the gem then loads the rest of the
// OpenTelemetry gems from OTEL_RUBY_ADDITIONAL_GEM_PATH, which we point at the same directory.
const ruby_entry_file_relative_path = "opentelemetry-auto-instrumentation.rb";

var libc_info: ?types.LibCInfo = null;

pub fn setLibcInfo(info: types.LibCInfo) void {
    libc_info = info;
}

/// Whether the current process should receive the Ruby auto-instrumentation.
pub const Eligibility = enum {
    /// A Ruby process at or above the minimum version, or any process when the version check is turned off.
    eligible,
    /// Not an MRI process: shells, wrapper scripts, other runtimes, JRuby. Each Ruby process they start runs the
    /// injector again, so leaving them alone loses nothing.
    not_ruby,
    /// A Ruby process older than the minimum version, which the agent would crash at startup.
    unsupported,
};

var eligibility_cache: ?Eligibility = null;

/// Determines, once per process, whether it should receive the Ruby auto-instrumentation. Detection reads
/// /proc/self/maps in Ruby processes, so callers run their cheaper checks first.
fn determineEligibility(io: std.Io, configuration: config.InjectorConfiguration) Eligibility {
    if (eligibility_cache) |eligibility| return eligibility;
    const eligibility = computeEligibility(
        io,
        configuration.ruby_auto_instrumentation_minimum_ruby_version,
        detectRubyVersion,
    );
    eligibility_cache = eligibility;
    return eligibility;
}

fn computeEligibility(
    io: std.Io,
    minimum_ruby_version_value: []const u8,
    comptime detect_ruby_version: fn (std.Io) ?RubyVersion,
) Eligibility {
    const minimum = parseMinimumRubyVersion(minimum_ruby_version_value) orelse invalid: {
        print.printError(
            "Invalid minimum Ruby version \"{s}\", using the default minimum version {s} instead.",
            .{ minimum_ruby_version_value, config.default_ruby_auto_instrumentation_minimum_ruby_version },
        );
        break :invalid parseMinimumRubyVersion(config.default_ruby_auto_instrumentation_minimum_ruby_version).?;
    };

    const minimum_version = switch (minimum) {
        // A minimum of zero turns the gate off entirely: no detection runs and every process is injected, as before
        // the gate existed. Whoever would rather have the telemetry than the protection can opt into that.
        .disabled => {
            print.printDebug("Skipping Ruby version detection because the minimum Ruby version is set to 0.", .{});
            return .eligible;
        },
        .version => |version| version,
    };

    const version = detect_ruby_version(io) orelse {
        // This runs for every process on a host with Ruby instrumentation configured, so keep it at debug.
        print.printDebug("Skipping the injection of the Ruby OpenTelemetry auto-instrumentation because no Ruby interpreter is loaded.", .{});
        return .not_ruby;
    };

    if (!version.atLeast(minimum_version)) {
        print.printInfo(
            "Skipping the injection of the Ruby OpenTelemetry auto-instrumentation because Ruby {d}.{d} is older than the minimum supported version {d}.{d}.",
            .{ version.major, version.minor, minimum_version.major, minimum_version.minor },
        );
        return .unsupported;
    }
    return .eligible;
}

// Detects the version of the Ruby interpreter running in the current process.
//
// MRI exports its version in its public C API (include/ruby/version.h) as `const int ruby_api_version[3]`, for
// example `{3, 3, 0}`. The symbol lives in libruby.so for interpreters built with --enable-shared (distribution
// packages, the official container images), and in the executable itself for static builds (the default of
// ruby-build, and therefore of rbenv, asdf, and mise). In both cases the object is mapped and relocated before the
// injector's constructor runs, and the symbol is read-only data that needs no initialization, so it can be read
// straight from memory without loading anything. The executable is found through the program headers in the
// auxiliary vector, and libruby.so through /proc/self/maps, which is only read when the executable needs libruby.
//
// No other process exports this symbol: not shells or the wrapper scripts that later exec Ruby (Fedora's
// /usr/bin/ruby is one), and not Ruby implementations other than MRI, such as JRuby (a JVM) or TruffleRuby.

const ruby_api_version_symbol = "ruby_api_version";

const RubyVersion = struct {
    major: u32,
    minor: u32,

    pub fn atLeast(self: RubyVersion, minimum: RubyVersion) bool {
        return self.major > minimum.major or (self.major == minimum.major and self.minor >= minimum.minor);
    }
};

const MinimumRubyVersion = union(enum) {
    /// Version detection is turned off: every process is treated as an eligible Ruby process.
    disabled,
    version: RubyVersion,
};

/// Parses a minimum Ruby version given as `<major>.<minor>` or `<major>`, ignoring surrounding whitespace. `0` turns
/// the check off. Returns null for anything else.
fn parseMinimumRubyVersion(value: []const u8) ?MinimumRubyVersion {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) return null;

    var parts = std.mem.splitScalar(u8, trimmed, '.');
    const major = parseVersionComponent(parts.next().?) orelse return null;
    const minor = if (parts.next()) |part| parseVersionComponent(part) orelse return null else 0;
    if (parts.next() != null) return null;

    if (major == 0 and minor == 0) return .disabled;
    return .{ .version = .{ .major = major, .minor = minor } };
}

fn parseVersionComponent(component: []const u8) ?u32 {
    if (component.len == 0) return null;
    for (component) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    return std.fmt.parseInt(u32, component, 10) catch null;
}

/// Reads the Ruby version from a memory range holding a mapped ELF object, or returns null when the object does not
/// export `ruby_api_version`.
const ReadRubyVersionFn = fn (start: usize, end: usize) ?RubyVersion;

/// Returns the version of the Ruby interpreter loaded in the current process, or null when the process is not running
/// MRI, or its version cannot be read.
fn detectRubyVersion(io: std.Io) ?RubyVersion {
    // The main executable is located through the program headers the kernel reports in the auxiliary vector, like the
    // dynamic linker does.
    const executable = elf.ElfDynLib.openMainExecutable(auxv.getauxval(std.elf.AT.PHDR), auxv.getauxval(std.elf.AT.PHNUM)) catch |err| {
        print.printDebug("Ruby version detection: cannot inspect the executable: {}", .{err});
        return null;
    };
    return detectRubyVersionOfExecutable(io, &executable, proc.self_maps_path, readRubyVersionFromMemory);
}

/// Reads the version from the executable when Ruby is statically linked into it, or from libruby when the executable
/// needs it. The dynamic linker maps libruby before the injector runs, so an executable that does not need it is not
/// Ruby, and /proc/self/maps is not read at all, like Node.js detection does with libnode.so.
fn detectRubyVersionOfExecutable(
    io: std.Io,
    executable: *const elf.ElfDynLib,
    maps_path: []const u8,
    comptime read_ruby_version: ReadRubyVersionFn,
) ?RubyVersion {
    if (executable.lookup([*]const c_int, ruby_api_version_symbol)) |api_version| {
        const version = versionFromApiVersion(api_version[0..3]) orelse return null;
        print.printDebug("Ruby version detection: found Ruby {d}.{d} in the executable.", .{ version.major, version.minor });
        return version;
    }
    if (!needsLibruby(executable)) return null;
    return detectRubyVersionFromMaps(io, maps_path, read_ruby_version) catch |err| {
        print.printDebug("Ruby version detection: cannot read \"{s}\": {}", .{ maps_path, err });
        return null;
    };
}

/// Matches the DT_NEEDED entry of libruby across distributions, with the same naming schemes as isLibruby.
fn needsLibruby(executable: *const elf.ElfDynLib) bool {
    return executable.needsLibraryWithPrefix("libruby.so") or executable.needsLibraryWithPrefix("libruby-");
}

/// Looks for libruby in /proc/self/maps and reads the version from where it is mapped.
fn detectRubyVersionFromMaps(io: std.Io, maps_path: []const u8, comptime read_ruby_version: ReadRubyVersionFn) !?RubyVersion {
    const file = try std.Io.Dir.openFileAbsolute(io, maps_path, .{});
    defer file.close(io);

    var buffer: [8192]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);

    // Only the first mapping of a file holds its ELF image at the start of the range. A later mapping can also have file
    // offset 0, when a segment starts on the first page of the file: objects linked for 2 MiB pages map their data
    // segment that way. Read from there, the ELF header looks valid, but the addresses it leads to are not mapped.
    var previous_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var previous_path: []const u8 = "";
    while (try takeDelimiterSkippingOverlyLong(&reader.interface, '\n')) |line| {
        const candidate = candidateFromMapsLine(line) orelse continue;
        if (std.mem.eql(u8, candidate.path, previous_path)) continue;
        if (candidate.path.len <= previous_path_buffer.len) {
            @memcpy(previous_path_buffer[0..candidate.path.len], candidate.path);
            previous_path = previous_path_buffer[0..candidate.path.len];
        }
        if (read_ruby_version(candidate.start, candidate.end)) |version| {
            print.printDebug("Ruby version detection: found Ruby {d}.{d} in \"{s}\".", .{ version.major, version.minor, candidate.path });
            return version;
        }
    }
    return null;
}

fn takeDelimiterSkippingOverlyLong(reader: *std.Io.Reader, delimiter: u8) !?[]u8 {
    while (true) {
        return reader.takeDelimiter(delimiter) catch |err| switch (err) {
            // takeDelimiter leaves the stream untouched when it fails this way, so the discard starts at the first
            // byte of the overlong item.
            error.StreamTooLong => {
                _ = reader.discardDelimiterInclusive(delimiter) catch |discard_err| switch (discard_err) {
                    // An unterminated item was the last one, so there is nothing left after it.
                    error.EndOfStream => return null,
                    else => |e| return e,
                };
                continue;
            },
            else => |e| return e,
        };
    }
}

const Candidate = struct { start: usize, end: usize, path: []const u8 };

/// Selects the mappings of libruby.so that can hold its ELF header, which ElfDynLib needs: readable, at file offset 0.
fn candidateFromMapsLine(line: []const u8) ?Candidate {
    var fields = std.mem.tokenizeAny(u8, line, " \t");
    const address_range = fields.next() orelse return null;
    const permissions = fields.next() orelse return null;
    const offset = fields.next() orelse return null;
    // Skip the device and inode fields.
    for (0..2) |_| _ = fields.next() orelse return null;

    // The kernel appends " (deleted)" to the path when the file has been replaced since it was mapped, which happens
    // to a long-running process across a Ruby package upgrade.
    const deleted_suffix = " (deleted)";
    var path = std.mem.trim(u8, fields.rest(), " \t\r");
    if (std.mem.endsWith(u8, path, deleted_suffix)) {
        path = path[0 .. path.len - deleted_suffix.len];
    }
    if (!std.fs.path.isAbsolute(path)) return null;
    if (!isLibruby(std.fs.path.basename(path))) return null;

    if (permissions.len == 0 or permissions[0] != 'r') return null;
    const file_offset = std.fmt.parseInt(usize, offset, 16) catch return null;
    if (file_offset != 0) return null;

    const separator = std.mem.indexOfScalar(u8, address_range, '-') orelse return null;
    const start = std.fmt.parseInt(usize, address_range[0..separator], 16) catch return null;
    const end = std.fmt.parseInt(usize, address_range[separator + 1 ..], 16) catch return null;
    if (end <= start) return null;

    return .{ .start = start, .end = end, .path = path };
}

/// Matches the shared Ruby library across distributions: libruby.so.3.3 (official images, Fedora, Alpine),
/// libruby-3.1.so.3.1 (Debian, Ubuntu).
fn isLibruby(basename: []const u8) bool {
    return std.mem.startsWith(u8, basename, "libruby") and std.mem.indexOf(u8, basename, ".so") != null;
}

fn readRubyVersionFromMemory(start: usize, end: usize) ?RubyVersion {
    const elf_lib = elf.ElfDynLib.open(start, end) catch |err| {
        print.printDebug("Ruby version detection: cannot open the mapped range {x}-{x} as an ELF object: {}", .{ start, end, err });
        return null;
    };
    const api_version = elf_lib.lookup([*]const c_int, ruby_api_version_symbol) orelse return null;
    return versionFromApiVersion(api_version[0..3]);
}

/// Validates the `{major, minor, teeny}` triple, so that a symbol that only happens to share the name cannot pass for
/// a Ruby version.
fn versionFromApiVersion(api_version: []const c_int) ?RubyVersion {
    const major = api_version[0];
    const minor = api_version[1];
    if (major < 1 or major > 99 or minor < 0 or minor > 99) return null;
    return .{ .major = @intCast(major), .minor = @intCast(minor) };
}

/// Returns the modified value for RUBYOPT, including the `-r <entry file>` flag, based on the original value of
/// RUBYOPT. Returns null if Ruby auto-instrumentation is disabled, unconfigured, the libc flavor is unknown,
/// `existing_gem_path` is a user-provided value, or the entry file cannot be accessed.
///
/// In a process that is not an eligible Ruby (an older Ruby, JRuby, TruffleRuby, or no Ruby at all), returns RUBYOPT
/// without the `-r <entry file>` flag instead, when it carries one: a parent process may have passed it on, for
/// example a supported Ruby starting an older one. An eligible Ruby started further down adds the flag again.
///
/// The caller is responsible for freeing the returned string (unless the result is passed on to setenv and needs to
/// stay in memory).
pub fn checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue(
    io: std.Io,
    gpa: std.mem.Allocator,
    original_value_optional: ?[:0]const u8,
    existing_gem_path: ?[]const u8,
    configuration: config.InjectorConfiguration,
) ?[:0]u8 {
    const libc_dir = determineLibcDir(gpa, configuration) orelse return null;
    defer gpa.free(libc_dir);

    const entry_file = std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ libc_dir, ruby_entry_file_relative_path }, 0) catch |err| {
        print.printError("Cannot allocate memory to manipulate the value of \"{s}\": {}", .{ rubyopt_env_var_name, err });
        return null;
    };
    defer gpa.free(entry_file);

    switch (determineEligibility(io, configuration)) {
        .eligible => {},
        .not_ruby, .unsupported => {
            const original_value = original_value_optional orelse return null;
            return getRubyoptValueWithoutRequire(gpa, original_value, entry_file);
        },
    }

    // The two Ruby env vars are a coupled pair: our entry file requires its bundled OpenTelemetry dependencies from
    // OTEL_RUBY_ADDITIONAL_GEM_PATH. If the user has pre-set the gem path, we respect their value -- so we must also
    // skip RUBYOPT here to avoid a hybrid boot where our entry file loads but its dependencies resolve against the
    // user's path (LoadError on every Ruby process). A gem path pointing at our own directory was passed on by a
    // parent process we injected into, not set by the user.
    if (existing_gem_path) |gem_path| {
        if (!std.mem.eql(u8, gem_path, libc_dir)) {
            print.printInfo("Skipping the injection of the Ruby OpenTelemetry auto-instrumentation because \"{s}\" is already set to a user-provided value.", .{ruby_additional_gem_path_env_var_name});
            return null;
        }
    }

    // Stand down if the entry file does not exist; requiring a missing file would crash the Ruby process at startup.
    std.Io.Dir.cwd().access(io, entry_file, .{}) catch |err| {
        print.printError("Skipping the injection of the Ruby OpenTelemetry auto-instrumentation in \"{s}\" because of an issue accessing the entry point at \"{s}\": {}", .{ rubyopt_env_var_name, entry_file, err });
        return null;
    };

    const require_flag = std.fmt.allocPrintSentinel(gpa, "-r {s}", .{entry_file}, 0) catch |err| {
        print.printError("Cannot allocate memory to manipulate the value of \"{s}\": {}", .{ rubyopt_env_var_name, err });
        return null;
    };

    return getModifiedRubyoptValue(gpa, original_value_optional, require_flag, entry_file);
}

/// Returns the value for OTEL_RUBY_ADDITIONAL_GEM_PATH (the libc-specific gem directory) so the auto-instrumentation
/// gem can locate its bundled OpenTelemetry dependencies. Returns null under the same conditions as
/// checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue -- in particular, the entry file must exist and the
/// process must be an eligible Ruby process. The two env vars share a gate so we never inject one without the other.
///
/// The caller is responsible for freeing the returned string (unless it is passed on to setenv).
pub fn getRubyAdditionalGemPath(
    io: std.Io,
    gpa: std.mem.Allocator,
    configuration: config.InjectorConfiguration,
) ?[:0]u8 {
    const libc_dir = determineLibcDir(gpa, configuration) orelse return null;

    const entry_file = std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ libc_dir, ruby_entry_file_relative_path }, 0) catch |err| {
        print.printError("Cannot allocate memory to manipulate the value of \"{s}\": {}", .{ ruby_additional_gem_path_env_var_name, err });
        gpa.free(libc_dir);
        return null;
    };
    defer gpa.free(entry_file);

    std.Io.Dir.cwd().access(io, entry_file, .{}) catch |err| {
        print.printError("Skipping the injection of the Ruby OpenTelemetry auto-instrumentation in \"{s}\" because of an issue accessing the entry point at \"{s}\": {}", .{ ruby_additional_gem_path_env_var_name, entry_file, err });
        gpa.free(libc_dir);
        return null;
    };

    if (determineEligibility(io, configuration) != .eligible) {
        gpa.free(libc_dir);
        return null;
    }

    return libc_dir;
}

/// Resolves <prefix>/<libc flavor> and returns it, or null if disabled, unconfigured, the prefix
/// contains whitespace, or the libc flavor is unknown.
fn determineLibcDir(gpa: std.mem.Allocator, configuration: config.InjectorConfiguration) ?[:0]u8 {
    if (configuration.auto_instrumentation_disabled.ruby) {
        print.printInfo("Skipping the injection of the Ruby OpenTelemetry auto-instrumentation because it has been explicitly disabled.", .{});
        return null;
    }
    if (configuration.ruby_auto_instrumentation_agent_path_prefix.len == 0) {
        // The default state on hosts that have the injector but no ruby.conf drop-in. This runs for every
        // process on the host, so keep the log at debug to avoid flooding operator logs with an intentional
        // no-op.
        print.printDebug("Skipping the injection of the Ruby OpenTelemetry auto-instrumentation because it has not been configured (no path prefix set).", .{});
        return null;
    }

    // Ruby tokenizes RUBYOPT on whitespace like a command line, so a prefix containing whitespace would
    // either crash every Ruby process with "invalid switch in RUBYOPT" (benign misconfig) or, worse, let
    // an attacker inject additional Ruby switches such as `-I<dir>` to hijack $LOAD_PATH (security). Reject
    // whitespace at composition time and stand down.
    for (configuration.ruby_auto_instrumentation_agent_path_prefix) |c| {
        if (std.ascii.isWhitespace(c)) {
            print.printError("Skipping the injection of the Ruby OpenTelemetry auto-instrumentation because the configured path prefix \"{s}\" contains a whitespace character; whitespace in the prefix would break Ruby's RUBYOPT tokenization.", .{configuration.ruby_auto_instrumentation_agent_path_prefix});
            return null;
        }
    }

    if (libc_info == null) {
        print.printError("invariant violated: libc info has not been set prior to calling determineLibcDir().", .{});
        return null;
    }

    // Fail-safe on any libc flavor we don't have a directory suffix for. This covers .UNKNOWN today, and
    // any variant added to LibCFlavor in the future -- an `else => unreachable` here would panic in every
    // process's .init_array on hosts running a newly-supported libc before ruby.zig learns about it.
    const libc_flavor_suffix = switch (libc_info.?.flavor) {
        .GNU => "glibc",
        .MUSL => "musl",
        else => {
            print.printError("Cannot determine libc flavor for Ruby auto-instrumentation: \"{s}\"", .{@tagName(libc_info.?.flavor)});
            return null;
        },
    };

    return std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{
        configuration.ruby_auto_instrumentation_agent_path_prefix, libc_flavor_suffix,
    }, 0) catch |err| {
        print.printError("Cannot allocate memory to manipulate the value of \"{s}\" for libc flavor \"{s}\": {}", .{
            rubyopt_env_var_name, libc_flavor_suffix, err,
        });
        return null;
    };
}

fn getModifiedRubyoptValue(
    gpa: std.mem.Allocator,
    original_value_optional: ?[:0]const u8,
    require_flag: [:0]u8,
    entry_file: []const u8,
) ?[:0]u8 {
    if (original_value_optional) |original_value| {
        if (rubyoptAlreadyRequires(original_value, entry_file)) {
            // Our entry file is already required in RUBYOPT, do nothing. This avoids double injection, e.g. when we
            // inject into a shell entry point that then starts the Ruby process, which inherits the modified env.
            gpa.free(require_flag);
            return null;
        }

        // RUBYOPT is already set, prepend our `-r ...` flag to the original value.
        defer gpa.free(require_flag);
        return std.fmt.allocPrintSentinel(gpa, "{s} {s}", .{ require_flag, original_value }, 0) catch |err| {
            print.printError("Cannot allocate memory to manipulate the value of \"{s}\": {}", .{ rubyopt_env_var_name, err });
            return null;
        };
    }

    // RUBYOPT is not set, simply return the `-r ...` flag.
    return require_flag[0..];
}

/// Returns true when `rubyopt_value` already requires `entry_file` via `-r`. Mirrors Ruby's RUBYOPT
/// parsing: whitespace-tokenized, and each `-r` token can be followed by the path as the next token
/// (`-r PATH`) or attached to the flag (`-rPATH`). Substring matching is not enough -- a coincidental
/// `-r <entry_file>.disabled` would falsely suppress our injection, and Ruby's no-space attached form
/// would slip past a `"-r " ++ path` substring check and cause double injection.
fn rubyoptAlreadyRequires(rubyopt_value: []const u8, entry_file: []const u8) bool {
    var tokens = std.mem.tokenizeAny(u8, rubyopt_value, " \t\r\n");
    while (tokens.next()) |token| {
        if (std.mem.eql(u8, token, "-r")) {
            if (tokens.next()) |next_token| {
                if (std.mem.eql(u8, next_token, entry_file)) return true;
            }
        } else if (std.mem.startsWith(u8, token, "-r") and std.mem.eql(u8, token[2..], entry_file)) {
            return true;
        }
    }
    return false;
}

/// Returns `rubyopt_value` without the flags requiring `entry_file`, in either the `-r PATH` or the `-rPATH` form,
/// or null when there is no such flag and RUBYOPT can be left alone. The remaining options keep their order and are
/// separated by single spaces.
fn getRubyoptValueWithoutRequire(gpa: std.mem.Allocator, rubyopt_value: []const u8, entry_file: []const u8) ?[:0]u8 {
    if (!rubyoptAlreadyRequires(rubyopt_value, entry_file)) return null;

    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(gpa);
    doGetRubyoptValueWithoutRequire(gpa, &result, rubyopt_value, entry_file) catch |err| {
        print.printError("Cannot allocate memory to manipulate the value of \"{s}\": {}", .{ rubyopt_env_var_name, err });
        result.deinit(gpa);
        return null;
    };
    print.printInfo("Removing the Ruby OpenTelemetry auto-instrumentation inherited from a parent process from \"{s}\".", .{rubyopt_env_var_name});
    return result.toOwnedSliceSentinel(gpa, 0) catch |err| {
        print.printError("Cannot allocate memory to manipulate the value of \"{s}\": {}", .{ rubyopt_env_var_name, err });
        result.deinit(gpa);
        return null;
    };
}

fn doGetRubyoptValueWithoutRequire(gpa: std.mem.Allocator, result: *std.ArrayList(u8), rubyopt_value: []const u8, entry_file: []const u8) !void {
    var tokens = std.mem.tokenizeAny(u8, rubyopt_value, " \t\r\n");
    while (tokens.next()) |token| {
        if (std.mem.eql(u8, token, "-r")) {
            const next_token = tokens.peek();
            if (next_token != null and std.mem.eql(u8, next_token.?, entry_file)) {
                _ = tokens.next();
                continue;
            }
        } else if (std.mem.startsWith(u8, token, "-r") and std.mem.eql(u8, token[2..], entry_file)) {
            continue;
        }
        if (result.items.len > 0) try result.append(gpa, ' ');
        try result.appendSlice(gpa, token);
    }
}

test "checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue: returns null if ruby instrumentation is disabled" {
    const allocator = testing.allocator;
    _resetState();
    defer _resetState();

    libc_info = test_util.testLibcInfo(.GNU);
    var configuration = try testConfiguration("/some/valid/path", true);
    defer configuration.deinit(allocator);
    const result = checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue(testing.io, allocator, null, null, configuration);
    try test_util.expectWithMessage(result == null, "result == null");
}

test "checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue: returns null if path prefix is empty" {
    const allocator = testing.allocator;
    _resetState();
    defer _resetState();

    libc_info = test_util.testLibcInfo(.GNU);
    var configuration = try testConfiguration("", false);
    defer configuration.deinit(allocator);
    const result = checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue(testing.io, allocator, null, null, configuration);
    try test_util.expectWithMessage(result == null, "result == null");
}

test "checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue: returns null if libc flavor is unknown" {
    const allocator = testing.allocator;
    _resetState();
    defer _resetState();

    libc_info = test_util.testLibcInfo(.UNKNOWN);
    var configuration = try testConfiguration("/some/valid/path", false);
    defer configuration.deinit(allocator);
    const result = checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue(testing.io, allocator, null, null, configuration);
    try test_util.expectWithMessage(result == null, "result == null");
}

test "checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue: returns null if entry file cannot be accessed" {
    const allocator = testing.allocator;
    _resetState();
    defer _resetState();

    libc_info = test_util.testLibcInfo(.GNU);
    var configuration = try testConfiguration("/invalid/path", false);
    defer configuration.deinit(allocator);
    const result = checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue(testing.io, allocator, null, null, configuration);
    try test_util.expectWithMessage(result == null, "result == null");
}

test "checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue: returns null if prefix contains whitespace" {
    const allocator = testing.allocator;
    _resetState();
    defer _resetState();

    libc_info = test_util.testLibcInfo(.GNU);
    // Rejected because a space in the prefix would let Ruby's RUBYOPT tokenizer parse additional switches.
    var configuration_space = try testConfiguration("/opt/OpenTelemetry Injector/ruby", false);
    defer configuration_space.deinit(allocator);
    try test_util.expectWithMessage(
        checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue(testing.io, allocator, null, null, configuration_space) == null,
        "space in prefix -> null",
    );
    // Tab, newline, and carriage return also break RUBYOPT tokenization.
    var configuration_tab = try testConfiguration("/opt/otel\tinjector/ruby", false);
    defer configuration_tab.deinit(allocator);
    try test_util.expectWithMessage(
        checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue(testing.io, allocator, null, null, configuration_tab) == null,
        "tab in prefix -> null",
    );
    var configuration_newline = try testConfiguration("/opt/otel\ninjector/ruby", false);
    defer configuration_newline.deinit(allocator);
    try test_util.expectWithMessage(
        checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue(testing.io, allocator, null, null, configuration_newline) == null,
        "newline in prefix -> null",
    );
    var configuration_cr = try testConfiguration("/opt/otel\rinjector/ruby", false);
    defer configuration_cr.deinit(allocator);
    try test_util.expectWithMessage(
        checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue(testing.io, allocator, null, null, configuration_cr) == null,
        "cr in prefix -> null",
    );
    // Vertical tab and form feed round out ASCII whitespace.
    var configuration_vt = try testConfiguration("/opt/otel\x0binjector/ruby", false);
    defer configuration_vt.deinit(allocator);
    try test_util.expectWithMessage(
        checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue(testing.io, allocator, null, null, configuration_vt) == null,
        "vertical tab in prefix -> null",
    );
    var configuration_ff = try testConfiguration("/opt/otel\x0cinjector/ruby", false);
    defer configuration_ff.deinit(allocator);
    try test_util.expectWithMessage(
        checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue(testing.io, allocator, null, null, configuration_ff) == null,
        "form feed in prefix -> null",
    );
}

test "getRubyAdditionalGemPath: returns <prefix>/glibc for GNU libc" {
    const allocator = testing.allocator;
    _resetState();
    defer _resetState();
    eligibility_cache = .eligible;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.createDir(testing.io, "glibc", .default_dir);
    (try tmp_dir.dir.createFile(testing.io, "glibc/" ++ ruby_entry_file_relative_path, .{})).close(testing.io);
    const prefix = try tmp_dir.dir.realPathFileAlloc(testing.io, ".", allocator);
    defer allocator.free(prefix);

    libc_info = test_util.testLibcInfo(.GNU);
    var configuration = try testConfiguration(prefix, false);
    defer configuration.deinit(allocator);
    const result = getRubyAdditionalGemPath(testing.io, allocator, configuration);
    defer if (result) |v| allocator.free(v);
    const expected = try std.fmt.allocPrint(allocator, "{s}/glibc", .{prefix});
    defer allocator.free(expected);
    try testing.expectEqualStrings(expected, result orelse "-");
}

test "getRubyAdditionalGemPath: returns <prefix>/musl for musl libc" {
    const allocator = testing.allocator;
    _resetState();
    defer _resetState();
    eligibility_cache = .eligible;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.createDir(testing.io, "musl", .default_dir);
    (try tmp_dir.dir.createFile(testing.io, "musl/" ++ ruby_entry_file_relative_path, .{})).close(testing.io);
    const prefix = try tmp_dir.dir.realPathFileAlloc(testing.io, ".", allocator);
    defer allocator.free(prefix);

    libc_info = test_util.testLibcInfo(.MUSL);
    var configuration = try testConfiguration(prefix, false);
    defer configuration.deinit(allocator);
    const result = getRubyAdditionalGemPath(testing.io, allocator, configuration);
    defer if (result) |v| allocator.free(v);
    const expected = try std.fmt.allocPrint(allocator, "{s}/musl", .{prefix});
    defer allocator.free(expected);
    try testing.expectEqualStrings(expected, result orelse "-");
}

test "getRubyAdditionalGemPath: returns null if entry file cannot be accessed" {
    const allocator = testing.allocator;
    _resetState();
    defer _resetState();

    libc_info = test_util.testLibcInfo(.GNU);
    var configuration = try testConfiguration("/invalid/path", false);
    defer configuration.deinit(allocator);
    const result = getRubyAdditionalGemPath(testing.io, allocator, configuration);
    try test_util.expectWithMessage(result == null, "result == null");
}

test "getModifiedRubyoptValue: returns -r flag if original value is unset" {
    const allocator = testing.allocator;
    const entry_file = "/usr/lib/opentelemetry/ruby/glibc/opentelemetry-auto-instrumentation.rb";
    const require_flag = try std.fmt.allocPrintSentinel(allocator, "-r {s}", .{entry_file}, 0);
    const result = getModifiedRubyoptValue(allocator, null, require_flag, entry_file);
    defer if (result) |v| allocator.free(v);
    try testing.expectEqualStrings(
        "-r /usr/lib/opentelemetry/ruby/glibc/opentelemetry-auto-instrumentation.rb",
        result orelse "-",
    );
}

test "getModifiedRubyoptValue: prepends -r flag if original value exists" {
    const allocator = testing.allocator;
    const original_value: [:0]const u8 = "--enable-frozen-string-literal"[0.. :0];
    const entry_file = "/opt/otel/ruby/glibc/opentelemetry-auto-instrumentation.rb";
    const require_flag = try std.fmt.allocPrintSentinel(allocator, "-r {s}", .{entry_file}, 0);
    const result = getModifiedRubyoptValue(allocator, original_value, require_flag, entry_file);
    defer if (result) |v| allocator.free(v);
    try testing.expectEqualStrings(
        "-r /opt/otel/ruby/glibc/opentelemetry-auto-instrumentation.rb --enable-frozen-string-literal",
        result orelse "-",
    );
}

test "getModifiedRubyoptValue: does nothing if our -r flag is already present (space form)" {
    const allocator = testing.allocator;
    const original_value: [:0]const u8 = "--yjit -r /opt/otel/ruby/glibc/opentelemetry-auto-instrumentation.rb --enable-frozen-string-literal"[0.. :0];
    const entry_file = "/opt/otel/ruby/glibc/opentelemetry-auto-instrumentation.rb";
    const require_flag = try std.fmt.allocPrintSentinel(allocator, "-r {s}", .{entry_file}, 0);
    const result = getModifiedRubyoptValue(allocator, original_value, require_flag, entry_file);
    try test_util.expectWithMessage(result == null, "result == null");
}

test "getModifiedRubyoptValue: does nothing if our -r flag is already present (attached -rPATH form)" {
    const allocator = testing.allocator;
    // Ruby accepts `-rPATH` (no space between flag and path) as an equivalent to `-r PATH`.
    const original_value: [:0]const u8 = "--yjit -r/opt/otel/ruby/glibc/opentelemetry-auto-instrumentation.rb --enable-frozen-string-literal"[0.. :0];
    const entry_file = "/opt/otel/ruby/glibc/opentelemetry-auto-instrumentation.rb";
    const require_flag = try std.fmt.allocPrintSentinel(allocator, "-r {s}", .{entry_file}, 0);
    const result = getModifiedRubyoptValue(allocator, original_value, require_flag, entry_file);
    try test_util.expectWithMessage(result == null, "result == null");
}

test "getModifiedRubyoptValue: prepends when RUBYOPT contains our path as a substring of a different token" {
    const allocator = testing.allocator;
    // A coincidental `-r <entry_file>.disabled` must not suppress our injection.
    const entry_file = "/opt/otel/ruby/glibc/opentelemetry-auto-instrumentation.rb";
    const original_value: [:0]const u8 = "-r /opt/otel/ruby/glibc/opentelemetry-auto-instrumentation.rb.disabled"[0.. :0];
    const require_flag = try std.fmt.allocPrintSentinel(allocator, "-r {s}", .{entry_file}, 0);
    const result = getModifiedRubyoptValue(allocator, original_value, require_flag, entry_file);
    defer if (result) |v| allocator.free(v);
    try testing.expectEqualStrings(
        "-r /opt/otel/ruby/glibc/opentelemetry-auto-instrumentation.rb -r /opt/otel/ruby/glibc/opentelemetry-auto-instrumentation.rb.disabled",
        result orelse "-",
    );
}

/// Builds a minimal InjectorConfiguration for unit tests. Only the Ruby-relevant fields are meaningful.
fn testConfiguration(path_prefix: []const u8, disabled: bool) std.mem.Allocator.Error!config.InjectorConfiguration {
    var configuration = config.InjectorConfiguration.initEmpty(testing.allocator);
    configuration.ruby_auto_instrumentation_agent_path_prefix = try testing.allocator.dupe(u8, path_prefix);
    configuration.ruby_auto_instrumentation_minimum_ruby_version = try testing.allocator.dupe(u8, config.default_ruby_auto_instrumentation_minimum_ruby_version);
    configuration.auto_instrumentation_disabled.ruby = disabled;
    return configuration;
}

/// Only used for unit tests.
fn _resetState() void {
    libc_info = null;
    eligibility_cache = null;
}

fn detectRuby3_1(_: std.Io) ?RubyVersion {
    return .{ .major = 3, .minor = 1 };
}

fn detectRuby3_3(_: std.Io) ?RubyVersion {
    return .{ .major = 3, .minor = 3 };
}

fn detectRuby4_0(_: std.Io) ?RubyVersion {
    return .{ .major = 4, .minor = 0 };
}

fn detectNoRuby(_: std.Io) ?RubyVersion {
    return null;
}

test "computeEligibility: Ruby at or above the minimum is eligible" {
    try testing.expectEqual(Eligibility.eligible, computeEligibility(testing.io, "3.3", detectRuby3_3));
    try testing.expectEqual(Eligibility.eligible, computeEligibility(testing.io, "3.3", detectRuby4_0));
    try testing.expectEqual(Eligibility.eligible, computeEligibility(testing.io, "3", detectRuby3_1));
}

test "computeEligibility: Ruby below the minimum is unsupported" {
    try testing.expectEqual(Eligibility.unsupported, computeEligibility(testing.io, "3.3", detectRuby3_1));
    try testing.expectEqual(Eligibility.unsupported, computeEligibility(testing.io, "4", detectRuby3_3));
}

test "computeEligibility: a process without a detectable Ruby is not Ruby" {
    try testing.expectEqual(Eligibility.not_ruby, computeEligibility(testing.io, "3.3", detectNoRuby));
}

test "computeEligibility: a minimum of 0 makes every process eligible" {
    try testing.expectEqual(Eligibility.eligible, computeEligibility(testing.io, "0", detectNoRuby));
    try testing.expectEqual(Eligibility.eligible, computeEligibility(testing.io, "0", detectRuby3_1));
}

test "computeEligibility: an invalid minimum falls back to the default minimum" {
    try testing.expectEqual(Eligibility.unsupported, computeEligibility(testing.io, "banana", detectRuby3_1));
    try testing.expectEqual(Eligibility.eligible, computeEligibility(testing.io, "banana", detectRuby3_3));
}

fn expectRubyoptWithoutRequire(expected: ?[]const u8, rubyopt_value: []const u8) !void {
    const result = getRubyoptValueWithoutRequire(testing.allocator, rubyopt_value, "/opt/otel/ruby/glibc/opentelemetry-auto-instrumentation.rb");
    defer if (result) |v| testing.allocator.free(v);
    if (expected) |e| {
        try testing.expectEqualStrings(e, result orelse "<null>");
    } else {
        try testing.expect(result == null);
    }
}

test "getRubyoptValueWithoutRequire: removes the -r PATH form and keeps other options" {
    try expectRubyoptWithoutRequire("-W0", "-r /opt/otel/ruby/glibc/opentelemetry-auto-instrumentation.rb -W0");
    try expectRubyoptWithoutRequire("-W0 -rjson", "-W0  -r /opt/otel/ruby/glibc/opentelemetry-auto-instrumentation.rb\t-rjson");
}

test "getRubyoptValueWithoutRequire: removes the attached -rPATH form" {
    try expectRubyoptWithoutRequire("-W0", "-W0 -r/opt/otel/ruby/glibc/opentelemetry-auto-instrumentation.rb");
}

test "getRubyoptValueWithoutRequire: returns an empty value when only the flag was set" {
    try expectRubyoptWithoutRequire("", "-r /opt/otel/ruby/glibc/opentelemetry-auto-instrumentation.rb");
}

test "getRubyoptValueWithoutRequire: returns null when RUBYOPT does not require the entry file" {
    try expectRubyoptWithoutRequire(null, "-W0 -rjson");
    try expectRubyoptWithoutRequire(null, "-r /opt/otel/ruby/glibc/opentelemetry-auto-instrumentation.rb.disabled");
}

fn testEntryPointPrefix(tmp_dir: *testing.TmpDir) ![:0]u8 {
    try tmp_dir.dir.createDir(testing.io, "glibc", .default_dir);
    (try tmp_dir.dir.createFile(testing.io, "glibc/" ++ ruby_entry_file_relative_path, .{})).close(testing.io);
    return tmp_dir.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
}

test "checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue: strips the inherited flag in ineligible processes" {
    const allocator = testing.allocator;
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const prefix = try testEntryPointPrefix(&tmp_dir);
    defer allocator.free(prefix);
    var configuration = try testConfiguration(prefix, false);
    defer configuration.deinit(allocator);
    const inherited = try std.fmt.allocPrintSentinel(allocator, "-r {s}/glibc/{s} -W0", .{ prefix, ruby_entry_file_relative_path }, 0);
    defer allocator.free(inherited);

    for ([_]Eligibility{ .not_ruby, .unsupported }) |eligibility| {
        _resetState();
        defer _resetState();
        libc_info = test_util.testLibcInfo(.GNU);
        eligibility_cache = eligibility;
        const result = checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue(testing.io, allocator, inherited, prefix, configuration);
        defer if (result) |v| allocator.free(v);
        try testing.expectEqualStrings("-W0", result orelse "<null>");
        try testing.expect(getRubyAdditionalGemPath(testing.io, allocator, configuration) == null);
    }
}

test "checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue: leaves RUBYOPT alone in ineligible processes without the flag" {
    const allocator = testing.allocator;
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const prefix = try testEntryPointPrefix(&tmp_dir);
    defer allocator.free(prefix);
    var configuration = try testConfiguration(prefix, false);
    defer configuration.deinit(allocator);

    for ([_]Eligibility{ .not_ruby, .unsupported }) |eligibility| {
        _resetState();
        defer _resetState();
        libc_info = test_util.testLibcInfo(.GNU);
        eligibility_cache = eligibility;
        try testing.expect(checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue(testing.io, allocator, null, null, configuration) == null);
        try testing.expect(checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue(testing.io, allocator, "-W0", null, configuration) == null);
    }
}

test "parseMinimumRubyVersion: accepts major and major.minor" {
    try testing.expectEqualDeep(MinimumRubyVersion{ .version = .{ .major = 3, .minor = 3 } }, parseMinimumRubyVersion("3.3").?);
    try testing.expectEqualDeep(MinimumRubyVersion{ .version = .{ .major = 3, .minor = 2 } }, parseMinimumRubyVersion(" 3.2\n").?);
    try testing.expectEqualDeep(MinimumRubyVersion{ .version = .{ .major = 4, .minor = 0 } }, parseMinimumRubyVersion("4").?);
    try testing.expectEqualDeep(MinimumRubyVersion{ .version = .{ .major = 3, .minor = 10 } }, parseMinimumRubyVersion("3.10").?);
}

test "parseMinimumRubyVersion: zero turns the check off" {
    try testing.expectEqualDeep(MinimumRubyVersion.disabled, parseMinimumRubyVersion("0").?);
    try testing.expectEqualDeep(MinimumRubyVersion.disabled, parseMinimumRubyVersion("0.0").?);
}

test "parseMinimumRubyVersion: rejects anything else" {
    for ([_][]const u8{ "", "  ", "3.", ".3", "3.3.0", "v3.3", "3.x", "-1", "3 .3", "99999999999" }) |value| {
        try testing.expect(parseMinimumRubyVersion(value) == null);
    }
}

test "RubyVersion.atLeast compares major before minor" {
    const minimum = RubyVersion{ .major = 3, .minor = 3 };
    try testing.expect((RubyVersion{ .major = 3, .minor = 3 }).atLeast(minimum));
    try testing.expect((RubyVersion{ .major = 3, .minor = 4 }).atLeast(minimum));
    try testing.expect((RubyVersion{ .major = 4, .minor = 0 }).atLeast(minimum));
    try testing.expect(!(RubyVersion{ .major = 3, .minor = 2 }).atLeast(minimum));
    try testing.expect(!(RubyVersion{ .major = 2, .minor = 7 }).atLeast(minimum));
}

test "candidateFromMapsLine: selects the first mapping of libruby across naming schemes" {
    const official = candidateFromMapsLine("ffff8a000000-ffff8a100000 r--p 00000000 fe:01 123 /usr/local/lib/libruby.so.3.3").?;
    try testing.expectEqual(@as(usize, 0xffff8a000000), official.start);
    try testing.expectEqual(@as(usize, 0xffff8a100000), official.end);
    try testing.expectEqualStrings("/usr/local/lib/libruby.so.3.3", official.path);

    const debian = candidateFromMapsLine("7f0000000000-7f0000100000 r-xp 00000000 08:01 42 /usr/lib/x86_64-linux-gnu/libruby-3.1.so.3.1").?;
    try testing.expectEqualStrings("/usr/lib/x86_64-linux-gnu/libruby-3.1.so.3.1", debian.path);

    const deleted = candidateFromMapsLine("1000-2000 r--p 00000000 08:01 1 /lib64/libruby.so.3.4 (deleted)").?;
    try testing.expectEqualStrings("/lib64/libruby.so.3.4", deleted.path);
}

test "candidateFromMapsLine: skips everything else" {
    for ([_][]const u8{
        // Not the first mapping of the object.
        "ffff8a100000-ffff8a300000 r-xp 00100000 fe:01 123 /usr/local/lib/libruby.so.3.3",
        // Not readable.
        "ffff8a000000-ffff8a100000 ---p 00000000 fe:01 123 /usr/local/lib/libruby.so.3.3",
        // Other libraries.
        "ffff8a000000-ffff8a100000 r--p 00000000 fe:01 9 /usr/lib/aarch64-linux-gnu/libc.so.6",
        "ffff8a000000-ffff8a100000 r--p 00000000 fe:01 9 /usr/lib/librubberband.so.2",
        // Anonymous and pseudo mappings.
        "ffff8a000000-ffff8a100000 rw-p 00000000 00:00 0 ",
        "ffff8a000000-ffff8a100000 rw-p 00000000 00:00 0 [heap]",
        // Executables, including Ruby: static builds are read through the program headers instead.
        "aaaa00000000-aaaa00400000 r-xp 00000000 fe:01 7 /usr/bin/bash",
        "aaaa00000000-aaaa00400000 r-xp 00000000 fe:01 7 /usr/local/bin/ruby",
        // Malformed.
        "ffff8a000000 r--p 00000000 fe:01 123 /usr/local/lib/libruby.so.3.3",
        "garbage",
    }) |line| {
        try testing.expect(candidateFromMapsLine(line) == null);
    }
}

test "versionFromApiVersion: validates the triple" {
    try testing.expectEqualDeep(RubyVersion{ .major = 3, .minor = 3 }, versionFromApiVersion(&[_]c_int{ 3, 3, 0 }).?);
    try testing.expect(versionFromApiVersion(&[_]c_int{ 0, 3, 0 }) == null);
    try testing.expect(versionFromApiVersion(&[_]c_int{ 300, 3, 0 }) == null);
    try testing.expect(versionFromApiVersion(&[_]c_int{ 3, -1, 0 }) == null);
}

fn fakeReadRubyVersion(start: usize, end: usize) ?RubyVersion {
    _ = end;
    // Pretend only the mapping at 0x5000 exports ruby_api_version, and that reading from 0x9000, a later mapping of
    // the same file at offset 0, would find it too, as dereferencing it would crash.
    if (start == 0x5000) return .{ .major = 3, .minor = 1 };
    if (start == 0x9000) return .{ .major = 9, .minor = 9 };
    return null;
}

test "detectRubyVersionFromMaps: returns the version of the first candidate that exports it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const maps =
        \\1000-2000 r--p 00000000 08:01 1 /usr/bin/ruby3.1
        \\3000-4000 r--p 00000000 08:01 2 /usr/lib/aarch64-linux-gnu/libc.so.6
        \\5000-6000 r--p 00000000 08:01 3 /usr/lib/aarch64-linux-gnu/libruby-3.1.so.3.1
        \\6000-7000 r-xp 00001000 08:01 3 /usr/lib/aarch64-linux-gnu/libruby-3.1.so.3.1
        \\
    ;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "maps", .data = maps });
    const maps_path = try tmp.dir.realPathFileAlloc(testing.io, "maps", testing.allocator);
    defer testing.allocator.free(maps_path);

    const version = try detectRubyVersionFromMaps(testing.io, maps_path, fakeReadRubyVersion);
    try testing.expectEqualDeep(RubyVersion{ .major = 3, .minor = 1 }, version.?);
}

test "detectRubyVersionFromMaps: returns null for processes without Ruby" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const maps =
        \\1000-2000 r--p 00000000 08:01 1 /usr/bin/dash
        \\3000-4000 r--p 00000000 08:01 2 /usr/lib/aarch64-linux-gnu/libc.so.6
        \\
    ;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "maps", .data = maps });
    const maps_path = try tmp.dir.realPathFileAlloc(testing.io, "maps", testing.allocator);
    defer testing.allocator.free(maps_path);

    try testing.expect(try detectRubyVersionFromMaps(testing.io, maps_path, fakeReadRubyVersion) == null);
}

test "detectRubyVersionFromMaps: reads only the first mapping of a file at offset 0" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Objects linked for 2 MiB pages, like the Java 8 launcher, map their data segment from file offset 0 too.
    const maps =
        \\1000-2000 r--p 00000000 08:01 1 /usr/lib/libruby.so.3.4
        \\2000-3000 r-xp 00001000 08:01 1 /usr/lib/libruby.so.3.4
        \\9000-a000 r--p 00000000 08:01 1 /usr/lib/libruby.so.3.4
        \\
    ;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "maps", .data = maps });
    const maps_path = try tmp.dir.realPathFileAlloc(testing.io, "maps", testing.allocator);
    defer testing.allocator.free(maps_path);

    try testing.expect(try detectRubyVersionFromMaps(testing.io, maps_path, fakeReadRubyVersion) == null);
}

fn detectRubyVersionOfTestImage(needed_library: ?[]const u8) !?RubyVersion {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // fakeReadRubyVersion finds Ruby 3.1 in the libruby mapped at 0x5000.
    const maps =
        \\1000-2000 r--p 00000000 08:01 1 /usr/bin/ruby
        \\5000-6000 r--p 00000000 08:01 3 /usr/lib/libruby.so.3.1
        \\
    ;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "maps", .data = maps });
    const maps_path = try tmp.dir.realPathFileAlloc(testing.io, "maps", testing.allocator);
    defer testing.allocator.free(maps_path);

    var image: test_util.ElfTestImage = undefined;
    image.init(.{ .needed_library = needed_library });
    const executable = try elf.ElfDynLib.openMainExecutable(image.programHeadersAddress(), image.program_headers.len);
    return detectRubyVersionOfExecutable(testing.io, &executable, maps_path, fakeReadRubyVersion);
}

test "detectRubyVersionOfExecutable: reads /proc/self/maps when the executable needs libruby" {
    try testing.expectEqualDeep(RubyVersion{ .major = 3, .minor = 1 }, (try detectRubyVersionOfTestImage("libruby.so.3.1")).?);
    try testing.expectEqualDeep(RubyVersion{ .major = 3, .minor = 1 }, (try detectRubyVersionOfTestImage("libruby-3.1.so.3.1")).?);
}

test "detectRubyVersionOfExecutable: does not read /proc/self/maps when the executable does not need libruby" {
    try testing.expect(try detectRubyVersionOfTestImage(null) == null);
    try testing.expect(try detectRubyVersionOfTestImage("libc.so.6") == null);
    try testing.expect(try detectRubyVersionOfTestImage("librubberband.so.2") == null);
}
