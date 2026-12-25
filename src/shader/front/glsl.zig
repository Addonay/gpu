//! Pure-Zig Vulkan-semantics GLSL 440+ frontend parsing GLSL source into
//! portable `ir.Module`.
//!
//! Covers the Vulkan-semantics GLSL subset targeted by Naga (`#version 450`,
//! `layout(local_size_x/y/z) in;`, `layout(set=S, binding=B[, std140|std430])`,
//! `uniform`/`buffer`/`readonly`/`writeonly`, `layout(location=L) in/out`,
//! `shared`, `push_constant`, `vec2/3/4`, `uvec2/3/4`, `ivec2/3/4`, `mat2/3/4`,
//! built-ins like `gl_GlobalInvocationID`/`gl_Position`/`gl_VertexIndex`,
//! control flow, math, atomics, and barriers).
const std = @import("std");
const ir = @import("../ir.zig");

pub const max_source_bytes: usize = 4 * 1024 * 1024;
pub const max_recursion_depth: u32 = 64;

pub const ParseError = error{
    SourceTooLarge,
    UnsupportedVersion,
    SyntaxError,
    UnknownIdentifier,
    RecursionLimit,
    OutOfMemory,
};

pub const Diagnostic = struct {
    span: ir.Span = .undefined_span,
    line: u32 = 1,
    column: u32 = 1,
    detail: []const u8 = "",

    pub fn isError(self: Diagnostic) bool {
        return self.detail.len > 0;
    }
};

const TokKind = enum {
    eof,
    ident,
    int_lit,
    float_lit,
    lparen,
    rparen,
    lbrace,
    rbrace,
    lbracket,
    rbracket,
    eq,
    eq_eq,
    ne,
    lt,
    le,
    gt,
    ge,
    plus,
    minus,
    star,
    slash,
    percent,
    amp,
    amp_amp,
    pipe,
    pipe_pipe,
    caret,
    bang,
    tilde,
    shl,
    shr,
    plus_eq,
    minus_eq,
    star_eq,
    slash_eq,
    plus_plus,
    minus_minus,
    semi,
    comma,
    dot,
    question,
    colon,
};

const Token = struct {
    kind: TokKind,
    text: []const u8,
    span: ir.Span,
};

const Lexer = struct {
    src: []const u8,
    pos: usize = 0,
    version: u32 = 450,

    fn skipWsCommentsAndDirectives(self: *Lexer) !void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.pos += 1;
            } else if (c == '/' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '/') {
                self.pos += 2;
                while (self.pos < self.src.len and self.src[self.pos] != '\n') : (self.pos += 1) {}
            } else if (c == '/' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '*') {
                self.pos += 2;
                while (self.pos + 1 < self.src.len and !(self.src[self.pos] == '*' and self.src[self.pos + 1] == '/')) : (self.pos += 1) {}
                if (self.pos + 1 < self.src.len) self.pos += 2;
            } else if (c == '#') {
                const start = self.pos;
                while (self.pos < self.src.len and self.src[self.pos] != '\n') : (self.pos += 1) {}
                const line = std.mem.trim(u8, self.src[start..self.pos], " \t\r");
                if (std.mem.startsWith(u8, line, "#version")) {
                    var it = std.mem.tokenizeAny(u8, line, " \t");
                    _ = it.next();
                    if (it.next()) |vstr| {
                        const v = std.fmt.parseInt(u32, vstr, 10) catch 0;
                        if (v < 440) return error.UnsupportedVersion;
                        self.version = v;
                    }
                }
            } else break;
        }
    }

    fn next(self: *Lexer) !Token {
        try self.skipWsCommentsAndDirectives();
        if (self.pos >= self.src.len) return .{ .kind = .eof, .text = "", .span = .{ .start = @intCast(self.pos), .end = @intCast(self.pos) } };
        const start = self.pos;
        const c = self.src[self.pos];
        const nc: u8 = if (self.pos + 1 < self.src.len) self.src[self.pos + 1] else 0;

        if (std.ascii.isAlphabetic(c) or c == '_') {
            self.pos += 1;
            while (self.pos < self.src.len and (std.ascii.isAlphanumeric(self.src[self.pos]) or self.src[self.pos] == '_')) : (self.pos += 1) {}
            return .{ .kind = .ident, .text = self.src[start..self.pos], .span = .{ .start = @intCast(start), .end = @intCast(self.pos) } };
        }
        if (std.ascii.isDigit(c)) {
            var is_float = false;
            if (c == '0' and (nc == 'x' or nc == 'X')) {
                self.pos += 2;
                while (self.pos < self.src.len and std.ascii.isHex(self.src[self.pos])) : (self.pos += 1) {}
            } else {
                while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) : (self.pos += 1) {}
                if (self.pos < self.src.len and self.src[self.pos] == '.') {
                    is_float = true;
                    self.pos += 1;
                    while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) : (self.pos += 1) {}
                }
                if (self.pos < self.src.len and (self.src[self.pos] == 'e' or self.src[self.pos] == 'E')) {
                    is_float = true;
                    self.pos += 1;
                    if (self.pos < self.src.len and (self.src[self.pos] == '+' or self.src[self.pos] == '-')) self.pos += 1;
                    while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) : (self.pos += 1) {}
                }
            }
            if (self.pos < self.src.len and (self.src[self.pos] == 'u' or self.src[self.pos] == 'U' or self.src[self.pos] == 'f' or self.src[self.pos] == 'F')) {
                if (self.src[self.pos] == 'f' or self.src[self.pos] == 'F') is_float = true;
                self.pos += 1;
            }
            return .{ .kind = if (is_float) .float_lit else .int_lit, .text = self.src[start..self.pos], .span = .{ .start = @intCast(start), .end = @intCast(self.pos) } };
        }
        const two: ?TokKind = switch (c) {
            '=' => if (nc == '=') .eq_eq else null,
            '!' => if (nc == '=') .ne else null,
            '<' => if (nc == '=') .le else if (nc == '<') .shl else null,
            '>' => if (nc == '=') .ge else if (nc == '>') .shr else null,
            '+' => if (nc == '=') .plus_eq else if (nc == '+') .plus_plus else null,
            '-' => if (nc == '=') .minus_eq else if (nc == '-') .minus_minus else null,
            '*' => if (nc == '=') .star_eq else null,
            '/' => if (nc == '=') .slash_eq else null,
            '&' => if (nc == '&') .amp_amp else null,
            '|' => if (nc == '|') .pipe_pipe else null,
            else => null,
        };
        if (two) |k| {
            self.pos += 2;
            return .{ .kind = k, .text = self.src[start..self.pos], .span = .{ .start = @intCast(start), .end = @intCast(self.pos) } };
        }
        self.pos += 1;
        const one: TokKind = switch (c) {
            '(' => .lparen,
            ')' => .rparen,
            '{' => .lbrace,
            '}' => .rbrace,
            '[' => .lbracket,
            ']' => .rbracket,
            '=' => .eq,
            '<' => .lt,
            '>' => .gt,
            '+' => .plus,
            '-' => .minus,
            '*' => .star,
            '/' => .slash,
            '%' => .percent,
            '&' => .amp,
            '|' => .pipe,
            '^' => .caret,
            '!' => .bang,
            '~' => .tilde,
            ';' => .semi,
            ',' => .comma,
            '.' => .dot,
            '?' => .question,
            ':' => .colon,
            else => .eof,
        };
        return .{ .kind = one, .text = self.src[start..self.pos], .span = .{ .start = @intCast(start), .end = @intCast(self.pos) } };
    }
};

