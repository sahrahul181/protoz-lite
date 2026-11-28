const std = @import("std");

// --- AST ---

const Syntax = enum { proto2, proto3 };
const Label = enum { implicit, optional, required, repeated };
const AstField = struct { label: Label, type_name: []const u8, name: []const u8, number: u29, packed_opt: ?bool = null };
const AstMap = struct { key_type: []const u8, value_type: []const u8, name: []const u8, number: u29 };
const AstOneof = struct { name: []const u8, fields: []AstField };
const AstEnumVal = struct { name: []const u8, number: i32 };
const AstEnum = struct { name: []const u8, values: []AstEnumVal };
const AstMessage = struct {
    name: []const u8,
    msg_id: ?u32 = null,
    fields: []AstField,
    maps: []AstMap,
    oneofs: []AstOneof,
    nested_messages: []AstMessage,
    nested_enums: []AstEnum,
};
const AstFile = struct { syntax: Syntax = .proto2, package: []const u8 = "", messages: []AstMessage, enums: []AstEnum };

// --- Lexer ---

const TokKind = enum { ident, number, string, lbrace, rbrace, lbracket, rbracket, lparen, rparen, langle, rangle, eq, comma, semi, dot, minus, plus, invalid, eof };
const Tok = struct { kind: TokKind, text: []const u8 };

const Lexer = struct {
    src: []const u8,
    pos: usize = 0,

    fn skipWs(self: *Lexer) bool {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.pos += 1;
            } else if (c == '/' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '/') {
                self.pos += 2;
                while (self.pos < self.src.len and self.src[self.pos] != '\n') self.pos += 1;
            } else if (c == '/' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '*') {
                self.pos += 2;
                while (self.pos + 1 < self.src.len and !(self.src[self.pos] == '*' and self.src[self.pos + 1] == '/')) self.pos += 1;
                if (self.pos + 1 >= self.src.len) {
                    self.pos = self.src.len;
                    return false;
                }
                self.pos += 2;
            } else break;
        }
        return true;
    }

    fn next(self: *Lexer) Tok {
        if (!self.skipWs()) return .{ .kind = .invalid, .text = "/*" };
        if (self.pos >= self.src.len) return .{ .kind = .eof, .text = "" };
        const start = self.pos;
        const c = self.src[self.pos];

        const punct: ?TokKind = switch (c) {
            '{' => .lbrace,
            '}' => .rbrace,
            '[' => .lbracket,
            ']' => .rbracket,
            '(' => .lparen,
            ')' => .rparen,
            '<' => .langle,
            '>' => .rangle,
            '=' => .eq,
            ',' => .comma,
            ';' => .semi,
            '.' => .dot,
            '-' => .minus,
            '+' => .plus,
            else => null,
        };
        if (punct) |k| {
            self.pos += 1;
            return .{ .kind = k, .text = self.src[start..self.pos] };
        }
        if (c == '"' or c == '\'') {
            self.pos += 1;
            const s = self.pos;
            while (self.pos < self.src.len and self.src[self.pos] != c) {
                self.pos += if (self.src[self.pos] == '\\' and self.pos + 1 < self.src.len) @as(usize, 2) else 1;
            }
            const txt = self.src[s..self.pos];
            if (self.pos < self.src.len) self.pos += 1;
            return .{ .kind = .string, .text = txt };
        }
        if (std.ascii.isDigit(c)) {
            while (self.pos < self.src.len and (std.ascii.isAlphanumeric(self.src[self.pos]) or self.src[self.pos] == '.')) self.pos += 1;
            return .{ .kind = .number, .text = self.src[start..self.pos] };
        }
        while (self.pos < self.src.len and (std.ascii.isAlphanumeric(self.src[self.pos]) or self.src[self.pos] == '_')) self.pos += 1;
        if (self.pos == start) self.pos += 1;
        return .{ .kind = .ident, .text = self.src[start..self.pos] };
    }
};

// --- Parser ---

const ParseError = std.mem.Allocator.Error || error{ UnexpectedToken, InvalidNumber };

