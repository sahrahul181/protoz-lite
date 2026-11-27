const std = @import("std");
const root = @This();

pub const max_recursion_depth: u32 = 100;

pub const WireType = enum(u3) {
    varint = 0,
    i64 = 1,
    len = 2,
    sgroup = 3,
    egroup = 4,
    i32 = 5,
};

pub const WireKind = enum {
    int32,
    int64,
    uint32,
    uint64,
    sint32,
    sint64,
    bool_,
    fixed32,
    sfixed32,
    float_,
    fixed64,
    sfixed64,
    double_,
    string,
    bytes,
    @"enum",
    message,
    lazy,
};

pub const FieldKind = enum { singular, optional, repeated, map, oneof };

pub const Field = struct {
    name: []const u8,
    number: u29,
    wire: WireKind,
    kind: FieldKind = .singular,
    packed_write: bool = true,
    oneof_field: []const u8 = "",
};

pub const EncodeError = error{BufferTooSmall};

pub const DecodeError = error{
    UnexpectedEof,
    VarintOverflow,
    InvalidTag,
    InvalidWireType,
    WireTypeMismatch,
    UnmatchedEndGroup,
    RecursionLimitExceeded,
    InvalidUtf8,
    DisjointMergeUnsupported,
};

pub const S = ScalarCodec;
pub const E = EnumCodec;
pub const M = MessageCodec;

const root_mod = @import("root");

/// Global default for string UTF-8 validation.
/// Override in your main/root file with: `pub const pb_validate_utf8 = false;`
pub const default_validate_utf8: bool = if (@hasDecl(root_mod, "pb_validate_utf8"))
    root_mod.pb_validate_utf8
else
    true;

pub const DecodeOpts = struct {
    validate_utf8: bool = default_validate_utf8,
};

// --- Public API (0 Heap Allocations) ---

pub fn encodeSlice(msg: anytype, buf: []u8) EncodeError![]const u8 {
    var rw = ReverseWriter.init(buf);
    try encodeReverse(msg, &rw);
    return rw.written();
}

pub fn decode(comptime Msg: type, bytes: []const u8) DecodeError!Msg {
    return decodeDepthOpts(Msg, bytes, max_recursion_depth, .{});
}

pub fn decodeOpts(comptime Msg: type, bytes: []const u8, comptime opts: DecodeOpts) DecodeError!Msg {
    return decodeDepthOpts(Msg, bytes, max_recursion_depth, opts);
}

pub fn decodeDepth(comptime Msg: type, bytes: []const u8, depth: u32) DecodeError!Msg {
    return decodeDepthOpts(Msg, bytes, depth, .{});
}

pub fn decodeDepthOpts(comptime Msg: type, bytes: []const u8, depth: u32, comptime opts: DecodeOpts) DecodeError!Msg {
    var out: Msg = .{};
    try mergeDepthOpts(Msg, &out, bytes, depth, opts);
    return out;
}

pub fn mergeDepth(comptime Msg: type, out: *Msg, bytes: []const u8, depth: u32) DecodeError!void {
    return mergeDepthOpts(Msg, out, bytes, depth, .{});
}

pub fn validate(comptime Msg: type, bytes: []const u8) DecodeError!void {
    return validateDepthOpts(Msg, bytes, max_recursion_depth, .{});
}

pub fn validateOpts(comptime Msg: type, bytes: []const u8, comptime opts: DecodeOpts) DecodeError!void {
    return validateDepthOpts(Msg, bytes, max_recursion_depth, opts);
}

pub fn validateDepth(comptime Msg: type, bytes: []const u8, depth: u32) DecodeError!void {
    return validateDepthOpts(Msg, bytes, depth, .{});
}

// --- Wire Primitives ---

const Tag = struct { field_number: u29, wire_type: WireType };

inline fn decodeTag(raw: u32) DecodeError!Tag {
    const field_num: u29 = @truncate(raw >> 3);
    if (field_num == 0) return error.InvalidTag;
    const raw_wt: u3 = @truncate(raw & 7);
    if (raw_wt > 5) return error.InvalidWireType;
    return .{ .field_number = field_num, .wire_type = @fromBackingInt(raw_wt) };
}

inline fn varintSize(v: u64) usize {
    const bits: usize = 63 - @as(usize, @clz(v | 1));
    return (bits * 9 + 73) >> 6;
}

inline fn encodeZigZag32(v: i32) u32 {
    return @bitCast((v << 1) ^ (v >> 31));
}
inline fn decodeZigZag32(v: u32) i32 {
    return @as(i32, @bitCast(v >> 1)) ^ -@as(i32, @intCast(v & 1));
}
inline fn encodeZigZag64(v: i64) u64 {
    return @bitCast((v << 1) ^ (v >> 63));
}
inline fn decodeZigZag64(v: u64) i64 {
    return @as(i64, @bitCast(v >> 1)) ^ -@as(i64, @intCast(v & 1));
}

pub const SliceWriter = struct {
    pub const Error = EncodeError;

    buf: []u8,
    pos: usize = 0,

    pub inline fn init(buf: []u8) SliceWriter {
        return .{ .buf = buf };
    }

    pub inline fn writeByte(self: *SliceWriter, b: u8) EncodeError!void {
        if (self.pos >= self.buf.len) return error.BufferTooSmall;
        self.buf[self.pos] = b;
        self.pos += 1;
    }

    pub inline fn writeAll(self: *SliceWriter, data: []const u8) EncodeError!void {
        if (data.len > self.buf.len - self.pos) return error.BufferTooSmall;
        @memcpy(self.buf[self.pos .. self.pos + data.len], data);
        self.pos += data.len;
    }

    pub inline fn writeVarint(self: *SliceWriter, value: u64) EncodeError!void {
        var v = value;
        while (v >= 0x80) : (v >>= 7) {
            try self.writeByte(@as(u8, @truncate(v)) | 0x80);
        }
        try self.writeByte(@truncate(v));
    }

    pub inline fn writeFixed32(self: *SliceWriter, v: u32) EncodeError!void {
        var tmp: [4]u8 = undefined;
        std.mem.writeInt(u32, &tmp, v, .little);
        try self.writeAll(&tmp);
    }

    pub inline fn writeFixed64(self: *SliceWriter, v: u64) EncodeError!void {
        var tmp: [8]u8 = undefined;
        std.mem.writeInt(u64, &tmp, v, .little);
        try self.writeAll(&tmp);
    }
};

pub const ReverseWriter = struct {
    buf: []u8,
    pos: usize,

    pub inline fn init(buf: []u8) ReverseWriter {
        return .{ .buf = buf, .pos = buf.len };
    }

    pub inline fn written(self: *const ReverseWriter) []const u8 {
        return self.buf[self.pos..];
    }

    pub inline fn reserve(self: *ReverseWriter, n: usize) EncodeError![]u8 {
        if (n > self.pos) {
            @branchHint(.unlikely);
            return error.BufferTooSmall;
        }
        self.pos -= n;
        return self.buf[self.pos .. self.pos + n];
    }

    pub inline fn writeByte(self: *ReverseWriter, b: u8) EncodeError!void {
        if (self.pos == 0) {
            @branchHint(.unlikely);
            return error.BufferTooSmall;
        }
        self.pos -= 1;
        self.buf[self.pos] = b;
    }

    pub inline fn writeAll(self: *ReverseWriter, data: []const u8) EncodeError!void {
        const dst = try self.reserve(data.len);
        @memcpy(dst, data);
    }

    pub inline fn writeVarint(self: *ReverseWriter, value: u64) EncodeError!void {
        if (value < 0x80) {
            @branchHint(.likely);
            return self.writeByte(@truncate(value));
        }
        var v = value;
        var tmp: [10]u8 = undefined;
        var i: usize = 0;
        while (v >= 0x80) : (i += 1) {
            tmp[i] = @as(u8, @truncate(v)) | 0x80;
            v >>= 7;
        }
        tmp[i] = @truncate(v);
        try self.writeAll(tmp[0 .. i + 1]);
    }

    pub inline fn writeTag(self: *ReverseWriter, field_number: u29, wt: WireType) EncodeError!void {
        const key: u32 = (@as(u32, field_number) << 3) | @backingInt(wt);
        try self.writeVarint(key);
    }

    pub inline fn writeFixed32(self: *ReverseWriter, v: u32) EncodeError!void {
        const dst = try self.reserve(4);
        std.mem.writeInt(u32, dst[0..4], v, .little);
    }

    pub inline fn writeFixed64(self: *ReverseWriter, v: u64) EncodeError!void {
        const dst = try self.reserve(8);
        std.mem.writeInt(u64, dst[0..8], v, .little);
    }

    pub inline fn writeBytes(self: *ReverseWriter, data: []const u8) EncodeError!void {
        try self.writeAll(data);
        try self.writeVarint(data.len);
    }
};

