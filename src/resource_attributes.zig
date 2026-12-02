// Copyright The OpenTelemetry Authors
// SPDX-License-Identifier: Apache-2.0

const std = @import("std");

const print = @import("print.zig");
const types = @import("types.zig");
const options = @import("config_generated.zig");

pub const modification_happened_msg = "adding additional OpenTelemetry resources attributes via {s}";

var libc_info: ?types.LibCInfo = null;

pub fn setLibcInfo(info: types.LibCInfo) void {
    libc_info = info;
}

pub const otel_resource_attributes_env_var_name = "OTEL_RESOURCE_ATTRIBUTES";
pub const injected_process_pid_env_var_name = "OTEL_INJECTOR_INJECTED_PROCESS_PID";

pub const ProcessPidMarkerAction = union(enum) {
    unchanged,
    clear,
    set: u32,
};

/// Derive the modified value for OTEL_RESOURCE_ATTRIBUTES based on the original value, and on other resource attributes
/// provided via the OTEL_INJECTOR_* environment variables.
/// The caller is responsible for freeing the returned string (unless the result is passed on to setenv and needs to
/// stay in memory).
pub fn getModifiedOtelResourceAttributesValue(gpa: std.mem.Allocator, process_pid: ?u32) !?[:0]u8 {
    var marker_action: ProcessPidMarkerAction = .unchanged;
    return getModifiedOtelResourceAttributesValueWithMarker(gpa, process_pid, &marker_action);
}

pub fn getModifiedOtelResourceAttributesValueWithMarker(
    gpa: std.mem.Allocator,
    process_pid: ?u32,
    marker_action: *ProcessPidMarkerAction,
) !?[:0]u8 {
    if (libc_info == null) {
        print.printError("invariant violated: libc info has not been set prior to calling getModifiedOtelResourceAttributesValue().", .{});
        return null;
    }
    const getenv_fn = libc_info.?.getenv_fn_ptr;
    var result_list = try std.ArrayList(u8).initCapacity(gpa, std.heap.pageSize());
    const inherited_pid_marker = if (getenv_fn(injected_process_pid_env_var_name)) |value| std.mem.span(value) else "";
    const original_has_injected_pid = if (process_pid == null)
        false
    else if (getenv_fn(otel_resource_attributes_env_var_name)) |value| blk: {
        const original = std.mem.span(value);
        const original_pid = findResourceAttributeValue(original, "process.pid") orelse "";
        break :blk inherited_pid_marker.len > 0 and
            countResourceAttributes(original, "process.pid") == 1 and
            std.mem.eql(u8, std.mem.trim(u8, original_pid, " \t\r\n"), inherited_pid_marker);
    } else false;

    // Key-value pairs from the original environment variable value have the highest priority. We write them first, and
    // then later, when processing OTEL_INJECTOR_RESOURCE_ATTRIBUTES or any of the mappings, we check for each key if
    // we have already written it earlier. This avoids duplicate keys and resolves conflicts between the original
    // OTEL_RESOURCE_ATTRIBUTES value and our modifications in favor of the original OTEL_RESOURCE_ATTRIBUTES value.
    if (getenv_fn(otel_resource_attributes_env_var_name)) |original_ptr| {
        const original_value = std.mem.span(original_ptr);
        if (std.mem.trim(u8, original_value, " \t\r\n").len > 0) {
            if (original_has_injected_pid) {
                try appendAttributesExceptKey(gpa, &result_list, original_value, "process.pid");
            } else {
                try result_list.appendSlice(gpa, original_value);
            }
        }
    }

    var has_modified_value = false;

    // OTEL_INJECTOR_RESOURCE_ATTRIBUTES should have priority over the built-in mappings, so we process
    // OTEL_INJECTOR_RESOURCE_ATTRIBUTES first. Then later, when iterating over `mappings`, we will check whether a key
    // has already been written (and if so, skip it in the mappings-loop).
    if (options.resource_attributes.readLibcEnvironment(getenv_fn)) |otel_injector_resource_attributes_value| {
        // Split the value of OTEL_INJECTOR_RESOURCE_ATTRIBUTES into individual key-value pairs.
        var all_key_value_pairs = std.mem.splitAny(u8, otel_injector_resource_attributes_value, ",");
        while (true) {
            // Terminate the while (true) loop if the SplitIterator resource_attributes returns null.
            const key_value_pair = all_key_value_pairs.next() orelse break;

            // Split the key-value pair into key and value.
            var key_value_pair_split = std.mem.splitAny(u8, key_value_pair, "=");
            const key = std.mem.trim(u8, key_value_pair_split.first(), " \t\r\n");
            if (key.len == 0) {
                // Skip empty keys (e.g. if there is something like ",," in  OTEL_INJECTOR_RESOURCE_ATTRIBUTES)
                continue;
            }
            // deliberately not trimming the value, strictly speaking leading or trailing whitespace could be part of
            // the value
            const value = key_value_pair_split.rest();

            // Check if we have written this particular key already, either when copying over the original value of
            // OTEL_RESOURCE_ATTRIBUTES, or when processing the key-value pairs from OTEL_INJECTOR_RESOURCE_ATTRIBUTES:
            var value_already_written: ?[]const u8 = null;
            var all_key_value_pairs_already_written = std.mem.splitAny(u8, result_list.items, ",");
            while (true) {
                // Terminate the inner while (true) loop for the already-written check if the SplitIterator
                // already_set_attributes returns null.
                const key_value_pair_already_written: []const u8 = all_key_value_pairs_already_written.next() orelse break;
                var key_value_pair_already_written_split = std.mem.splitAny(u8, key_value_pair_already_written, "=");
                const key_already_written = key_value_pair_already_written_split.first();

                if (std.mem.eql(u8, key_already_written, key)) {
                    // We have written this key already. Set value_already_written so we can log this and skip this
                    // key-value pair.
                    value_already_written = key_value_pair_already_written_split.rest();
                    break;
                }
            }

            if (value_already_written) |val| {
                print.printDebug("OTEL_RESOURCE_ATTRIBUTES already sets '{s}={s}'; skipping appending '{s}={s}' from OTEL_INJECTOR_RESOURCE_ATTRIBUTES", .{ key, val, key, value });
                continue;
            }

            // We have not written this key before, let's write the key-value pair now:
            if (result_list.items.len > 0) {
                // write leading comma if we have already written key-value pairs
                try result_list.appendSlice(gpa, ",");
            }

            // write key-value pair
            try result_list.appendSlice(gpa, key);
            try result_list.appendSlice(gpa, "=");
            try result_list.appendSlice(gpa, value);

            has_modified_value = true;
        }
    }

    // Now iterate over the mappings from OTEL_INJECTOR_* environment variables to resource attributes:
    for (options.resource_mappings) |mapping| {
        const key = mapping.attribute;

        // If no value is set in the process environment, i.e. there we are processing the mapping from
        // OTEL_INJECTOR_K8S_POD_NAME to k8s.pod.name but OTEL_INJECTOR_K8S_POD_NAME is not set, we skip this mapping.
        const value = mapping.option.readLibcEnvironment(getenv_fn) orelse continue;

        // Check if the original value contains the key already:
        var value_already_written: ?[]const u8 = null;
        var all_key_value_pairs_already_written = std.mem.splitAny(u8, result_list.items, ",");
        while (true) {
            // Terminate the inner while (true) loop for the already-written check if the SplitIterator
            // already_set_attributes returns null.
            const key_value_pair_already_written: []const u8 = all_key_value_pairs_already_written.next() orelse break;
            var key_value_pair_already_written_split = std.mem.splitAny(u8, key_value_pair_already_written, "=");
            const key_already_written = key_value_pair_already_written_split.first();

            if (std.mem.eql(u8, key_already_written, key)) {
                // We have written this key already. Set value_already_written so we can log this and skip this
                // key-value pair.
                value_already_written = key_value_pair_already_written_split.rest();
                break;
            }
        }
        if (value_already_written) |val| {
            print.printDebug("OTEL_RESOURCE_ATTRIBUTES already sets '{s}={s}'; skipping appending '{s}={s}' from {s}", .{ key, val, key, value, mapping.option.env_name.? });
            continue;
        }

        if (result_list.items.len > 0) {
            try result_list.appendSlice(gpa, ",");
        }

        try result_list.appendSlice(gpa, key);
        try result_list.appendSlice(gpa, "=");
        try result_list.appendSlice(gpa, value);

        has_modified_value = true;
    }

    if (process_pid) |pid| {
        const injector_attributes = options.resource_attributes.readLibcEnvironment(getenv_fn) orelse "";
        const explicit_injector_pid = findResourceAttributeValue(injector_attributes, "process.pid");
        const existing_pid = findResourceAttributeValue(result_list.items, "process.pid");

        if (explicit_injector_pid != null) {
            marker_action.* = .clear;
        } else if (existing_pid != null) {
            // An unchanged injector-generated value was removed above before the standard merge, allowing explicit
            // OTEL_INJECTOR_RESOURCE_ATTRIBUTES to take precedence. All other existing values are application-owned.
            marker_action.* = .clear;
        } else {
            if (result_list.items.len > 0) try result_list.append(gpa, ',');
            const process_pid_attribute = try std.fmt.allocPrint(gpa, "process.pid={d}", .{pid});
            defer gpa.free(process_pid_attribute);
            try result_list.appendSlice(gpa, process_pid_attribute);
            has_modified_value = true;
            marker_action.* = .{ .set = pid };
        }
    }

    if (!has_modified_value) {
        result_list.deinit(gpa);
        return null;
    }

    return try result_list.toOwnedSliceSentinel(gpa, 0);
}