const Parser = struct {
    arena: std.mem.Allocator,
    lex: Lexer,
    cur: Tok,
    p1: Tok,
    p2: Tok,

    fn init(arena: std.mem.Allocator, src: []const u8) Parser {
        var lex = Lexer{ .src = src };
        const t0 = lex.next();
        const t1 = lex.next();
        const t2 = lex.next();
        return .{ .arena = arena, .lex = lex, .cur = t0, .p1 = t1, .p2 = t2 };
    }

    fn adv(self: *Parser) Tok {
        const t = self.cur;
        self.cur = self.p1;
        self.p1 = self.p2;
        self.p2 = self.lex.next();
        return t;
    }

    fn expect(self: *Parser, kind: TokKind) ParseError!Tok {
        if (self.cur.kind != kind) return error.UnexpectedToken;
        return self.adv();
    }

    fn isId(t: Tok, s: []const u8) bool {
        return t.kind == .ident and std.mem.eql(u8, t.text, s);
    }

    fn skipBalanced(self: *Parser, open: TokKind, close: TokKind) ParseError!void {
        _ = try self.expect(open);
        var d: usize = 1;
        while (d > 0 and self.cur.kind != .eof) {
            const k = self.adv().kind;
            if (k == open) d += 1 else if (k == close) d -= 1;
        }
        if (d != 0) return error.UnexpectedToken;
    }

    fn skipUntilSemi(self: *Parser) ParseError!void {
        while (self.cur.kind != .semi and self.cur.kind != .eof) {
            if (self.cur.kind == .lbrace) try self.skipBalanced(.lbrace, .rbrace) else _ = self.adv();
        }
        _ = try self.expect(.semi);
    }

    fn parseQualIdent(self: *Parser) ParseError![]const u8 {
        var b: std.ArrayList(u8) = .empty;
        if (self.cur.kind == .dot) {
            _ = self.adv();
            try b.append(self.arena, '.');
        }
        try b.appendSlice(self.arena, (try self.expect(.ident)).text);
        while (self.cur.kind == .dot) {
            _ = self.adv();
            try b.append(self.arena, '.');
            try b.appendSlice(self.arena, (try self.expect(.ident)).text);
        }
        return b.toOwnedSlice(self.arena);
    }

    fn parseInt(txt: []const u8) ParseError!i64 {
        if (txt.len >= 2 and txt[0] == '0' and (txt[1] == 'x' or txt[1] == 'X')) {
            return std.fmt.parseInt(i64, txt[2..], 16) catch return error.InvalidNumber;
        }
        if (txt.len >= 2 and txt[0] == '0') {
            return std.fmt.parseInt(i64, txt[1..], 8) catch return error.InvalidNumber;
        }
        return std.fmt.parseInt(i64, txt, 10) catch return error.InvalidNumber;
    }

    fn parseFieldNum(self: *Parser) ParseError!u29 {
        const n = std.math.cast(u29, try parseInt((try self.expect(.number)).text)) orelse return error.InvalidNumber;
        return if (n == 0) error.InvalidNumber else n;
    }

    fn parseMsgIdOption(self: *Parser) ParseError!?u32 {
        _ = self.adv(); // consume "option"
        const is_paren = self.cur.kind == .lparen;
        if (is_paren) _ = self.adv();

        var is_msg_id = false;
        if (self.cur.kind == .ident or self.cur.kind == .dot) {
            const name = try self.parseQualIdent();
            is_msg_id = std.mem.eql(u8, name, "msg_id") or std.mem.endsWith(u8, name, ".msg_id");
        }
        if (is_paren and self.cur.kind == .rparen) _ = self.adv();

        if (is_msg_id and self.cur.kind == .eq and self.p1.kind == .number) {
            _ = self.adv(); // consume '='
            const n = std.math.cast(u32, try parseInt(self.adv().text)) orelse return error.InvalidNumber;
            _ = try self.expect(.semi);
            return n;
        }
        try self.skipUntilSemi();
        return null;
    }

    fn parseFieldOpts(self: *Parser) ParseError!?bool {
        if (self.cur.kind != .lbracket) return null;
        _ = self.adv();
        var packed_opt: ?bool = null;
        while (self.cur.kind != .rbracket and self.cur.kind != .eof) {
            var is_packed = false;
            if (self.cur.kind == .lparen) try self.skipBalanced(.lparen, .rparen) else {
                is_packed = isId(self.cur, "packed");
                _ = self.adv();
            }
            while (self.cur.kind == .dot) {
                is_packed = false;
                _ = self.adv();
                if (self.cur.kind == .lparen) try self.skipBalanced(.lparen, .rparen) else _ = self.adv();
            }
            _ = try self.expect(.eq);
            if (self.cur.kind == .lbrace) {
                try self.skipBalanced(.lbrace, .rbrace);
            } else {
                if (self.cur.kind == .minus or self.cur.kind == .plus) _ = self.adv();
                const val = self.adv();
                if (is_packed) packed_opt = std.mem.eql(u8, val.text, "true");
                while (val.kind == .string and self.cur.kind == .string) _ = self.adv();
            }
            if (self.cur.kind == .comma) _ = self.adv();
        }
        _ = try self.expect(.rbracket);
        return packed_opt;
    }

    fn parseFieldTail(self: *Parser, label: Label) ParseError!AstField {
        const tname = try self.parseQualIdent();
        const fname = (try self.expect(.ident)).text;
        _ = try self.expect(.eq);
        const num = try self.parseFieldNum();
        const po = try self.parseFieldOpts();
        _ = try self.expect(.semi);
        return .{ .label = label, .type_name = tname, .name = fname, .number = num, .packed_opt = po };
    }

    fn parseFile(self: *Parser) ParseError!AstFile {
        var syntax: Syntax = .proto2;
        var pkg: []const u8 = "";
        var msgs: std.ArrayList(AstMessage) = .empty;
        var enums: std.ArrayList(AstEnum) = .empty;

        while (self.cur.kind != .eof) {
            if (self.cur.kind == .semi) {
                _ = self.adv();
            } else if (isId(self.cur, "syntax")) {
                _ = self.adv();
                _ = try self.expect(.eq);
                syntax = if (std.mem.eql(u8, (try self.expect(.string)).text, "proto3")) .proto3 else .proto2;
                _ = try self.expect(.semi);
            } else if (isId(self.cur, "edition")) {
                syntax = .proto3;
                try self.skipUntilSemi();
            } else if (isId(self.cur, "package")) {
                _ = self.adv();
                pkg = try self.parseQualIdent();
                _ = try self.expect(.semi);
            } else if (isId(self.cur, "import") or isId(self.cur, "option")) {
                try self.skipUntilSemi();
            } else if (isId(self.cur, "message")) {
                _ = self.adv();
                try msgs.append(self.arena, try self.parseMessage());
            } else if (isId(self.cur, "enum")) {
                _ = self.adv();
                try enums.append(self.arena, try self.parseEnum());
            } else if (isId(self.cur, "service") or isId(self.cur, "extend")) {
                _ = self.adv();
                _ = try self.parseQualIdent();
                try self.skipBalanced(.lbrace, .rbrace);
            } else return error.UnexpectedToken;
        }
        return .{ .syntax = syntax, .package = pkg, .messages = try msgs.toOwnedSlice(self.arena), .enums = try enums.toOwnedSlice(self.arena) };
    }

    fn parseEnum(self: *Parser) ParseError!AstEnum {
        const name = (try self.expect(.ident)).text;
        _ = try self.expect(.lbrace);
        var vals: std.ArrayList(AstEnumVal) = .empty;
        while (self.cur.kind != .rbrace and self.cur.kind != .eof) {
            if (self.cur.kind == .semi) {
                _ = self.adv();
            } else if ((isId(self.cur, "option") or isId(self.cur, "reserved")) and self.p1.kind != .eq) {
                try self.skipUntilSemi();
            } else {
                const vname = (try self.expect(.ident)).text;
                _ = try self.expect(.eq);
                var neg = false;
                if (self.cur.kind == .minus) {
                    neg = true;
                    _ = self.adv();
                } else if (self.cur.kind == .plus) _ = self.adv();
                const mag = try parseInt((try self.expect(.number)).text);
                const num = std.math.cast(i32, if (neg) -mag else mag) orelse return error.InvalidNumber;
                _ = try self.parseFieldOpts();
                _ = try self.expect(.semi);
                try vals.append(self.arena, .{ .name = vname, .number = num });
            }
        }
        _ = try self.expect(.rbrace);
        return .{ .name = name, .values = try vals.toOwnedSlice(self.arena) };
    }

    fn parseMessage(self: *Parser) ParseError!AstMessage {
        const name = (try self.expect(.ident)).text;
        _ = try self.expect(.lbrace);
        var msg_id: ?u32 = null;
        var fields: std.ArrayList(AstField) = .empty;
        var maps: std.ArrayList(AstMap) = .empty;
        var oneofs: std.ArrayList(AstOneof) = .empty;
        var nmsgs: std.ArrayList(AstMessage) = .empty;
        var nenums: std.ArrayList(AstEnum) = .empty;

        while (self.cur.kind != .rbrace and self.cur.kind != .eof) {
            if (self.cur.kind == .semi) {
                _ = self.adv();
            } else if (isId(self.cur, "message") and self.p1.kind == .ident and self.p2.kind == .lbrace) {
                _ = self.adv();
                try nmsgs.append(self.arena, try self.parseMessage());
            } else if (isId(self.cur, "enum") and self.p1.kind == .ident and self.p2.kind == .lbrace) {
                _ = self.adv();
                try nenums.append(self.arena, try self.parseEnum());
            } else if (isId(self.cur, "oneof") and self.p1.kind == .ident and self.p2.kind == .lbrace) {
                _ = self.adv();
                const oname = (try self.expect(.ident)).text;
                _ = try self.expect(.lbrace);
                var ofields: std.ArrayList(AstField) = .empty;
                while (self.cur.kind != .rbrace and self.cur.kind != .eof) {
                    if (self.cur.kind == .semi) {
                        _ = self.adv();
                    } else if (isId(self.cur, "option") and self.p1.kind != .eq) {
                        try self.skipUntilSemi();
                    } else {
                        try ofields.append(self.arena, try self.parseFieldTail(.optional));
                    }
                }
                _ = try self.expect(.rbrace);
                try oneofs.append(self.arena, .{ .name = oname, .fields = try ofields.toOwnedSlice(self.arena) });
            } else if (isId(self.cur, "map") and self.p1.kind == .langle) {
                _ = self.adv();
                _ = try self.expect(.langle);
                const kt = (try self.expect(.ident)).text;
                _ = try self.expect(.comma);
                const vt = try self.parseQualIdent();
                _ = try self.expect(.rangle);
                const mname = (try self.expect(.ident)).text;
                _ = try self.expect(.eq);
                const num = try self.parseFieldNum();
                _ = try self.parseFieldOpts();
                _ = try self.expect(.semi);
                try maps.append(self.arena, .{ .key_type = kt, .value_type = vt, .name = mname, .number = num });
            } else if (isId(self.cur, "option") and self.p1.kind != .eq) {
                if (try self.parseMsgIdOption()) |id| msg_id = id;
            } else if ((isId(self.cur, "reserved") or isId(self.cur, "extensions")) and self.p1.kind != .eq) {
                try self.skipUntilSemi();
            } else if (isId(self.cur, "extend") and (self.p1.kind == .ident or self.p1.kind == .dot) and self.p2.kind != .eq) {
                _ = self.adv();
                _ = try self.parseQualIdent();
                try self.skipBalanced(.lbrace, .rbrace);
            } else {
                var label: Label = .implicit;
                if (self.p1.kind != .eq) {
                    if (isId(self.cur, "repeated")) {
                        label = .repeated;
                        _ = self.adv();
                    } else if (isId(self.cur, "optional")) {
                        label = .optional;
                        _ = self.adv();
                    } else if (isId(self.cur, "required")) {
                        label = .required;
                        _ = self.adv();
                    }
                }
                if (isId(self.cur, "group") and self.p1.kind == .ident and self.p2.kind == .eq) {
                    _ = self.adv();
                    _ = self.adv();
                    _ = try self.expect(.eq);
                    _ = try self.expect(.number);
                    _ = try self.parseFieldOpts();
                    try self.skipBalanced(.lbrace, .rbrace);
                    continue;
                }
                try fields.append(self.arena, try self.parseFieldTail(label));
            }
        }
        _ = try self.expect(.rbrace);
        return .{
            .name = name,
            .msg_id = msg_id,
            .fields = try fields.toOwnedSlice(self.arena),
            .maps = try maps.toOwnedSlice(self.arena),
            .oneofs = try oneofs.toOwnedSlice(self.arena),
            .nested_messages = try nmsgs.toOwnedSlice(self.arena),
            .nested_enums = try nenums.toOwnedSlice(self.arena),
        };
    }
};

