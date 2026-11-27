const std = @import("std");
const pb_rt = @import("pb_rt");
const pb = @import("telemetry_pb");

pub fn main(init: std.process.Init) !void {
    var stdout_buf: [2048]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .init(.stdout(), init.io, &stdout_buf);
    const out = &stdout_writer.interface;

    // 1. Construct messages entirely on the stack (0 heap allocations)
    var parent_event = pb.Event{
        .device_id = "gateway-01",
        .timestamp_ms = 1795796000000,
        .status = .OK,
    };

    const metrics = [_]pb.Metric{
        .{ .name = "cpu_pct", .value = 78.5 },
        .{ .name = "temp_c", .value = 64.25 },
    };
    const samples = [_]i32{ 12, 15, 19, 24 };
    const tags = [_]@FieldType(pb.Event, "tags").Entry{
        .{ .key = "env", .value = "prod" },
        .{ .key = "region", .value = "us-west" },
    };

    const event = pb.Event{
        .device_id = "sensor-42",
        .timestamp_ms = 1795796001234,
        .status = .DEGRADED,
        .note = "high cpu spike",
        .metrics = .{ .slice = &metrics },
        .samples = .{ .slice = &samples },
        .tags = .{ .slice = &tags },
        .payload = .{ .alert_text = "thermal throttle approaching" },
        .parent = .{ .ptr = &parent_event },
    };

    // 2. Single-pass reverse encode into a stack buffer
    var wire_buf: [512]u8 = undefined;
    const wire = try pb_rt.encodeSlice(event, &wire_buf);

    try out.print("Encoded {d} bytes on stack:\n  ", .{wire.len});
    for (wire) |b| try out.print("{x:0>2} ", .{b});
    try out.writeAll("\n\n");

    // 3. Validate and zero-copy decode (strings & views point directly into `wire`)
    try pb_rt.validate(pb.Event, wire);
    const decoded = try pb_rt.decode(pb.Event, wire);

    try out.print("Device: {s} (status={s}, ts={d})\n", .{
        decoded.device_id,
        @tagName(decoded.status),
        decoded.timestamp_ms,
    });
    if (decoded.note) |n| try out.print("Note: {s}\n", .{n});

    try out.writeAll("Metrics:\n");
    var m_it = decoded.metrics.iterator();
    while (try m_it.next()) |m| {
        try out.print("  - {s}: {d:.2}\n", .{ m.name, m.value });
    }

    try out.writeAll("Samples:");
    var s_it = decoded.samples.iterator();
    while (try s_it.next()) |s| {
        try out.print(" {d}", .{s});
    }
    try out.writeByte('\n');

    try out.print("Tags: env={s}, region={s}\n", .{
        (try decoded.tags.get("env")) orelse "<missing>",
        (try decoded.tags.get("region")) orelse "<missing>",
    });

    if (decoded.payload) |p| switch (p) {
        .alert_text => |txt| try out.print("Payload (alert): {s}\n", .{txt}),
        .raw_blob => |blob| try out.print("Payload (blob): {d} bytes\n", .{blob.len}),
    };

    // 4. Lazily decode the cyclic parent Event on demand
    if (decoded.parent) |parent_lazy| {
        const parent = try parent_lazy.decode();
        try out.print("Parent: {s} (status={s})\n", .{
            parent.device_id,
            @tagName(parent.status),
        });
    }

    // 5. Re-encode decoded zero-copy views directly back to wire bytes
    var re_buf: [512]u8 = undefined;
    const re_wire = try pb_rt.encodeSlice(decoded, &re_buf);
    try out.print("\nRe-encoded identical wire bytes: {}\n", .{std.mem.eql(u8, wire, re_wire)});

    // 6. Zero-allocation JSON logging ({f}) and stack-buffered stringify
    try out.print("\nCompact JSON ({{f}} logger):\n  {f}\n", .{pb_rt.fmt(decoded)});

    var blob_ev = event;
    blob_ev.payload = .{ .raw_blob = &.{ 0xde, 0xad, 0xbe, 0xef } };
    var json_buf: [1024]u8 = undefined;
    const pretty_hex = try pb_rt.stringifySlice(blob_ev, &json_buf, .{
        .indent = 2,
        .bytes_format = .hex,
    });
    try out.print("\nPretty JSON with hex bytes:\n{s}\n", .{pretty_hex});

    try out.flush();
}

test "telemetry example zero-alloc roundtrip" {
    var parent = pb.Event{ .device_id = "gw", .status = .OK };
    const metrics = [_]pb.Metric{.{ .name = "mem", .value = 42.0 }};
    const tags = [_]@FieldType(pb.Event, "tags").Entry{.{ .key = "k", .value = "v" }};
    const ev = pb.Event{
        .device_id = "dev-1",
        .status = .CRITICAL,
        .metrics = .{ .slice = &metrics },
        .samples = .{ .slice = &.{ 1, 2, 3 } },
        .tags = .{ .slice = &tags },
        .payload = .{ .alert_text = "alert" },
        .parent = .{ .ptr = &parent },
    };

    var buf: [256]u8 = undefined;
    const wire = try pb_rt.encodeSlice(ev, &buf);
    const dec = try pb_rt.decode(pb.Event, wire);

    try std.testing.expectEqualStrings("dev-1", dec.device_id);
    try std.testing.expectEqual(pb.Status.CRITICAL, dec.status);
    try std.testing.expectEqualStrings("v", (try dec.tags.get("k")).?);
    try std.testing.expectEqualStrings("alert", dec.payload.?.alert_text);
    try std.testing.expectEqualStrings("gw", (try dec.parent.?.decode()).device_id);

    var buf2: [256]u8 = undefined;
    const wire2 = try pb_rt.encodeSlice(dec, &buf2);
    try std.testing.expectEqualSlices(u8, wire, wire2);

    var jbuf: [512]u8 = undefined;
    const json = try pb_rt.stringifySlice(dec, &jbuf, .{});
    try std.testing.expectEqualStrings(
        "{\"device_id\":\"dev-1\",\"status\":\"CRITICAL\",\"metrics\":[{\"name\":\"mem\",\"value\":42}],\"samples\":[1,2,3],\"parent\":{\"device_id\":\"gw\",\"status\":\"OK\"},\"tags\":{\"k\":\"v\"},\"alert_text\":\"alert\"}",
        json,
    );
}
