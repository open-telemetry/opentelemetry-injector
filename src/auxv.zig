const std = @import("std");

const print = @import("print.zig");
const test_util = @import("test_util.zig");

const testing = std.testing;

pub const proc_self_auxv_path: []const u8 = "/proc/self/auxv";

// Need to implement and export this symbol to prevent an unwanted dependency on the `getauxval` symbol from libc, which
// will not be fulfilled when linking to a process that does not include libc itself. It is safe to export this, since
// we do not export any _global_ symbols, only local symbols, and in particular, getauxval is only exported locally.
// Executables requiring getauxval will bind to libc's getauxval, not the symbol exported here.
pub export fn getauxval(auxv_type: u32) callconv(.c) usize {
    // C ABI entry point: no caller can hand us an Io, so use the global single-threaded one.
    return readAuxValFromFile(std.Io.Threaded.global_single_threaded.io(), auxv_type, proc_self_auxv_path);
}

/// The Linux auxiliary vector type AT_SECURE. Defined here rather than taken from std.elf.AT, because std.elf.AT
/// depends on the OS the code is compiled for, and the unit tests also run on macOS.
const at_secure: u32 = 23;

var secure_execution_cached: ?bool = null;

/// Reports whether the current process runs in secure-execution mode, that is, whether the kernel has set AT_SECURE
/// in the auxiliary vector. This is the case for setuid/setgid programs and programs with file capabilities, and it
/// is the same check glibc's dynamic linker uses to decide whether it can trust the environment.
///
/// If the auxiliary vector cannot be read, or does not contain AT_SECURE, this function reports secure-execution
/// mode, so that a failure to read /proc/self/auxv cannot be used to make the injector trust its environment.
///
/// The result is cached for the lifetime of the process.
pub fn isSecureExecution(io: std.Io) bool {
    if (secure_execution_cached) |cached| {
        return cached;
    }
    const result = isSecureExecutionFromFile(io, proc_self_auxv_path);
    secure_execution_cached = result;
    return result;
}

fn isSecureExecutionFromFile(io: std.Io, auxv_path: []const u8) bool {
    const maybe_at_secure_value = findAuxValInFile(io, at_secure, auxv_path) catch |err| {
        print.printDebug("Cannot read AT_SECURE from {s}, assuming secure-execution mode: {}", .{ auxv_path, err });
        return true;
    };
    const at_secure_value = maybe_at_secure_value orelse {
        print.printDebug("{s} does not contain AT_SECURE, assuming secure-execution mode", .{auxv_path});
        return true;
    };
    return at_secure_value != 0;
}

fn readAuxValFromFile(io: std.Io, auxv_type: u32, auxv_path: []const u8) usize {
    const maybe_value = findAuxValInFile(io, auxv_type, auxv_path) catch |err| {
        switch (err) {
            error.ShortRead => print.printError("Short read from {s}", .{auxv_path}),
            else => print.printError("Failed to read from {s}: {}", .{ auxv_path, err }),
        }
        return 0;
    };
    return maybe_value orelse 0;
}

/// Looks up the given type in the auxiliary vector stored in the file at auxv_path. Returns null if the type is not
/// present, and an error if the file cannot be opened or read.
fn findAuxValInFile(io: std.Io, auxv_type: u32, auxv_path: []const u8) !?usize {
    var auxv_file = try std.Io.Dir.openFileAbsolute(io, auxv_path, .{});
    defer auxv_file.close(io);

    while (true) {
        var auxv_symbol: std.elf.Elf64_auxv_t = undefined;
        const bytes_read = try auxv_file.readStreaming(io, &.{std.mem.asBytes(&auxv_symbol)});

        if (bytes_read == 0) {
            break;
        }

        if (bytes_read < @sizeOf(std.elf.Elf64_auxv_t)) {
            return error.ShortRead;
        }

        if (auxv_symbol.a_type == auxv_type) {
            return auxv_symbol.a_un.a_val;
        } else if (auxv_symbol.a_type == std.elf.AT.NULL) {
            break;
        }
    }

    return null;
}

test "readAuxValFromFile: should read value" {
    const auxv_files = [_][]const u8{
        "unit-test-assets/proc-self-auxv/auxv-glibc-arm64",
        "unit-test-assets/proc-self-auxv/auxv-glibc-x86_64",
        "unit-test-assets/proc-self-auxv/auxv-musl-arm64",
        "unit-test-assets/proc-self-auxv/auxv-musl-x86_64",
    };

    for (auxv_files) |auxv_file| {
        const allocator = std.testing.allocator;
        const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", allocator);
        defer allocator.free(cwd_path);
        const absolute_path_to_auxv_file = try std.fs.path.resolve(allocator, &.{
            cwd_path,
            auxv_file,
        });
        defer allocator.free(absolute_path_to_auxv_file);
        const auxv_result = readAuxValFromFile(testing.io, std.elf.AT.BASE, absolute_path_to_auxv_file);
        try test_util.expectWithMessage(auxv_result > 0, "readAuxValFromFile(AT_BASE) should return > 0");
    }
}

fn absoluteTestAssetPath(allocator: std.mem.Allocator, relative_path: []const u8) ![]u8 {
    const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(cwd_path);
    return std.fs.path.resolve(allocator, &.{ cwd_path, relative_path });
}

test "isSecureExecutionFromFile: AT_SECURE is 0" {
    const auxv_files = [_][]const u8{
        "unit-test-assets/proc-self-auxv/auxv-glibc-arm64",
        "unit-test-assets/proc-self-auxv/auxv-glibc-x86_64",
        "unit-test-assets/proc-self-auxv/auxv-musl-arm64",
        "unit-test-assets/proc-self-auxv/auxv-musl-x86_64",
    };
    for (auxv_files) |auxv_file| {
        const allocator = std.testing.allocator;
        const path = try absoluteTestAssetPath(allocator, auxv_file);
        defer allocator.free(path);
        try test_util.expectWithMessage(
            !isSecureExecutionFromFile(testing.io, path),
            "isSecureExecutionFromFile should return false if AT_SECURE is 0",
        );
    }
}

test "isSecureExecutionFromFile: AT_SECURE is 1" {
    // auxv-glibc-x86_64-secure is a copy of auxv-glibc-x86_64 with the value of AT_SECURE changed from 0 to 1.
    const allocator = std.testing.allocator;
    const path = try absoluteTestAssetPath(allocator, "unit-test-assets/proc-self-auxv/auxv-glibc-x86_64-secure");
    defer allocator.free(path);
    try test_util.expectWithMessage(
        isSecureExecutionFromFile(testing.io, path),
        "isSecureExecutionFromFile should return true if AT_SECURE is 1",
    );
}

test "isSecureExecutionFromFile: auxv cannot be read" {
    try test_util.expectWithMessage(
        isSecureExecutionFromFile(testing.io, "/does/not/exist/auxv"),
        "isSecureExecutionFromFile should fail closed if the auxiliary vector cannot be read",
    );
}

test "isSecureExecutionFromFile: AT_SECURE is missing" {
    // An empty file is a valid auxiliary vector without any entries.
    const allocator = std.testing.allocator;
    const path = try absoluteTestAssetPath(allocator, "unit-test-assets/config/empty.conf");
    defer allocator.free(path);
    try test_util.expectWithMessage(
        isSecureExecutionFromFile(testing.io, path),
        "isSecureExecutionFromFile should fail closed if AT_SECURE is missing",
    );
}