pub const Reader = struct {
    ptr: [*]const u8,
    end: [*]const u8,

    pub inline fn init(buf: []const u8) Reader {
        return .{ .ptr = buf.ptr, .end = buf.ptr + buf.len };
    }

    pub inline fn eof(self: *const Reader) bool {
        return self.ptr == self.end;
    }

    pub inline fn remaining(self: *const Reader) usize {
        return @intFromPtr(self.end) - @intFromPtr(self.ptr);
    }

    pub inline fn readVarint(self: *Reader) DecodeError!u64 {
        if (self.ptr == self.end) return error.UnexpectedEof;
        const b0 = self.ptr[0];
        self.ptr += 1;
        if (b0 < 0x80) return b0;
        var result: u64 = b0 & 0x7F;
        var count: usize = 1;
        while (count < 10) : (count += 1) {
            if (self.ptr == self.end) return error.UnexpectedEof;
            const b = self.ptr[0];
            self.ptr += 1;
            if (count == 9) {
                if (b >= 0x80) return error.VarintOverflow;
                return result | (@as(u64, b & 1) << 63);
            }
            result |= @as(u64, b & 0x7F) << @as(u6, @intCast(count * 7));
            if (b < 0x80) return result;
        }
        return error.VarintOverflow;
    }

    pub inline fn skipVarint(self: *Reader) DecodeError!void {
        var count: usize = 0;
        while (true) : (count += 1) {
            if (self.ptr == self.end) return error.UnexpectedEof;
            const b = self.ptr[0];
            self.ptr += 1;
            if (count == 9) {
                if (b >= 0x80) return error.VarintOverflow;
                return;
            }
            if (b < 0x80) return;
        }
    }

    pub inline fn readRawTag(self: *Reader) DecodeError!?u32 {
        if (self.ptr == self.end) return null;
        const b0 = self.ptr[0];
        if (b0 < 0x80) {
            @branchHint(.likely);
            self.ptr += 1;
            return b0;
        }
        const raw = try self.readVarint();
        if (raw == 0 or raw > std.math.maxInt(u32)) return error.InvalidTag;
        return @intCast(raw);
    }

    pub inline fn readFixed32(self: *Reader) DecodeError!u32 {
        if (self.remaining() < 4) return error.UnexpectedEof;
        const v = std.mem.readInt(u32, self.ptr[0..4], .little);
        self.ptr += 4;
        return v;
    }

    pub inline fn readFixed64(self: *Reader) DecodeError!u64 {
        if (self.remaining() < 8) return error.UnexpectedEof;
        const v = std.mem.readInt(u64, self.ptr[0..8], .little);
        self.ptr += 8;
        return v;
    }

    pub inline fn readBytes(self: *Reader) DecodeError![]const u8 {
        const len_u64 = try self.readVarint();
        const len = std.math.cast(usize, len_u64) orelse return error.UnexpectedEof;
        if (len > self.remaining()) return error.UnexpectedEof;
        const s = self.ptr[0..len];
        self.ptr += len;
        return s;
    }

    pub fn skipField(self: *Reader, tag: Tag, depth: u32) DecodeError!void {
        switch (tag.wire_type) {
            .varint => try self.skipVarint(),
            .i64 => {
                if (self.remaining() < 8) return error.UnexpectedEof;
                self.ptr += 8;
            },
            .len => _ = try self.readBytes(),
            .i32 => {
                if (self.remaining() < 4) return error.UnexpectedEof;
                self.ptr += 4;
            },
            .egroup => return error.UnmatchedEndGroup,
            .sgroup => {
                if (depth == 0) return error.RecursionLimitExceeded;
                while (try self.readRawTag()) |raw| {
                    const inner = try decodeTag(raw);
                    if (inner.wire_type == .egroup) {
                        if (inner.field_number != tag.field_number) return error.UnmatchedEndGroup;
                        return;
                    }
                    try self.skipField(inner, depth - 1);
                }
                return error.UnexpectedEof;
            },
        }
    }

    pub inline fn skipWireType(self: *Reader, comptime wt: WireType) DecodeError!void {
        switch (wt) {
            .varint => try self.skipVarint(),
            .i64 => {
                if (self.remaining() < 8) return error.UnexpectedEof;
                self.ptr += 8;
            },
            .len => _ = try self.readBytes(),
            .i32 => {
                if (self.remaining() < 4) return error.UnexpectedEof;
                self.ptr += 4;
            },
            .sgroup, .egroup => unreachable,
        }
    }
};

// --- Codecs ---

pub fn ScalarCodec(comptime kind: WireKind) type {
    return struct {
        pub const T = switch (kind) {
            .int32, .sint32, .sfixed32 => i32,
            .int64, .sint64, .sfixed64 => i64,
            .uint32, .fixed32 => u32,
            .uint64, .fixed64 => u64,
            .bool_ => bool,
            .float_ => f32,
            .double_ => f64,
            .string, .bytes => []const u8,
            else => @compileError("not a scalar WireKind"),
        };

        pub const wire_type: WireType = switch (kind) {
            .int32, .int64, .uint32, .uint64, .sint32, .sint64, .bool_ => .varint,
            .fixed32, .sfixed32, .float_ => .i32,
            .fixed64, .sfixed64, .double_ => .i64,
            .string, .bytes => .len,
            else => unreachable,
        };

        pub const is_packable: bool = (wire_type != .len);
        pub const is_message: bool = false;
        pub const is_bytes: bool = (kind == .bytes);
        pub const fixed_size: ?usize = switch (wire_type) {
            .i32 => 4,
            .i64 => 8,
            else => null,
        };
        pub const default_value: T = switch (kind) {
            .bool_ => false,
            .float_, .double_ => 0.0,
            .string, .bytes => "",
            else => 0,
        };

        pub inline fn isDefault(v: T) bool {
            return switch (kind) {
                .bool_ => !v,
                .float_ => @as(u32, @bitCast(v)) == 0,
                .double_ => @as(u64, @bitCast(v)) == 0,
                .string, .bytes => v.len == 0,
                else => v == 0,
            };
        }

        pub inline fn size(v: T) usize {
            return switch (kind) {
                .int32 => varintSize(@bitCast(@as(i64, v))),
                .int64 => varintSize(@bitCast(v)),
                .uint32, .uint64 => varintSize(v),
                .sint32 => varintSize(encodeZigZag32(v)),
                .sint64 => varintSize(encodeZigZag64(v)),
                .bool_ => 1,
                .fixed32, .sfixed32, .float_ => 4,
                .fixed64, .sfixed64, .double_ => 8,
                .string, .bytes => varintSize(v.len) + v.len,
                else => unreachable,
            };
        }

        pub inline fn writeForward(sw: *SliceWriter, v: T) EncodeError!void {
            switch (kind) {
                .int32 => try sw.writeVarint(@bitCast(@as(i64, v))),
                .int64 => try sw.writeVarint(@bitCast(v)),
                .uint32, .uint64 => try sw.writeVarint(v),
                .sint32 => try sw.writeVarint(encodeZigZag32(v)),
                .sint64 => try sw.writeVarint(encodeZigZag64(v)),
                .bool_ => try sw.writeByte(@intFromBool(v)),
                .fixed32 => try sw.writeFixed32(v),
                .sfixed32, .float_ => try sw.writeFixed32(@bitCast(v)),
                .fixed64 => try sw.writeFixed64(v),
                .sfixed64, .double_ => try sw.writeFixed64(@bitCast(v)),
                .string, .bytes => {
                    try sw.writeVarint(v.len);
                    try sw.writeAll(v);
                },
                else => unreachable,
            }
        }

        pub inline fn writeReverse(rw: *ReverseWriter, v: T) EncodeError!void {
            switch (kind) {
                .int32 => try rw.writeVarint(@bitCast(@as(i64, v))),
                .int64 => try rw.writeVarint(@bitCast(v)),
                .uint32, .uint64 => try rw.writeVarint(v),
                .sint32 => try rw.writeVarint(encodeZigZag32(v)),
                .sint64 => try rw.writeVarint(encodeZigZag64(v)),
                .bool_ => try rw.writeByte(@intFromBool(v)),
                .fixed32 => try rw.writeFixed32(v),
                .sfixed32, .float_ => try rw.writeFixed32(@bitCast(v)),
                .fixed64 => try rw.writeFixed64(v),
                .sfixed64, .double_ => try rw.writeFixed64(@bitCast(v)),
                .string, .bytes => try rw.writeBytes(v),
                else => unreachable,
            }
        }

        pub inline fn read(r: *Reader, depth: u32) DecodeError!T {
            return @This().readOpts(r, depth, .{});
        }

        pub inline fn readOpts(r: *Reader, depth: u32, comptime opts: DecodeOpts) DecodeError!T {
            _ = depth;
            return switch (kind) {
                .int32 => @as(i32, @truncate(@as(i64, @bitCast(try r.readVarint())))),
                .int64 => @as(i64, @bitCast(try r.readVarint())),
                .uint32 => @as(u32, @truncate(try r.readVarint())),
                .uint64 => try r.readVarint(),
                .sint32 => decodeZigZag32(@truncate(try r.readVarint())),
                .sint64 => decodeZigZag64(try r.readVarint()),
                .bool_ => (try r.readVarint()) != 0,
                .fixed32 => try r.readFixed32(),
                .sfixed32, .float_ => @bitCast(try r.readFixed32()),
                .fixed64 => try r.readFixed64(),
                .sfixed64, .double_ => @bitCast(try r.readFixed64()),
                .bytes => try r.readBytes(),
                .string => blk: {
                    const s = try r.readBytes();
                    if (comptime opts.validate_utf8) {
                        if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
                    }
                    break :blk s;
                },
                else => unreachable,
            };
        }

        pub inline fn validate(r: *Reader, depth: u32) DecodeError!void {
            return @This().validateOpts(r, depth, .{});
        }

        pub inline fn validateOpts(r: *Reader, depth: u32, comptime opts: DecodeOpts) DecodeError!void {
            _ = depth;
            switch (wire_type) {
                .varint => try r.skipVarint(),
                .i32 => try r.skipWireType(.i32),
                .i64 => try r.skipWireType(.i64),
                .len => {
                    const s = try r.readBytes();
                    if (comptime (kind == .string and opts.validate_utf8)) {
                        if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
                    }
                },
                else => unreachable,
            }
        }
    };
}