// --- Resolver & Reachability ---

const Scalar = struct { wire: []const u8, zig: []const u8, def: []const u8 };
fn lookupScalar(name: []const u8, syntax: Syntax) ?Scalar {
    const map = std.StaticStringMap(Scalar).initComptime(.{
        .{ "int32", Scalar{ .wire = ".int32", .zig = "i32", .def = "0" } },
        .{ "int64", Scalar{ .wire = ".int64", .zig = "i64", .def = "0" } },
        .{ "uint32", Scalar{ .wire = ".uint32", .zig = "u32", .def = "0" } },
        .{ "uint64", Scalar{ .wire = ".uint64", .zig = "u64", .def = "0" } },
        .{ "sint32", Scalar{ .wire = ".sint32", .zig = "i32", .def = "0" } },
        .{ "sint64", Scalar{ .wire = ".sint64", .zig = "i64", .def = "0" } },
        .{ "bool", Scalar{ .wire = ".bool_", .zig = "bool", .def = "false" } },
        .{ "fixed32", Scalar{ .wire = ".fixed32", .zig = "u32", .def = "0" } },
        .{ "sfixed32", Scalar{ .wire = ".sfixed32", .zig = "i32", .def = "0" } },
        .{ "float", Scalar{ .wire = ".float_", .zig = "f32", .def = "0.0" } },
        .{ "fixed64", Scalar{ .wire = ".fixed64", .zig = "u64", .def = "0" } },
        .{ "sfixed64", Scalar{ .wire = ".sfixed64", .zig = "i64", .def = "0" } },
        .{ "double", Scalar{ .wire = ".double_", .zig = "f64", .def = "0.0" } },
        .{ "string", Scalar{ .wire = ".string", .zig = "[]const u8", .def = "\"\"" } },
        .{ "bytes", Scalar{ .wire = ".bytes", .zig = "[]const u8", .def = "\"\"" } },
    });
    var s = map.get(name) orelse return null;
    if (syntax == .proto2 and std.mem.eql(u8, name, "string")) s.wire = ".bytes";
    return s;
}

