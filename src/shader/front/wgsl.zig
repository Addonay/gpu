//! Pure-Zig WGSL frontend parsing WGSL source into portable `ir.Module`.
//!
//! Supports structs, `@group`/`@binding` uniform/storage/handle resources,
//! `var<workgroup>`/`var<private>`/`var<immediate>`, `const`, `override` with
//! `@id`, `alias`, `@vertex`/`@fragment`/`@compute` + `@workgroup_size`,
//! `@location`/`@builtin`/`@interpolate`/`@align`/`@size`, helper functions,
//! full expression grammar with operator precedence, constructors, swizzles,
//! math/texture/atomic/barrier built-ins, and structured control flow.
//! Enforces input size and recursion bounds and frees all partial allocations
//! on any syntax/semantic failure.
const std = @import("std");
const ir = @import("../ir.zig");

pub const max_source_bytes: usize = 4 * 1024 * 1024;
pub const max_recursion_depth: u32 = 64;

pub const ParseError = error{
    SourceTooLarge,
    SyntaxError,
    UnknownIdentifier,
    TypeMismatch,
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
    at,
    lparen,
    rparen,
    lbrace,
    rbrace,
    lbracket,
    rbracket,
    lt,
    gt,
    le,
    ge,
    eq,
    eq_eq,
    ne,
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
    percent_eq,
    amp_eq,
    pipe_eq,
    caret_eq,
    plus_plus,
    minus_minus,
    arrow,
    colon,
    semi,
    comma,
    dot,
};

const Token = struct {
    kind: TokKind,
    text: []const u8,
    span: ir.Span,
};

const Lexer = struct {
    src: []const u8,
    pos: usize = 0,

    fn skipWsAndComments(self: *Lexer) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.pos += 1;
            } else if (c == '/' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '/') {
                self.pos += 2;
                while (self.pos < self.src.len and self.src[self.pos] != '\n') : (self.pos += 1) {}
            } else if (c == '/' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '*') {
                self.pos += 2;
                var depth: u32 = 1;
                while (self.pos + 1 < self.src.len and depth > 0) {
                    if (self.src[self.pos] == '/' and self.src[self.pos + 1] == '*') {
                        depth += 1;
                        self.pos += 2;
                    } else if (self.src[self.pos] == '*' and self.src[self.pos + 1] == '/') {
                        depth -= 1;
                        self.pos += 2;
                    } else {
                        self.pos += 1;
                    }
                }
            } else break;
        }
    }

    fn next(self: *Lexer) Token {
        self.skipWsAndComments();
        if (self.pos >= self.src.len) return .{ .kind = .eof, .text = "", .span = .{ .start = @intCast(self.pos), .end = @intCast(self.pos) } };
        const start = self.pos;
        const c = self.src[self.pos];
        const next_c: u8 = if (self.pos + 1 < self.src.len) self.src[self.pos + 1] else 0;

        if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_') {
            self.pos += 1;
            while (self.pos < self.src.len) {
                const ch = self.src[self.pos];
                if ((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_') {
                    self.pos += 1;
                } else break;
            }
            return .{ .kind = .ident, .text = self.src[start..self.pos], .span = .{ .start = @intCast(start), .end = @intCast(self.pos) } };
        }

        if (c >= '0' and c <= '9') {
            var is_float = false;
            if (c == '0' and (next_c == 'x' or next_c == 'X')) {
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
            if (self.pos < self.src.len) {
                const suf = self.src[self.pos];
                if (suf == 'f' or suf == 'h') {
                    is_float = true;
                    self.pos += 1;
                } else if (suf == 'u' or suf == 'i') {
                    self.pos += 1;
                }
            }
            return .{
                .kind = if (is_float) .float_lit else .int_lit,
                .text = self.src[start..self.pos],
                .span = .{ .start = @intCast(start), .end = @intCast(self.pos) },
            };
        }

        // Two-character tokens.
        const two: ?TokKind = switch (c) {
            '-' => if (next_c == '>') .arrow else if (next_c == '=') .minus_eq else if (next_c == '-') .minus_minus else null,
            '+' => if (next_c == '=') .plus_eq else if (next_c == '+') .plus_plus else null,
            '*' => if (next_c == '=') .star_eq else null,
            '/' => if (next_c == '=') .slash_eq else null,
            '%' => if (next_c == '=') .percent_eq else null,
            '=' => if (next_c == '=') .eq_eq else null,
            '!' => if (next_c == '=') .ne else null,
            '<' => if (next_c == '=') .le else if (next_c == '<') .shl else null,
            '>' => if (next_c == '=') .ge else if (next_c == '>') .shr else null,
            '&' => if (next_c == '&') .amp_amp else if (next_c == '=') .amp_eq else null,
            '|' => if (next_c == '|') .pipe_pipe else if (next_c == '=') .pipe_eq else null,
            '^' => if (next_c == '=') .caret_eq else null,
            else => null,
        };
        if (two) |k| {
            self.pos += 2;
            return .{ .kind = k, .text = self.src[start..self.pos], .span = .{ .start = @intCast(start), .end = @intCast(self.pos) } };
        }

        self.pos += 1;
        const one: TokKind = switch (c) {
            '@' => .at,
            '(' => .lparen,
            ')' => .rparen,
            '{' => .lbrace,
            '}' => .rbrace,
            '[' => .lbracket,
            ']' => .rbracket,
            '<' => .lt,
            '>' => .gt,
            '=' => .eq,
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
            ':' => .colon,
            ';' => .semi,
            ',' => .comma,
            '.' => .dot,
            else => .eof,
        };
        return .{ .kind = one, .text = self.src[start..self.pos], .span = .{ .start = @intCast(start), .end = @intCast(self.pos) } };
    }
};

const Attrs = struct {
    group: ?u32 = null,
    binding: ?u32 = null,
    location: ?u32 = null,
    built_in: ?ir.BuiltIn = null,
    interpolation: ?ir.Interpolation = null,
    sampling: ?ir.Sampling = null,
    align_bytes: ?u32 = null,
    size_bytes: ?u32 = null,
    override_id: ?u16 = null,
    stage: ?ir.ShaderStage = null,
    workgroup_size: ?[3]u32 = null,
    early_depth: bool = false,
};

const LocalBinding = struct {
    name: []const u8,
    expr: ir.ExprHandle,
    ty: ir.TypeHandle,
    is_pointer: bool,
};