pub fn EnumCodec(comptime EnumT: type) type {
    return struct {
        pub const T = EnumT;
        pub const wire_type: WireType = .varint;
        pub const is_packable: bool = true;
        pub const is_message: bool = false;
        pub const is_bytes: bool = false;
        pub const fixed_size: ?usize = null;
        pub const default_value: T = @fromBackingInt(0);

        pub inline fn isDefault(v: T) bool {
            return @backingInt(v) == 0;
        }
        pub inline fn size(v: T) usize {
            return varintSize(@bitCast(@as(i64, @backingInt(v))));
        }
        pub inline fn writeForward(sw: *SliceWriter, v: T) EncodeError!void {
            try sw.writeVarint(@bitCast(@as(i64, @backingInt(v))));
        }
        pub inline fn writeReverse(rw: *ReverseWriter, v: T) EncodeError!void {
            try rw.writeVarint(@bitCast(@as(i64, @backingInt(v))));
        }
        pub inline fn read(r: *Reader, depth: u32) DecodeError!T {
            _ = depth;
            const raw: i32 = @truncate(@as(i64, @bitCast(try r.readVarint())));
            return @fromBackingInt(raw);
        }
        pub inline fn readOpts(r: *Reader, depth: u32, comptime opts: DecodeOpts) DecodeError!T {
            _ = opts;
            return @This().read(r, depth);
        }
        pub inline fn validate(r: *Reader, depth: u32) DecodeError!void {
            _ = depth;
            try r.skipVarint();
        }
        pub inline fn validateOpts(r: *Reader, depth: u32, comptime opts: DecodeOpts) DecodeError!void {
            _ = opts;
            return @This().validate(r, depth);
        }
    };
}

pub fn MessageCodec(comptime MsgT: type) type {
    return struct {
        pub const T = MsgT;
        pub const wire_type: WireType = .len;
        pub const is_packable: bool = false;
        pub const is_message: bool = true;
        pub const is_bytes: bool = false;
        pub const fixed_size: ?usize = null;
        pub const default_value: T = .{};

        pub inline fn isDefault(_: T) bool {
            return false;
        }
        pub fn writeReverse(rw: *ReverseWriter, v: T) EncodeError!void {
            const end = rw.pos;
            try encodeReverse(v, rw);
            try rw.writeVarint(end - rw.pos);
        }
        pub fn read(r: *Reader, depth: u32) DecodeError!T {
            return @This().readOpts(r, depth, .{});
        }
        pub fn readOpts(r: *Reader, depth: u32, comptime opts: DecodeOpts) DecodeError!T {
            return decodeDepthOpts(MsgT, try r.readBytes(), depth, opts);
        }
        pub fn mergeRead(dst: *T, r: *Reader, depth: u32) DecodeError!void {
            return @This().mergeReadOpts(dst, r, depth, .{});
        }
        pub fn mergeReadOpts(dst: *T, r: *Reader, depth: u32, comptime opts: DecodeOpts) DecodeError!void {
            try mergeDepthOpts(MsgT, dst, try r.readBytes(), depth, opts);
        }
        pub fn validate(r: *Reader, depth: u32) DecodeError!void {
            return @This().validateOpts(r, depth, .{});
        }
        pub fn validateOpts(r: *Reader, depth: u32, comptime opts: DecodeOpts) DecodeError!void {
            try validateDepthOpts(MsgT, try r.readBytes(), depth, opts);
        }
    };
}

fn FieldCodec(comptime kind: WireKind, comptime T: type) type {
    return switch (kind) {
        .@"enum" => EnumCodec(T),
        .message => MessageCodec(T),
        .lazy => @compileError("Lazy handled directly"),
        else => ScalarCodec(kind),
    };
}

// --- Zero-Allocation Views: Lazy, Repeated, Map ---

const WireWindow = struct { buf: []const u8, field_number: u29 };
const RawTagSlice = struct { data: []const u8, tag_ptr: [*]const u8 };

inline fn canExtend(prev_ptr: [*]const u8, msg_start: [*]const u8, tag_ptr: [*]const u8) bool {
    const base = @intFromPtr(msg_start);
    const p = @intFromPtr(prev_ptr);
    const t = @intFromPtr(tag_ptr);
    return p >= base and p <= t;
}

fn rawSpanSize(buf: []const u8, src_field: u29, dst_field: u29, comptime wt: WireType) usize {
    var total: usize = 0;
    var r = Reader.init(buf);
    const want: u32 = (@as(u32, src_field) << 3) | @backingInt(wt);
    const dst_tag_len = varintSize((@as(u32, dst_field) << 3) | @backingInt(wt));
    while (true) {
        const start = r.ptr;
        const raw = (r.readRawTag() catch return 0) orelse break;
        const after_tag = r.ptr;
        const tag = decodeTag(raw) catch return 0;
        r.skipField(tag, max_recursion_depth) catch return 0;
        if (raw == want) {
            total += if (src_field == dst_field)
                @intFromPtr(r.ptr) - @intFromPtr(start)
            else
                dst_tag_len + (@intFromPtr(r.ptr) - @intFromPtr(after_tag));
        }
    }
    return total;
}

fn writeRawSpans(buf: []const u8, src_field: u29, dst_field: u29, comptime wt: WireType, sw: *SliceWriter) EncodeError!void {
    var r = Reader.init(buf);
    const want: u32 = (@as(u32, src_field) << 3) | @backingInt(wt);
    const dst_tag: u32 = (@as(u32, dst_field) << 3) | @backingInt(wt);
    while (true) {
        const start = r.ptr;
        const raw = (r.readRawTag() catch unreachable) orelse break;
        const after_tag = r.ptr;
        const tag = decodeTag(raw) catch unreachable;
        r.skipField(tag, max_recursion_depth) catch unreachable;
        if (raw == want) {
            if (src_field == dst_field) {
                try sw.writeAll(start[0 .. @intFromPtr(r.ptr) - @intFromPtr(start)]);
            } else {
                try sw.writeVarint(dst_tag);
                try sw.writeAll(after_tag[0 .. @intFromPtr(r.ptr) - @intFromPtr(after_tag)]);
            }
        }
    }
}

pub fn Lazy(comptime MsgT: type) type {
    return union(enum) {
        raw: []const u8,
        ptr: *const MsgT,
        raw_wire: RawTagSlice,
        wire: WireWindow,

        pub const Child = MsgT;

        pub fn decode(self: @This()) DecodeError!MsgT {
            return self.decodeDepthOpts(max_recursion_depth, .{});
        }

        pub fn decodeOpts(self: @This(), comptime opts: DecodeOpts) DecodeError!MsgT {
            return self.decodeDepthOpts(max_recursion_depth, opts);
        }

        pub fn decodeDepth(self: @This(), depth: u32) DecodeError!MsgT {
            return self.decodeDepthOpts(depth, .{});
        }

        pub fn decodeDepthOpts(self: @This(), depth: u32, comptime opts: DecodeOpts) DecodeError!MsgT {
            return switch (self) {
                .raw => |b| root.decodeDepthOpts(MsgT, b, depth, opts),
                .raw_wire => |s| root.decodeDepthOpts(MsgT, s.data, depth, opts),
                .ptr => |p| p.*,
                .wire => |w| blk: {
                    var msg: MsgT = .{};
                    var r = Reader.init(w.buf);
                    const want: u32 = (@as(u32, w.field_number) << 3) | @backingInt(WireType.len);
                    while (try r.readRawTag()) |raw| {
                        if (raw == want) {
                            try mergeDepthOpts(MsgT, &msg, try r.readBytes(), depth, opts);
                        } else {
                            try r.skipField(try decodeTag(raw), depth);
                        }
                    }
                    break :blk msg;
                },
            };
        }

        pub fn mergeRaw(self: *@This(), msg_start: [*]const u8, tag_ptr: [*]const u8, sub: []const u8, end_ptr: [*]const u8, field_number: u29) DecodeError!void {
            switch (self.*) {
                .raw_wire => |prev| {
                    if (!canExtend(prev.tag_ptr, msg_start, tag_ptr)) return error.DisjointMergeUnsupported;
                    self.* = .{ .wire = .{
                        .buf = prev.tag_ptr[0 .. @intFromPtr(end_ptr) - @intFromPtr(prev.tag_ptr)],
                        .field_number = field_number,
                    } };
                },
                .wire => |*prev| {
                    if (!canExtend(prev.buf.ptr, msg_start, tag_ptr)) return error.DisjointMergeUnsupported;
                    prev.buf = prev.buf.ptr[0 .. @intFromPtr(end_ptr) - @intFromPtr(prev.buf.ptr)];
                },
                else => {
                    _ = sub;
                    return error.DisjointMergeUnsupported;
                },
            }
        }

        pub fn encodeReverse(self: @This(), rw: *ReverseWriter) EncodeError!void {
            switch (self) {
                .raw => |b| try rw.writeAll(b),
                .raw_wire => |s| try rw.writeAll(s.data),
                .ptr => |p| try root.encodeReverse(p.*, rw),
                .wire => |w| {
                    var sz: usize = 0;
                    var r1 = Reader.init(w.buf);
                    const want: u32 = (@as(u32, w.field_number) << 3) | @backingInt(WireType.len);
                    while (r1.readRawTag() catch unreachable) |raw| {
                        if (raw == want) sz += (r1.readBytes() catch unreachable).len else r1.skipField(decodeTag(raw) catch unreachable, max_recursion_depth) catch unreachable;
                    }
                    const dst = try rw.reserve(sz);
                    var sw = SliceWriter.init(dst);
                    var r2 = Reader.init(w.buf);
                    while (r2.readRawTag() catch unreachable) |raw| {
                        if (raw == want) try sw.writeAll(r2.readBytes() catch unreachable) else r2.skipField(decodeTag(raw) catch unreachable, max_recursion_depth) catch unreachable;
                    }
                },
            }
        }
    };
}