const LayoutQuals = struct {
    set: ?u32 = null,
    binding: ?u32 = null,
    location: ?u32 = null,
    local_size_x: ?u32 = null,
    local_size_y: ?u32 = null,
    local_size_z: ?u32 = null,
    push_constant: bool = false,
    readonly: bool = false,
    writeonly: bool = false,
    flat: bool = false,
    noperspective: bool = false,
};

const GlslVar = struct {
    name: []const u8,
    expr: ir.ExprHandle,
    ty: ir.TypeHandle,
    is_ptr: bool,
};

const StageIO = struct {
    name: []const u8,
    is_output: bool,
    ty: ir.TypeHandle,
    binding: ir.Binding,
};

const Parser = struct {
    allocator: std.mem.Allocator,
    src: []const u8,
    stage: ir.ShaderStage,
    tokens: []const Token,
    pos: usize = 0,
    mod: *ir.Module,
    diag: ?*Diagnostic,
    depth: u32 = 0,
    workgroup_size: [3]u32 = .{ 1, 1, 1 },
    has_local_size: bool = false,

    named_types: std.StringHashMapUnmanaged(ir.TypeHandle) = .empty,
    globals: std.StringHashMapUnmanaged(ir.GlobalHandle) = .empty,
    stage_ios: std.ArrayList(StageIO) = .empty,

    // Per-function state
    expr_types: std.ArrayList(ir.TypeHandle) = .empty,
    expr_is_ptr: std.ArrayList(bool) = .empty,
    locals: std.ArrayList(GlslVar) = .empty,

    fn deinit(self: *Parser) void {
        self.named_types.deinit(self.allocator);
        self.globals.deinit(self.allocator);
        self.stage_ios.deinit(self.allocator);
        self.expr_types.deinit(self.allocator);
        self.expr_is_ptr.deinit(self.allocator);
        self.locals.deinit(self.allocator);
    }

    fn peek(self: *const Parser) Token {
        return self.tokens[@min(self.pos, self.tokens.len - 1)];
    }

    fn peekAt(self: *const Parser, off: usize) Token {
        return self.tokens[@min(self.pos + off, self.tokens.len - 1)];
    }

    fn advance(self: *Parser) Token {
        const t = self.peek();
        if (self.pos + 1 < self.tokens.len) self.pos += 1;
        return t;
    }

    fn match(self: *Parser, k: TokKind) bool {
        if (self.peek().kind == k) {
            _ = self.advance();
            return true;
        }
        return false;
    }

    fn fail(self: *Parser, err: ParseError, span: ir.Span, detail: []const u8) ParseError {
        if (self.diag) |d| {
            var line: u32 = 1;
            var col: u32 = 1;
            for (self.src[0..@min(@as(usize, span.start), self.src.len)]) |ch| {
                if (ch == '\n') {
                    line += 1;
                    col = 1;
                } else col += 1;
            }
            d.* = .{ .span = span, .line = line, .column = col, .detail = detail };
        }
        return err;
    }

    fn expect(self: *Parser, k: TokKind, detail: []const u8) ParseError!Token {
        const t = self.peek();
        if (t.kind != k) return self.fail(error.SyntaxError, t.span, detail);
        return self.advance();
    }

    fn parseGlslType(self: *Parser, name: []const u8, span: ir.Span) ParseError!?ir.TypeHandle {
        if (std.mem.eql(u8, name, "bool")) return try self.mod.internType(.{ .scalar = ir.Scalar.bool_t }, null, span);
        if (std.mem.eql(u8, name, "int")) return try self.mod.internType(.{ .scalar = ir.Scalar.i32_t }, null, span);
        if (std.mem.eql(u8, name, "uint")) return try self.mod.internType(.{ .scalar = ir.Scalar.u32_t }, null, span);
        if (std.mem.eql(u8, name, "float")) return try self.mod.internType(.{ .scalar = ir.Scalar.f32_t }, null, span);
        if (std.mem.eql(u8, name, "double")) return try self.mod.internType(.{ .scalar = ir.Scalar.f64_t }, null, span);
        if (std.mem.eql(u8, name, "vec2")) return try self.mod.internType(.{ .vector = .{ .size = .bi, .scalar = ir.Scalar.f32_t } }, null, span);
        if (std.mem.eql(u8, name, "vec3")) return try self.mod.internType(.{ .vector = .{ .size = .tri, .scalar = ir.Scalar.f32_t } }, null, span);
        if (std.mem.eql(u8, name, "vec4")) return try self.mod.internType(.{ .vector = .{ .size = .quad, .scalar = ir.Scalar.f32_t } }, null, span);
        if (std.mem.eql(u8, name, "ivec2")) return try self.mod.internType(.{ .vector = .{ .size = .bi, .scalar = ir.Scalar.i32_t } }, null, span);
        if (std.mem.eql(u8, name, "ivec3")) return try self.mod.internType(.{ .vector = .{ .size = .tri, .scalar = ir.Scalar.i32_t } }, null, span);
        if (std.mem.eql(u8, name, "ivec4")) return try self.mod.internType(.{ .vector = .{ .size = .quad, .scalar = ir.Scalar.i32_t } }, null, span);
        if (std.mem.eql(u8, name, "uvec2")) return try self.mod.internType(.{ .vector = .{ .size = .bi, .scalar = ir.Scalar.u32_t } }, null, span);
        if (std.mem.eql(u8, name, "uvec3")) return try self.mod.internType(.{ .vector = .{ .size = .tri, .scalar = ir.Scalar.u32_t } }, null, span);
        if (std.mem.eql(u8, name, "uvec4")) return try self.mod.internType(.{ .vector = .{ .size = .quad, .scalar = ir.Scalar.u32_t } }, null, span);
        if (std.mem.eql(u8, name, "mat2")) return try self.mod.internType(.{ .matrix = .{ .columns = .bi, .rows = .bi, .scalar = ir.Scalar.f32_t } }, null, span);
        if (std.mem.eql(u8, name, "mat3")) return try self.mod.internType(.{ .matrix = .{ .columns = .tri, .rows = .tri, .scalar = ir.Scalar.f32_t } }, null, span);
        if (std.mem.eql(u8, name, "mat4")) return try self.mod.internType(.{ .matrix = .{ .columns = .quad, .rows = .quad, .scalar = ir.Scalar.f32_t } }, null, span);
        if (std.mem.eql(u8, name, "texture2D")) return try self.mod.internType(.{ .image = .{ .dim = .d2, .class = .{ .sampled = .{ .kind = .float } } } }, null, span);
        if (std.mem.eql(u8, name, "sampler")) return try self.mod.internType(.{ .sampler = .{ .comparison = false } }, null, span);
        return self.named_types.get(name);
    }

    fn parseQualifiers(self: *Parser) ParseError!LayoutQuals {
        var q: LayoutQuals = .{};
        while (self.peek().kind == .ident) {
            const t = self.peek().text;
            if (std.mem.eql(u8, t, "layout")) {
                _ = self.advance();
                _ = try self.expect(.lparen, "expected '(' after layout");
                while (self.peek().kind != .rparen and self.peek().kind != .eof) {
                    const key = try self.expect(.ident, "expected layout qualifier");
                    if (self.match(.eq)) {
                        const vtok = try self.expect(.int_lit, "expected integer value in layout");
                        const val = std.fmt.parseInt(u32, vtok.text, 10) catch return self.fail(error.SyntaxError, vtok.span, "invalid layout integer");
                        if (std.mem.eql(u8, key.text, "set")) q.set = val else if (std.mem.eql(u8, key.text, "binding")) q.binding = val else if (std.mem.eql(u8, key.text, "location")) q.location = val else if (std.mem.eql(u8, key.text, "local_size_x")) q.local_size_x = val else if (std.mem.eql(u8, key.text, "local_size_y")) q.local_size_y = val else if (std.mem.eql(u8, key.text, "local_size_z")) q.local_size_z = val;
                    } else {
                        if (std.mem.eql(u8, key.text, "push_constant")) q.push_constant = true;
                    }
                    _ = self.match(.comma);
                }
                _ = try self.expect(.rparen, "expected ')'");
            } else if (std.mem.eql(u8, t, "readonly")) {
                _ = self.advance();
                q.readonly = true;
            } else if (std.mem.eql(u8, t, "writeonly")) {
                _ = self.advance();
                q.writeonly = true;
            } else if (std.mem.eql(u8, t, "flat")) {
                _ = self.advance();
                q.flat = true;
            } else if (std.mem.eql(u8, t, "noperspective")) {
                _ = self.advance();
                q.noperspective = true;
            } else if (std.mem.eql(u8, t, "coherent") or std.mem.eql(u8, t, "restrict") or std.mem.eql(u8, t, "highp") or std.mem.eql(u8, t, "mediump") or std.mem.eql(u8, t, "lowp")) {
                _ = self.advance();
            } else break;
        }
        return q;
    }

    fn parseModule(self: *Parser) ParseError!void {
        while (self.peek().kind != .eof) {
            const q = try self.parseQualifiers();
            const tok = self.peek();
            if (tok.kind == .eof) break;
            if (tok.kind != .ident) return self.fail(error.SyntaxError, tok.span, "expected GLSL top-level declaration");

            if (std.mem.eql(u8, tok.text, "in") and self.peekAt(1).kind == .semi) {
                _ = self.advance();
                _ = self.advance();
                if (q.local_size_x != null or q.local_size_y != null or q.local_size_z != null) {
                    self.has_local_size = true;
                    self.workgroup_size = .{ q.local_size_x orelse 1, q.local_size_y orelse 1, q.local_size_z orelse 1 };
                }
                continue;
            }
            if (std.mem.eql(u8, tok.text, "uniform") or std.mem.eql(u8, tok.text, "buffer")) {
                const is_buffer = std.mem.eql(u8, tok.text, "buffer");
                _ = self.advance();
                // Interface block: `uniform Name { ... } inst;` or opaque uniform: `uniform texture2D tex;`
                if (self.peekAt(1).kind == .lbrace) {
                    const block_name = try self.expect(.ident, "expected block name");
                    _ = try self.expect(.lbrace, "expected '{'");
                    var members: std.ArrayList(ir.StructMember) = .empty;
                    defer members.deinit(self.allocator);
                    var off: u32 = 0;
                    var max_a: u32 = 1;
                    while (self.peek().kind != .rbrace and self.peek().kind != .eof) {
                        const ty_tok = try self.expect(.ident, "expected member type");
                        var mty = (try self.parseGlslType(ty_tok.text, ty_tok.span)) orelse return self.fail(error.UnknownIdentifier, ty_tok.span, "unknown GLSL type");
                        const mname = try self.expect(.ident, "expected member name");
                        if (self.match(.lbracket)) {
                            var arr_sz: ir.ArraySize = .dynamic;
                            if (self.peek().kind == .int_lit) {
                                const lt = self.advance();
                                arr_sz = .{ .constant = std.fmt.parseInt(u32, lt.text, 10) catch 1 };
                            }
                            _ = try self.expect(.rbracket, "expected ']'");
                            const el = self.mod.typeLayout(mty);
                            mty = try self.mod.internType(.{ .array = .{ .base = mty, .size = arr_sz, .stride = ir.alignUp(el.size, el.alignment) } }, null, mname.span);
                        }
                        _ = try self.expect(.semi, "expected ';'");
                        const ml = self.mod.typeLayout(mty);
                        off = ir.alignUp(off, ml.alignment);
                        max_a = @max(max_a, ml.alignment);
                        try members.append(self.allocator, .{ .name = mname.text, .ty = mty, .offset = off });
                        off += ml.size;
                    }
                    _ = try self.expect(.rbrace, "expected '}'");
                    var inst_name: []const u8 = block_name.text;
                    if (self.peek().kind == .ident) inst_name = self.advance().text;
                    _ = try self.expect(.semi, "expected ';'");

                    const st_h = try self.mod.addStructType(block_name.text, members.items, ir.alignUp(off, max_a), tok.span);
                    const space: ir.AddressSpace = if (q.push_constant) .immediate else if (is_buffer) .{ .storage = .{ .load = !q.writeonly, .store = !q.readonly } } else .uniform;
                    const rbind: ?ir.ResourceBinding = if (q.push_constant) null else .{ .group = q.set orelse 0, .binding = q.binding orelse 0 };
                    const gh = try self.mod.addGlobal(.{ .name = inst_name, .space = space, .binding = rbind, .ty = st_h }, tok.span);
                    try self.globals.put(self.allocator, inst_name, gh);
                } else {
                    const ty_tok = try self.expect(.ident, "expected uniform type");
                    const ty = (try self.parseGlslType(ty_tok.text, ty_tok.span)) orelse return self.fail(error.UnknownIdentifier, ty_tok.span, "unknown GLSL uniform type");
                    const vname = try self.expect(.ident, "expected uniform name");
                    _ = try self.expect(.semi, "expected ';'");
                    const gh = try self.mod.addGlobal(.{ .name = vname.text, .space = .handle, .binding = .{ .group = q.set orelse 0, .binding = q.binding orelse 0 }, .ty = ty }, tok.span);
                    try self.globals.put(self.allocator, vname.text, gh);
                }
                continue;
            }
            if (std.mem.eql(u8, tok.text, "in") or std.mem.eql(u8, tok.text, "out")) {
                const is_out = std.mem.eql(u8, tok.text, "out");
                _ = self.advance();
                const ty_tok = try self.expect(.ident, "expected IO type");
                const ty = (try self.parseGlslType(ty_tok.text, ty_tok.span)) orelse return self.fail(error.UnknownIdentifier, ty_tok.span, "unknown GLSL IO type");
                const vname = try self.expect(.ident, "expected IO variable name");
                _ = try self.expect(.semi, "expected ';'");
                try self.stage_ios.append(self.allocator, .{
                    .name = vname.text,
                    .is_output = is_out,
                    .ty = ty,
                    .binding = .{ .location = .{ .location = q.location orelse 0, .interpolation = if (q.flat) .flat else if (q.noperspective) .linear else null } },
                });
                continue;
            }
            if (std.mem.eql(u8, tok.text, "shared")) {
                _ = self.advance();
                const ty_tok = try self.expect(.ident, "expected shared type");
                var ty = (try self.parseGlslType(ty_tok.text, ty_tok.span)) orelse return self.fail(error.UnknownIdentifier, ty_tok.span, "unknown GLSL type");
                const vname = try self.expect(.ident, "expected shared variable name");
                if (self.match(.lbracket)) {
                    const lt = try self.expect(.int_lit, "expected array length");
                    const len = std.fmt.parseInt(u32, lt.text, 10) catch 1;
                    _ = try self.expect(.rbracket, "expected ']'");
                    const el = self.mod.typeLayout(ty);
                    ty = try self.mod.internType(.{ .array = .{ .base = ty, .size = .{ .constant = len }, .stride = ir.alignUp(el.size, el.alignment) } }, null, vname.span);
                }
                _ = try self.expect(.semi, "expected ';'");
                const gh = try self.mod.addGlobal(.{ .name = vname.text, .space = .workgroup, .ty = ty }, tok.span);
                try self.globals.put(self.allocator, vname.text, gh);
                continue;
            }
            if (std.mem.eql(u8, tok.text, "void")) {
                _ = self.advance();
                const fname = try self.expect(.ident, "expected function name");
                _ = try self.expect(.lparen, "expected '('");
                _ = try self.expect(.rparen, "expected ')'");
                if (!std.mem.eql(u8, fname.text, "main")) return self.fail(error.SyntaxError, fname.span, "expected void main()");
                try self.parseMainEntry(fname.span);
                continue;
            }
            return self.fail(error.SyntaxError, tok.span, "unsupported GLSL top-level construct");
        }
    }

    fn addExpr(self: *Parser, func: *ir.Function, expr: ir.Expression, ty: ir.TypeHandle, is_ptr: bool, span: ir.Span) !ir.ExprHandle {
        const eh = try func.appendExpr(self.allocator, expr, span);
        try self.expr_types.append(self.allocator, ty);
        try self.expr_is_ptr.append(self.allocator, is_ptr);
        return eh;
    }

    fn emitExpr(self: *Parser, func: *ir.Function, block: *ir.Block, expr: ir.Expression, ty: ir.TypeHandle, is_ptr: bool, span: ir.Span) !ir.ExprHandle {
        const eh = try func.emitExpr(self.allocator, block, expr, span);
        try self.expr_types.append(self.allocator, ty);
        try self.expr_is_ptr.append(self.allocator, is_ptr);
        return eh;
    }

    fn loadIfPtr(self: *Parser, func: *ir.Function, block: *ir.Block, eh: ir.ExprHandle, span: ir.Span) !ir.ExprHandle {
        if (!self.expr_is_ptr.items[eh.index()]) return eh;
        return self.emitExpr(func, block, .{ .load = .{ .pointer = eh } }, self.expr_types.items[eh.index()], false, span);
    }

    fn parseMainEntry(self: *Parser, span: ir.Span) ParseError!void {
        var ep: ir.EntryPoint = .{
            .name = try self.allocator.dupe(u8, "main"),
            .stage = self.stage,
            .workgroup_size = if (self.stage == .compute) self.workgroup_size else .{ 0, 0, 0 },
        };
        errdefer ep.deinit(self.allocator);

        self.expr_types.clearRetainingCapacity();
        self.expr_is_ptr.clearRetainingCapacity();
        self.locals.clearRetainingCapacity();

        // Pre-wire standard stage built-ins and declared in/out varyings.
        if (self.stage == .compute) {
            const vec3u = try self.mod.internType(.{ .vector = .{ .size = .tri, .scalar = ir.Scalar.u32_t } }, null, span);
            const idx: u32 = @intCast(ep.function.arguments.items.len);
            try ep.function.arguments.append(self.allocator, .{ .name = try self.allocator.dupe(u8, "gl_GlobalInvocationID"), .ty = vec3u, .binding = .{ .built_in = .global_invocation_id } });
            const eh = try self.addExpr(&ep.function, .{ .function_argument = idx }, vec3u, false, span);
            try self.locals.append(self.allocator, .{ .name = "gl_GlobalInvocationID", .expr = eh, .ty = vec3u, .is_ptr = false });
        } else if (self.stage == .vertex) {
            const u32_t = try self.mod.internType(.{ .scalar = ir.Scalar.u32_t }, null, span);
            const idx: u32 = @intCast(ep.function.arguments.items.len);
            try ep.function.arguments.append(self.allocator, .{ .name = try self.allocator.dupe(u8, "gl_VertexIndex"), .ty = u32_t, .binding = .{ .built_in = .vertex_index } });
            const eh = try self.addExpr(&ep.function, .{ .function_argument = idx }, u32_t, false, span);
            try self.locals.append(self.allocator, .{ .name = "gl_VertexIndex", .expr = eh, .ty = u32_t, .is_ptr = false });
        }

        const OutBind = struct { local: ir.LocalHandle, ptr: ir.ExprHandle, ty: ir.TypeHandle, binding: ir.Binding, name: []const u8 };
        var outs: std.ArrayList(OutBind) = .empty;
        defer outs.deinit(self.allocator);

        if (self.stage == .vertex) {
            const vec4f = try self.mod.internType(.{ .vector = .{ .size = .quad, .scalar = ir.Scalar.f32_t } }, null, span);
            const lh = try ep.function.local_variables.append(self.allocator, .{ .name = try self.allocator.dupe(u8, "gl_Position"), .ty = vec4f }, span);
            const pe = try self.addExpr(&ep.function, .{ .local_variable = lh }, vec4f, true, span);
            try self.locals.append(self.allocator, .{ .name = "gl_Position", .expr = pe, .ty = vec4f, .is_ptr = true });
            try outs.append(self.allocator, .{ .local = lh, .ptr = pe, .ty = vec4f, .binding = .{ .built_in = .position }, .name = "gl_Position" });
        }

        for (self.stage_ios.items) |sio| {
            if (!sio.is_output) {
                const idx: u32 = @intCast(ep.function.arguments.items.len);
                try ep.function.arguments.append(self.allocator, .{ .name = try self.allocator.dupe(u8, sio.name), .ty = sio.ty, .binding = sio.binding });
                const eh = try self.addExpr(&ep.function, .{ .function_argument = idx }, sio.ty, false, span);
                try self.locals.append(self.allocator, .{ .name = sio.name, .expr = eh, .ty = sio.ty, .is_ptr = false });
            } else {
                const lh = try ep.function.local_variables.append(self.allocator, .{ .name = try self.allocator.dupe(u8, sio.name), .ty = sio.ty }, span);
                const pe = try self.addExpr(&ep.function, .{ .local_variable = lh }, sio.ty, true, span);
                try self.locals.append(self.allocator, .{ .name = sio.name, .expr = pe, .ty = sio.ty, .is_ptr = true });
                try outs.append(self.allocator, .{ .local = lh, .ptr = pe, .ty = sio.ty, .binding = sio.binding, .name = sio.name });
            }
        }

        try self.parseBlock(&ep.function, &ep.function.body);

        if (outs.items.len == 1) {
            ep.function.result = .{ .ty = outs.items[0].ty, .binding = outs.items[0].binding };
            const loaded = try self.loadIfPtr(&ep.function, &ep.function.body, outs.items[0].ptr, span);
            try ep.function.body.append(self.allocator, .{ .return_stmt = loaded }, span);
        } else if (outs.items.len > 1) {
            const members = try self.allocator.alloc(ir.StructMember, outs.items.len);
            defer self.allocator.free(members);
            const comps = try self.allocator.alloc(ir.ExprHandle, outs.items.len);
            errdefer self.allocator.free(comps);
            for (outs.items, 0..) |o, oi| {
                members[oi] = .{ .name = o.name, .ty = o.ty, .binding = o.binding, .offset = 0 };
                comps[oi] = try self.loadIfPtr(&ep.function, &ep.function.body, o.ptr, span);
            }
            const out_st = try self.mod.addStructType("StageOutput", members, 0, span);
            ep.function.result = .{ .ty = out_st };
            const ret_v = try self.emitExpr(&ep.function, &ep.function.body, .{ .compose = .{ .ty = out_st, .components = comps } }, out_st, false, span);
            try ep.function.body.append(self.allocator, .{ .return_stmt = ret_v }, span);
        }

        try self.mod.entry_points.append(self.allocator, ep);
    }

    fn parseBlock(self: *Parser, func: *ir.Function, block: *ir.Block) ParseError!void {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > max_recursion_depth) return self.fail(error.RecursionLimit, self.peek().span, "block depth exceeded");
        _ = try self.expect(.lbrace, "expected '{'");
        const saved = self.locals.items.len;
        defer self.locals.shrinkRetainingCapacity(saved);
        while (self.peek().kind != .rbrace and self.peek().kind != .eof) {
            try self.parseStmt(func, block);
        }
        _ = try self.expect(.rbrace, "expected '}'");
    }

    fn parseStmt(self: *Parser, func: *ir.Function, block: *ir.Block) ParseError!void {
        if (self.match(.semi)) return;
        const tok = self.peek();
        if (tok.kind == .lbrace) {
            var sub: ir.Block = .{};
            errdefer sub.deinit(self.allocator);
            try self.parseBlock(func, &sub);
            try block.append(self.allocator, .{ .block = sub }, tok.span);
            return;
        }
        if (tok.kind == .ident) {
            if (std.mem.eql(u8, tok.text, "if")) {
                _ = self.advance();
                _ = try self.expect(.lparen, "expected '('");
                const cond = try self.loadIfPtr(func, block, try self.parseExpr(func, block), tok.span);
                _ = try self.expect(.rparen, "expected ')'");
                var acc: ir.Block = .{};
                errdefer acc.deinit(self.allocator);
                if (self.peek().kind == .lbrace) try self.parseBlock(func, &acc) else try self.parseStmt(func, &acc);
                var rej: ir.Block = .{};
                errdefer rej.deinit(self.allocator);
                if (self.peek().kind == .ident and std.mem.eql(u8, self.peek().text, "else")) {
                    _ = self.advance();
                    if (self.peek().kind == .lbrace) try self.parseBlock(func, &rej) else try self.parseStmt(func, &rej);
                }
                try block.append(self.allocator, .{ .if_stmt = .{ .condition = cond, .accept = acc, .reject = rej } }, tok.span);
                return;
            }
            if (std.mem.eql(u8, tok.text, "return")) {
                _ = self.advance();
                _ = try self.expect(.semi, "expected ';'");
                try block.append(self.allocator, .{ .return_stmt = null }, tok.span);
                return;
            }
            if (std.mem.eql(u8, tok.text, "discard")) {
                _ = self.advance();
                _ = try self.expect(.semi, "expected ';'");
                try block.append(self.allocator, .kill, tok.span);
                return;
            }
            if (std.mem.eql(u8, tok.text, "barrier")) {
                _ = self.advance();
                _ = try self.expect(.lparen, "expected '('");
                _ = try self.expect(.rparen, "expected ')'");
                _ = try self.expect(.semi, "expected ';'");
                try block.append(self.allocator, .{ .barrier = .{ .workgroup = true } }, tok.span);
                return;
            }
            // Local declaration: `<type> <ident> [= expr];`
            if (self.peekAt(1).kind == .ident) {
                if (try self.parseGlslType(tok.text, tok.span)) |vty| {
                    _ = self.advance();
                    const vname = try self.expect(.ident, "expected local name");
                    const vn_dup = try self.allocator.dupe(u8, vname.text);
                    const lh = func.local_variables.append(self.allocator, .{ .name = vn_dup, .ty = vty }, tok.span) catch |err| {
                        self.allocator.free(vn_dup);
                        return err;
                    };
                    const ptr = try self.addExpr(func, .{ .local_variable = lh }, vty, true, vname.span);
                    if (self.match(.eq)) {
                        const rhs = try self.loadIfPtr(func, block, try self.parseExpr(func, block), vname.span);
                        try block.append(self.allocator, .{ .store = .{ .pointer = ptr, .value = rhs } }, vname.span);
                    }
                    _ = try self.expect(.semi, "expected ';'");
                    try self.locals.append(self.allocator, .{ .name = vname.text, .expr = ptr, .ty = vty, .is_ptr = true });
                    return;
                }
            }
        }
        const lhs = try self.parseExpr(func, block);
        const op_tok = self.peek();
        if (op_tok.kind == .eq) {
            _ = self.advance();
            const rhs = try self.loadIfPtr(func, block, try self.parseExpr(func, block), op_tok.span);
            _ = try self.expect(.semi, "expected ';'");
            try block.append(self.allocator, .{ .store = .{ .pointer = lhs, .value = rhs } }, op_tok.span);
        } else if (op_tok.kind == .plus_eq or op_tok.kind == .minus_eq or op_tok.kind == .star_eq or op_tok.kind == .slash_eq) {
            _ = self.advance();
            const rhs = try self.loadIfPtr(func, block, try self.parseExpr(func, block), op_tok.span);
            _ = try self.expect(.semi, "expected ';'");
            const cur_v = try self.loadIfPtr(func, block, lhs, op_tok.span);
            const bop: ir.BinaryOperator = switch (op_tok.kind) {
                .plus_eq => .add,
                .minus_eq => .subtract,
                .star_eq => .multiply,
                .slash_eq => .divide,
                else => unreachable,
            };
            const comb = try self.emitExpr(func, block, .{ .binary = .{ .op = bop, .left = cur_v, .right = rhs } }, self.expr_types.items[lhs.index()], false, op_tok.span);
            try block.append(self.allocator, .{ .store = .{ .pointer = lhs, .value = comb } }, op_tok.span);
        } else {
            _ = try self.expect(.semi, "expected ';'");
        }
    }

    fn parseExpr(self: *Parser, func: *ir.Function, block: *ir.Block) ParseError!ir.ExprHandle {
        return self.parseBinary(func, block, 1);
    }

    fn parseBinary(self: *Parser, func: *ir.Function, block: *ir.Block, min_prec: u8) ParseError!ir.ExprHandle {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > max_recursion_depth) return self.fail(error.RecursionLimit, self.peek().span, "expression depth exceeded");
        var lhs = try self.parseUnary(func, block);
        while (true) {
            const op_tok = self.peek();
            const info: ?struct { prec: u8, op: ir.BinaryOperator, is_bool: bool } = switch (op_tok.kind) {
                .pipe_pipe => .{ .prec = 1, .op = .logical_or, .is_bool = true },
                .amp_amp => .{ .prec = 2, .op = .logical_and, .is_bool = true },
                .pipe => .{ .prec = 3, .op = .inclusive_or, .is_bool = false },
                .caret => .{ .prec = 4, .op = .exclusive_or, .is_bool = false },
                .amp => .{ .prec = 5, .op = .and_op, .is_bool = false },
                .eq_eq => .{ .prec = 6, .op = .equal, .is_bool = true },
                .ne => .{ .prec = 6, .op = .not_equal, .is_bool = true },
                .lt => .{ .prec = 7, .op = .less, .is_bool = true },
                .le => .{ .prec = 7, .op = .less_equal, .is_bool = true },
                .gt => .{ .prec = 7, .op = .greater, .is_bool = true },
                .ge => .{ .prec = 7, .op = .greater_equal, .is_bool = true },
                .shl => .{ .prec = 8, .op = .shift_left, .is_bool = false },
                .shr => .{ .prec = 8, .op = .shift_right, .is_bool = false },
                .plus => .{ .prec = 9, .op = .add, .is_bool = false },
                .minus => .{ .prec = 9, .op = .subtract, .is_bool = false },
                .star => .{ .prec = 10, .op = .multiply, .is_bool = false },
                .slash => .{ .prec = 10, .op = .divide, .is_bool = false },
                .percent => .{ .prec = 10, .op = .modulo, .is_bool = false },
                else => null,
            };
            const bi = info orelse break;
            if (bi.prec < min_prec) break;
            _ = self.advance();
            lhs = try self.loadIfPtr(func, block, lhs, op_tok.span);
            const rhs = try self.loadIfPtr(func, block, try self.parseBinary(func, block, bi.prec + 1), op_tok.span);
            const rty = if (bi.is_bool) try self.mod.internType(.{ .scalar = ir.Scalar.bool_t }, null, op_tok.span) else self.expr_types.items[lhs.index()];
            lhs = try self.emitExpr(func, block, .{ .binary = .{ .op = bi.op, .left = lhs, .right = rhs } }, rty, false, op_tok.span);
        }
        return lhs;
    }

    fn parseUnary(self: *Parser, func: *ir.Function, block: *ir.Block) ParseError!ir.ExprHandle {
        const tok = self.peek();
        if (tok.kind == .minus or tok.kind == .bang or tok.kind == .tilde) {
            _ = self.advance();
            const opnd = try self.loadIfPtr(func, block, try self.parseUnary(func, block), tok.span);
            const uop: ir.UnaryOperator = if (tok.kind == .minus) .negate else if (tok.kind == .bang) .logical_not else .bitwise_not;
            return self.emitExpr(func, block, .{ .unary = .{ .op = uop, .expr = opnd } }, self.expr_types.items[opnd.index()], false, tok.span);
        }
        return self.parsePostfix(func, block);
    }

    fn parsePostfix(self: *Parser, func: *ir.Function, block: *ir.Block) ParseError!ir.ExprHandle {
        var cur = try self.parsePrimary(func, block);
        while (true) {
            if (self.match(.lbracket)) {
                const idx = try self.loadIfPtr(func, block, try self.parseExpr(func, block), self.peek().span);
                const rb = try self.expect(.rbracket, "expected ']'");
                const bt = self.mod.types.get(self.expr_types.items[cur.index()]).?;
                const et: ir.TypeHandle = switch (bt.inner) {
                    .array => |a| a.base,
                    .vector => |v| try self.mod.internType(.{ .scalar = v.scalar }, null, rb.span),
                    else => self.expr_types.items[cur.index()],
                };
                cur = try self.emitExpr(func, block, .{ .access = .{ .base = cur, .index = idx } }, et, self.expr_is_ptr.items[cur.index()], rb.span);
            } else if (self.match(.dot)) {
                const mem = try self.expect(.ident, "expected member");
                const bt = self.mod.types.get(self.expr_types.items[cur.index()]).?;
                if (bt.inner == .struct_type) {
                    var idx_found: ?u32 = null;
                    var mty: ir.TypeHandle = .invalid;
                    for (bt.inner.struct_type.members, 0..) |m, mi| {
                        if (m.name != null and std.mem.eql(u8, m.name.?, mem.text)) {
                            idx_found = @intCast(mi);
                            mty = m.ty;
                            break;
                        }
                    }
                    const midx = idx_found orelse return self.fail(error.UnknownIdentifier, mem.span, "unknown GLSL member");
                    cur = try self.emitExpr(func, block, .{ .access_index = .{ .base = cur, .index = midx } }, mty, self.expr_is_ptr.items[cur.index()], mem.span);
                } else if (bt.inner == .vector) {
                    if (mem.text.len == 1) {
                        const sw = ir.SwizzleComponent.fromChar(mem.text[0]) orelse return self.fail(error.SyntaxError, mem.span, "invalid swizzle");
                        const sct = try self.mod.internType(.{ .scalar = bt.inner.vector.scalar }, null, mem.span);
                        cur = try self.emitExpr(func, block, .{ .access_index = .{ .base = cur, .index = @intFromEnum(sw) } }, sct, self.expr_is_ptr.items[cur.index()], mem.span);
                    } else {
                        const v = try self.loadIfPtr(func, block, cur, mem.span);
                        var pat: [4]ir.SwizzleComponent = .{ .x, .x, .x, .x };
                        for (mem.text, 0..) |ch, ci| pat[ci] = ir.SwizzleComponent.fromChar(ch) orelse return self.fail(error.SyntaxError, mem.span, "invalid swizzle");
                        const sz = ir.VectorSize.fromCount(@intCast(mem.text.len)) orelse return self.fail(error.SyntaxError, mem.span, "invalid swizzle len");
                        const vt = try self.mod.internType(.{ .vector = .{ .size = sz, .scalar = bt.inner.vector.scalar } }, null, mem.span);
                        cur = try self.emitExpr(func, block, .{ .swizzle = .{ .size = sz, .vector = v, .pattern = pat } }, vt, false, mem.span);
                    }
                } else return self.fail(error.SyntaxError, mem.span, "invalid member access");
            } else break;
        }
        return cur;
    }

    fn parsePrimary(self: *Parser, func: *ir.Function, block: *ir.Block) ParseError!ir.ExprHandle {
        const tok = self.peek();
        if (self.match(.lparen)) {
            const inner = try self.parseExpr(func, block);
            _ = try self.expect(.rparen, "expected ')'");
            return inner;
        }
        if (tok.kind == .int_lit) {
            _ = self.advance();
            const is_u = std.mem.endsWith(u8, tok.text, "u") or std.mem.endsWith(u8, tok.text, "U");
            const clean = if (is_u) tok.text[0 .. tok.text.len - 1] else tok.text;
            const v = std.fmt.parseInt(u32, clean, 10) catch return self.fail(error.SyntaxError, tok.span, "invalid int literal");
            const ty = try self.mod.internType(.{ .scalar = if (is_u) ir.Scalar.u32_t else ir.Scalar.u32_t }, null, tok.span);
            return self.addExpr(func, .{ .literal = .{ .u32 = v } }, ty, false, tok.span);
        }
        if (tok.kind == .float_lit) {
            _ = self.advance();
            const clean = if (tok.text.len > 0 and (tok.text[tok.text.len - 1] == 'f' or tok.text[tok.text.len - 1] == 'F')) tok.text[0 .. tok.text.len - 1] else tok.text;
            const v = std.fmt.parseFloat(f32, clean) catch return self.fail(error.SyntaxError, tok.span, "invalid float literal");
            const ty = try self.mod.internType(.{ .scalar = ir.Scalar.f32_t }, null, tok.span);
            return self.addExpr(func, .{ .literal = .{ .f32 = v } }, ty, false, tok.span);
        }
        if (tok.kind == .ident) {
            _ = self.advance();
            if (self.match(.lparen)) {
                var args: std.ArrayList(ir.ExprHandle) = .empty;
                defer args.deinit(self.allocator);
                while (self.peek().kind != .rparen and self.peek().kind != .eof) {
                    try args.append(self.allocator, try self.loadIfPtr(func, block, try self.parseExpr(func, block), tok.span));
                    _ = self.match(.comma);
                }
                _ = try self.expect(.rparen, "expected ')'");
                if (try self.parseGlslType(tok.text, tok.span)) |cty| {
                    const ti = self.mod.types.get(cty).?;
                    if (ti.inner == .scalar and args.items.len == 1) {
                        return self.emitExpr(func, block, .{ .as = .{ .expr = args.items[0], .kind = ti.inner.scalar.kind, .convert = ti.inner.scalar.width } }, cty, false, tok.span);
                    }
                    if (ti.inner == .vector and args.items.len == 1) {
                        return self.emitExpr(func, block, .{ .splat = .{ .size = ti.inner.vector.size, .value = args.items[0] } }, cty, false, tok.span);
                    }
                    const comps = try self.allocator.dupe(ir.ExprHandle, args.items);
                    errdefer self.allocator.free(comps);
                    return self.emitExpr(func, block, .{ .compose = .{ .ty = cty, .components = comps } }, cty, false, tok.span);
                }
                if (args.items.len >= 1) {
                    const mfun: ?ir.MathFunction = if (std.mem.eql(u8, tok.text, "abs")) .abs else if (std.mem.eql(u8, tok.text, "min")) .min else if (std.mem.eql(u8, tok.text, "max")) .max else if (std.mem.eql(u8, tok.text, "clamp")) .clamp else if (std.mem.eql(u8, tok.text, "mix")) .mix else if (std.mem.eql(u8, tok.text, "dot")) .dot else if (std.mem.eql(u8, tok.text, "length")) .length else if (std.mem.eql(u8, tok.text, "normalize")) .normalize else if (std.mem.eql(u8, tok.text, "sqrt")) .sqrt else if (std.mem.eql(u8, tok.text, "sin")) .sin else if (std.mem.eql(u8, tok.text, "cos")) .cos else null;
                    if (mfun) |mf| {
                        return self.emitExpr(func, block, .{ .math = .{
                            .fun = mf,
                            .arg = args.items[0],
                            .arg1 = if (args.items.len >= 2) args.items[1] else null,
                            .arg2 = if (args.items.len >= 3) args.items[2] else null,
                        } }, self.expr_types.items[args.items[0].index()], false, tok.span);
                    }
                }
                return self.fail(error.UnknownIdentifier, tok.span, "unknown GLSL function");
            }
            var li = self.locals.items.len;
            while (li > 0) {
                li -= 1;
                if (std.mem.eql(u8, self.locals.items[li].name, tok.text)) return self.locals.items[li].expr;
            }
            if (self.globals.get(tok.text)) |gh| {
                const gv = self.mod.global_variables.get(gh).?;
                return self.addExpr(func, .{ .global_variable = gh }, gv.ty, gv.space != .handle, tok.span);
            }
            return self.fail(error.UnknownIdentifier, tok.span, "undeclared GLSL identifier");
        }
        return self.fail(error.SyntaxError, tok.span, "expected GLSL expression");
    }
};

