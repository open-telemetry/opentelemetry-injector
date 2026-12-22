// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

const builtin = @import("builtin");
const std = @import("std");

const config = @import("config.zig");
const dotnet = @import("dotnet.zig");
const libc = @import("libc.zig");
const jvm = @import("jvm.zig");
const nodejs = @import("nodejs.zig");
const print = @import("print.zig");
const proc_self_environ_values = @import("proc_self_environ_values.zig");
const proc_self_environ_parser = @import("proc_self_environ_parser.zig");
const python = @import("python.zig");
const ruby = @import("ruby.zig");
const res_attrs = @import("resource_attributes.zig");
const types = @import("types.zig");
const pattern_matcher = @import("patterns_matcher.zig");
const args_parser = @import("args_parser.zig");
const auxv = @import("auxv.zig");

const init_section_name = switch (builtin.target.os.tag) {
    .linux => ".init_array",
    // Note: the injector does not support any OS besides Linux, this case is only here to support running Zig unit
    // tests directly on Darwin.
    .macos => "__DATA,__mod_init_func",
    else => {
        error.OsNotSupported;
    },
};

pub const panic = std.debug.FullPanic(injectorPanic);

fn injectorPanic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    @branchHint(.cold);
    print.printPanic(msg);
    std.debug.defaultPanic(msg, first_trace_addr orelse @returnAddress());
}

export const init_array: [1]*const fn () callconv(.c) void linksection(init_section_name) = .{&initEnviron};

/// Whether the process runs in secure-execution mode (AT_SECURE is set, e.g. setuid/setgid programs or programs with
/// file capabilities). In this mode, the environment has been set by a less privileged user, so no environment variable
/// that influences what the injector does, which files it reads or what it logs must be honored (except for
/// OTEL_INJECTOR_DISABLED, which can only switch the injector off).
var secure_execution: bool = false;