pub fn Repeated(comptime Codec: type) type {
    return union(enum) {
        slice: []const Codec.T,
        packed_wire: RawTagSlice,
        wire: WireWindow,

        pub const ItemCodec = Codec;
        pub const empty: @This() = .{ .slice = &.{} };

        pub const Iterator = struct {
            src: union(enum) {
                slice: struct { items: []const Codec.T, idx: usize = 0 },
                packed_r: Reader,
                wire: struct { r: Reader, field_number: u29, pr: ?Reader = null },
            },

            pub fn next(self: *Iterator) DecodeError!?Codec.T {
                return self.nextOpts(.{});
            }

            pub fn nextOpts(self: *Iterator, comptime opts: DecodeOpts) DecodeError!?Codec.T {
                switch (self.src) {
                    .slice => |*s| {
                        if (s.idx >= s.items.len) return null;
                        const item = s.items[s.idx];
                        s.idx += 1;
                        return item;
                    },
                    .packed_r => |*pr| {
                        if (pr.eof()) return null;
                        return try Codec.readOpts(pr, max_recursion_depth, opts);
                    },
                    .wire => |*w| {
                        const want_u: u32 = (@as(u32, w.field_number) << 3) | @backingInt(Codec.wire_type);
                        const want_p: u32 = (@as(u32, w.field_number) << 3) | @backingInt(WireType.len);
                        while (true) {
                            if (w.pr) |*pr| {
                                if (!pr.eof()) return try Codec.readOpts(pr, max_recursion_depth, opts);
                                w.pr = null;
                            }
                            const raw = (try w.r.readRawTag()) orelse return null;
                            if (raw == want_u) return try Codec.readOpts(&w.r, max_recursion_depth, opts);
                            if (comptime Codec.is_packable) {
                                if (raw == want_p) {
                                    w.pr = Reader.init(try w.r.readBytes());
                                    continue;
                                }
                            }
                            const tag = try decodeTag(raw);
                            if (tag.field_number == w.field_number) return error.WireTypeMismatch;
                            try w.r.skipField(tag, max_recursion_depth);
                        }
                    },
                }
            }
        };

        pub inline fn iterator(self: @This()) Iterator {
            return switch (self) {
                .slice => |s| .{ .src = .{ .slice = .{ .items = s } } },
                .packed_wire => |p| .{ .src = .{ .packed_r = Reader.init(p.data) } },
                .wire => |w| .{ .src = .{ .wire = .{ .r = Reader.init(w.buf), .field_number = w.field_number } } },
            };
        }

        pub fn validatePacked(payload: []const u8) DecodeError!void {
            if (comptime Codec.fixed_size) |fsz| {
                if (payload.len % fsz != 0) return error.UnexpectedEof;
            } else {
                var r = Reader.init(payload);
                while (!r.eof()) try r.skipVarint();
            }
        }

        pub fn recordPacked(self: *@This(), msg_start: [*]const u8, tag_ptr: [*]const u8, r: *Reader, field_number: u29) DecodeError!void {
            const payload = try r.readBytes();
            try validatePacked(payload);
            switch (self.*) {
                .slice => |s| {
                    if (s.len != 0) return error.DisjointMergeUnsupported;
                    self.* = .{ .packed_wire = .{ .data = payload, .tag_ptr = tag_ptr } };
                },
                .packed_wire => |prev| {
                    if (payload.len == 0) return;
                    if (prev.data.len == 0) {
                        self.* = .{ .packed_wire = .{ .data = payload, .tag_ptr = tag_ptr } };
                        return;
                    }
                    if (!canExtend(prev.tag_ptr, msg_start, tag_ptr)) return error.DisjointMergeUnsupported;
                    self.* = .{ .wire = .{
                        .buf = prev.tag_ptr[0 .. @intFromPtr(r.ptr) - @intFromPtr(prev.tag_ptr)],
                        .field_number = field_number,
                    } };
                },
                .wire => |*prev| {
                    if (!canExtend(prev.buf.ptr, msg_start, tag_ptr)) return error.DisjointMergeUnsupported;
                    prev.buf = prev.buf.ptr[0 .. @intFromPtr(r.ptr) - @intFromPtr(prev.buf.ptr)];
                },
            }
        }

        pub fn recordUnpacked(self: *@This(), msg_start: [*]const u8, tag_ptr: [*]const u8, r: *Reader, field_number: u29, depth: u32) DecodeError!void {
            return self.recordUnpackedOpts(msg_start, tag_ptr, r, field_number, depth, .{});
        }

        pub fn recordUnpackedOpts(self: *@This(), msg_start: [*]const u8, tag_ptr: [*]const u8, r: *Reader, field_number: u29, depth: u32, comptime opts: DecodeOpts) DecodeError!void {
            try Codec.validateOpts(r, depth, opts);
            const span = tag_ptr[0 .. @intFromPtr(r.ptr) - @intFromPtr(tag_ptr)];
            switch (self.*) {
                .slice => |s| {
                    if (s.len != 0) return error.DisjointMergeUnsupported;
                    self.* = .{ .wire = .{ .buf = span, .field_number = field_number } };
                },
                .packed_wire => |prev| {
                    if (prev.data.len == 0) {
                        self.* = .{ .wire = .{ .buf = span, .field_number = field_number } };
                        return;
                    }
                    if (!canExtend(prev.tag_ptr, msg_start, tag_ptr)) return error.DisjointMergeUnsupported;
                    self.* = .{ .wire = .{
                        .buf = prev.tag_ptr[0 .. @intFromPtr(r.ptr) - @intFromPtr(prev.tag_ptr)],
                        .field_number = field_number,
                    } };
                },
                .wire => |*prev| {
                    if (!canExtend(prev.buf.ptr, msg_start, tag_ptr)) return error.DisjointMergeUnsupported;
                    prev.buf = prev.buf.ptr[0 .. @intFromPtr(r.ptr) - @intFromPtr(prev.buf.ptr)];
                },
            }
        }

        pub fn encodeReverse(self: @This(), field_number: u29, comptime pack: bool, rw: *ReverseWriter) EncodeError!void {
            switch (self) {
                .slice => |items| {
                    if (items.len == 0) return;
                    if (comptime (Codec.is_packable and pack)) {
                        const end = rw.pos;
                        var i = items.len;
                        while (i > 0) {
                            i -= 1;
                            try Codec.writeReverse(rw, items[i]);
                        }
                        try rw.writeVarint(end - rw.pos);
                        try rw.writeTag(field_number, .len);
                    } else {
                        var i = items.len;
                        while (i > 0) {
                            i -= 1;
                            try Codec.writeReverse(rw, items[i]);
                            try rw.writeTag(field_number, Codec.wire_type);
                        }
                    }
                },
                .packed_wire => |p| {
                    if (comptime !Codec.is_packable) unreachable;
                    if (p.data.len == 0) return;
                    if (comptime pack) {
                        try rw.writeBytes(p.data);
                        try rw.writeTag(field_number, .len);
                    } else {
                        var sz: usize = 0;
                        var r1 = Reader.init(p.data);
                        while (!r1.eof()) {
                            const v = Codec.read(&r1, max_recursion_depth) catch unreachable;
                            sz += varintSize(@as(u64, field_number) << 3) + Codec.size(v);
                        }
                        const dst = try rw.reserve(sz);
                        var sw = SliceWriter.init(dst);
                        var r2 = Reader.init(p.data);
                        while (!r2.eof()) {
                            const v = Codec.read(&r2, max_recursion_depth) catch unreachable;
                            try sw.writeVarint((@as(u32, field_number) << 3) | @backingInt(Codec.wire_type));
                            try Codec.writeForward(&sw, v);
                        }
                    }
                },
                .wire => |w| {
                    if (comptime !Codec.is_packable) {
                        const sz = rawSpanSize(w.buf, w.field_number, field_number, Codec.wire_type);
                        if (sz == 0) return;
                        const dst = try rw.reserve(sz);
                        var sw = SliceWriter.init(dst);
                        try writeRawSpans(w.buf, w.field_number, field_number, Codec.wire_type, &sw);
                    } else if (comptime pack) {
                        var payload: usize = 0;
                        var it1 = self.iterator();
                        while (it1.next() catch unreachable) |v| payload += Codec.size(v);
                        if (payload == 0) return;
                        const dst = try rw.reserve(payload);
                        var sw = SliceWriter.init(dst);
                        var it2 = self.iterator();
                        while (it2.next() catch unreachable) |v| try Codec.writeForward(&sw, v);
                        try rw.writeVarint(payload);
                        try rw.writeTag(field_number, .len);
                    } else {
                        var total: usize = 0;
                        const tsz = varintSize(@as(u64, field_number) << 3);
                        var it1 = self.iterator();
                        while (it1.next() catch unreachable) |v| total += tsz + Codec.size(v);
                        if (total == 0) return;
                        const dst = try rw.reserve(total);
                        var sw = SliceWriter.init(dst);
                        var it2 = self.iterator();
                        while (it2.next() catch unreachable) |v| {
                            try sw.writeVarint((@as(u32, field_number) << 3) | @backingInt(Codec.wire_type));
                            try Codec.writeForward(&sw, v);
                        }
                    }
                },
            }
        }
    };
}

inline fn keysEqual(comptime K: type, a: K, b: K) bool {
    return if (K == []const u8) std.mem.eql(u8, a, b) else a == b;
}