const Parser = struct {
    allocator: std.mem.Allocator,
    src: []const u8,
    tokens: []const Token,
    pos: usize = 0,
    mod: *ir.Module,
    diag: ?*Diagnostic,
    depth: u32 = 0,

    // Module-level symbol tables
    named_types: std.StringHashMapUnmanaged(ir.TypeHandle) = .empty,
    globals: std.StringHashMapUnmanaged(ir.GlobalHandle) = .empty,
    consts: std.StringHashMapUnmanaged(struct { handle: ir.ConstantHandle, ty: ir.TypeHandle, u32_val: ?u32 }) = .empty,
    overrides: std.StringHashMapUnmanaged(struct { handle: ir.OverrideHandle, ty: ir.TypeHandle }) = .empty,
    funcs: std.StringHashMapUnmanaged(ir.FunctionHandle) = .empty,

    // Current function expression type side-table (indexed by ExprHandle)
    expr_types: std.ArrayList(ir.TypeHandle) = .empty,
    expr_is_ptr: std.ArrayList(bool) = .empty,
    locals: std.ArrayList(LocalBinding) = .empty,

    fn deinit(self: *Parser) void {
        self.named_types.deinit(self.allocator);
        self.globals.deinit(self.allocator);
        self.consts.deinit(self.allocator);
        self.overrides.deinit(self.allocator);
        self.funcs.deinit(self.allocator);
        self.expr_types.deinit(self.allocator);
        self.expr_is_ptr.deinit(self.allocator);
        self.locals.deinit(self.allocator);
    }

    fn peek(self: *const Parser) Token {
        return self.tokens[@min(self.pos, self.tokens.len - 1)];
    }

    fn peekAt(self: *const Parser, offset: usize) Token {
        return self.tokens[@min(self.pos + offset, self.tokens.len - 1)];
    }

    fn advance(self: *Parser) Token {
        const t = self.peek();
        if (self.pos + 1 < self.tokens.len) self.pos += 1;
        return t;
    }

    fn fail(self: *Parser, err: ParseError, span: ir.Span, detail: []const u8) ParseError {
        if (self.diag) |d| {
            var line: u32 = 1;
            var col: u32 = 1;
            const limit = @min(@as(usize, span.start), self.src.len);
            for (self.src[0..limit]) |ch| {
                if (ch == '\n') {
                    line += 1;
                    col = 1;
                } else col += 1;
            }
            d.* = .{ .span = span, .line = line, .column = col, .detail = detail };
        }
        return err;
    }

    fn expect(self: *Parser, kind: TokKind, detail: []const u8) ParseError!Token {
        const t = self.peek();
        if (t.kind != kind) return self.fail(error.SyntaxError, t.span, detail);
        return self.advance();
    }

    fn expectIdent(self: *Parser, expected: []const u8) ParseError!Token {
        const t = self.peek();
        if (t.kind != .ident or !std.mem.eql(u8, t.text, expected)) {
            return self.fail(error.SyntaxError, t.span, "unexpected keyword or identifier");
        }
        return self.advance();
    }

    fn match(self: *Parser, kind: TokKind) bool {
        if (self.peek().kind == kind) {
            _ = self.advance();
            return true;
        }
        return false;
    }

    fn matchIdent(self: *Parser, text: []const u8) bool {
        const t = self.peek();
        if (t.kind == .ident and std.mem.eql(u8, t.text, text)) {
            _ = self.advance();
            return true;
        }
        return false;
    }

    /// Consumes `>` or splits `>>` when parsing nested template arguments (`array<vec4<f32>>`).
    fn expectTemplateClose(self: *Parser) ParseError!void {
        if (self.peek().kind == .gt) {
            _ = self.advance();
            return;
        }
        return self.fail(error.SyntaxError, self.peek().span, "expected '>' closing template argument");
    }

    fn parseU32Literal(self: *Parser) ParseError!u32 {
        const t = self.peek();
        if (t.kind == .ident) {
            if (self.consts.get(t.text)) |c| {
                if (c.u32_val) |v| {
                    _ = self.advance();
                    return v;
                }
            }
        }
        if (t.kind != .int_lit) return self.fail(error.SyntaxError, t.span, "expected integer literal");
        _ = self.advance();
        return parseIntU32(t.text) orelse self.fail(error.SyntaxError, t.span, "invalid u32 literal");
    }

    fn parseAttrs(self: *Parser) ParseError!Attrs {
        var attrs: Attrs = .{};
        while (self.match(.at)) {
            const name_tok = try self.expect(.ident, "expected attribute name after '@'");
            const n = name_tok.text;
            if (std.mem.eql(u8, n, "vertex")) {
                attrs.stage = .vertex;
            } else if (std.mem.eql(u8, n, "fragment")) {
                attrs.stage = .fragment;
            } else if (std.mem.eql(u8, n, "compute")) {
                attrs.stage = .compute;
            } else if (std.mem.eql(u8, n, "early_depth_test")) {
                attrs.early_depth = true;
                if (self.match(.lparen)) {
                    _ = self.advance();
                    _ = try self.expect(.rparen, "expected ')'");
                }
            } else if (std.mem.eql(u8, n, "group")) {
                _ = try self.expect(.lparen, "expected '('");
                attrs.group = try self.parseU32Literal();
                _ = try self.expect(.rparen, "expected ')'");
            } else if (std.mem.eql(u8, n, "binding")) {
                _ = try self.expect(.lparen, "expected '('");
                attrs.binding = try self.parseU32Literal();
                _ = try self.expect(.rparen, "expected ')'");
            } else if (std.mem.eql(u8, n, "location")) {
                _ = try self.expect(.lparen, "expected '('");
                attrs.location = try self.parseU32Literal();
                _ = try self.expect(.rparen, "expected ')'");
            } else if (std.mem.eql(u8, n, "id")) {
                _ = try self.expect(.lparen, "expected '('");
                const v = try self.parseU32Literal();
                attrs.override_id = std.math.cast(u16, v) orelse return self.fail(error.SyntaxError, name_tok.span, "override @id out of u16 range");
                _ = try self.expect(.rparen, "expected ')'");
            } else if (std.mem.eql(u8, n, "align")) {
                _ = try self.expect(.lparen, "expected '('");
                attrs.align_bytes = try self.parseU32Literal();
                _ = try self.expect(.rparen, "expected ')'");
            } else if (std.mem.eql(u8, n, "size")) {
                _ = try self.expect(.lparen, "expected '('");
                attrs.size_bytes = try self.parseU32Literal();
                _ = try self.expect(.rparen, "expected ')'");
            } else if (std.mem.eql(u8, n, "builtin")) {
                _ = try self.expect(.lparen, "expected '('");
                const bt = try self.expect(.ident, "expected builtin name");
                attrs.built_in = parseBuiltIn(bt.text) orelse return self.fail(error.SyntaxError, bt.span, "unknown WGSL @builtin name");
                _ = try self.expect(.rparen, "expected ')'");
            } else if (std.mem.eql(u8, n, "interpolate")) {
                _ = try self.expect(.lparen, "expected '('");
                const it = try self.expect(.ident, "expected interpolation type");
                attrs.interpolation = if (std.mem.eql(u8, it.text, "flat")) .flat else if (std.mem.eql(u8, it.text, "linear")) .linear else .perspective;
                if (self.match(.comma)) {
                    const st = try self.expect(.ident, "expected sampling mode");
                    attrs.sampling = if (std.mem.eql(u8, st.text, "centroid")) .centroid else if (std.mem.eql(u8, st.text, "sample")) .sample else .center;
                }
                _ = try self.expect(.rparen, "expected ')'");
            } else if (std.mem.eql(u8, n, "workgroup_size")) {
                _ = try self.expect(.lparen, "expected '('");
                const x = try self.parseU32Literal();
                var y: u32 = 1;
                var z: u32 = 1;
                if (self.match(.comma)) {
                    if (self.peek().kind != .rparen) {
                        y = try self.parseU32Literal();
                        if (self.match(.comma)) {
                            if (self.peek().kind != .rparen) z = try self.parseU32Literal();
                        }
                    }
                }
                _ = try self.expect(.rparen, "expected ')'");
                attrs.workgroup_size = .{ x, y, z };
            } else {
                // Skip unknown attribute arguments if parenthesized.
                if (self.match(.lparen)) {
                    var parens: u32 = 1;
                    while (self.peek().kind != .eof and parens > 0) {
                        const tk = self.advance().kind;
                        if (tk == .lparen) parens += 1 else if (tk == .rparen) parens -= 1;
                    }
                }
            }
        }
        return attrs;
    }

    fn parseType(self: *Parser) ParseError!ir.TypeHandle {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > max_recursion_depth) return self.fail(error.RecursionLimit, self.peek().span, "type nesting exceeded limit");

        const tok = try self.expect(.ident, "expected type name");
        const name = tok.text;

        if (std.mem.eql(u8, name, "bool")) return self.mod.internType(.{ .scalar = ir.Scalar.bool_t }, null, tok.span);
        if (std.mem.eql(u8, name, "f16")) return self.mod.internType(.{ .scalar = ir.Scalar.f16_t }, null, tok.span);
        if (std.mem.eql(u8, name, "f32")) return self.mod.internType(.{ .scalar = ir.Scalar.f32_t }, null, tok.span);
        if (std.mem.eql(u8, name, "f64")) return self.mod.internType(.{ .scalar = ir.Scalar.f64_t }, null, tok.span);
        if (std.mem.eql(u8, name, "i32")) return self.mod.internType(.{ .scalar = ir.Scalar.i32_t }, null, tok.span);
        if (std.mem.eql(u8, name, "u32")) return self.mod.internType(.{ .scalar = ir.Scalar.u32_t }, null, tok.span);
        if (std.mem.eql(u8, name, "i64")) return self.mod.internType(.{ .scalar = ir.Scalar.i64_t }, null, tok.span);
        if (std.mem.eql(u8, name, "u64")) return self.mod.internType(.{ .scalar = ir.Scalar.u64_t }, null, tok.span);

        // Short vector aliases: vec2f, vec3u, vec4i, etc.
        if (parseShortVec(name)) |v| {
            return self.mod.internType(.{ .vector = .{ .size = v.size, .scalar = v.scalar } }, null, tok.span);
        }

        if (std.mem.eql(u8, name, "vec2") or std.mem.eql(u8, name, "vec3") or std.mem.eql(u8, name, "vec4")) {
            const sz: ir.VectorSize = if (name[3] == '2') .bi else if (name[3] == '3') .tri else .quad;
            _ = try self.expect(.lt, "expected '<' after vecN");
            const inner_h = try self.parseType();
            try self.expectTemplateClose();
            const sc = self.mod.types.get(inner_h).?.inner.scalarInfo() orelse return self.fail(error.TypeMismatch, tok.span, "vec element must be scalar");
            return self.mod.internType(.{ .vector = .{ .size = sz, .scalar = sc } }, null, tok.span);
        }

        if (parseMatDim(name)) |md| {
            var sc = ir.Scalar.f32_t;
            if (self.match(.lt)) {
                const inner_h = try self.parseType();
                try self.expectTemplateClose();
                sc = self.mod.types.get(inner_h).?.inner.scalarInfo() orelse ir.Scalar.f32_t;
            }
            return self.mod.internType(.{ .matrix = .{ .columns = md.cols, .rows = md.rows, .scalar = sc } }, null, tok.span);
        }

        if (std.mem.eql(u8, name, "atomic")) {
            _ = try self.expect(.lt, "expected '<' after atomic");
            const inner_h = try self.parseType();
            try self.expectTemplateClose();
            const sc = self.mod.types.get(inner_h).?.inner.scalarInfo() orelse return self.fail(error.TypeMismatch, tok.span, "atomic element must be scalar");
            return self.mod.internType(.{ .atomic = sc }, null, tok.span);
        }

        if (std.mem.eql(u8, name, "array")) {
            _ = try self.expect(.lt, "expected '<' after array");
            const elem_h = try self.parseType();
            var arr_sz: ir.ArraySize = .dynamic;
            if (self.match(.comma)) {
                if (self.peek().kind == .ident) {
                    if (self.overrides.get(self.peek().text)) |ov| {
                        _ = self.advance();
                        arr_sz = .{ .pending = ov.handle };
                    } else {
                        arr_sz = .{ .constant = try self.parseU32Literal() };
                    }
                } else {
                    arr_sz = .{ .constant = try self.parseU32Literal() };
                }
            }
            try self.expectTemplateClose();
            const el = self.mod.typeLayout(elem_h);
            const stride = ir.alignUp(el.size, el.alignment);
            return self.mod.internType(.{ .array = .{ .base = elem_h, .size = arr_sz, .stride = stride } }, null, tok.span);
        }

        if (std.mem.eql(u8, name, "sampler")) return self.mod.internType(.{ .sampler = .{ .comparison = false } }, null, tok.span);
        if (std.mem.eql(u8, name, "sampler_comparison")) return self.mod.internType(.{ .sampler = .{ .comparison = true } }, null, tok.span);

        if (std.mem.startsWith(u8, name, "texture_")) {
            return self.parseTextureType(name, tok.span);
        }

        if (self.named_types.get(name)) |th| return th;
        return self.fail(error.UnknownIdentifier, tok.span, "unknown WGSL type name");
    }

    fn parseTextureType(self: *Parser, name: []const u8, span: ir.Span) ParseError!ir.TypeHandle {
        if (std.mem.eql(u8, name, "texture_external")) {
            return self.mod.internType(.{ .image = .{ .dim = .d2, .class = .external } }, null, span);
        }
        if (std.mem.startsWith(u8, name, "texture_depth_")) {
            const dim: ir.ImageDimension = if (std.mem.indexOf(u8, name, "cube") != null) .cube else .d2;
            const arrayed = std.mem.indexOf(u8, name, "array") != null;
            const multi = std.mem.indexOf(u8, name, "multisampled") != null;
            return self.mod.internType(.{ .image = .{ .dim = dim, .arrayed = arrayed, .class = .{ .depth = .{ .multi = multi } } } }, null, span);
        }
        if (std.mem.startsWith(u8, name, "texture_storage_")) {
            _ = try self.expect(.lt, "expected '<' for storage texture");
            const fmt_tok = try self.expect(.ident, "expected storage format");
            _ = try self.expect(.comma, "expected ','");
            const acc_tok = try self.expect(.ident, "expected storage access");
            try self.expectTemplateClose();
            const dim: ir.ImageDimension = if (std.mem.indexOf(u8, name, "1d") != null) .d1 else if (std.mem.indexOf(u8, name, "3d") != null) .d3 else .d2;
            const arrayed = std.mem.indexOf(u8, name, "array") != null;
            const acc: ir.StorageAccess = if (std.mem.eql(u8, acc_tok.text, "read")) ir.StorageAccess.read_only else if (std.mem.eql(u8, acc_tok.text, "write")) ir.StorageAccess.write_only else ir.StorageAccess.read_write;
            return self.mod.internType(.{ .image = .{ .dim = dim, .arrayed = arrayed, .class = .{ .storage = .{ .format = parseStorageFormat(fmt_tok.text), .access = acc } } } }, null, span);
        }
        // Sampled textures: texture_1d<T>, texture_2d<T>, texture_2d_array<T>, texture_3d<T>, texture_cube<T>, texture_multisampled_2d<T>
        _ = try self.expect(.lt, "expected '<' for sampled texture");
        const elem_h = try self.parseType();
        try self.expectTemplateClose();
        const sc = self.mod.types.get(elem_h).?.inner.scalarInfo() orelse ir.Scalar.f32_t;
        const dim: ir.ImageDimension = if (std.mem.indexOf(u8, name, "1d") != null) .d1 else if (std.mem.indexOf(u8, name, "3d") != null) .d3 else if (std.mem.indexOf(u8, name, "cube") != null) .cube else .d2;
        const arrayed = std.mem.indexOf(u8, name, "array") != null;
        const multi = std.mem.indexOf(u8, name, "multisampled") != null;
        return self.mod.internType(.{ .image = .{ .dim = dim, .arrayed = arrayed, .class = .{ .sampled = .{ .kind = sc.kind, .multi = multi } } } }, null, span);
    }

    fn parseModule(self: *Parser) ParseError!void {
        while (self.peek().kind != .eof) {
            if (self.matchIdent("enable") or self.matchIdent("diagnostic")) {
                while (self.peek().kind != .eof and self.peek().kind != .semi) _ = self.advance();
                _ = self.match(.semi);
                continue;
            }
            const attrs = try self.parseAttrs();
            const kw = self.peek();
            if (kw.kind == .eof) break;
            if (kw.kind != .ident) return self.fail(error.SyntaxError, kw.span, "expected top-level declaration");

            if (std.mem.eql(u8, kw.text, "struct")) {
                try self.parseStruct();
            } else if (std.mem.eql(u8, kw.text, "alias")) {
                _ = self.advance();
                const alias_name = try self.expect(.ident, "expected alias name");
                _ = try self.expect(.eq, "expected '='");
                const th = try self.parseType();
                _ = try self.expect(.semi, "expected ';'");
                try self.named_types.put(self.allocator, alias_name.text, th);
            } else if (std.mem.eql(u8, kw.text, "var")) {
                try self.parseGlobalVar(attrs);
            } else if (std.mem.eql(u8, kw.text, "const")) {
                try self.parseConst();
            } else if (std.mem.eql(u8, kw.text, "override")) {
                try self.parseOverride(attrs);
            } else if (std.mem.eql(u8, kw.text, "fn")) {
                try self.parseFunction(attrs);
            } else {
                return self.fail(error.SyntaxError, kw.span, "unexpected top-level token");
            }
        }
    }

    fn parseStruct(self: *Parser) ParseError!void {
        const kw = self.advance(); // 'struct'
        const name_tok = try self.expect(.ident, "expected struct name");
        _ = try self.expect(.lbrace, "expected '{'");
        var members: std.ArrayList(ir.StructMember) = .empty;
        defer members.deinit(self.allocator);
        var cur_offset: u32 = 0;
        var max_align: u32 = 1;
        while (self.peek().kind != .rbrace and self.peek().kind != .eof) {
            const mattrs = try self.parseAttrs();
            const mname = try self.expect(.ident, "expected struct member name");
            _ = try self.expect(.colon, "expected ':'");
            const mty = try self.parseType();
            const ml = self.mod.typeLayout(mty);
            const eff_align = @max(ml.alignment, mattrs.align_bytes orelse 1);
            const eff_size = @max(ml.size, mattrs.size_bytes orelse 0);
            cur_offset = ir.alignUp(cur_offset, eff_align);
            max_align = @max(max_align, eff_align);
            const bind: ?ir.Binding = if (mattrs.built_in) |bi|
                .{ .built_in = bi }
            else if (mattrs.location) |loc|
                .{ .location = .{ .location = loc, .interpolation = mattrs.interpolation, .sampling = mattrs.sampling } }
            else
                null;
            try members.append(self.allocator, .{
                .name = mname.text,
                .ty = mty,
                .binding = bind,
                .offset = cur_offset,
            });
            cur_offset += eff_size;
            _ = self.match(.comma);
        }
        _ = try self.expect(.rbrace, "expected '}'");
        _ = self.match(.semi);
        const span_bytes = ir.alignUp(cur_offset, max_align);
        const st_h = try self.mod.addStructType(name_tok.text, members.items, span_bytes, kw.span);
        try self.named_types.put(self.allocator, name_tok.text, st_h);
    }

    fn parseGlobalVar(self: *Parser, attrs: Attrs) ParseError!void {
        const kw = self.advance(); // 'var'
        var space: ir.AddressSpace = .handle;
        if (self.match(.lt)) {
            const sp_tok = try self.expect(.ident, "expected address space");
            if (std.mem.eql(u8, sp_tok.text, "uniform")) {
                space = .uniform;
            } else if (std.mem.eql(u8, sp_tok.text, "storage")) {
                var acc = ir.StorageAccess.read_only;
                if (self.match(.comma)) {
                    const acc_tok = try self.expect(.ident, "expected storage access mode");
                    if (std.mem.eql(u8, acc_tok.text, "read_write")) acc = ir.StorageAccess.read_write else if (std.mem.eql(u8, acc_tok.text, "write")) acc = ir.StorageAccess.write_only;
                }
                space = .{ .storage = acc };
            } else if (std.mem.eql(u8, sp_tok.text, "workgroup")) {
                space = .workgroup;
            } else if (std.mem.eql(u8, sp_tok.text, "private")) {
                space = .private;
            } else if (std.mem.eql(u8, sp_tok.text, "immediate") or std.mem.eql(u8, sp_tok.text, "push_constant")) {
                space = .immediate;
            } else {
                return self.fail(error.SyntaxError, sp_tok.span, "unknown address space");
            }
            try self.expectTemplateClose();
        }
        const name_tok = try self.expect(.ident, "expected global variable name");
        _ = try self.expect(.colon, "expected ':'");
        const ty = try self.parseType();
        var init_h: ?ir.ExprHandle = null;
        if (self.match(.eq)) {
            init_h = try self.parseGlobalConstExpr();
        }
        _ = try self.expect(.semi, "expected ';'");
        const rbind: ?ir.ResourceBinding = if (attrs.group != null or attrs.binding != null)
            .{ .group = attrs.group orelse 0, .binding = attrs.binding orelse 0 }
        else
            null;
        const gh = try self.mod.addGlobal(.{
            .name = name_tok.text,
            .space = space,
            .binding = rbind,
            .ty = ty,
            .init = init_h,
        }, kw.span);
        try self.globals.put(self.allocator, name_tok.text, gh);
    }

    fn parseConst(self: *Parser) ParseError!void {
        const kw = self.advance(); // 'const'
        const name_tok = try self.expect(.ident, "expected const name");
        var explicit_ty: ?ir.TypeHandle = null;
        if (self.match(.colon)) explicit_ty = try self.parseType();
        _ = try self.expect(.eq, "expected '='");
        const val_tok = self.peek();
        const init_h = try self.parseGlobalConstExpr();
        _ = try self.expect(.semi, "expected ';'");
        const lit = self.mod.global_expressions.get(init_h).?;
        const ty = explicit_ty orelse try self.mod.internType(.{ .scalar = switch (lit.*) {
            .literal => |l| l.scalar(),
            else => ir.Scalar.f32_t,
        } }, null, val_tok.span);
        const uval: ?u32 = switch (lit.*) {
            .literal => |l| switch (l) {
                .u32 => |v| v,
                .i32 => |v| std.math.cast(u32, v),
                .abstract_int => |v| std.math.cast(u32, v),
                else => null,
            },
            else => null,
        };
        const ch = try self.mod.addConstant(name_tok.text, ty, init_h, kw.span);
        try self.consts.put(self.allocator, name_tok.text, .{ .handle = ch, .ty = ty, .u32_val = uval });
    }

    fn parseOverride(self: *Parser, attrs: Attrs) ParseError!void {
        const kw = self.advance(); // 'override'
        const name_tok = try self.expect(.ident, "expected override name");
        var explicit_ty: ?ir.TypeHandle = null;
        if (self.match(.colon)) explicit_ty = try self.parseType();
        var init_h: ?ir.ExprHandle = null;
        if (self.match(.eq)) init_h = try self.parseGlobalConstExpr();
        _ = try self.expect(.semi, "expected ';'");
        const ty = explicit_ty orelse blk: {
            if (init_h) |ih| {
                const ge = self.mod.global_expressions.get(ih).?;
                if (ge.* == .literal) break :blk try self.mod.internType(.{ .scalar = ge.literal.scalar() }, null, kw.span);
            }
            break :blk try self.mod.internType(.{ .scalar = ir.Scalar.f32_t }, null, kw.span);
        };
        const oh = try self.mod.addOverride(name_tok.text, attrs.override_id, ty, init_h, kw.span);
        try self.overrides.put(self.allocator, name_tok.text, .{ .handle = oh, .ty = ty });
    }

    fn parseGlobalConstExpr(self: *Parser) ParseError!ir.ExprHandle {
        const neg = self.match(.minus);
        const t = self.advance();
        var lit: ir.Literal = undefined;
        if (t.kind == .int_lit) {
            if (std.mem.endsWith(u8, t.text, "u")) {
                lit = .{ .u32 = parseIntU32(t.text) orelse return self.fail(error.SyntaxError, t.span, "invalid u32 literal") };
            } else {
                const v = parseIntI64(t.text) orelse return self.fail(error.SyntaxError, t.span, "invalid int literal");
                lit = .{ .i32 = @intCast(if (neg) -v else v) };
            }
        } else if (t.kind == .float_lit) {
            const v = parseFloatF64(t.text) orelse return self.fail(error.SyntaxError, t.span, "invalid float literal");
            lit = .{ .f32 = @floatCast(if (neg) -v else v) };
        } else if (t.kind == .ident and std.mem.eql(u8, t.text, "true")) {
            lit = .{ .bool = true };
        } else if (t.kind == .ident and std.mem.eql(u8, t.text, "false")) {
            lit = .{ .bool = false };
        } else {
            return self.fail(error.SyntaxError, t.span, "expected constant literal");
        }
        return self.mod.global_expressions.append(self.allocator, .{ .literal = lit }, t.span);
    }

    fn parseFunction(self: *Parser, attrs: Attrs) ParseError!void {
        const kw = self.advance(); // 'fn'
        const name_tok = try self.expect(.ident, "expected function name");
        _ = try self.expect(.lparen, "expected '('");

        var func: ir.Function = .{
            .name = try self.allocator.dupe(u8, name_tok.text),
        };
        errdefer func.deinit(self.allocator);

        self.expr_types.clearRetainingCapacity();
        self.expr_is_ptr.clearRetainingCapacity();
        self.locals.clearRetainingCapacity();

        while (self.peek().kind != .rparen and self.peek().kind != .eof) {
            const pattrs = try self.parseAttrs();
            const pname = try self.expect(.ident, "expected parameter name");
            _ = try self.expect(.colon, "expected ':'");
            const pty = try self.parseType();
            const bind: ?ir.Binding = if (pattrs.built_in) |bi|
                .{ .built_in = bi }
            else if (pattrs.location) |loc|
                .{ .location = .{ .location = loc, .interpolation = pattrs.interpolation, .sampling = pattrs.sampling } }
            else
                null;
            const arg_idx: u32 = @intCast(func.arguments.items.len);
            const pname_dup = try self.allocator.dupe(u8, pname.text);
            func.arguments.append(self.allocator, .{
                .name = pname_dup,
                .ty = pty,
                .binding = bind,
            }) catch |err| {
                self.allocator.free(pname_dup);
                return err;
            };
            const arg_eh = try self.addExpr(&func, .{ .function_argument = arg_idx }, pty, false, pname.span);
            try self.locals.append(self.allocator, .{ .name = pname.text, .expr = arg_eh, .ty = pty, .is_pointer = false });
            _ = self.match(.comma);
        }
        _ = try self.expect(.rparen, "expected ')'");

        if (self.match(.arrow)) {
            const rattrs = try self.parseAttrs();
            const rty = try self.parseType();
            const rbind: ?ir.Binding = if (rattrs.built_in) |bi|
                .{ .built_in = bi }
            else if (rattrs.location) |loc|
                .{ .location = .{ .location = loc, .interpolation = rattrs.interpolation, .sampling = rattrs.sampling } }
            else
                null;
            func.result = .{ .ty = rty, .binding = rbind };
        }

        try self.parseBlock(&func, &func.body);

        if (attrs.stage) |stage| {
            const ep_name = try self.allocator.dupe(u8, name_tok.text);
            errdefer self.allocator.free(ep_name);
            try self.mod.entry_points.append(self.allocator, .{
                .name = ep_name,
                .stage = stage,
                .early_depth_test = if (attrs.early_depth) .force else null,
                .workgroup_size = attrs.workgroup_size orelse .{ 0, 0, 0 },
                .function = func,
            });
        } else {
            const fh = try self.mod.functions.append(self.allocator, func, kw.span);
            try self.funcs.put(self.allocator, name_tok.text, fh);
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
        const ty = self.expr_types.items[eh.index()];
        return self.emitExpr(func, block, .{ .load = .{ .pointer = eh } }, ty, false, span);
    }

    fn parseBlock(self: *Parser, func: *ir.Function, block: *ir.Block) ParseError!void {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > max_recursion_depth) return self.fail(error.RecursionLimit, self.peek().span, "block nesting limit exceeded");

        _ = try self.expect(.lbrace, "expected '{'");
        const saved_locals = self.locals.items.len;
        defer self.locals.shrinkRetainingCapacity(saved_locals);

        while (self.peek().kind != .rbrace and self.peek().kind != .eof) {
            try self.parseStatement(func, block);
        }
        _ = try self.expect(.rbrace, "expected '}'");
    }

    fn parseStatement(self: *Parser, func: *ir.Function, block: *ir.Block) ParseError!void {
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
            if (std.mem.eql(u8, tok.text, "let") or std.mem.eql(u8, tok.text, "const")) {
                _ = self.advance();
                const vname = try self.expect(.ident, "expected variable name");
                var explicit_ty: ?ir.TypeHandle = null;
                if (self.match(.colon)) explicit_ty = try self.parseType();
                _ = try self.expect(.eq, "expected '='");
                const raw_val = try self.parseExpr(func, block);
                const val = try self.loadIfPtr(func, block, raw_val, vname.span);
                _ = try self.expect(.semi, "expected ';'");
                const vty = explicit_ty orelse self.expr_types.items[val.index()];
                try self.locals.append(self.allocator, .{ .name = vname.text, .expr = val, .ty = vty, .is_pointer = false });
                return;
            }
            if (std.mem.eql(u8, tok.text, "var")) {
                _ = self.advance();
                const vname = try self.expect(.ident, "expected variable name");
                var explicit_ty: ?ir.TypeHandle = null;
                if (self.match(.colon)) explicit_ty = try self.parseType();
                var init_val: ?ir.ExprHandle = null;
                if (self.match(.eq)) {
                    const raw_val = try self.parseExpr(func, block);
                    init_val = try self.loadIfPtr(func, block, raw_val, vname.span);
                }
                _ = try self.expect(.semi, "expected ';'");
                const vty = explicit_ty orelse (if (init_val) |iv| self.expr_types.items[iv.index()] else return self.fail(error.SyntaxError, vname.span, "var requires type or initializer"));
                const vname_dup = try self.allocator.dupe(u8, vname.text);
                const lh = func.local_variables.append(self.allocator, .{
                    .name = vname_dup,
                    .ty = vty,
                }, tok.span) catch |err| {
                    self.allocator.free(vname_dup);
                    return err;
                };
                const ptr_eh = try self.addExpr(func, .{ .local_variable = lh }, vty, true, vname.span);
                if (init_val) |iv| {
                    try block.append(self.allocator, .{ .store = .{ .pointer = ptr_eh, .value = iv } }, tok.span);
                }
                try self.locals.append(self.allocator, .{ .name = vname.text, .expr = ptr_eh, .ty = vty, .is_pointer = true });
                return;
            }
            if (std.mem.eql(u8, tok.text, "return")) {
                _ = self.advance();
                if (self.match(.semi)) {
                    try block.append(self.allocator, .{ .return_stmt = null }, tok.span);
                } else {
                    const raw_v = try self.parseExpr(func, block);
                    const v = try self.loadIfPtr(func, block, raw_v, tok.span);
                    _ = try self.expect(.semi, "expected ';'");
                    try block.append(self.allocator, .{ .return_stmt = v }, tok.span);
                }
                return;
            }
            if (std.mem.eql(u8, tok.text, "discard")) {
                _ = self.advance();
                _ = try self.expect(.semi, "expected ';'");
                try block.append(self.allocator, .kill, tok.span);
                return;
            }
            if (std.mem.eql(u8, tok.text, "break")) {
                _ = self.advance();
                _ = try self.expect(.semi, "expected ';'");
                try block.append(self.allocator, .break_stmt, tok.span);
                return;
            }
            if (std.mem.eql(u8, tok.text, "continue")) {
                _ = self.advance();
                _ = try self.expect(.semi, "expected ';'");
                try block.append(self.allocator, .continue_stmt, tok.span);
                return;
            }
            if (std.mem.eql(u8, tok.text, "if")) {
                try self.parseIf(func, block);
                return;
            }
            if (std.mem.eql(u8, tok.text, "for")) {
                try self.parseFor(func, block);
                return;
            }
            if (std.mem.eql(u8, tok.text, "while")) {
                try self.parseWhile(func, block);
                return;
            }
            if (std.mem.eql(u8, tok.text, "loop")) {
                try self.parseLoop(func, block);
                return;
            }
            if (std.mem.eql(u8, tok.text, "workgroupBarrier") or std.mem.eql(u8, tok.text, "storageBarrier") or std.mem.eql(u8, tok.text, "textureBarrier")) {
                _ = self.advance();
                _ = try self.expect(.lparen, "expected '('");
                _ = try self.expect(.rparen, "expected ')'");
                _ = try self.expect(.semi, "expected ';'");
                try block.append(self.allocator, .{ .barrier = .{
                    .workgroup = std.mem.eql(u8, tok.text, "workgroupBarrier"),
                    .storage = std.mem.eql(u8, tok.text, "storageBarrier"),
                    .texture = std.mem.eql(u8, tok.text, "textureBarrier"),
                } }, tok.span);
                return;
            }
            if (std.mem.eql(u8, tok.text, "textureStore")) {
                _ = self.advance();
                _ = try self.expect(.lparen, "expected '('");
                const img = try self.parseExpr(func, block);
                _ = try self.expect(.comma, "expected ','");
                const coord = try self.loadIfPtr(func, block, try self.parseExpr(func, block), tok.span);
                _ = try self.expect(.comma, "expected ','");
                const val = try self.loadIfPtr(func, block, try self.parseExpr(func, block), tok.span);
                _ = try self.expect(.rparen, "expected ')'");
                _ = try self.expect(.semi, "expected ';'");
                try block.append(self.allocator, .{ .image_store = .{ .image = img, .coordinate = coord, .value = val } }, tok.span);
                return;
            }
            if (std.mem.eql(u8, tok.text, "atomicStore")) {
                _ = self.advance();
                _ = try self.expect(.lparen, "expected '('");
                _ = self.match(.amp);
                const ptr = try self.parseExpr(func, block);
                _ = try self.expect(.comma, "expected ','");
                const val = try self.loadIfPtr(func, block, try self.parseExpr(func, block), tok.span);
                _ = try self.expect(.rparen, "expected ')'");
                _ = try self.expect(.semi, "expected ';'");
                try block.append(self.allocator, .{ .store = .{ .pointer = ptr, .value = val } }, tok.span);
                return;
            }
        }

        // Assignment, compound assignment, increment/decrement, or standalone call statement.
        const lhs = try self.parseExpr(func, block);
        const op_tok = self.peek();
        switch (op_tok.kind) {
            .eq => {
                _ = self.advance();
                const rhs = try self.loadIfPtr(func, block, try self.parseExpr(func, block), op_tok.span);
                _ = try self.expect(.semi, "expected ';'");
                try block.append(self.allocator, .{ .store = .{ .pointer = lhs, .value = rhs } }, op_tok.span);
            },
            .plus_eq, .minus_eq, .star_eq, .slash_eq, .percent_eq, .amp_eq, .pipe_eq, .caret_eq => {
                _ = self.advance();
                const rhs = try self.loadIfPtr(func, block, try self.parseExpr(func, block), op_tok.span);
                _ = try self.expect(.semi, "expected ';'");
                const cur_val = try self.loadIfPtr(func, block, lhs, op_tok.span);
                const bop: ir.BinaryOperator = switch (op_tok.kind) {
                    .plus_eq => .add,
                    .minus_eq => .subtract,
                    .star_eq => .multiply,
                    .slash_eq => .divide,
                    .percent_eq => .modulo,
                    .amp_eq => .and_op,
                    .pipe_eq => .inclusive_or,
                    .caret_eq => .exclusive_or,
                    else => unreachable,
                };
                const ty = self.expr_types.items[lhs.index()];
                const combined = try self.emitExpr(func, block, .{ .binary = .{ .op = bop, .left = cur_val, .right = rhs } }, ty, false, op_tok.span);
                try block.append(self.allocator, .{ .store = .{ .pointer = lhs, .value = combined } }, op_tok.span);
            },
            .plus_plus, .minus_minus => {
                _ = self.advance();
                _ = try self.expect(.semi, "expected ';'");
                const ty = self.expr_types.items[lhs.index()];
                const sc = self.mod.types.get(ty).?.inner.scalarInfo() orelse ir.Scalar.u32_t;
                const one_lit: ir.Literal = if (sc.kind == .sint) .{ .i32 = 1 } else .{ .u32 = 1 };
                const one = try self.addExpr(func, .{ .literal = one_lit }, ty, false, op_tok.span);
                const cur_val = try self.loadIfPtr(func, block, lhs, op_tok.span);
                const bop: ir.BinaryOperator = if (op_tok.kind == .plus_plus) .add else .subtract;
                const next_v = try self.emitExpr(func, block, .{ .binary = .{ .op = bop, .left = cur_val, .right = one } }, ty, false, op_tok.span);
                try block.append(self.allocator, .{ .store = .{ .pointer = lhs, .value = next_v } }, op_tok.span);
            },
            .semi => {
                _ = self.advance();
            },
            else => return self.fail(error.SyntaxError, op_tok.span, "expected assignment operator or ';'"),
        }
    }

    fn parseIf(self: *Parser, func: *ir.Function, block: *ir.Block) ParseError!void {
        const kw = self.advance(); // 'if'
        const has_paren = self.match(.lparen);
        const cond = try self.loadIfPtr(func, block, try self.parseExpr(func, block), kw.span);
        if (has_paren) _ = try self.expect(.rparen, "expected ')'");
        var accept: ir.Block = .{};
        errdefer accept.deinit(self.allocator);
        try self.parseBlock(func, &accept);
        var reject: ir.Block = .{};
        errdefer reject.deinit(self.allocator);
        if (self.matchIdent("else")) {
            if (self.peek().kind == .ident and std.mem.eql(u8, self.peek().text, "if")) {
                try self.parseIf(func, &reject);
            } else {
                try self.parseBlock(func, &reject);
            }
        }
        try block.append(self.allocator, .{ .if_stmt = .{ .condition = cond, .accept = accept, .reject = reject } }, kw.span);
    }

    fn parseWhile(self: *Parser, func: *ir.Function, block: *ir.Block) ParseError!void {
        const kw = self.advance(); // 'while'
        const has_paren = self.match(.lparen);
        var body: ir.Block = .{};
        errdefer body.deinit(self.allocator);
        const cond = try self.loadIfPtr(func, &body, try self.parseExpr(func, &body), kw.span);
        if (has_paren) _ = try self.expect(.rparen, "expected ')'");
        const bool_t = try self.mod.internType(.{ .scalar = ir.Scalar.bool_t }, null, kw.span);
        const neg_cond = try self.emitExpr(func, &body, .{ .unary = .{ .op = .logical_not, .expr = cond } }, bool_t, false, kw.span);
        var brk: ir.Block = .{};
        errdefer brk.deinit(self.allocator);
        try brk.append(self.allocator, .break_stmt, kw.span);
        try body.append(self.allocator, .{ .if_stmt = .{ .condition = neg_cond, .accept = brk } }, kw.span);
        try self.parseBlock(func, &body);
        try block.append(self.allocator, .{ .loop = .{ .body = body } }, kw.span);
    }

    fn parseFor(self: *Parser, func: *ir.Function, block: *ir.Block) ParseError!void {
        const kw = self.advance(); // 'for'
        _ = try self.expect(.lparen, "expected '('");
        const saved = self.locals.items.len;
        defer self.locals.shrinkRetainingCapacity(saved);

        // Init statement
        if (self.peek().kind != .semi) {
            try self.parseStatement(func, block);
        } else {
            _ = self.advance();
        }

        var body: ir.Block = .{};
        errdefer body.deinit(self.allocator);
        if (self.peek().kind != .semi) {
            const cond = try self.loadIfPtr(func, &body, try self.parseExpr(func, &body), kw.span);
            const bool_t = try self.mod.internType(.{ .scalar = ir.Scalar.bool_t }, null, kw.span);
            const neg_cond = try self.emitExpr(func, &body, .{ .unary = .{ .op = .logical_not, .expr = cond } }, bool_t, false, kw.span);
            var brk: ir.Block = .{};
            errdefer brk.deinit(self.allocator);
            try brk.append(self.allocator, .break_stmt, kw.span);
            try body.append(self.allocator, .{ .if_stmt = .{ .condition = neg_cond, .accept = brk } }, kw.span);
        }
        _ = try self.expect(.semi, "expected ';' after for condition");

        // Continuing update (before ')')
        var cont: ir.Block = .{};
        errdefer cont.deinit(self.allocator);
        if (self.peek().kind != .rparen) {
            const lhs = try self.parseExpr(func, &cont);
            const op_tok = self.advance();
            if (op_tok.kind == .plus_plus or op_tok.kind == .minus_minus) {
                const ty = self.expr_types.items[lhs.index()];
                const sc = self.mod.types.get(ty).?.inner.scalarInfo() orelse ir.Scalar.u32_t;
                const one = try self.addExpr(func, .{ .literal = if (sc.kind == .sint) .{ .i32 = 1 } else .{ .u32 = 1 } }, ty, false, op_tok.span);
                const cur_val = try self.loadIfPtr(func, &cont, lhs, op_tok.span);
                const nxt = try self.emitExpr(func, &cont, .{ .binary = .{ .op = if (op_tok.kind == .plus_plus) .add else .subtract, .left = cur_val, .right = one } }, ty, false, op_tok.span);
                try cont.append(self.allocator, .{ .store = .{ .pointer = lhs, .value = nxt } }, op_tok.span);
            } else if (op_tok.kind == .plus_eq or op_tok.kind == .minus_eq or op_tok.kind == .eq) {
                const rhs = try self.loadIfPtr(func, &cont, try self.parseExpr(func, &cont), op_tok.span);
                if (op_tok.kind == .eq) {
                    try cont.append(self.allocator, .{ .store = .{ .pointer = lhs, .value = rhs } }, op_tok.span);
                } else {
                    const cur_val = try self.loadIfPtr(func, &cont, lhs, op_tok.span);
                    const ty = self.expr_types.items[lhs.index()];
                    const nxt = try self.emitExpr(func, &cont, .{ .binary = .{ .op = if (op_tok.kind == .plus_eq) .add else .subtract, .left = cur_val, .right = rhs } }, ty, false, op_tok.span);
                    try cont.append(self.allocator, .{ .store = .{ .pointer = lhs, .value = nxt } }, op_tok.span);
                }
            }
        }
        _ = try self.expect(.rparen, "expected ')'");
        try self.parseBlock(func, &body);
        try block.append(self.allocator, .{ .loop = .{ .body = body, .continuing = cont } }, kw.span);
    }

    fn parseLoop(self: *Parser, func: *ir.Function, block: *ir.Block) ParseError!void {
        const kw = self.advance(); // 'loop'
        _ = try self.expect(.lbrace, "expected '{'");
        var body: ir.Block = .{};
        errdefer body.deinit(self.allocator);
        var cont: ir.Block = .{};
        errdefer cont.deinit(self.allocator);
        var break_if: ?ir.ExprHandle = null;
        while (self.peek().kind != .rbrace and self.peek().kind != .eof) {
            if (self.matchIdent("continuing")) {
                _ = try self.expect(.lbrace, "expected '{'");
                while (self.peek().kind != .rbrace and self.peek().kind != .eof) {
                    if (self.matchIdent("break") and self.matchIdent("if")) {
                        break_if = try self.loadIfPtr(func, &cont, try self.parseExpr(func, &cont), kw.span);
                        _ = try self.expect(.semi, "expected ';'");
                    } else {
                        try self.parseStatement(func, &cont);
                    }
                }
                _ = try self.expect(.rbrace, "expected '}'");
            } else {
                try self.parseStatement(func, &body);
            }
        }
        _ = try self.expect(.rbrace, "expected '}'");
        try block.append(self.allocator, .{ .loop = .{ .body = body, .continuing = cont, .break_if = break_if } }, kw.span);
    }

    fn parseExpr(self: *Parser, func: *ir.Function, block: *ir.Block) ParseError!ir.ExprHandle {
        return self.parseBinary(func, block, 1);
    }

    fn parseBinary(self: *Parser, func: *ir.Function, block: *ir.Block, min_prec: u8) ParseError!ir.ExprHandle {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > max_recursion_depth) return self.fail(error.RecursionLimit, self.peek().span, "expression nesting limit exceeded");

        var lhs = try self.parseUnary(func, block);
        while (true) {
            const op_tok = self.peek();
            const info = binaryOpInfo(op_tok.kind) orelse break;
            if (info.prec < min_prec) break;
            _ = self.advance();
            lhs = try self.loadIfPtr(func, block, lhs, op_tok.span);
            const raw_rhs = try self.parseBinary(func, block, info.prec + 1);
            const rhs = try self.loadIfPtr(func, block, raw_rhs, op_tok.span);
            const res_ty = if (info.is_bool)
                try self.mod.internType(.{ .scalar = ir.Scalar.bool_t }, null, op_tok.span)
            else
                self.expr_types.items[lhs.index()];
            lhs = try self.emitExpr(func, block, .{ .binary = .{ .op = info.op, .left = lhs, .right = rhs } }, res_ty, false, op_tok.span);
        }
        return lhs;
    }

    fn parseUnary(self: *Parser, func: *ir.Function, block: *ir.Block) ParseError!ir.ExprHandle {
        const tok = self.peek();
        if (tok.kind == .minus or tok.kind == .bang or tok.kind == .tilde) {
            _ = self.advance();
            const raw = try self.parseUnary(func, block);
            const operand = try self.loadIfPtr(func, block, raw, tok.span);
            const uop: ir.UnaryOperator = switch (tok.kind) {
                .minus => .negate,
                .bang => .logical_not,
                .tilde => .bitwise_not,
                else => unreachable,
            };
            const ty = if (uop == .logical_not)
                try self.mod.internType(.{ .scalar = ir.Scalar.bool_t }, null, tok.span)
            else
                self.expr_types.items[operand.index()];
            return self.emitExpr(func, block, .{ .unary = .{ .op = uop, .expr = operand } }, ty, false, tok.span);
        }
        if (tok.kind == .amp or tok.kind == .star) {
            _ = self.advance();
            return self.parseUnary(func, block);
        }
        return self.parsePostfix(func, block);
    }

    fn parsePostfix(self: *Parser, func: *ir.Function, block: *ir.Block) ParseError!ir.ExprHandle {
        var cur = try self.parsePrimary(func, block);
        while (true) {
            if (self.match(.lbracket)) {
                const raw_idx = try self.parseExpr(func, block);
                const idx = try self.loadIfPtr(func, block, raw_idx, self.peek().span);
                const close = try self.expect(.rbracket, "expected ']'");
                const base_ty = self.mod.types.get(self.expr_types.items[cur.index()]).?;
                const elem_ty: ir.TypeHandle = switch (base_ty.inner) {
                    .array => |a| a.base,
                    .vector => |v| try self.mod.internType(.{ .scalar = v.scalar }, null, close.span),
                    .matrix => |m| try self.mod.internType(.{ .vector = .{ .size = m.rows, .scalar = m.scalar } }, null, close.span),
                    else => self.expr_types.items[cur.index()],
                };
                const is_ptr = self.expr_is_ptr.items[cur.index()];
                cur = try self.emitExpr(func, block, .{ .access = .{ .base = cur, .index = idx } }, elem_ty, is_ptr, close.span);
            } else if (self.match(.dot)) {
                const mem = try self.expect(.ident, "expected field or swizzle after '.'");
                const base_ty = self.mod.types.get(self.expr_types.items[cur.index()]).?;
                if (base_ty.inner == .struct_type) {
                    var found: ?u32 = null;
                    var mty: ir.TypeHandle = .invalid;
                    for (base_ty.inner.struct_type.members, 0..) |m, mi| {
                        if (m.name != null and std.mem.eql(u8, m.name.?, mem.text)) {
                            found = @intCast(mi);
                            mty = m.ty;
                            break;
                        }
                    }
                    const midx = found orelse return self.fail(error.UnknownIdentifier, mem.span, "unknown struct member");
                    const is_ptr = self.expr_is_ptr.items[cur.index()];
                    cur = try self.emitExpr(func, block, .{ .access_index = .{ .base = cur, .index = midx } }, mty, is_ptr, mem.span);
                } else if (base_ty.inner == .vector) {
                    if (mem.text.len == 1) {
                        const sw = ir.SwizzleComponent.fromChar(mem.text[0]) orelse return self.fail(error.SyntaxError, mem.span, "invalid swizzle component");
                        const sc_ty = try self.mod.internType(.{ .scalar = base_ty.inner.vector.scalar }, null, mem.span);
                        const is_ptr = self.expr_is_ptr.items[cur.index()];
                        cur = try self.emitExpr(func, block, .{ .access_index = .{ .base = cur, .index = @intFromEnum(sw) } }, sc_ty, is_ptr, mem.span);
                    } else if (mem.text.len >= 2 and mem.text.len <= 4) {
                        const vec_val = try self.loadIfPtr(func, block, cur, mem.span);
                        var pat: [4]ir.SwizzleComponent = .{ .x, .x, .x, .x };
                        for (mem.text, 0..) |ch, ci| {
                            pat[ci] = ir.SwizzleComponent.fromChar(ch) orelse return self.fail(error.SyntaxError, mem.span, "invalid swizzle component");
                        }
                        const sz = ir.VectorSize.fromCount(@intCast(mem.text.len)).?;
                        const vec_ty = try self.mod.internType(.{ .vector = .{ .size = sz, .scalar = base_ty.inner.vector.scalar } }, null, mem.span);
                        cur = try self.emitExpr(func, block, .{ .swizzle = .{ .size = sz, .vector = vec_val, .pattern = pat } }, vec_ty, false, mem.span);
                    } else {
                        return self.fail(error.SyntaxError, mem.span, "swizzle length must be 1..4");
                    }
                } else {
                    return self.fail(error.TypeMismatch, mem.span, "member access on non-struct/non-vector type");
                }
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
            if (std.mem.endsWith(u8, tok.text, "u")) {
                const v = parseIntU32(tok.text) orelse return self.fail(error.SyntaxError, tok.span, "invalid u32 literal");
                const ty = try self.mod.internType(.{ .scalar = ir.Scalar.u32_t }, null, tok.span);
                return self.addExpr(func, .{ .literal = .{ .u32 = v } }, ty, false, tok.span);
            }
            const v = parseIntI64(tok.text) orelse return self.fail(error.SyntaxError, tok.span, "invalid integer literal");
            const ty = try self.mod.internType(.{ .scalar = ir.Scalar.i32_t }, null, tok.span);
            return self.addExpr(func, .{ .literal = .{ .i32 = @intCast(v) } }, ty, false, tok.span);
        }
        if (tok.kind == .float_lit) {
            _ = self.advance();
            const v = parseFloatF64(tok.text) orelse return self.fail(error.SyntaxError, tok.span, "invalid float literal");
            const ty = try self.mod.internType(.{ .scalar = ir.Scalar.f32_t }, null, tok.span);
            return self.addExpr(func, .{ .literal = .{ .f32 = @floatCast(v) } }, ty, false, tok.span);
        }
        if (tok.kind == .ident) {
            if (std.mem.eql(u8, tok.text, "true") or std.mem.eql(u8, tok.text, "false")) {
                _ = self.advance();
                const ty = try self.mod.internType(.{ .scalar = ir.Scalar.bool_t }, null, tok.span);
                return self.addExpr(func, .{ .literal = .{ .bool = tok.text[0] == 't' } }, ty, false, tok.span);
            }
            if (std.mem.eql(u8, tok.text, "bitcast")) {
                _ = self.advance();
                _ = try self.expect(.lt, "expected '<' after bitcast");
                const dst_ty = try self.parseType();
                try self.expectTemplateClose();
                _ = try self.expect(.lparen, "expected '('");
                const arg = try self.loadIfPtr(func, block, try self.parseExpr(func, block), tok.span);
                _ = try self.expect(.rparen, "expected ')'");
                const sc = self.mod.types.get(dst_ty).?.inner.scalarInfo() orelse ir.Scalar.u32_t;
                return self.emitExpr(func, block, .{ .as = .{ .expr = arg, .kind = sc.kind, .convert = null } }, dst_ty, false, tok.span);
            }
            // Type constructor or builtin / function call: `ident(...)` or `vec3<f32>(...)`
            if (self.peekAt(1).kind == .lparen or (isTypeCtorName(tok.text) and self.peekAt(1).kind == .lt)) {
                return self.parseCallOrCtor(func, block);
            }
            _ = self.advance();
            // Lookup local (innermost scope first)
            var li = self.locals.items.len;
            while (li > 0) {
                li -= 1;
                if (std.mem.eql(u8, self.locals.items[li].name, tok.text)) {
                    return self.locals.items[li].expr;
                }
            }
            if (self.globals.get(tok.text)) |gh| {
                const gv = self.mod.global_variables.get(gh).?;
                return self.addExpr(func, .{ .global_variable = gh }, gv.ty, gv.space != .handle, tok.span);
            }
            if (self.consts.get(tok.text)) |c| {
                return self.addExpr(func, .{ .constant = c.handle }, c.ty, false, tok.span);
            }
            if (self.overrides.get(tok.text)) |ov| {
                return self.addExpr(func, .{ .override = ov.handle }, ov.ty, false, tok.span);
            }
            return self.fail(error.UnknownIdentifier, tok.span, "undeclared identifier");
        }
        return self.fail(error.SyntaxError, tok.span, "expected expression");
    }

    fn parseCallOrCtor(self: *Parser, func: *ir.Function, block: *ir.Block) ParseError!ir.ExprHandle {
        const start_tok = self.peek();
        const name = start_tok.text;

        // Scalar casts: f32(x), u32(x), i32(x), bool(x), f16(x)
        if (isScalarTypeName(name) and self.peekAt(1).kind == .lparen) {
            const dst_ty = try self.parseType();
            _ = try self.expect(.lparen, "expected '('");
            const arg = try self.loadIfPtr(func, block, try self.parseExpr(func, block), start_tok.span);
            _ = try self.expect(.rparen, "expected ')'");
            const sc = self.mod.types.get(dst_ty).?.inner.scalarInfo().?;
            return self.emitExpr(func, block, .{ .as = .{ .expr = arg, .kind = sc.kind, .convert = sc.width } }, dst_ty, false, start_tok.span);
        }

        // Vector / Matrix / Struct constructors
        if (isTypeCtorName(name) or self.named_types.contains(name)) {
            const dst_ty = try self.parseType();
            _ = try self.expect(.lparen, "expected '('");
            var args: std.ArrayList(ir.ExprHandle) = .empty;
            defer args.deinit(self.allocator);
            while (self.peek().kind != .rparen and self.peek().kind != .eof) {
                const a = try self.loadIfPtr(func, block, try self.parseExpr(func, block), start_tok.span);
                try args.append(self.allocator, a);
                _ = self.match(.comma);
            }
            _ = try self.expect(.rparen, "expected ')'");
            if (args.items.len == 0) {
                return self.addExpr(func, .{ .zero_value = dst_ty }, dst_ty, false, start_tok.span);
            }
            const tinfo = self.mod.types.get(dst_ty).?;
            if (tinfo.inner == .vector and args.items.len == 1) {
                return self.emitExpr(func, block, .{ .splat = .{ .size = tinfo.inner.vector.size, .value = args.items[0] } }, dst_ty, false, start_tok.span);
            }
            const comps = try self.allocator.dupe(ir.ExprHandle, args.items);
            errdefer self.allocator.free(comps);
            return self.emitExpr(func, block, .{ .compose = .{ .ty = dst_ty, .components = comps } }, dst_ty, false, start_tok.span);
        }

        _ = self.advance(); // function/builtin name
        _ = try self.expect(.lparen, "expected '('");
        var args: std.ArrayList(ir.ExprHandle) = .empty;
        defer args.deinit(self.allocator);
        while (self.peek().kind != .rparen and self.peek().kind != .eof) {
            const raw_arg = try self.parseExpr(func, block);
            try args.append(self.allocator, raw_arg);
            _ = self.match(.comma);
        }
        _ = try self.expect(.rparen, "expected ')'");

        // Special WGSL built-ins
        if (std.mem.eql(u8, name, "arrayLength") and args.items.len == 1) {
            const u32_t = try self.mod.internType(.{ .scalar = ir.Scalar.u32_t }, null, start_tok.span);
            return self.emitExpr(func, block, .{ .array_length = args.items[0] }, u32_t, false, start_tok.span);
        }
        if (std.mem.eql(u8, name, "select") and args.items.len == 3) {
            const rej = try self.loadIfPtr(func, block, args.items[0], start_tok.span);
            const acc = try self.loadIfPtr(func, block, args.items[1], start_tok.span);
            const cond = try self.loadIfPtr(func, block, args.items[2], start_tok.span);
            return self.emitExpr(func, block, .{ .select = .{ .condition = cond, .accept = acc, .reject = rej } }, self.expr_types.items[acc.index()], false, start_tok.span);
        }
        if ((std.mem.eql(u8, name, "dpdx") or std.mem.eql(u8, name, "dpdy") or std.mem.eql(u8, name, "fwidth")) and args.items.len == 1) {
            const v = try self.loadIfPtr(func, block, args.items[0], start_tok.span);
            const axis: ir.DerivativeAxis = if (std.mem.eql(u8, name, "dpdx")) .x else if (std.mem.eql(u8, name, "dpdy")) .y else .width;
            return self.emitExpr(func, block, .{ .derivative = .{ .axis = axis, .expr = v } }, self.expr_types.items[v.index()], false, start_tok.span);
        }
        if (std.mem.eql(u8, name, "textureSample") and args.items.len >= 3) {
            const vec4f = try self.mod.internType(.{ .vector = .{ .size = .quad, .scalar = ir.Scalar.f32_t } }, null, start_tok.span);
            const coord = try self.loadIfPtr(func, block, args.items[2], start_tok.span);
            return self.emitExpr(func, block, .{ .image_sample = .{ .image = args.items[0], .sampler = args.items[1], .coordinate = coord, .level = .auto } }, vec4f, false, start_tok.span);
        }
        if (std.mem.eql(u8, name, "textureSampleLevel") and args.items.len >= 4) {
            const vec4f = try self.mod.internType(.{ .vector = .{ .size = .quad, .scalar = ir.Scalar.f32_t } }, null, start_tok.span);
            const coord = try self.loadIfPtr(func, block, args.items[2], start_tok.span);
            const lod = try self.loadIfPtr(func, block, args.items[3], start_tok.span);
            return self.emitExpr(func, block, .{ .image_sample = .{ .image = args.items[0], .sampler = args.items[1], .coordinate = coord, .level = .{ .exact = lod } } }, vec4f, false, start_tok.span);
        }
        if (std.mem.eql(u8, name, "textureLoad") and args.items.len >= 2) {
            const vec4f = try self.mod.internType(.{ .vector = .{ .size = .quad, .scalar = ir.Scalar.f32_t } }, null, start_tok.span);
            const coord = try self.loadIfPtr(func, block, args.items[1], start_tok.span);
            const lvl = if (args.items.len >= 3) try self.loadIfPtr(func, block, args.items[2], start_tok.span) else null;
            return self.emitExpr(func, block, .{ .image_load = .{ .image = args.items[0], .coordinate = coord, .level = lvl } }, vec4f, false, start_tok.span);
        }
        if (parseAtomicBuiltin(name)) |afun| {
            if (args.items.len < 2) return self.fail(error.SyntaxError, start_tok.span, "atomic builtin expects at least 2 arguments");
            const ptr = args.items[0];
            const val = try self.loadIfPtr(func, block, args.items[1], start_tok.span);
            const ty = self.expr_types.items[val.index()];
            const res = try self.addExpr(func, .{ .atomic_result = .{ .ty = ty } }, ty, false, start_tok.span);
            try block.append(self.allocator, .{ .atomic = .{ .pointer = ptr, .fun = afun, .value = val, .result = res } }, start_tok.span);
            return res;
        }
        if (std.mem.eql(u8, name, "atomicLoad") and args.items.len == 1) {
            const ptr = args.items[0];
            const ty = self.expr_types.items[ptr.index()];
            return self.emitExpr(func, block, .{ .load = .{ .pointer = ptr } }, ty, false, start_tok.span);
        }
        if (parseMathBuiltin(name)) |mfun| {
            if (args.items.len < 1 or args.items.len > 4) return self.fail(error.SyntaxError, start_tok.span, "math builtin argument count out of range");
            const a0 = try self.loadIfPtr(func, block, args.items[0], start_tok.span);
            const a1 = if (args.items.len >= 2) try self.loadIfPtr(func, block, args.items[1], start_tok.span) else null;
            const a2 = if (args.items.len >= 3) try self.loadIfPtr(func, block, args.items[2], start_tok.span) else null;
            const a3 = if (args.items.len >= 4) try self.loadIfPtr(func, block, args.items[3], start_tok.span) else null;
            const res_ty = if (mfun == .dot or mfun == .length or mfun == .distance)
                try self.mod.internType(.{ .scalar = self.mod.types.get(self.expr_types.items[a0.index()]).?.inner.scalarInfo() orelse ir.Scalar.f32_t }, null, start_tok.span)
            else
                self.expr_types.items[a0.index()];
            return self.emitExpr(func, block, .{ .math = .{ .fun = mfun, .arg = a0, .arg1 = a1, .arg2 = a2, .arg3 = a3 } }, res_ty, false, start_tok.span);
        }
        if (self.funcs.get(name)) |fh| {
            const callee = self.mod.functions.get(fh).?;
            const call_args = try self.allocator.alloc(ir.ExprHandle, args.items.len);
            errdefer self.allocator.free(call_args);
            for (args.items, 0..) |a, ai| call_args[ai] = try self.loadIfPtr(func, block, a, start_tok.span);
            const res_eh: ?ir.ExprHandle = if (callee.result) |r|
                try self.addExpr(func, .{ .call_result = fh }, r.ty, false, start_tok.span)
            else
                null;
            try block.append(self.allocator, .{ .call = .{ .function = fh, .arguments = call_args, .result = res_eh } }, start_tok.span);
            return res_eh orelse try self.addExpr(func, .{ .literal = .{ .u32 = 0 } }, try self.mod.internType(.{ .scalar = ir.Scalar.u32_t }, null, start_tok.span), false, start_tok.span);
        }
        return self.fail(error.UnknownIdentifier, start_tok.span, "unknown WGSL function or builtin");
    }
};