const Sym = struct { is_enum: bool, fqn: []const u8, zig_path: []const u8, msg: ?*const AstMessage = null };
const Resolved = union(enum) {
    scalar: Scalar,
    @"enum": Sym,
    message: Sym,

    fn sym(self: Resolved) ?Sym {
        return switch (self) {
            .scalar => null,
            .@"enum", .message => |s| s,
        };
    }
};

const ResolveError = std.mem.Allocator.Error || error{UnknownType};

const Index = struct {
    arena: std.mem.Allocator,
    syntax: Syntax,
    syms: std.StringHashMapUnmanaged(Sym) = .empty,

    fn join(self: *const Index, a: []const u8, b: []const u8) std.mem.Allocator.Error![]const u8 {
        return if (a.len == 0) b else std.fmt.allocPrint(self.arena, "{s}.{s}", .{ a, b });
    }

    fn addEnum(self: *Index, scope: []const u8, zscope: []const u8, e: *const AstEnum) std.mem.Allocator.Error!void {
        const fqn = try self.join(scope, e.name);
        try self.syms.put(self.arena, fqn, .{ .is_enum = true, .fqn = fqn, .zig_path = try self.join(zscope, e.name) });
    }

    fn addMsg(self: *Index, scope: []const u8, zscope: []const u8, m: *const AstMessage) std.mem.Allocator.Error!void {
        const fqn = try self.join(scope, m.name);
        const zp = try self.join(zscope, m.name);
        try self.syms.put(self.arena, fqn, .{ .is_enum = false, .fqn = fqn, .zig_path = zp, .msg = m });
        for (m.nested_enums) |*ne| try self.addEnum(fqn, zp, ne);
        for (m.nested_messages) |*nm| try self.addMsg(fqn, zp, nm);
    }

    fn resolve(self: *const Index, scope: []const u8, tname: []const u8) ResolveError!Resolved {
        if (lookupScalar(tname, self.syntax)) |s| return .{ .scalar = s };
        if (tname.len > 0 and tname[0] == '.') {
            const s = self.syms.get(tname[1..]) orelse return error.UnknownType;
            return if (s.is_enum) .{ .@"enum" = s } else .{ .message = s };
        }
        var cur = scope;
        while (true) {
            if (self.syms.get(try self.join(cur, tname))) |s| {
                return if (s.is_enum) .{ .@"enum" = s } else .{ .message = s };
            }
            if (cur.len == 0) break;
            cur = if (std.mem.lastIndexOfScalar(u8, cur, '.')) |dot| cur[0..dot] else "";
        }
        return error.UnknownType;
    }

    fn createsCycle(self: *const Index, owner: []const u8, target: []const u8) std.mem.Allocator.Error!bool {
        var vis: std.StringHashMapUnmanaged(void) = .empty;
        return self.canReach(target, owner, &vis);
    }

    fn canReach(self: *const Index, cur: []const u8, goal: []const u8, vis: *std.StringHashMapUnmanaged(void)) std.mem.Allocator.Error!bool {
        if (std.mem.eql(u8, cur, goal)) return true;
        if (vis.contains(cur)) return false;
        try vis.put(self.arena, cur, {});
        const m = (self.syms.get(cur) orelse return false).msg orelse return false;
        for (m.fields) |f| if (f.label != .repeated) {
            const rt = self.resolve(cur, f.type_name) catch continue;
            if (rt == .message and try self.canReach(rt.message.fqn, goal, vis)) return true;
        };
        for (m.oneofs) |o| for (o.fields) |f| {
            const rt = self.resolve(cur, f.type_name) catch continue;
            if (rt == .message and try self.canReach(rt.message.fqn, goal, vis)) return true;
        };
        return false;
    }
};