pub fn Map(comptime KCodec: type, comptime VCodec: type) type {
    return union(enum) {
        slice: []const Entry,
        wire: WireWindow,

        pub const ValCodec = VCodec;
        pub const Entry = struct { key: KCodec.T, value: VCodec.T };
        pub const empty: @This() = .{ .slice = &.{} };

        pub fn validateEntry(bytes: []const u8, depth: u32) DecodeError!void {
            return validateEntryOpts(bytes, depth, .{});
        }

        pub fn validateEntryOpts(bytes: []const u8, depth: u32, comptime opts: DecodeOpts) DecodeError!void {
            if (depth == 0) return error.RecursionLimitExceeded;
            var r = Reader.init(bytes);
            const ktag: u32 = (@as(u32, 1) << 3) | @backingInt(KCodec.wire_type);
            const vtag: u32 = (@as(u32, 2) << 3) | @backingInt(VCodec.wire_type);
            while (try r.readRawTag()) |raw| {
                if (raw == ktag) {
                    try KCodec.validateOpts(&r, depth - 1, opts);
                } else if (raw == vtag) {
                    try VCodec.validateOpts(&r, depth - 1, opts);
                } else {
                    const tag = try decodeTag(raw);
                    if (tag.field_number == 1 or tag.field_number == 2) return error.WireTypeMismatch;
                    try r.skipField(tag, depth - 1);
                }
            }
        }

        pub fn decodeEntry(bytes: []const u8, depth: u32) DecodeError!Entry {
            return decodeEntryOpts(bytes, depth, .{});
        }

        pub fn decodeEntryOpts(bytes: []const u8, depth: u32, comptime opts: DecodeOpts) DecodeError!Entry {
            var k: KCodec.T = KCodec.default_value;
            var v: VCodec.T = VCodec.default_value;
            var r = Reader.init(bytes);
            const ktag: u32 = (@as(u32, 1) << 3) | @backingInt(KCodec.wire_type);
            const vtag: u32 = (@as(u32, 2) << 3) | @backingInt(VCodec.wire_type);
            while (try r.readRawTag()) |raw| {
                if (raw == ktag) {
                    k = try KCodec.readOpts(&r, depth, opts);
                } else if (raw == vtag) {
                    if (comptime VCodec.is_message) {
                        if (depth == 0) return error.RecursionLimitExceeded;
                        try VCodec.mergeReadOpts(&v, &r, depth - 1, opts);
                    } else {
                        v = try VCodec.readOpts(&r, depth, opts);
                    }
                } else {
                    const tag = try decodeTag(raw);
                    if (tag.field_number == 1 or tag.field_number == 2) return error.WireTypeMismatch;
                    try r.skipField(tag, depth);
                }
            }
            return .{ .key = k, .value = v };
        }

        pub fn recordEntry(self: *@This(), msg_start: [*]const u8, tag_ptr: [*]const u8, r: *Reader, field_number: u29, depth: u32) DecodeError!void {
            return self.recordEntryOpts(msg_start, tag_ptr, r, field_number, depth, .{});
        }

        pub fn recordEntryOpts(self: *@This(), msg_start: [*]const u8, tag_ptr: [*]const u8, r: *Reader, field_number: u29, depth: u32, comptime opts: DecodeOpts) DecodeError!void {
            try validateEntryOpts(try r.readBytes(), depth, opts);
            const span = tag_ptr[0 .. @intFromPtr(r.ptr) - @intFromPtr(tag_ptr)];
            switch (self.*) {
                .slice => |s| {
                    if (s.len != 0) return error.DisjointMergeUnsupported;
                    self.* = .{ .wire = .{ .buf = span, .field_number = field_number } };
                },
                .wire => |*prev| {
                    if (!canExtend(prev.buf.ptr, msg_start, tag_ptr)) return error.DisjointMergeUnsupported;
                    prev.buf = prev.buf.ptr[0 .. @intFromPtr(r.ptr) - @intFromPtr(prev.buf.ptr)];
                },
            }
        }

        pub const Iterator = struct {
            src: union(enum) {
                slice: struct { items: []const Entry, idx: usize = 0 },
                wire: struct { r: Reader, field_number: u29 },
            },

            pub fn next(self: *Iterator) DecodeError!?Entry {
                return self.nextOpts(.{});
            }

            pub fn nextOpts(self: *Iterator, comptime opts: DecodeOpts) DecodeError!?Entry {
                switch (self.src) {
                    .slice => |*s| {
                        if (s.idx >= s.items.len) return null;
                        const e = s.items[s.idx];
                        s.idx += 1;
                        return e;
                    },
                    .wire => |*w| {
                        const want: u32 = (@as(u32, w.field_number) << 3) | @backingInt(WireType.len);
                        while (try w.r.readRawTag()) |raw| {
                            if (raw == want) return try decodeEntryOpts(try w.r.readBytes(), max_recursion_depth, opts);
                            const tag = try decodeTag(raw);
                            if (tag.field_number == w.field_number) return error.WireTypeMismatch;
                            try w.r.skipField(tag, max_recursion_depth);
                        }
                        return null;
                    },
                }
            }
        };

        pub inline fn iterator(self: @This()) Iterator {
            return switch (self) {
                .slice => |s| .{ .src = .{ .slice = .{ .items = s } } },
                .wire => |w| .{ .src = .{ .wire = .{ .r = Reader.init(w.buf), .field_number = w.field_number } } },
            };
        }

        pub fn get(self: @This(), key: KCodec.T) DecodeError!?VCodec.T {
            return self.getOpts(key, .{});
        }

        pub fn getOpts(self: @This(), key: KCodec.T, comptime opts: DecodeOpts) DecodeError!?VCodec.T {
            switch (self) {
                .slice => |items| {
                    var i = items.len;
                    while (i > 0) {
                        i -= 1;
                        if (keysEqual(KCodec.T, items[i].key, key)) return items[i].value;
                    }
                    return null;
                },
                .wire => |w| {
                    var found: ?VCodec.T = null;
                    var r = Reader.init(w.buf);
                    const want: u32 = (@as(u32, w.field_number) << 3) | @backingInt(WireType.len);
                    const ktag: u32 = (@as(u32, 1) << 3) | @backingInt(KCodec.wire_type);
                    const vtag: u32 = (@as(u32, 2) << 3) | @backingInt(VCodec.wire_type);
                    while (try r.readRawTag()) |raw| {
                        if (raw != want) {
                            try r.skipField(try decodeTag(raw), max_recursion_depth);
                            continue;
                        }
                        const eb = try r.readBytes();
                        var er = Reader.init(eb);
                        var k: KCodec.T = KCodec.default_value;
                        var v: VCodec.T = VCodec.default_value;
                        var has_k = false;
                        var match_k = false;
                        var skipped_v = false;
                        while (try er.readRawTag()) |eraw| {
                            if (eraw == ktag) {
                                k = try KCodec.readOpts(&er, max_recursion_depth - 1, opts);
                                has_k = true;
                                match_k = keysEqual(KCodec.T, k, key);
                                if (match_k and skipped_v) {
                                    const full = try decodeEntryOpts(eb, max_recursion_depth, opts);
                                    if (keysEqual(KCodec.T, full.key, key)) found = full.value;
                                    match_k = false;
                                    break;
                                }
                            } else if (eraw == vtag) {
                                if (has_k and !match_k) {
                                    try er.skipWireType(VCodec.wire_type);
                                    skipped_v = true;
                                } else if (comptime VCodec.is_message) {
                                    try VCodec.mergeReadOpts(&v, &er, max_recursion_depth - 1, opts);
                                } else {
                                    v = try VCodec.readOpts(&er, max_recursion_depth - 1, opts);
                                }
                            } else {
                                try er.skipField(try decodeTag(eraw), max_recursion_depth - 1);
                            }
                        }
                        if (!has_k) match_k = keysEqual(KCodec.T, k, key);
                        if (match_k) found = v;
                    }
                    return found;
                },
            }
        }

        pub fn encodeReverse(self: @This(), field_number: u29, rw: *ReverseWriter) EncodeError!void {
            switch (self) {
                .slice => |items| {
                    var i = items.len;
                    while (i > 0) {
                        i -= 1;
                        const e = items[i];
                        const end = rw.pos;
                        if (!VCodec.isDefault(e.value)) {
                            try VCodec.writeReverse(rw, e.value);
                            try rw.writeTag(2, VCodec.wire_type);
                        }
                        if (!KCodec.isDefault(e.key)) {
                            try KCodec.writeReverse(rw, e.key);
                            try rw.writeTag(1, KCodec.wire_type);
                        }
                        try rw.writeVarint(end - rw.pos);
                        try rw.writeTag(field_number, .len);
                    }
                },
                .wire => |w| {
                    const sz = rawSpanSize(w.buf, w.field_number, field_number, .len);
                    if (sz == 0) return;
                    const dst = try rw.reserve(sz);
                    var sw = SliceWriter.init(dst);
                    try writeRawSpans(w.buf, w.field_number, field_number, .len, &sw);
                },
            }
        }
    };
}

// --- Table-Driven Comptime Wire Engine ---