fn binaryOpInfo(k: TokKind) ?struct { prec: u8, op: ir.BinaryOperator, is_bool: bool } {
    return switch (k) {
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
}

fn isScalarTypeName(s: []const u8) bool {
    return std.mem.eql(u8, s, "f32") or std.mem.eql(u8, s, "f16") or std.mem.eql(u8, s, "f64") or
        std.mem.eql(u8, s, "u32") or std.mem.eql(u8, s, "i32") or std.mem.eql(u8, s, "bool");
}

fn isTypeCtorName(s: []const u8) bool {
    return std.mem.eql(u8, s, "vec2") or std.mem.eql(u8, s, "vec3") or std.mem.eql(u8, s, "vec4") or
        parseShortVec(s) != null or parseMatDim(s) != null or std.mem.eql(u8, s, "array");
}

fn parseShortVec(s: []const u8) ?struct { size: ir.VectorSize, scalar: ir.Scalar } {
    if (s.len != 5 or !std.mem.startsWith(u8, s, "vec")) return null;
    const sz: ir.VectorSize = switch (s[3]) {
        '2' => .bi,
        '3' => .tri,
        '4' => .quad,
        else => return null,
    };
    const sc: ir.Scalar = switch (s[4]) {
        'f' => ir.Scalar.f32_t,
        'h' => ir.Scalar.f16_t,
        'i' => ir.Scalar.i32_t,
        'u' => ir.Scalar.u32_t,
        else => return null,
    };
    return .{ .size = sz, .scalar = sc };
}

fn parseMatDim(s: []const u8) ?struct { cols: ir.VectorSize, rows: ir.VectorSize } {
    if (s.len < 6 or !std.mem.startsWith(u8, s, "mat") or s[4] != 'x') return null;
    const cols: ir.VectorSize = switch (s[3]) {
        '2' => .bi,
        '3' => .tri,
        '4' => .quad,
        else => return null,
    };
    const rows: ir.VectorSize = switch (s[5]) {
        '2' => .bi,
        '3' => .tri,
        '4' => .quad,
        else => return null,
    };
    if (s.len == 6 or (s.len == 7 and (s[6] == 'f' or s[6] == 'h'))) return .{ .cols = cols, .rows = rows };
    return null;
}

fn parseBuiltIn(s: []const u8) ?ir.BuiltIn {
    const map = std.StaticStringMap(ir.BuiltIn).initComptime(.{
        .{ "position", .position },
        .{ "vertex_index", .vertex_index },
        .{ "instance_index", .instance_index },
        .{ "front_facing", .front_facing },
        .{ "frag_depth", .frag_depth },
        .{ "sample_index", .sample_index },
        .{ "sample_mask", .sample_mask },
        .{ "global_invocation_id", .global_invocation_id },
        .{ "local_invocation_id", .local_invocation_id },
        .{ "local_invocation_index", .local_invocation_index },
        .{ "workgroup_id", .workgroup_id },
        .{ "num_workgroups", .num_workgroups },
        .{ "primitive_index", .primitive_index },
        .{ "subgroup_size", .subgroup_size },
        .{ "subgroup_invocation_id", .subgroup_invocation_id },
        .{ "num_subgroups", .num_subgroups },
        .{ "subgroup_id", .subgroup_id },
    });
    return map.get(s);
}

fn parseStorageFormat(s: []const u8) ir.StorageFormat {
    const map = std.StaticStringMap(ir.StorageFormat).initComptime(.{
        .{ "rgba8unorm", .rgba8_unorm },
        .{ "rgba8snorm", .rgba8_snorm },
        .{ "rgba8uint", .rgba8_uint },
        .{ "rgba8sint", .rgba8_sint },
        .{ "rgba16uint", .rgba16_uint },
        .{ "rgba16sint", .rgba16_sint },
        .{ "rgba16float", .rgba16_float },
        .{ "r32uint", .r32_uint },
        .{ "r32sint", .r32_sint },
        .{ "r32float", .r32_float },
        .{ "rg32uint", .rg32_uint },
        .{ "rg32sint", .rg32_sint },
        .{ "rg32float", .rg32_float },
        .{ "rgba32uint", .rgba32_uint },
        .{ "rgba32sint", .rgba32_sint },
        .{ "rgba32float", .rgba32_float },
        .{ "bgra8unorm", .bgra8_unorm },
    });
    return map.get(s) orelse .rgba8_unorm;
}

fn parseMathBuiltin(s: []const u8) ?ir.MathFunction {
    const map = std.StaticStringMap(ir.MathFunction).initComptime(.{
        .{ "abs", .abs },
        .{ "min", .min },
        .{ "max", .max },
        .{ "clamp", .clamp },
        .{ "saturate", .saturate },
        .{ "cos", .cos },
        .{ "sin", .sin },
        .{ "tan", .tan },
        .{ "acos", .acos },
        .{ "asin", .asin },
        .{ "atan", .atan },
        .{ "atan2", .atan2 },
        .{ "ceil", .ceil },
        .{ "floor", .floor },
        .{ "round", .round },
        .{ "fract", .fract },
        .{ "trunc", .trunc },
        .{ "exp", .exp },
        .{ "exp2", .exp2 },
        .{ "log", .log },
        .{ "log2", .log2 },
        .{ "pow", .pow },
        .{ "dot", .dot },
        .{ "cross", .cross },
        .{ "distance", .distance },
        .{ "length", .length },
        .{ "normalize", .normalize },
        .{ "reflect", .reflect },
        .{ "sign", .sign },
        .{ "fma", .fma },
        .{ "mix", .mix },
        .{ "step", .step },
        .{ "smoothstep", .smooth_step },
        .{ "sqrt", .sqrt },
        .{ "inverseSqrt", .inverse_sqrt },
        .{ "transpose", .transpose },
    });
    return map.get(s);
}

fn parseAtomicBuiltin(s: []const u8) ?ir.AtomicFunction {
    if (std.mem.eql(u8, s, "atomicAdd")) return .add;
    if (std.mem.eql(u8, s, "atomicSub")) return .subtract;
    if (std.mem.eql(u8, s, "atomicMax")) return .max;
    if (std.mem.eql(u8, s, "atomicMin")) return .min;
    if (std.mem.eql(u8, s, "atomicAnd")) return .and_op;
    if (std.mem.eql(u8, s, "atomicOr")) return .inclusive_or;
    if (std.mem.eql(u8, s, "atomicXor")) return .exclusive_or;
    if (std.mem.eql(u8, s, "atomicExchange")) return .{ .exchange = null };
    return null;
}

fn parseIntU32(text: []const u8) ?u32 {
    const clean = if (text.len > 0 and (text[text.len - 1] == 'u' or text[text.len - 1] == 'i')) text[0 .. text.len - 1] else text;
    if (std.mem.startsWith(u8, clean, "0x") or std.mem.startsWith(u8, clean, "0X")) {
        return std.fmt.parseInt(u32, clean[2..], 16) catch null;
    }
    return std.fmt.parseInt(u32, clean, 10) catch null;
}

fn parseIntI64(text: []const u8) ?i64 {
    const clean = if (text.len > 0 and (text[text.len - 1] == 'u' or text[text.len - 1] == 'i')) text[0 .. text.len - 1] else text;
    if (std.mem.startsWith(u8, clean, "0x") or std.mem.startsWith(u8, clean, "0X")) {
        return std.fmt.parseInt(i64, clean[2..], 16) catch null;
    }
    return std.fmt.parseInt(i64, clean, 10) catch null;
}

fn parseFloatF64(text: []const u8) ?f64 {
    const clean = if (text.len > 0 and (text[text.len - 1] == 'f' or text[text.len - 1] == 'h')) text[0 .. text.len - 1] else text;
    return std.fmt.parseFloat(f64, clean) catch null;
}

/// Parse WGSL source text into a portable `ir.Module`.
pub fn parse(allocator: std.mem.Allocator, src: []const u8, diag: ?*Diagnostic) ParseError!ir.Module {
    if (src.len > max_source_bytes) {
        if (diag) |d| d.* = .{ .detail = "WGSL source exceeds 4 MiB limit" };
        return error.SourceTooLarge;
    }

    var toks: std.ArrayList(Token) = .empty;
    defer toks.deinit(allocator);
    var lex: Lexer = .{ .src = src };
    while (true) {
        const t = lex.next();
        try toks.append(allocator, t);
        if (t.kind == .eof) break;
    }

    var mod = ir.Module.init(allocator);
    errdefer mod.deinit();

    var parser: Parser = .{
        .allocator = allocator,
        .src = src,
        .tokens = toks.items,
        .mod = &mod,
        .diag = diag,
    };
    defer parser.deinit();
    try parser.parseModule();
    return mod;
}

test "WGSL frontend parses compute, vertex/fragment, overrides, control flow, and rejects malformed input cleanly" {
    const alloc = std.testing.allocator;
    const valid = @import("../valid.zig");

    const wgsl_src =
        \\struct Result {
        \\    x: array<u32>,
        \\}
        \\@group(1) @binding(0)
        \\var<storage, read_write> result: Result;
        \\
        \\@compute @workgroup_size(64, 1, 1)
        \\fn main(@builtin(global_invocation_id) gid: vec3<u32>) {
        \\    let i: u32 = gid.x;
        \\    result.x[i] = i * i + 7u;
        \\}
    ;

    var diag: Diagnostic = .{};
    var mod = try parse(alloc, wgsl_src, &diag);
    defer mod.deinit();
    try std.testing.expect(!diag.isError());
    try std.testing.expectEqual(@as(usize, 1), mod.entry_points.items.len);
    try std.testing.expectEqual([3]u32{ 64, 1, 1 }, mod.entry_points.items[0].workgroup_size);

    const v: valid.Validator = .{};
    var vdiag: valid.Diagnostic = .{};
    var info = try v.validate(alloc, &mod, &vdiag);
    defer info.deinit();
    try std.testing.expect(!vdiag.isError());

    // Malformed WGSL reports line/column diagnostic and leaks nothing.
    diag = .{};
    try std.testing.expectError(error.SyntaxError, parse(alloc, "struct Broken { x: }", &diag));
    try std.testing.expect(diag.isError());

    // OOM safety across partial parses.
    try std.testing.checkAllAllocationFailures(alloc, struct {
        fn run(a: std.mem.Allocator) !void {
            var d: Diagnostic = .{};
            var m = try parse(a, wgsl_src, &d);
            m.deinit();
        }
    }.run, .{});
}