const Reachable = struct {
    full: std.StringHashMapUnmanaged(void) = .empty,
    shells: std.StringHashMapUnmanaged(void) = .empty,

    fn markType(self: *Reachable, idx: *const Index, scope: []const u8, tname: []const u8) ResolveError!void {
        if ((try idx.resolve(scope, tname)).sym()) |s| try self.mark(idx, s);
    }

    fn mark(self: *Reachable, idx: *const Index, s: Sym) ResolveError!void {
        if (self.full.contains(s.fqn)) return;
        try self.full.put(idx.arena, s.fqn, {});
        var cur = s.fqn;
        while (std.mem.lastIndexOfScalar(u8, cur, '.')) |dot| {
            cur = cur[0..dot];
            if (idx.syms.get(cur)) |ps| if (!ps.is_enum) try self.shells.put(idx.arena, ps.fqn, {});
        }
        const m = s.msg orelse return;
        for (m.fields) |f| try self.markType(idx, s.fqn, f.type_name);
        for (m.maps) |mp| {
            try self.markType(idx, s.fqn, mp.key_type);
            try self.markType(idx, s.fqn, mp.value_type);
        }
        for (m.oneofs) |o| for (o.fields) |f| try self.markType(idx, s.fqn, f.type_name);
    }
};

// --- Codegen ---

const EmitError = ResolveError || std.Io.Writer.Error;

const Out = struct {
    w: *std.Io.Writer,

    fn ind(self: Out, n: usize) std.Io.Writer.Error!void {
        for (0..n) |_| try self.w.writeAll("    ");
    }

    fn ident(self: Out, name: []const u8) std.Io.Writer.Error!void {
        const esc = std.mem.eql(u8, name, "_") or
            std.zig.Token.getKeyword(name) != null or
            std.zig.primitives.isPrimitive(name);
        if (esc) try self.w.print("@\"{s}\"", .{name}) else try self.w.writeAll(name);
    }

    fn sym(self: Out, s: Sym) std.Io.Writer.Error!void {
        try self.w.writeAll("_pb_file.");
        var it = std.mem.splitScalar(u8, s.zig_path, '.');
        var first = true;
        while (it.next()) |seg| {
            if (!first) try self.w.writeByte('.');
            try self.ident(seg);
            first = false;
        }
    }

    fn codec(self: Out, rt: Resolved) std.Io.Writer.Error!void {
        switch (rt) {
            .scalar => |s| try self.w.print("_pb_rt.S({s})", .{s.wire}),
            .@"enum" => |e| {
                try self.w.writeAll("_pb_rt.E(");
                try self.sym(e);
                try self.w.writeByte(')');
            },
            .message => |m| {
                try self.w.writeAll("_pb_rt.M(");
                try self.sym(m);
                try self.w.writeByte(')');
            },
        }
    }
};