pub fn encodeReverse(msg: anytype, rw: *ReverseWriter) EncodeError!void {
    @setEvalBranchQuota(100_000);
    const Msg = @TypeOf(msg);
    const fields = Msg._pb;

    comptime var i: usize = fields.len;
    inline while (i > 0) {
        i -= 1;
        const f = fields[i];
        switch (comptime f.kind) {
            .singular => {
                const v = @field(msg, f.name);
                const Codec = FieldCodec(f.wire, @TypeOf(v));
                if (!Codec.isDefault(v)) {
                    try Codec.writeReverse(rw, v);
                    try rw.writeTag(f.number, Codec.wire_type);
                }
            },
            .optional => {
                if (@field(msg, f.name)) |v| {
                    if (comptime f.wire == .message) {
                        const end = rw.pos;
                        try encodeReverse(v, rw);
                        try rw.writeVarint(end - rw.pos);
                        try rw.writeTag(f.number, .len);
                    } else if (comptime f.wire == .lazy) {
                        const end = rw.pos;
                        try v.encodeReverse(rw);
                        try rw.writeVarint(end - rw.pos);
                        try rw.writeTag(f.number, .len);
                    } else {
                        const Codec = FieldCodec(f.wire, @TypeOf(v));
                        try Codec.writeReverse(rw, v);
                        try rw.writeTag(f.number, Codec.wire_type);
                    }
                }
            },
            .repeated => try @field(msg, f.name).encodeReverse(f.number, f.packed_write, rw),
            .map => try @field(msg, f.name).encodeReverse(f.number, rw),
            .oneof => {
                if (@field(msg, f.oneof_field)) |u| {
                    switch (u) {
                        inline else => |payload, active_tag| {
                            if (comptime std.mem.eql(u8, @tagName(active_tag), f.name)) {
                                if (comptime f.wire == .message) {
                                    const end = rw.pos;
                                    try encodeReverse(payload, rw);
                                    try rw.writeVarint(end - rw.pos);
                                    try rw.writeTag(f.number, .len);
                                } else if (comptime f.wire == .lazy) {
                                    const end = rw.pos;
                                    try payload.encodeReverse(rw);
                                    try rw.writeVarint(end - rw.pos);
                                    try rw.writeTag(f.number, .len);
                                } else {
                                    const Codec = FieldCodec(f.wire, @TypeOf(payload));
                                    try Codec.writeReverse(rw, payload);
                                    try rw.writeTag(f.number, Codec.wire_type);
                                }
                            }
                        },
                    }
                }
            },
        }
    }
}

const TagEntry = struct {
    raw_tag: u32,
    field_idx: usize,
    is_packed: bool,
};

fn fieldPrimaryWireType(comptime Msg: type, comptime f: Field) WireType {
    return switch (f.kind) {
        .singular => FieldCodec(f.wire, @FieldType(Msg, f.name)).wire_type,
        .optional => blk: {
            if (f.wire == .message or f.wire == .lazy) break :blk .len;
            const Inner = @typeInfo(@FieldType(Msg, f.name)).optional.child;
            break :blk FieldCodec(f.wire, Inner).wire_type;
        },
        .repeated => @FieldType(Msg, f.name).ItemCodec.wire_type,
        .map => .len,
        .oneof => blk: {
            if (f.wire == .message or f.wire == .lazy) break :blk .len;
            const UnionT = @typeInfo(@FieldType(Msg, f.oneof_field)).optional.child;
            break :blk FieldCodec(f.wire, @FieldType(UnionT, f.name)).wire_type;
        },
    };
}

fn fieldIsPackableRepeated(comptime Msg: type, comptime f: Field) bool {
    return f.kind == .repeated and @FieldType(Msg, f.name).ItemCodec.is_packable;
}

fn TagDispatch(comptime Msg: type) type {
    return struct {
        pub const entries: []const TagEntry = blk: {
            @setEvalBranchQuota(1_000_000);
            var count: usize = 0;
            for (Msg._pb) |f| {
                count += if (fieldIsPackableRepeated(Msg, f)) 2 else 1;
            }
            var arr: [count]TagEntry = undefined;
            var i: usize = 0;
            for (Msg._pb, 0..) |f, fi| {
                const wt = fieldPrimaryWireType(Msg, f);
                arr[i] = .{
                    .raw_tag = (@as(u32, f.number) << 3) | @backingInt(wt),
                    .field_idx = fi,
                    .is_packed = false,
                };
                i += 1;
                if (fieldIsPackableRepeated(Msg, f)) {
                    arr[i] = .{
                        .raw_tag = (@as(u32, f.number) << 3) | @backingInt(WireType.len),
                        .field_idx = fi,
                        .is_packed = true,
                    };
                    i += 1;
                }
            }
            const final = arr;
            break :blk &final;
        };

        pub const IdxT = if (entries.len < 255) u8 else if (entries.len < 65535) u16 else u32;
        pub const no_match: IdxT = std.math.maxInt(IdxT);

        /// O(1) lookup for all 1-byte protobuf tags (field numbers 1..15).
        pub const fast_lut: [128]IdxT = blk: {
            @setEvalBranchQuota(1_000_000);
            var lut: [128]IdxT = @splat(no_match);
            for (entries, 0..) |e, ei| {
                if (e.raw_tag < 128) lut[e.raw_tag] = @intCast(ei);
            }
            break :blk lut;
        };

        const HighEntry = struct { raw_tag: u32, entry_idx: IdxT };

        /// Comptime-sorted table for multi-byte tags (field numbers >= 16).
        pub const high_entries: []const HighEntry = blk: {
            @setEvalBranchQuota(1_000_000);
            var count: usize = 0;
            for (entries) |e| if (e.raw_tag >= 128) {
                count += 1;
            };
            var arr: [count]HighEntry = undefined;
            var i: usize = 0;
            for (entries, 0..) |e, ei| if (e.raw_tag >= 128) {
                arr[i] = .{ .raw_tag = e.raw_tag, .entry_idx = @intCast(ei) };
                i += 1;
            };
            var a: usize = 1;
            while (a < arr.len) : (a += 1) {
                const key = arr[a];
                var b = a;
                while (b > 0 and arr[b - 1].raw_tag > key.raw_tag) : (b -= 1) {
                    arr[b] = arr[b - 1];
                }
                arr[b] = key;
            }
            const final = arr;
            break :blk &final;
        };

        pub const low_field_mask: u64 = blk: {
            @setEvalBranchQuota(1_000_000);
            var m: u64 = 0;
            for (Msg._pb) |f| {
                if (f.number < 64) m |= @as(u64, 1) << @intCast(f.number);
            }
            break :blk m;
        };

        pub const has_high_fields: bool = blk: {
            @setEvalBranchQuota(1_000_000);
            for (Msg._pb) |f| {
                if (f.number >= 64) break :blk true;
            }
            break :blk false;
        };

        pub inline fn lookup(raw_tag: u32) IdxT {
            if (raw_tag < 128) {
                @branchHint(.likely);
                return fast_lut[raw_tag];
            }
            if (comptime high_entries.len == 0) return no_match;
            if (comptime high_entries.len <= 12) {
                inline for (high_entries) |he| {
                    if (raw_tag == he.raw_tag) return he.entry_idx;
                }
                return no_match;
            }
            var lo: usize = 0;
            var hi: usize = high_entries.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const k = high_entries[mid].raw_tag;
                if (raw_tag == k) return high_entries[mid].entry_idx;
                if (raw_tag < k) hi = mid else lo = mid + 1;
            }
            return no_match;
        }

        pub inline fn isKnownField(field_number: u29) bool {
            if (field_number < 64) {
                return (low_field_mask & (@as(u64, 1) << @intCast(field_number))) != 0;
            }
            if (comptime !has_high_fields) return false;
            inline for (Msg._pb) |f| {
                if (comptime f.number >= 64) {
                    if (field_number == f.number) return true;
                }
            }
            return false;
        }
    };
}

fn skipOrReject(comptime Msg: type, r: *Reader, raw_tag: u32, depth: u32) DecodeError!void {
    @branchHint(.cold);
    const tag = try decodeTag(raw_tag);
    if (TagDispatch(Msg).isKnownField(tag.field_number)) return error.WireTypeMismatch;
    try r.skipField(tag, depth);
}