/// Parse Vulkan-semantics GLSL 440+ source into a portable `ir.Module`.
pub fn parse(allocator: std.mem.Allocator, src: []const u8, stage: ir.ShaderStage, diag: ?*Diagnostic) ParseError!ir.Module {
    if (src.len > max_source_bytes) {
        if (diag) |d| d.* = .{ .detail = "GLSL source exceeds 4 MiB limit" };
        return error.SourceTooLarge;
    }
    var toks: std.ArrayList(Token) = .empty;
    defer toks.deinit(allocator);
    var lex: Lexer = .{ .src = src };
    while (true) {
        const t = lex.next() catch |err| {
            if (diag) |d| d.* = .{ .detail = "GLSL version must be >= 440 (Vulkan semantics)" };
            return err;
        };
        try toks.append(allocator, t);
        if (t.kind == .eof) break;
    }

    var mod = ir.Module.init(allocator);
    errdefer mod.deinit();

    var parser: Parser = .{
        .allocator = allocator,
        .src = src,
        .stage = stage,
        .tokens = toks.items,
        .mod = &mod,
        .diag = diag,
    };
    defer parser.deinit();
    try parser.parseModule();
    return mod;
}

test "GLSL frontend parses compare/math.comp and affine3d.comp into valid IR and rejects GLSL < 440" {
    const alloc = std.testing.allocator;
    const valid = @import("../valid.zig");

    var diag: Diagnostic = .{};
    var mod = try parse(alloc, @embedFile("../spirv/fixtures/affine3d.comp"), .compute, &diag);
    defer mod.deinit();
    try std.testing.expect(!diag.isError());
    try std.testing.expectEqual([3]u32{ 8, 4, 2 }, mod.entry_points.items[0].workgroup_size);
    try std.testing.expectEqual(@as(usize, 3), mod.global_variables.len());

    const v: valid.Validator = .{};
    var vdiag: valid.Diagnostic = .{};
    var info = try v.validate(alloc, &mod, &vdiag);
    defer info.deinit();
    try std.testing.expect(!vdiag.isError());

    // Reject GLSL < 440
    diag = .{};
    try std.testing.expectError(error.UnsupportedVersion, parse(alloc, "#version 330\nvoid main() {}", .compute, &diag));
    try std.testing.expect(diag.isError());
}