fn oneofTypeName(arena: std.mem.Allocator, m: AstMessage, name: []const u8) std.mem.Allocator.Error![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    var cap = true;
    for (name) |c| {
        if (c == '_') cap = true else {
            try b.append(arena, if (cap) std.ascii.toUpper(c) else c);
            cap = false;
        }
    }
    const cand = try b.toOwnedSlice(arena);
    for (m.nested_messages) |nm| if (std.mem.eql(u8, nm.name, cand)) return std.fmt.allocPrint(arena, "{s}Oneof", .{cand});
    for (m.nested_enums) |ne| if (std.mem.eql(u8, ne.name, cand)) return std.fmt.allocPrint(arena, "{s}Oneof", .{cand});
    return cand;
}

fn safeFieldName(arena: std.mem.Allocator, m: AstMessage, name: []const u8) std.mem.Allocator.Error![]const u8 {
    var cand = name;
    while (true) {
        var clash = std.mem.eql(u8, cand, "_pb") or (m.msg_id != null and std.mem.eql(u8, cand, "msg_id"));
        for (m.nested_messages) |nm| if (std.mem.eql(u8, nm.name, cand)) {
            clash = true;
        };
        for (m.nested_enums) |ne| if (std.mem.eql(u8, ne.name, cand)) {
            clash = true;
        };
        for (m.oneofs) |o| if (std.mem.eql(u8, try oneofTypeName(arena, m, o.name), cand)) {
            clash = true;
        };
        if (!clash and !std.mem.eql(u8, cand, name)) {
            for (m.fields) |f| if (std.mem.eql(u8, f.name, cand)) {
                clash = true;
            };
            for (m.maps) |mp| if (std.mem.eql(u8, mp.name, cand)) {
                clash = true;
            };
            for (m.oneofs) |o| if (std.mem.eql(u8, o.name, cand)) {
                clash = true;
            };
        }
        if (!clash) return cand;
        cand = try std.fmt.allocPrint(arena, "{s}_", .{cand});
    }
}

fn trimEnumPrefix(ename: []const u8, vname: []const u8, strip: bool) []const u8 {
    if (!strip or ename.len == 0) return vname;
    var ei: usize = 0;
    var vi: usize = 0;
    while (ei < ename.len) : (ei += 1) {
        if (vi < vname.len and vname[vi] == '_' and ename[ei] != '_' and ei > 0) {
            const p = ename[ei - 1];
            const c = ename[ei];
            const boundary = (std.ascii.isUpper(c) and (std.ascii.isLower(p) or std.ascii.isDigit(p) or (ei + 1 < ename.len and std.ascii.isLower(ename[ei + 1])))) or
                (std.ascii.isDigit(c) and std.ascii.isAlphabetic(p));
            if (boundary) vi += 1;
        }
        if (vi >= vname.len or std.ascii.toLower(ename[ei]) != std.ascii.toLower(vname[vi])) return vname;
        vi += 1;
    }
    if (vi >= vname.len or vname[vi] != '_') return vname;
    const rest = vname[vi + 1 ..];
    return if (rest.len > 0 and !std.ascii.isDigit(rest[0])) rest else vname;
}

fn emitEnum(arena: std.mem.Allocator, e: AstEnum, strip: bool, lvl: usize, out: Out) EmitError!void {
    const znames = try arena.alloc([]const u8, e.values.len);
    for (e.values, 0..) |v, i| {
        var cand = trimEnumPrefix(e.name, v.name, strip);
        while (true) {
            var clash = std.mem.eql(u8, cand, "_");
            if (!clash) for (znames[0..i]) |prev| if (std.mem.eql(u8, prev, cand)) {
                clash = true;
                break;
            };
            if (!clash) break;
            cand = try std.fmt.allocPrint(arena, "{s}_", .{cand});
        }
        znames[i] = cand;
    }

    try out.ind(lvl);
    try out.w.writeAll("pub const ");
    try out.ident(e.name);
    try out.w.writeAll(" = enum(i32) {\n");
    for (e.values, 0..) |v, i| {
        const dup = for (e.values[0..i]) |prev| {
            if (prev.number == v.number) break true;
        } else false;
        if (!dup) {
            try out.ind(lvl + 1);
            try out.ident(znames[i]);
            try out.w.print(" = {d},\n", .{v.number});
        }
    }
    try out.ind(lvl + 1);
    try out.w.writeAll("_,\n");
    for (e.values, 0..) |v, i| {
        for (e.values[0..i], 0..) |prev, pi| if (prev.number == v.number) {
            try out.ind(lvl + 1);
            try out.w.writeAll("pub const ");
            try out.ident(znames[i]);
            try out.w.writeAll(": @This() = .");
            try out.ident(znames[pi]);
            try out.w.writeAll(";\n");
            break;
        };
    }
    try out.ind(lvl);
    try out.w.writeAll("};\n");
}