fn initEnviron() callconv(.c) void {
    const allocator = std.heap.page_allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    proc_self_environ_parser.initFromProcSelfEnviron(io) catch |err| {
        // If we fail to read the log level, we continue processing, using the default log level.
        print.printError("failed to read log level from environment: {}", .{err});
        print.printError("using default log level {}", .{print.getLogLevel()});
    };

    secure_execution = auxv.isSecureExecution(io);
    if (secure_execution) {
        // Print this before resetting the log level, so that it shows up with OTEL_INJECTOR_LOG_LEVEL=debug, which is
        // exactly when a user is trying to find out why their settings have no effect.
        print.printInfo(
            "The process runs in secure-execution mode (AT_SECURE), environment variables for the injector configuration and OTEL_INJECTOR_LOG_LEVEL will be ignored.",
            .{},
        );
        // OTEL_INJECTOR_LOG_LEVEL is ignored in secure-execution mode: debug log messages contain values from trusted
        // files (e.g. the environment variables from all_auto_instrumentation_agents_env_path), which must not end up
        // in the output of a process started by a less privileged user.
        proc_self_environ_values.setLogLevel(.Error);
    }

    if (proc_self_environ_values.getOtelInjectorDisabled()) {
        print.printInfo(
            "Injector has been explicitly disabled via {s}, no environment variables will be modified.",
            .{proc_self_environ_parser.otel_injector_disabled_env_var_name},
        );
        return;
    }

    // Read config and evaluate allow/deny before libc detection, so that filtered-out
    // processes never attempt libc detection and never emit libc-related warnings.
    // config.readConfiguration uses proc_self_environ_parser.getenv internally, which
    // reads /proc/self/environ directly without requiring libc.
    var configuration = config.readConfiguration(io, allocator, proc_self_environ_parser.getenv, secure_execution);
    defer configuration.deinit(allocator);

    if (!evaluateAllowDeny(io, allocator, configuration)) {
        return;
    }

    const libc_info = libc.getLibCInfo(io, allocator) catch |err| {
        if (err == error.UnknownLibCFlavor) {
            print.printError("no libc found: {}", .{err});
        } else {
            print.printError("failed to identify libc: {}", .{err});
        }
        return;
    };
    dotnet.setLibcInfo(libc_info);
    python.setLibcInfo(libc_info);
    ruby.setLibcInfo(libc_info);
    res_attrs.setLibcInfo(libc_info);

    const maybe_modified_resource_attributes = res_attrs.getModifiedOtelResourceAttributesValue(allocator) catch |err| {
        print.printError("cannot calculate modified OTEL_RESOURCE_ATTRIBUTES: {}", .{err});
        return;
    };

    if (maybe_modified_resource_attributes) |modified_resource_attributes| {
        // Note: getModifiedOtelResourceAttributesValue returns a sentinel-terminated slices, which can be coerced
        // automatically into the sentinel-terminated many pointer which is required by setenv.
        const setenv_res =
            libc_info.setenv_fn_ptr(
                res_attrs.otel_resource_attributes_env_var_name,
                modified_resource_attributes,
                true,
            );
        if (setenv_res == 0) {
            print.printDebug(
                "setting \"{s}\"=\"{s}\"",
                .{ res_attrs.otel_resource_attributes_env_var_name, modified_resource_attributes },
            );
        } else {
            print.printError(
                "failed to set {s}, setenv returned: {d}",
                .{ res_attrs.otel_resource_attributes_env_var_name, setenv_res },
            );
        }
    }

    modifyEnvironmentVariable(
        io,
        allocator,
        libc_info,
        nodejs.node_options_env_var_name,
        configuration,
    );
    modifyEnvironmentVariable(
        io,
        allocator,
        libc_info,
        jvm.java_tool_options_env_var_name,
        configuration,
    );
    modifyEnvironmentVariable(
        io,
        allocator,
        libc_info,
        python.pythonpath_env_var_name,
        configuration,
    );
    modifyEnvironmentVariable(
        io,
        allocator,
        libc_info,
        ruby.rubyopt_env_var_name,
        configuration,
    );
    modifyEnvironmentVariable(
        io,
        allocator,
        libc_info,
        ruby.ruby_additional_gem_path_env_var_name,
        configuration,
    );
    modifyEnvironmentVariable(
        io,
        allocator,
        libc_info,
        dotnet.coreclr_enable_profiling_env_var_name,
        configuration,
    );
    modifyEnvironmentVariable(
        io,
        allocator,
        libc_info,
        dotnet.coreclr_profiler_env_var_name,
        configuration,
    );
    modifyEnvironmentVariable(
        io,
        allocator,
        libc_info,
        dotnet.coreclr_profiler_path_env_var_name,
        configuration,
    );
    modifyEnvironmentVariable(
        io,
        allocator,
        libc_info,
        dotnet.dotnet_additional_deps_env_var_name,
        configuration,
    );
    modifyEnvironmentVariable(
        io,
        allocator,
        libc_info,
        dotnet.dotnet_shared_store_env_var_name,
        configuration,
    );
    modifyEnvironmentVariable(
        io,
        allocator,
        libc_info,
        dotnet.dotnet_startup_hooks_env_var_name,
        configuration,
    );
    modifyEnvironmentVariable(
        io,
        allocator,
        libc_info,
        dotnet.otel_dotnet_auto_home_env_var_name,
        configuration,
    );

    setCustomEnvironmentVariables(
        allocator,
        libc_info,
        configuration.all_auto_instrumentation_agents_env_vars,
    );

    // OTEL_JAVAAGENT_EXTENSIONS merges the injected extension paths into whatever value the process already has, so
    // unlike the other variables it has to run after setCustomEnvironmentVariables: an OTEL_JAVAAGENT_EXTENSIONS entry
    // in default_env.conf/conf.d is applied with overwrite=true and would otherwise discard the merged value.
    modifyEnvironmentVariable(
        io,
        allocator,
        libc_info,
        jvm.javaagent_extensions_env_var_name,
        configuration,
    );

    print.printInfo("environment injection finished", .{});
}

fn libcGetenv(getenv_fn: types.GetenvFnPtr, name: [:0]const u8) ?[:0]const u8 {
    return std.mem.span(getenv_fn(name) orelse return null);
}

fn evaluateAllowDeny(io: std.Io, allocator: std.mem.Allocator, configuration: config.InjectorConfiguration) bool {
    const exe_path = getExecutablePath(io, allocator) catch {
        // Skip allow-deny evaluation if getting the executable path has failed. The error has already been logged in
        // getExecutablePath.
        return true;
    };
    defer allocator.free(exe_path);

    const args = getCommandLineArgs(io, allocator) catch {
        // Skip allow-deny evaluation if getting the arguments has failed. The error has already been logged in
        // getCommandLineArgs.
        return true;
    };
    defer {
        for (args) |arg| allocator.free(arg);
        allocator.free(args);
    }

    const allow = pattern_matcher.evaluateAllow(exe_path, args, configuration.include_paths, configuration.include_with_arguments);
    const deny = pattern_matcher.evaluateDeny(exe_path, args, configuration.exclude_paths, configuration.exclude_with_arguments);

    if (!allow or deny) {
        print.printDebug("executable with path {s} ignored. allow={any}, deny={any}", .{ exe_path, allow, deny });
        if (print.isDebug()) {
            if (configuration.include_paths.len > 0) {
                print.printDebug("  include_paths:", .{});
                for (configuration.include_paths) |pattern| {
                    print.printDebug("    - {s}", .{pattern});
                }
            }
            if (configuration.include_with_arguments.len > 0) {
                print.printDebug("  include_with_arguments:", .{});
                for (configuration.include_with_arguments) |pattern| {
                    print.printDebug("    - {s}", .{pattern});
                }
            }
            if (configuration.exclude_paths.len > 0) {
                print.printDebug("  exclude_paths:", .{});
                for (configuration.exclude_paths) |pattern| {
                    print.printDebug("    - {s}", .{pattern});
                }
            }
            if (configuration.exclude_with_arguments.len > 0) {
                print.printDebug("  exclude_with_arguments:", .{});
                for (configuration.exclude_with_arguments) |pattern| {
                    print.printDebug("    - {s}", .{pattern});
                }
            }
        }
        return false;
    }
    return true;
}