pub fn mergeDepthOpts(comptime Msg: type, out: *Msg, bytes: []const u8, depth: u32, comptime opts: DecodeOpts) DecodeError!void {
    @setEvalBranchQuota(1_000_000);
    if (depth == 0) return error.RecursionLimitExceeded;
    const next_depth = depth - 1;
    var r = Reader.init(bytes);

    if (comptime Msg._pb.len == 0) {
        while (try r.readRawTag()) |raw_tag| {
            try r.skipField(try decodeTag(raw_tag), next_depth);
        }
        return;
    }

    const D = TagDispatch(Msg);
    while (true) {
        const tag_ptr = r.ptr;
        const raw_tag = (try r.readRawTag()) orelse break;
        const idx = D.lookup(raw_tag);
        if (idx == D.no_match) {
            @branchHint(.cold);
            try skipOrReject(Msg, &r, raw_tag, next_depth);
            continue;
        }
        switch (idx) {
            inline 0...(D.entries.len - 1) => |ei| {
                const entry = comptime D.entries[ei];
                const f = comptime Msg._pb[entry.field_idx];
                switch (comptime f.kind) {
                    .singular => {
                        const Codec = FieldCodec(f.wire, @FieldType(Msg, f.name));
                        @field(out, f.name) = try Codec.readOpts(&r, next_depth, opts);
                    },
                    .optional => {
                        const Inner = @typeInfo(@FieldType(Msg, f.name)).optional.child;
                        if (comptime f.wire == .message) {
                            const sub_bytes = try r.readBytes();
                            if (@field(out, f.name)) |*existing| {
                                try mergeDepthOpts(Inner, existing, sub_bytes, next_depth, opts);
                            } else {
                                var sub: Inner = .{};
                                try mergeDepthOpts(Inner, &sub, sub_bytes, next_depth, opts);
                                @field(out, f.name) = sub;
                            }
                        } else if (comptime f.wire == .lazy) {
                            const sub_bytes = try r.readBytes();
                            try validateDepthOpts(Inner.Child, sub_bytes, next_depth, opts);
                            if (@field(out, f.name)) |*existing| {
                                try existing.mergeRaw(bytes.ptr, tag_ptr, sub_bytes, r.ptr, f.number);
                            } else {
                                @field(out, f.name) = .{ .raw_wire = .{ .data = sub_bytes, .tag_ptr = tag_ptr } };
                            }
                        } else {
                            const Codec = FieldCodec(f.wire, Inner);
                            @field(out, f.name) = try Codec.readOpts(&r, next_depth, opts);
                        }
                    },
                    .repeated => {
                        if (comptime entry.is_packed) {
                            try @field(out, f.name).recordPacked(bytes.ptr, tag_ptr, &r, f.number);
                        } else {
                            try @field(out, f.name).recordUnpackedOpts(bytes.ptr, tag_ptr, &r, f.number, next_depth, opts);
                        }
                    },
                    .map => try @field(out, f.name).recordEntryOpts(bytes.ptr, tag_ptr, &r, f.number, next_depth, opts),
                    .oneof => {
                        const UnionT = @typeInfo(@FieldType(Msg, f.oneof_field)).optional.child;
                        const PayloadT = @FieldType(UnionT, f.name);
                        if (comptime f.wire == .message) {
                            const sub_bytes = try r.readBytes();
                            var merged = false;
                            if (@field(out, f.oneof_field)) |*eu| {
                                switch (eu.*) {
                                    inline else => |*p, active_tag| {
                                        if (comptime std.mem.eql(u8, @tagName(active_tag), f.name)) {
                                            try mergeDepthOpts(PayloadT, p, sub_bytes, next_depth, opts);
                                            merged = true;
                                        }
                                    },
                                }
                            }
                            if (!merged) {
                                var sub: PayloadT = .{};
                                try mergeDepthOpts(PayloadT, &sub, sub_bytes, next_depth, opts);
                                @field(out, f.oneof_field) = @unionInit(UnionT, f.name, sub);
                            }
                        } else if (comptime f.wire == .lazy) {
                            const sub_bytes = try r.readBytes();
                            try validateDepthOpts(PayloadT.Child, sub_bytes, next_depth, opts);
                            var merged = false;
                            if (@field(out, f.oneof_field)) |*eu| {
                                switch (eu.*) {
                                    inline else => |*p, active_tag| {
                                        if (comptime std.mem.eql(u8, @tagName(active_tag), f.name)) {
                                            try p.mergeRaw(bytes.ptr, tag_ptr, sub_bytes, r.ptr, f.number);
                                            merged = true;
                                        }
                                    },
                                }
                            }
                            if (!merged) {
                                @field(out, f.oneof_field) = @unionInit(UnionT, f.name, .{ .raw_wire = .{ .data = sub_bytes, .tag_ptr = tag_ptr } });
                            }
                        } else {
                            const Codec = FieldCodec(f.wire, PayloadT);
                            @field(out, f.oneof_field) = @unionInit(UnionT, f.name, try Codec.readOpts(&r, next_depth, opts));
                        }
                    },
                }
            },
            else => unreachable,
        }
    }
}

pub fn validateDepthOpts(comptime Msg: type, bytes: []const u8, depth: u32, comptime opts: DecodeOpts) DecodeError!void {
    @setEvalBranchQuota(1_000_000);
    if (depth == 0) return error.RecursionLimitExceeded;
    const next_depth = depth - 1;
    var r = Reader.init(bytes);

    if (comptime Msg._pb.len == 0) {
        while (try r.readRawTag()) |raw_tag| {
            try r.skipField(try decodeTag(raw_tag), next_depth);
        }
        return;
    }

    const D = TagDispatch(Msg);
    while (try r.readRawTag()) |raw_tag| {
        const idx = D.lookup(raw_tag);
        if (idx == D.no_match) {
            @branchHint(.cold);
            try skipOrReject(Msg, &r, raw_tag, next_depth);
            continue;
        }
        switch (idx) {
            inline 0...(D.entries.len - 1) => |ei| {
                const entry = comptime D.entries[ei];
                const f = comptime Msg._pb[entry.field_idx];
                switch (comptime f.kind) {
                    .singular => try FieldCodec(f.wire, @FieldType(Msg, f.name)).validateOpts(&r, next_depth, opts),
                    .optional => {
                        const Inner = @typeInfo(@FieldType(Msg, f.name)).optional.child;
                        if (comptime f.wire == .message) {
                            try validateDepthOpts(Inner, try r.readBytes(), next_depth, opts);
                        } else if (comptime f.wire == .lazy) {
                            try validateDepthOpts(Inner.Child, try r.readBytes(), next_depth, opts);
                        } else {
                            try FieldCodec(f.wire, Inner).validateOpts(&r, next_depth, opts);
                        }
                    },
                    .repeated => {
                        const Rep = @FieldType(Msg, f.name);
                        if (comptime entry.is_packed) {
                            try Rep.validatePacked(try r.readBytes());
                        } else {
                            try Rep.ItemCodec.validateOpts(&r, next_depth, opts);
                        }
                    },
                    .map => try @FieldType(Msg, f.name).validateEntryOpts(try r.readBytes(), next_depth, opts),
                    .oneof => {
                        const UnionT = @typeInfo(@FieldType(Msg, f.oneof_field)).optional.child;
                        const PayloadT = @FieldType(UnionT, f.name);
                        if (comptime f.wire == .message) {
                            try validateDepthOpts(PayloadT, try r.readBytes(), next_depth, opts);
                        } else if (comptime f.wire == .lazy) {
                            try validateDepthOpts(PayloadT.Child, try r.readBytes(), next_depth, opts);
                        } else {
                            try FieldCodec(f.wire, PayloadT).validateOpts(&r, next_depth, opts);
                        }
                    },
                }
            },
            else => unreachable,
        }
    }
}

// --- Zero-Allocation JSON Stringify & Logger (`{f}`) ---

pub const BytesFormat = enum { base64, hex };

pub const JsonOpts = struct {
    emit_defaults: bool = false,
    indent: u8 = 0,
    bytes_format: BytesFormat = .base64,
};

fn WriterError(comptime W: type) type {
    const T = switch (@typeInfo(W)) {
        .pointer => |p| p.child,
        else => W,
    };
    if (@hasDecl(T, "Error")) return T.Error;
    const ret = @typeInfo(@TypeOf(T.writeAll)).@"fn".return_type.?;
    return @typeInfo(ret).error_union.error_set;
}

pub fn stringifySlice(msg: anytype, buf: []u8, opts: JsonOpts) EncodeError![]const u8 {
    var sw = SliceWriter.init(buf);
    try writeJson(msg, &sw, opts);
    return sw.buf[0..sw.pos];
}

pub fn writeJson(msg: anytype, w: anytype, opts: JsonOpts) WriterError(@TypeOf(w))!void {
    return writeJsonDepth(msg, w, opts, 32, 0);
}

pub fn Formatter(comptime Msg: type) type {
    return struct {
        msg: Msg,
        opts: JsonOpts = .{},

        pub fn format(self: @This(), w: *std.Io.Writer) std.Io.Writer.Error!void {
            return writeJson(self.msg, w, self.opts);
        }
    };
}

pub inline fn fmt(msg: anytype) Formatter(@TypeOf(msg)) {
    return .{ .msg = msg };
}

pub inline fn fmtOpts(msg: anytype, opts: JsonOpts) Formatter(@TypeOf(msg)) {
    return .{ .msg = msg, .opts = opts };
}

fn writeNewlineIndent(w: anytype, opts: JsonOpts, level: u32) WriterError(@TypeOf(w))!void {
    if (opts.indent == 0) return;
    try w.writeByte('\n');
    const spaces = "                                ";
    var total: usize = @as(usize, opts.indent) * level;
    while (total > 0) {
        const n = @min(total, spaces.len);
        try w.writeAll(spaces[0..n]);
        total -= n;
    }
}