fn findResourceAttributeValue(attributes: []const u8, key: []const u8) ?[]const u8 {
    var pairs = std.mem.splitScalar(u8, attributes, ',');
    while (pairs.next()) |pair| {
        const separator = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, pair[0..separator], " \t\r\n"), key)) {
            return pair[separator + 1 ..];
        }
    }
    return null;
}

fn countResourceAttributes(attributes: []const u8, key: []const u8) usize {
    var count: usize = 0;
    var pairs = std.mem.splitScalar(u8, attributes, ',');
    while (pairs.next()) |pair| {
        const separator = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, pair[0..separator], " \t\r\n"), key)) count += 1;
    }
    return count;
}

fn appendAttributesExceptKey(
    gpa: std.mem.Allocator,
    destination: *std.ArrayList(u8),
    attributes: []const u8,
    excluded_key: []const u8,
) !void {
    var pairs = std.mem.splitScalar(u8, attributes, ',');
    while (pairs.next()) |pair| {
        const separator = std.mem.indexOfScalar(u8, pair, '=') orelse {
            if (destination.items.len > 0) try destination.append(gpa, ',');
            try destination.appendSlice(gpa, pair);
            continue;
        };
        const key = std.mem.trim(u8, pair[0..separator], " \t\r\n");
        if (std.mem.eql(u8, key, excluded_key)) continue;
        if (destination.items.len > 0) try destination.append(gpa, ',');
        try destination.appendSlice(gpa, pair);
    }
}