fn emitMessage(idx: *const Index, reach: ?*const Reachable, strip: bool, m: AstMessage, fqn: []const u8, lvl: usize, out: Out) EmitError!void {
    const shell = if (reach) |r| blk: {
        if (!r.full.contains(fqn) and !r.shells.contains(fqn)) return;
        break :blk !r.full.contains(fqn);
    } else false;

    try out.ind(lvl);
    try out.w.writeAll("pub const ");
    try out.ident(m.name);
    try out.w.writeAll(" = struct {\n");

    for (m.nested_enums) |ne| {
        if (reach == null or reach.?.full.contains(try idx.join(fqn, ne.name))) try emitEnum(idx.arena, ne, strip, lvl + 1, out);
    }
    for (m.nested_messages) |nm| try emitMessage(idx, reach, strip, nm, try idx.join(fqn, nm.name), lvl + 1, out);
    if (shell) {
        try out.ind(lvl);
        try out.w.writeAll("};\n");
        return;
    }

    var f_buf: std.Io.Writer.Allocating = .init(idx.arena);
    const fl = Out{ .w = &f_buf.writer };
    var pb_buf: std.Io.Writer.Allocating = .init(idx.arena);
    const pb = Out{ .w = &pb_buf.writer };

    for (m.fields) |f| {
        const rt = try idx.resolve(fqn, f.type_name);
        const zname = try safeFieldName(idx.arena, m, f.name);
        const cyc = f.label != .repeated and rt == .message and try idx.createsCycle(fqn, rt.message.fqn);
        const explicit = f.label == .optional or f.label == .required or idx.syntax == .proto2;

        try fl.ind(lvl + 1);
        try fl.ident(zname);
        try fl.w.writeAll(": ");
        if (f.label == .repeated) {
            try fl.w.writeAll("_pb_rt.Repeated(");
            try fl.codec(rt);
            try fl.w.writeAll(") = .empty,\n");
        } else if (rt == .message) {
            try fl.w.writeAll(if (cyc) "?_pb_rt.Lazy(" else "?");
            try fl.sym(rt.message);
            try fl.w.writeAll(if (cyc) ") = null,\n" else " = null,\n");
        } else if (explicit) {
            try fl.w.writeByte('?');
            if (rt == .scalar) try fl.w.writeAll(rt.scalar.zig) else try fl.sym(rt.@"enum");
            try fl.w.writeAll(" = null,\n");
        } else if (rt == .scalar) {
            try fl.w.print("{s} = {s},\n", .{ rt.scalar.zig, rt.scalar.def });
        } else {
            try fl.sym(rt.@"enum");
            try fl.w.writeAll(" = @fromBackingInt(0),\n");
        }

        const wire_s = switch (rt) {
            .scalar => |s| s.wire,
            .@"enum" => ".@\"enum\"",
            .message => if (cyc) ".lazy" else ".message",
        };
        const kind_s = if (f.label == .repeated) ".repeated" else if (rt == .message or explicit) ".optional" else ".singular";
        try pb.ind(lvl + 2);
        try pb.w.print(".{{ .name = \"{s}\", .number = {d}, .wire = {s}, .kind = {s}, .packed_write = {} }},\n", .{
            zname, f.number, wire_s, kind_s, f.packed_opt orelse (idx.syntax == .proto3),
        });
    }

    for (m.maps) |mp| {
        const zname = try safeFieldName(idx.arena, m, mp.name);
        try fl.ind(lvl + 1);
        try fl.ident(zname);
        try fl.w.writeAll(": _pb_rt.Map(");
        try fl.codec(try idx.resolve(fqn, mp.key_type));
        try fl.w.writeAll(", ");
        try fl.codec(try idx.resolve(fqn, mp.value_type));
        try fl.w.writeAll(") = .empty,\n");

        try pb.ind(lvl + 2);
        try pb.w.print(".{{ .name = \"{s}\", .number = {d}, .wire = .message, .kind = .map }},\n", .{ zname, mp.number });
    }

    for (m.oneofs) |o| {
        const ot = try oneofTypeName(idx.arena, m, o.name);
        const oz = try safeFieldName(idx.arena, m, o.name);
        try out.ind(lvl + 1);
        try out.w.writeAll("pub const ");
        try out.ident(ot);
        try out.w.writeAll(" = union(enum) {\n");
        for (o.fields) |f| {
            const rt = try idx.resolve(fqn, f.type_name);
            const cyc = rt == .message and try idx.createsCycle(fqn, rt.message.fqn);
            try out.ind(lvl + 2);
            try out.ident(f.name);
            try out.w.writeAll(": ");
            switch (rt) {
                .scalar => |s| try out.w.writeAll(s.zig),
                .@"enum" => |e| try out.sym(e),
                .message => |sym| {
                    if (cyc) try out.w.writeAll("_pb_rt.Lazy(");
                    try out.sym(sym);
                    if (cyc) try out.w.writeByte(')');
                },
            }
            try out.w.writeAll(",\n");

            const wire_s = switch (rt) {
                .scalar => |s| s.wire,
                .@"enum" => ".@\"enum\"",
                .message => if (cyc) ".lazy" else ".message",
            };
            try pb.ind(lvl + 2);
            try pb.w.print(".{{ .name = \"{s}\", .number = {d}, .wire = {s}, .kind = .oneof, .oneof_field = \"{s}\" }},\n", .{
                f.name, f.number, wire_s, oz,
            });
        }
        try out.ind(lvl + 1);
        try out.w.writeAll("};\n");

        try fl.ind(lvl + 1);
        try fl.ident(oz);
        try fl.w.writeAll(": ?@This().");
        try fl.ident(ot);
        try fl.w.writeAll(" = null,\n");
    }

    try out.w.writeAll(f_buf.written());

    try out.ind(lvl + 1);
    if (pb_buf.written().len == 0) {
        try out.w.writeAll("pub const _pb: []const _pb_rt.Field = &.{};\n");
    } else {
        try out.w.writeAll("pub const _pb: []const _pb_rt.Field = &.{\n");
        try out.w.writeAll(pb_buf.written());
        try out.ind(lvl + 1);
        try out.w.writeAll("};\n");
    }
    if (m.msg_id) |id| {
        try out.ind(lvl + 1);
        try out.w.print("pub const msg_id: u32 = {d};\n", .{id});
    }
    try out.ind(lvl);
    try out.w.writeAll("};\n");
}