fn writeJsonDepth(msg: anytype, w: anytype, opts: JsonOpts, depth: u32, level: u32) WriterError(@TypeOf(w))!void {
    @setEvalBranchQuota(100_000);
    if (depth == 0) {
        try w.writeAll("\"...\"");
        return;
    }
    const Msg = @TypeOf(msg);
    try w.writeByte('{');
    var first = true;

    inline for (Msg._pb) |f| {
        switch (comptime f.kind) {
            .singular => {
                const v = @field(msg, f.name);
                const Codec = FieldCodec(f.wire, @TypeOf(v));
                if (opts.emit_defaults or !Codec.isDefault(v)) {
                    try writeJsonKey(w, &first, f.name, opts, level + 1);
                    try writeJsonElem(v, f.wire == .bytes, w, opts, depth - 1, level + 1);
                }
            },
            .optional => {
                if (@field(msg, f.name)) |v| {
                    try writeJsonKey(w, &first, f.name, opts, level + 1);
                    if (comptime f.wire == .lazy) {
                        if (v.decodeDepth(depth - 1)) |sub| {
                            try writeJsonDepth(sub, w, opts, depth - 1, level + 1);
                        } else |_| {
                            try w.writeAll("\"<invalid>\"");
                        }
                    } else {
                        try writeJsonElem(v, f.wire == .bytes, w, opts, depth - 1, level + 1);
                    }
                }
            },
            .repeated => {
                const Rep = @FieldType(Msg, f.name);
                var it = @field(msg, f.name).iterator();
                if (it.next()) |first_item| {
                    if (first_item != null or opts.emit_defaults) {
                        try writeJsonKey(w, &first, f.name, opts, level + 1);
                        try w.writeByte('[');
                        if (first_item) |item0| {
                            try writeNewlineIndent(w, opts, level + 2);
                            try writeJsonElem(item0, Rep.ItemCodec.is_bytes, w, opts, depth - 1, level + 2);
                            while (true) {
                                const item = (it.next() catch {
                                    try w.writeByte(',');
                                    try writeNewlineIndent(w, opts, level + 2);
                                    try w.writeAll("\"<invalid>\"");
                                    break;
                                }) orelse break;
                                try w.writeByte(',');
                                try writeNewlineIndent(w, opts, level + 2);
                                try writeJsonElem(item, Rep.ItemCodec.is_bytes, w, opts, depth - 1, level + 2);
                            }
                            try writeNewlineIndent(w, opts, level + 1);
                        }
                        try w.writeByte(']');
                    }
                } else |_| {
                    try writeJsonKey(w, &first, f.name, opts, level + 1);
                    try w.writeAll("[\"<invalid>\"]");
                }
            },
            .map => {
                const MapT = @FieldType(Msg, f.name);
                var it = @field(msg, f.name).iterator();
                if (it.next()) |first_entry| {
                    if (first_entry != null or opts.emit_defaults) {
                        try writeJsonKey(w, &first, f.name, opts, level + 1);
                        try w.writeByte('{');
                        if (first_entry) |e0| {
                            try writeNewlineIndent(w, opts, level + 2);
                            try writeJsonMapKey(e0.key, w);
                            try w.writeAll(if (opts.indent > 0) ": " else ":");
                            try writeJsonElem(e0.value, MapT.ValCodec.is_bytes, w, opts, depth - 1, level + 2);
                            while (true) {
                                const entry = (it.next() catch {
                                    try w.writeByte(',');
                                    try writeNewlineIndent(w, opts, level + 2);
                                    try w.writeAll(if (opts.indent > 0) "\"<invalid>\": null" else "\"<invalid>\":null");
                                    break;
                                }) orelse break;
                                try w.writeByte(',');
                                try writeNewlineIndent(w, opts, level + 2);
                                try writeJsonMapKey(entry.key, w);
                                try w.writeAll(if (opts.indent > 0) ": " else ":");
                                try writeJsonElem(entry.value, MapT.ValCodec.is_bytes, w, opts, depth - 1, level + 2);
                            }
                            try writeNewlineIndent(w, opts, level + 1);
                        }
                        try w.writeByte('}');
                    }
                } else |_| {
                    try writeJsonKey(w, &first, f.name, opts, level + 1);
                    try w.writeAll("{\"<invalid>\":null}");
                }
            },
            .oneof => {
                if (@field(msg, f.oneof_field)) |u| {
                    switch (u) {
                        inline else => |payload, active_tag| {
                            if (comptime std.mem.eql(u8, @tagName(active_tag), f.name)) {
                                try writeJsonKey(w, &first, f.name, opts, level + 1);
                                if (comptime f.wire == .lazy) {
                                    if (payload.decodeDepth(depth - 1)) |sub| {
                                        try writeJsonDepth(sub, w, opts, depth - 1, level + 1);
                                    } else |_| {
                                        try w.writeAll("\"<invalid>\"");
                                    }
                                } else {
                                    try writeJsonElem(payload, f.wire == .bytes, w, opts, depth - 1, level + 1);
                                }
                            }
                        },
                    }
                }
            },
        }
    }

    if (!first) try writeNewlineIndent(w, opts, level);
    try w.writeByte('}');
}

fn writeJsonElem(val: anytype, comptime is_bytes: bool, w: anytype, opts: JsonOpts, depth: u32, level: u32) WriterError(@TypeOf(w))!void {
    const T = @TypeOf(val);
    if (comptime @typeInfo(T) == .@"struct" and @hasDecl(T, "_pb")) {
        try writeJsonDepth(val, w, opts, depth, level);
    } else if (comptime @typeInfo(T) == .@"enum") {
        try writeJsonEnum(val, w);
    } else {
        try writeJsonScalar(val, is_bytes, w, opts);
    }
}

fn writeJsonKey(w: anytype, first: *bool, name: []const u8, opts: JsonOpts, level: u32) WriterError(@TypeOf(w))!void {
    if (!first.*) try w.writeByte(',');
    first.* = false;
    try writeNewlineIndent(w, opts, level);
    try w.writeByte('"');
    try w.writeAll(name);
    try w.writeAll(if (opts.indent > 0) "\": " else "\":");
}

fn writeJsonMapKey(key: anytype, w: anytype) WriterError(@TypeOf(w))!void {
    switch (@typeInfo(@TypeOf(key))) {
        .pointer => try writeJsonString(w, key),
        .bool => try w.writeAll(if (key) "\"true\"" else "\"false\""),
        .int => try writeIntDecimal(w, key, true),
        else => unreachable,
    }
}

fn writeJsonEnum(val: anytype, w: anytype) WriterError(@TypeOf(w))!void {
    const raw: i32 = @backingInt(val);
    const e = @typeInfo(@TypeOf(val)).@"enum";
    inline for (e.field_names, e.field_values) |ename, ev| {
        if (raw == ev) {
            try w.writeByte('"');
            try w.writeAll(ename);
            try w.writeByte('"');
            return;
        }
    }
    try writeIntDecimal(w, raw, false);
}

fn writeJsonScalar(val: anytype, comptime is_bytes: bool, w: anytype, opts: JsonOpts) WriterError(@TypeOf(w))!void {
    const T = @TypeOf(val);
    switch (@typeInfo(T)) {
        .bool => try w.writeAll(if (val) "true" else "false"),
        .int => try writeIntDecimal(w, val, false),
        .float => {
            if (val != val) {
                try w.writeAll("\"NaN\"");
            } else if (val == std.math.inf(T)) {
                try w.writeAll("\"Infinity\"");
            } else if (val == -std.math.inf(T)) {
                try w.writeAll("\"-Infinity\"");
            } else {
                var tmp: [64]u8 = undefined;
                const text = std.fmt.float.render(&tmp, val, .{ .mode = .decimal }) catch
                    (std.fmt.float.render(&tmp, val, .{ .mode = .scientific }) catch unreachable);
                try w.writeAll(text);
            }
        },
        .pointer => if (comptime is_bytes) switch (opts.bytes_format) {
            .base64 => try writeBase64String(w, val),
            .hex => try writeHexString(w, val),
        } else try writeJsonString(w, val),
        else => unreachable,
    }
}

fn writeIntDecimal(w: anytype, val: anytype, comptime quoted: bool) WriterError(@TypeOf(w))!void {
    const info = @typeInfo(@TypeOf(val)).int;
    var buf: [24]u8 = undefined;
    var pos: usize = buf.len;
    if (comptime quoted) {
        pos -= 1;
        buf[pos] = '"';
    }
    const is_neg = if (comptime info.signedness == .signed) val < 0 else false;
    var mag: u64 = if (comptime info.signedness == .signed) @abs(val) else @as(u64, val);
    if (mag == 0) {
        pos -= 1;
        buf[pos] = '0';
    } else {
        while (mag > 0) : (mag /= 10) {
            pos -= 1;
            buf[pos] = @as(u8, @intCast(mag % 10)) + '0';
        }
    }
    if (is_neg) {
        pos -= 1;
        buf[pos] = '-';
    }
    if (comptime quoted) {
        pos -= 1;
        buf[pos] = '"';
    }
    try w.writeAll(buf[pos..]);
}

fn writeJsonString(w: anytype, s: []const u8) WriterError(@TypeOf(w))!void {
    try w.writeByte('"');
    var start: usize = 0;
    for (s, 0..) |b, i| {
        const esc: ?[]const u8 = switch (b) {
            '"' => "\\\"",
            '\\' => "\\\\",
            0x08 => "\\b",
            0x0C => "\\f",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            0x00...0x07, 0x0B, 0x0E...0x1F => null,
            else => continue,
        };
        if (i > start) try w.writeAll(s[start..i]);
        if (esc) |e| {
            try w.writeAll(e);
        } else {
            const hex = "0123456789abcdef";
            try w.writeAll(&.{ '\\', 'u', '0', '0', hex[b >> 4], hex[b & 0xF] });
        }
        start = i + 1;
    }
    if (start < s.len) try w.writeAll(s[start..]);
    try w.writeByte('"');
}

fn writeHexString(w: anytype, bytes: []const u8) WriterError(@TypeOf(w))!void {
    const hex = "0123456789abcdef";
    try w.writeByte('"');
    var buf: [64]u8 = undefined;
    var i: usize = 0;
    while (i < bytes.len) {
        const n = @min(bytes.len - i, buf.len / 2);
        for (0..n) |j| {
            const b = bytes[i + j];
            buf[j * 2] = hex[b >> 4];
            buf[j * 2 + 1] = hex[b & 0xF];
        }
        try w.writeAll(buf[0 .. n * 2]);
        i += n;
    }
    try w.writeByte('"');
}

fn writeBase64String(w: anytype, bytes: []const u8) WriterError(@TypeOf(w))!void {
    const a = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    try w.writeByte('"');
    var i: usize = 0;
    while (i + 3 <= bytes.len) : (i += 3) {
        const n: u24 = (@as(u24, bytes[i]) << 16) | (@as(u24, bytes[i + 1]) << 8) | bytes[i + 2];
        try w.writeAll(&.{ a[(n >> 18) & 63], a[(n >> 12) & 63], a[(n >> 6) & 63], a[n & 63] });
    }
    const rem = bytes.len - i;
    if (rem == 1) {
        const b0: u24 = bytes[i];
        try w.writeAll(&.{ a[(b0 >> 2) & 63], a[(b0 << 4) & 63], '=', '=' });
    } else if (rem == 2) {
        const n: u24 = (@as(u24, bytes[i]) << 8) | bytes[i + 1];
        try w.writeAll(&.{ a[(n >> 10) & 63], a[(n >> 4) & 63], a[(n << 2) & 63], '=' });
    }
    try w.writeByte('"');
}