fn getCommandLineArgs(io: std.Io, allocator: std.mem.Allocator) ![]const []const u8 {
    // Get command line arguments.
    // Dynamically injected libraries don't get std.process.argsAlloc populated and
    // neither does std.os.argv. We read using the /proc/{pid}/cmdline.
    const cmdline_args = args_parser.cmdLineForPID(io, allocator) catch |err| {
        print.printDebug("failed to get executable arguments: {any}", .{err});
        return err;
    };

    if (print.isDebug()) {
        for (cmdline_args, 0..) |arg, i| {
            print.printDebug("arg[{d}]: {s}", .{ i, arg });
        }
    }

    return cmdline_args;
}

fn getExecutablePath(io: std.Io, allocator: std.mem.Allocator) ![]u8 {
    // Get the program full executable path
    const executable_path = std.process.executablePathAlloc(io, allocator) catch |err| {
        print.printDebug("failed to get executable path: {any}", .{err});
        return err;
    };

    print.printDebug("executable: {s}", .{executable_path});

    return executable_path;
}

fn modifyEnvironmentVariable(
    io: std.Io,
    allocator: std.mem.Allocator,
    lci: types.LibCInfo,
    name: [:0]const u8,
    configuration: config.InjectorConfiguration,
) void {
    if (getEnvValue(io, allocator, lci, name, configuration)) |value| {
        // Note: We must *not* free/deallocate the return value of getEnvValue after handing it over to setenv, or we
        // may cause a USE_AFTER_FREE memory corruption in the parent process.
        // Note: getEnvValue returns a sentinel-terminated slices, which can be coerced automatically into the
        // sentinel-terminated many pointer which is required by setenv.
        const setenv_res = lci.setenv_fn_ptr(name, value, true);
        if (setenv_res == 0) {
            print.printDebug(
                "setting \"{s}\"=\"{s}\"",
                .{ name, value },
            );
        } else {
            print.printError(
                "failed to set {s}, setenv returned: {d}",
                .{ name, setenv_res },
            );
        }
    }
}