// --- CLI ---

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var in_path: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var rt_import: []const u8 = "pb_rt.zig";
    var strip_enum = false;
    var only_roots: std.ArrayList([]const u8) = .empty;

    var args = try init.minimal.args.iterateAllocator(arena);
    _ = args.next();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--out")) {
            out_path = args.next() orelse return error.MissingOutPath;
        } else if (std.mem.eql(u8, arg, "--rt")) {
            rt_import = args.next() orelse return error.MissingRtImport;
        } else if (std.mem.eql(u8, arg, "--strip-enum-prefix")) {
            strip_enum = true;
        } else if (std.mem.eql(u8, arg, "--only")) {
            var it = std.mem.splitScalar(u8, args.next() orelse return error.MissingOnlyRoots, ',');
            while (it.next()) |s| {
                const t = std.mem.trim(u8, s, " \t");
                if (t.len > 0) try only_roots.append(arena, t);
            }
        } else in_path = arg;
    }

    const cwd = std.Io.Dir.cwd();
    const in_file = if (in_path) |p| try cwd.openFile(init.io, p, .{}) else std.Io.File.stdin();
    defer if (in_path != null) in_file.close(init.io);
    var rbuf: [8192]u8 = undefined;
    var r = in_file.readerStreaming(init.io, &rbuf);
    const src = try r.interface.allocRemaining(arena, .limited(64 << 20));

    var parser = Parser.init(arena, src);
    const file = try parser.parseFile();

    var idx = Index{ .arena = arena, .syntax = file.syntax };
    for (file.enums) |*e| try idx.addEnum(file.package, "", e);
    for (file.messages) |*m| try idx.addMsg(file.package, "", m);

    var reach_mem: Reachable = .{};
    const reach: ?*const Reachable = if (only_roots.items.len > 0) blk: {
        for (only_roots.items) |raw_root| {
            const root = std.mem.trimStart(u8, raw_root, ".");
            if (idx.syms.get(root)) |s| {
                try reach_mem.mark(&idx, s);
            } else {
                var found = false;
                var it = idx.syms.valueIterator();
                while (it.next()) |sp| if (std.mem.eql(u8, sp.zig_path, root)) {
                    try reach_mem.mark(&idx, sp.*);
                    found = true;
                };
                if (!found) return error.UnknownRootSymbol;
            }
        }
        break :blk &reach_mem;
    } else null;

    var buf: std.Io.Writer.Allocating = .init(arena);
    const out = Out{ .w = &buf.writer };
    try out.w.print("// Auto-generated by pb_gen (zero-allocation).\nconst _pb_rt = @import(\"{s}\");\nconst _pb_file = @This();\n\n", .{rt_import});

    for (file.enums) |e| {
        if (reach == null or reach.?.full.contains(try idx.join(file.package, e.name))) {
            try emitEnum(arena, e, strip_enum, 0, out);
            try out.w.writeByte('\n');
        }
    }
    for (file.messages) |m| {
        try emitMessage(&idx, reach, strip_enum, m, try idx.join(file.package, m.name), 0, out);
        try out.w.writeByte('\n');
    }

    const out_file = if (out_path) |p| try cwd.createFile(init.io, p, .{}) else std.Io.File.stdout();
    defer if (out_path != null) out_file.close(init.io);
    var wbuf: [8192]u8 = undefined;
    var fw = out_file.writerStreaming(init.io, &wbuf);
    try fw.interface.writeAll(buf.written());
    try fw.interface.flush();
}
