// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

// All files with unit tests need to be referenced here:
pub const arg_parser = @import("args_parser.zig");
pub const auxv = @import("auxv.zig");
pub const config = @import("config.zig");
pub const config_option = @import("config_option.zig");
pub const dotnet = @import("dotnet.zig");
pub const elf = @import("elf.zig");
pub const libc = @import("libc.zig");
pub const jvm = @import("jvm.zig");
pub const jvm_version = @import("jvm_version.zig");
pub const js_runtime = @import("js_runtime.zig");
pub const jvm_launcher = @import("jvm_launcher.zig");
pub const nodejs = @import("nodejs.zig");
pub const patterns_matcher = @import("patterns_matcher.zig");
pub const patterns_util = @import("patterns_util.zig");
pub const proc_self_environ_parser = @import("proc_self_environ_parser.zig");
pub const print = @import("print.zig");
pub const php = @import("php.zig");
pub const python = @import("python.zig");
pub const ruby = @import("ruby.zig");
pub const res_attrs_test = @import("resource_attributes_test.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