fn getEnvValue(
    io: std.Io,
    allocator: std.mem.Allocator,
    lci: types.LibCInfo,
    name: [:0]const u8,
    configuration: config.InjectorConfiguration,
) ?[:0]const u8 {
    const original_value = libcGetenv(lci.getenv_fn_ptr, name);
    if (std.mem.eql(u8, name, jvm.java_tool_options_env_var_name)) {
        return jvm.checkOTelJavaAgentJarAndGetModifiedJavaToolOptionsValue(
            io,
            allocator,
            original_value,
            configuration,
            proc_self_environ_parser.getenv,
        );
    } else if (std.mem.eql(u8, name, jvm.javaagent_extensions_env_var_name)) {
        return jvm.checkJvmInstrumentationAndGetModifiedJavaAgentExtensionsValue(
            allocator,
            original_value,
            // OTEL_INJECTOR_JAVAAGENT_EXTENSIONS is ignored in secure-execution mode, see secure_execution.
            if (secure_execution) null else libcGetenv(lci.getenv_fn_ptr, jvm.java_extension_paths_env_var_name),
            configuration,
        );
    } else if (std.mem.eql(u8, name, nodejs.node_options_env_var_name)) {
        return nodejs.checkNodeJsAutoInstrumentationAgentAndGetModifiedNodeOptionsValue(
            io,
            allocator,
            original_value,
            configuration,
        );
    } else if (std.mem.eql(u8, name, python.pythonpath_env_var_name)) {
        return python.checkPythonAutoInstrumentationAgentAndGetModifiedPythonpathValue(
            io,
            allocator,
            original_value,
            configuration,
        );
    } else if (std.mem.eql(u8, name, ruby.rubyopt_env_var_name)) {
        // The two Ruby env vars are a coupled pair: our RUBYOPT entry file requires its bundled OpenTelemetry
        // dependencies from OTEL_RUBY_ADDITIONAL_GEM_PATH. If the user has pre-set the gem path, we respect
        // their value (see below) -- so we must also skip RUBYOPT here to avoid a hybrid boot where our entry
        // file loads but its deps resolve against the user's path (LoadError on every Ruby process).
        if (libcGetenv(lci.getenv_fn_ptr, ruby.ruby_additional_gem_path_env_var_name) != null) {
            print.printInfo("Skipping the injection of the Ruby OpenTelemetry auto-instrumentation because \"{s}\" is already set to a user-provided value.", .{ruby.ruby_additional_gem_path_env_var_name});
            return null;
        }
        return ruby.checkRubyAutoInstrumentationAgentAndGetModifiedRubyoptValue(
            io,
            allocator,
            original_value,
            configuration,
        );
    } else if (std.mem.eql(u8, name, ruby.ruby_additional_gem_path_env_var_name)) {
        // Respect a user-provided value; only set it ourselves when Ruby injection is active. The RUBYOPT branch
        // above mirrors this decision by standing down when the user has already set this variable.
        if (original_value != null) return null;
        return ruby.getRubyAdditionalGemPath(io, allocator, configuration);
    } else if (std.mem.eql(u8, name, dotnet.coreclr_enable_profiling_env_var_name)) {
        if (dotnet.getDotnetValues(io, allocator, configuration)) |v| {
            return v.coreclr_enable_profiling;
        }
    } else if (std.mem.eql(u8, name, dotnet.coreclr_profiler_env_var_name)) {
        if (dotnet.getDotnetValues(io, allocator, configuration)) |v| {
            return v.coreclr_profiler;
        }
    } else if (std.mem.eql(u8, name, dotnet.coreclr_profiler_path_env_var_name)) {
        if (dotnet.getDotnetValues(io, allocator, configuration)) |v| {
            return v.coreclr_profiler_path;
        }
    } else if (std.mem.eql(u8, name, dotnet.dotnet_additional_deps_env_var_name)) {
        if (dotnet.getDotnetValues(io, allocator, configuration)) |v| {
            if (v.additional_deps) |ad| {
                return ad;
            } else {
                // No additional_deps available, return null to skip injection of DOTNET_ADDITIONAL_DEPS.
                return null;
            }
        }
    } else if (std.mem.eql(u8, name, dotnet.dotnet_shared_store_env_var_name)) {
        if (dotnet.getDotnetValues(io, allocator, configuration)) |v| {
            if (v.shared_store) |ss| {
                return ss;
            } else {
                // No shared_store available, return null to skip injection of DOTNET_SHARED_STORE.
                return null;
            }
        }
    } else if (std.mem.eql(u8, name, dotnet.dotnet_startup_hooks_env_var_name)) {
        if (dotnet.getDotnetValues(io, allocator, configuration)) |v| {
            return v.startup_hooks;
        }
    } else if (std.mem.eql(u8, name, dotnet.otel_dotnet_auto_home_env_var_name)) {
        if (dotnet.getDotnetValues(io, allocator, configuration)) |v| {
            return v.otel_auto_home;
        }
    }

    return null;
}

fn setCustomEnvironmentVariables(
    allocator: std.mem.Allocator,
    lci: types.LibCInfo,
    custom_env_vars: std.StringHashMap([]u8),
) void {
    if (custom_env_vars.count() == 0) {
        return;
    }
    var env_var_iterator = custom_env_vars.iterator();
    while (env_var_iterator.next()) |env_var| {
        const name = allocator.dupeSentinel(u8, env_var.key_ptr.*, 0) catch |err| {
            // Do not print the value here: it comes from a trusted file (all_auto_instrumentation_agents_env_path),
            // which might not be readable by the user who started the process (see secure_execution).
            print.printError(
                "error allocating memory for name when setting custom environment variable {s} (remaining custom environment variables will be skipped): {}",
                .{ env_var.key_ptr.*, err },
            );
            return;
        };
        const value = allocator.dupeSentinel(u8, env_var.value_ptr.*, 0) catch |err| {
            print.printError(
                "error allocating memory for value when setting custom environment variable {s} (remaining custom environment variables will be skipped): {}",
                .{ env_var.key_ptr.*, err },
            );
            return;
        };
        const setenv_res = lci.setenv_fn_ptr(name, value, true);
        if (setenv_res == 0) {
            print.printDebug("setting \"{s}\"=\"{s}\"", .{ name, value });
        } else {
            print.printError(
                "failed to set {s}, setenv returned: {d}",
                .{ name, setenv_res },
            );
        }
    }
}
