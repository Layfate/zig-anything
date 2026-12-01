//! CPython runtime for `zig-anything bridge`.
//!
//! Copied into a Python function unit as src/cpython.zig and compiled,
//! together with a generated src/bridge_py.zig, into `bridge/_zaport.pyd`
//! (Windows) or `bridge/_zaport.so`: a native extension module that calls the
//! port with no JSON in between.
//!
//!   * Arguments are converted straight from Python objects to the port's
//!     parameter types (read at compile time), and results straight back.
//!   * `str` arguments for `[]const u8` parameters are borrowed: the port
//!     reads the string's own UTF-8 buffer.
//!   * An object with the buffer protocol (`array.array`, numpy arrays,
//!     `memoryview`, ...) passed to a numeric slice parameter of the same
//!     element type (`'d'` -> `[]const f64`, `'i'` -> `[]i32`, ...) is
//!     borrowed, not copied, when it is one-dimensional and contiguous. A
//!     mutable slice parameter writes straight into the caller's buffer.
//!   * A list passed to a mutable slice parameter is copied in and, after the
//!     call, copied back element by element, so in-place changes the port
//!     makes are visible to the caller as they would be in Python.
//!   * Per-thread arenas are kept between calls, so a warm call allocates
//!     almost nothing.
//!
//! The module needs no Python headers or import library: the C API is looked
//! up in the host process when the module loads (in the Python DLL that
//! called PyInit on Windows, with dlsym elsewhere). It uses only functions
//! that every CPython 3.8+ exports, and the object layout of the default
//! (GIL) build; port.py does not load it on free-threaded builds or other
//! Python implementations, and falls back to the ctypes binding.
//!
//! Do not edit the copy inside a unit; `zig-anything bridge` rewrites it.

const std = @import("std");
const builtin = @import("builtin");
const json = std.json;
const Io = std.Io;
const Allocator = std.mem.Allocator;

// ---------------------------------------------------------------- C API

pub const Object = opaque {};
const Obj = *Object;
const Ssize = isize;

const MethodDef = extern struct {
    name: ?[*:0]const u8,
    meth: ?*const anyopaque,
    flags: c_int,
    doc: ?[*:0]const u8,
};

/// PyModuleDef with the default build's PyObject_HEAD.
const ModuleDef = extern struct {
    ob_refcnt: Ssize = 1,
    ob_type: ?*anyopaque = null,
    m_init: ?*const anyopaque = null,
    m_index: Ssize = 0,
    m_copy: ?Obj = null,
    m_name: [*:0]const u8,
    m_doc: ?[*:0]const u8 = null,
    m_size: Ssize = -1,
    m_methods: ?[*]const MethodDef,
    m_slots: ?*anyopaque = null,
    m_traverse: ?*anyopaque = null,
    m_clear: ?*anyopaque = null,
    m_free: ?*anyopaque = null,
};

const meth_o: c_int = 0x0008;
const meth_fastcall: c_int = 0x0080;

/// Py_buffer (unchanged since Python 3.3).
const Buffer = extern struct {
    buf: ?*anyopaque = null,
    obj: ?Obj = null,
    len: Ssize = 0,
    itemsize: Ssize = 0,
    readonly: c_int = 0,
    ndim: c_int = 0,
    format: ?[*:0]const u8 = null,
    shape: ?[*]Ssize = null,
    strides: ?[*]Ssize = null,
    suboffsets: ?[*]Ssize = null,
    internal: ?*anyopaque = null,
};

const buf_writable: c_int = 0x0001;
const buf_format: c_int = 0x0004;
const buf_c_contiguous: c_int = 0x0038;

/// The C API functions this runtime uses. Each field is resolved from the
/// host process by its own name.
const Api = struct {
    Py_IncRef: *const fn (?Obj) callconv(.c) void,
    Py_DecRef: *const fn (?Obj) callconv(.c) void,
    PyErr_Occurred: *const fn () callconv(.c) ?Obj,
    PyErr_Clear: *const fn () callconv(.c) void,
    PyErr_SetString: *const fn (Obj, [*:0]const u8) callconv(.c) void,
    PyErr_NoMemory: *const fn () callconv(.c) ?Obj,
    PyErr_NewException: *const fn ([*:0]const u8, ?Obj, ?Obj) callconv(.c) ?Obj,
    PyFloat_AsDouble: *const fn (Obj) callconv(.c) f64,
    PyFloat_FromDouble: *const fn (f64) callconv(.c) ?Obj,
    PyLong_AsLongLong: *const fn (Obj) callconv(.c) c_longlong,
    PyLong_AsUnsignedLongLong: *const fn (Obj) callconv(.c) c_ulonglong,
    PyLong_FromLongLong: *const fn (c_longlong) callconv(.c) ?Obj,
    PyLong_FromUnsignedLongLong: *const fn (c_ulonglong) callconv(.c) ?Obj,
    PyLong_FromString: *const fn ([*:0]const u8, ?*[*:0]u8, c_int) callconv(.c) ?Obj,
    PyBool_FromLong: *const fn (c_long) callconv(.c) ?Obj,
    PyUnicode_AsUTF8AndSize: *const fn (Obj, ?*Ssize) callconv(.c) ?[*]const u8,
    PyUnicode_FromStringAndSize: *const fn ([*]const u8, Ssize) callconv(.c) ?Obj,
    PyList_New: *const fn (Ssize) callconv(.c) ?Obj,
    PyList_Size: *const fn (Obj) callconv(.c) Ssize,
    PyList_GetItem: *const fn (Obj, Ssize) callconv(.c) ?Obj,
    PyList_SetItem: *const fn (Obj, Ssize, Obj) callconv(.c) c_int,
    PyList_Append: *const fn (Obj, Obj) callconv(.c) c_int,
    PyTuple_Size: *const fn (Obj) callconv(.c) Ssize,
    PyTuple_GetItem: *const fn (Obj, Ssize) callconv(.c) ?Obj,
    PyDict_New: *const fn () callconv(.c) ?Obj,
    PyDict_GetItemString: *const fn (Obj, [*:0]const u8) callconv(.c) ?Obj,
    PyDict_SetItem: *const fn (Obj, Obj, Obj) callconv(.c) c_int,
    PyDict_Next: *const fn (Obj, *Ssize, *?Obj, *?Obj) callconv(.c) c_int,
    PyObject_IsInstance: *const fn (Obj, Obj) callconv(.c) c_int,
    PyObject_IsSubclass: *const fn (Obj, Obj) callconv(.c) c_int,
    PyObject_GetBuffer: *const fn (Obj, *Buffer, c_int) callconv(.c) c_int,
    PyBuffer_Release: *const fn (*Buffer) callconv(.c) void,
    PyObject_GetIter: *const fn (Obj) callconv(.c) ?Obj,
    PyIter_Next: *const fn (Obj) callconv(.c) ?Obj,
    PyObject_Str: *const fn (Obj) callconv(.c) ?Obj,
    PySequence_Check: *const fn (Obj) callconv(.c) c_int,
    PySequence_Tuple: *const fn (Obj) callconv(.c) ?Obj,
    PyEval_GetBuiltins: *const fn () callconv(.c) ?Obj,
    PyModule_Create2: *const fn (*ModuleDef, c_int) callconv(.c) ?Obj,
    PyModule_AddObject: *const fn (Obj, [*:0]const u8, Obj) callconv(.c) c_int,
};

/// Exported data: type objects and singletons (their addresses), and the
/// exception classes (pointers to them).
const Types = struct {
    PyLong_Type: Obj,
    PyFloat_Type: Obj,
    PyUnicode_Type: Obj,
    PyList_Type: Obj,
    PyTuple_Type: Obj,
    PyDict_Type: Obj,
    PyBytes_Type: Obj,
    PyByteArray_Type: Obj,
    PyType_Type: Obj,
    _Py_NoneStruct: Obj,
    _Py_TrueStruct: Obj,
    _Py_FalseStruct: Obj,
};

const Exceptions = struct {
    PyExc_TypeError: Obj,
    PyExc_Exception: Obj,
};

var api: Api = undefined;
var ty: Types = undefined;
var exc: Exceptions = undefined;

const win = struct {
    const from_address: u32 = 0x4;
    const unchanged_refcount: u32 = 0x2;
    extern "kernel32" fn GetModuleHandleW(name: ?[*:0]const u16) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetModuleHandleExW(flags: u32, name: ?*const anyopaque, module: *?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
};

/// The handle `dlsym` searches for symbols already loaded into the process.
const rtld_default: ?*anyopaque = switch (builtin.os.tag) {
    .linux => null,
    else => @ptrFromInt(@as(usize, @bitCast(@as(isize, -2)))), // macOS and the BSDs
};

/// Where the C API lives. On Windows it is the module that called PyInit
/// (python3X.dll, or the executable of an embedder that links Python
/// statically). Elsewhere the API is global to the process.
var python_module: ?*anyopaque = null;

fn lookup(name: [*:0]const u8) ?*anyopaque {
    if (builtin.os.tag == .windows) return win.GetProcAddress(python_module orelse return null, name);
    return std.c.dlsym(rtld_default, name);
}

fn findPythonModule(caller: usize) void {
    if (builtin.os.tag != .windows) return;
    var m: ?*anyopaque = null;
    if (win.GetModuleHandleExW(win.from_address | win.unchanged_refcount, @ptrFromInt(caller), &m) != 0) {
        if (m) |h| if (win.GetProcAddress(h, "Py_IncRef") != null) {
            python_module = h;
            return;
        };
    }
    const exe = win.GetModuleHandleW(null) orelse return;
    if (win.GetProcAddress(exe, "Py_IncRef") != null) python_module = exe;
}

fn loadApi(caller: usize) bool {
    findPythonModule(caller);
    inline for (@typeInfo(Api).@"struct".field_names, @typeInfo(Api).@"struct".field_types) |name, T| {
        const sym = lookup(name.ptr) orelse return false;
        @field(api, name) = @as(T, @ptrCast(@alignCast(sym)));
    }
    inline for (@typeInfo(Types).@"struct".field_names) |name| {
        @field(ty, name) = @ptrCast(lookup(name.ptr) orelse return false);
    }
    inline for (@typeInfo(Exceptions).@"struct".field_names) |name| {
        const slot: *const Obj = @ptrCast(@alignCast(lookup(name.ptr) orelse return false));
        @field(exc, name) = slot.*;
    }
    return true;
}

// ---------------------------------------------------------------- helpers

/// `Py_TYPE(o)` in the default build: the field after the reference count.
fn typeOf(o: Obj) Obj {
    const words: [*]const ?Obj = @ptrCast(@alignCast(o));
    return words[1].?;
}

fn isA(o: Obj, t: Obj) bool {
    if (typeOf(o) == t) return true;
    const r = api.PyObject_IsInstance(o, t);
    if (r < 0) api.PyErr_Clear();
    return r == 1;
}

fn isNone(o: Obj) bool {
    return o == ty._Py_NoneStruct;
}

fn isBool(o: Obj) bool {
    return o == ty._Py_TrueStruct or o == ty._Py_FalseStruct;
}

fn newRef(o: Obj) Obj {
    api.Py_IncRef(o);
    return o;
}

/// `Js`-style failure: a Python exception is set (or will be set by the caller).
const Fail = error{ TypeMismatch, OutOfMemory, Py };

fn orFail(o: ?Obj) Fail!Obj {
    return o orelse error.Py;
}

fn raise(err: Fail, what: [*:0]const u8) void {
    switch (err) {
        error.Py => if (api.PyErr_Occurred() == null) api.PyErr_SetString(exc.PyExc_TypeError, "zig-anything bridge: a Python C API call failed"),
        error.OutOfMemory => _ = api.PyErr_NoMemory(),
        error.TypeMismatch => {
            api.PyErr_Clear();
            api.PyErr_SetString(exc.PyExc_TypeError, what);
        },
    }
}

/// What a call borrowed and must give back afterwards: buffer views and
/// temporary objects whose memory the port's arguments point into.
const Held = struct {
    a: Allocator,
    buffers: std.ArrayList(*Buffer) = .empty,
    refs: std.ArrayList(Obj) = .empty,

    fn release(h: *Held) void {
        for (h.buffers.items) |b| api.PyBuffer_Release(b);
        for (h.refs.items) |o| api.Py_DecRef(o);
        h.buffers = .empty;
        h.refs = .empty;
    }
};

// ---------------------------------------------------------------- Python -> Zig

const Kind = enum { signed, unsigned, float };

fn kindOf(comptime T: type) ?Kind {
    return switch (@typeInfo(T)) {
        .int => |i| if (i.signedness == .signed) .signed else .unsigned,
        .float => .float,
        else => null,
    };
}

/// The element kind of a one-item struct format string ("d", "<i", "=q").
fn formatKind(fmt: [*:0]const u8) ?Kind {
    var s = std.mem.span(fmt);
    if (s.len == 0) return .unsigned; // "B"
    switch (s[0]) {
        '@', '=', '<' => s = s[1..],
        '>', '!' => {
            if (builtin.cpu.arch.endian() != .big) return null;
            s = s[1..];
        },
        else => {},
    }
    if (s.len != 1) return null;
    return switch (s[0]) {
        'b', 'h', 'i', 'l', 'q', 'n' => .signed,
        'B', 'H', 'I', 'L', 'Q', 'N' => .unsigned,
        'e', 'f', 'd' => .float,
        else => null,
    };
}

/// Borrows the memory of a buffer whose element type is `T`. Null when `o`
/// has no such buffer: not one-dimensional and contiguous, another element
/// type, misaligned, or (for a mutable `T`) read-only.
fn borrowBuffer(comptime T: type, comptime mutable: bool, h: *Held, o: Obj) Fail!?(if (mutable) []T else []const T) {
    const want = comptime kindOf(T) orelse return null;
    const t = typeOf(o);
    // Strings and bytes are not numeric arrays to the original either.
    if (t == ty.PyUnicode_Type or t == ty.PyBytes_Type or t == ty.PyByteArray_Type) return null;
    const view = try h.a.create(Buffer);
    view.* = .{};
    if (api.PyObject_GetBuffer(o, view, buf_c_contiguous | buf_format | (if (mutable) buf_writable else 0)) != 0) {
        api.PyErr_Clear();
        return null;
    }
    const ok = view.ndim == 1 and view.itemsize == @sizeOf(T) and
        (if (view.format) |f| formatKind(f) == want else false) and
        (view.len == 0 or @intFromPtr(view.buf) % @alignOf(T) == 0);
    if (!ok) {
        api.PyBuffer_Release(view);
        return null;
    }
    try h.buffers.append(h.a, view);
    const n: usize = @intCast(@divExact(view.len, view.itemsize));
    if (n == 0) return &.{};
    const many: [*]T = @ptrCast(@alignCast(view.buf.?));
    return many[0..n];
}

fn toF64(o: Obj) Fail!f64 {
    if (isBool(o) or isNone(o) or isA(o, ty.PyUnicode_Type)) return error.TypeMismatch;
    const x = api.PyFloat_AsDouble(o);
    if (x == -1.0 and api.PyErr_Occurred() != null) return error.TypeMismatch;
    return x;
}

fn toInt(comptime T: type, o: Obj) Fail!T {
    if (isBool(o) or isNone(o)) return error.TypeMismatch;
    if (isA(o, ty.PyFloat_Type)) {
        // Integral floats are accepted, as the JSON binding accepts 3.0.
        const f = api.PyFloat_AsDouble(o);
        if (!std.math.isFinite(f) or f != @trunc(f)) return error.TypeMismatch;
        if (f < @as(f64, @floatFromInt(std.math.minInt(T))) or f > @as(f64, @floatFromInt(std.math.maxInt(T)))) return error.TypeMismatch;
        return @intFromFloat(f);
    }
    const info = @typeInfo(T).int;
    if (info.signedness == .unsigned and info.bits > 63) {
        const x = api.PyLong_AsUnsignedLongLong(o);
        if (x == std.math.maxInt(c_ulonglong) and api.PyErr_Occurred() != null) return error.TypeMismatch;
        return std.math.cast(T, x) orelse error.TypeMismatch;
    }
    const x = api.PyLong_AsLongLong(o);
    if (x == -1 and api.PyErr_Occurred() != null) return error.TypeMismatch;
    return std.math.cast(T, x) orelse error.TypeMismatch;
}

fn getString(comptime mutable: bool, a: Allocator, o: Obj) Fail!(if (mutable) []u8 else []const u8) {
    if (!isA(o, ty.PyUnicode_Type)) return error.TypeMismatch;
    var n: Ssize = 0;
    const p = api.PyUnicode_AsUTF8AndSize(o, &n) orelse return error.TypeMismatch; // lone surrogates
    const s = p[0..@intCast(n)];
    return if (mutable) try a.dupe(u8, s) else s;
}

/// How a slice argument reached the port, for copying mutations back.
const Origin = enum { none, borrowed, list };

/// The items of a list or tuple as a borrowed view, or null.
const Seq = struct {
    obj: Obj,
    len: usize,
    list: bool,

    fn of(o: Obj) ?Seq {
        const t = typeOf(o);
        if (t == ty.PyList_Type or (t != ty.PyTuple_Type and isA(o, ty.PyList_Type)))
            return .{ .obj = o, .len = @intCast(api.PyList_Size(o)), .list = true };
        if (t == ty.PyTuple_Type or isA(o, ty.PyTuple_Type))
            return .{ .obj = o, .len = @intCast(api.PyTuple_Size(o)), .list = false };
        return null;
    }

    fn get(s: Seq, i: usize) Fail!Obj {
        const item = if (s.list) api.PyList_GetItem(s.obj, @intCast(i)) else api.PyTuple_GetItem(s.obj, @intCast(i));
        return item orelse error.Py; // the list shrank under us
    }
};

/// Converts a Python object into the Zig type `T`, allocating from `h.a`.
pub fn fromPy(comptime T: type, h: *Held, o: Obj, origin: *Origin) Fail!T {
    if (T == json.Value) return toJsonValue(h.a, o, 0);
    switch (@typeInfo(T)) {
        .bool => {
            if (!isBool(o)) return error.TypeMismatch;
            return o == ty._Py_TrueStruct;
        },
        .float => return @floatCast(try toF64(o)),
        .int => return toInt(T, o),
        .optional => |opt| {
            if (isNone(o)) return null;
            return try fromPy(opt.child, h, o, origin);
        },
        .pointer => |p| {
            if (p.size != .slice) @compileError("unsupported parameter type " ++ @typeName(T));
            const mutable = !p.attrs.@"const";
            if (p.child == u8) return getString(mutable, h.a, o);
            const seq = Seq.of(o) orelse {
                if (try borrowBuffer(p.child, mutable, h, o)) |s| {
                    origin.* = .borrowed;
                    return s;
                }
                // Any other sequence (a numpy array that is not contiguous,
                // a range, ...) is read through a temporary tuple. A copy
                // cannot carry changes back, so mutable slices refuse it.
                if (mutable or api.PySequence_Check(o) != 1 or isA(o, ty.PyDict_Type)) return error.TypeMismatch;
                const tuple = api.PySequence_Tuple(o) orelse return error.TypeMismatch;
                try h.refs.append(h.a, tuple);
                return fromPy(T, h, tuple, origin);
            };
            const out = try h.a.alloc(p.child, seq.len);
            var ignored: Origin = .none;
            for (out, 0..) |*slot, i| slot.* = try fromPy(p.child, h, try seq.get(i), &ignored);
            if (seq.list) origin.* = .list;
            return out;
        },
        .@"enum" => |e| {
            const s = try getString(false, h.a, o);
            inline for (e.field_names) |name| {
                if (std.mem.eql(u8, name, s)) return @field(T, name);
            }
            return error.TypeMismatch;
        },
        .@"struct" => |s| {
            if (!isA(o, ty.PyDict_Type)) return error.TypeMismatch;
            var out: T = undefined;
            inline for (s.field_names, s.field_types, s.field_attrs) |name, FT, attrs| {
                if (api.PyDict_GetItemString(o, name.ptr)) |fv| {
                    var ignored: Origin = .none;
                    @field(out, name) = try fromPy(FT, h, fv, &ignored);
                } else if (attrs.defaultValue(FT)) |d| {
                    @field(out, name) = d;
                } else if (@typeInfo(FT) == .optional) {
                    @field(out, name) = null;
                } else return error.TypeMismatch;
            }
            return out;
        },
        else => @compileError("unsupported parameter type " ++ @typeName(T)),
    }
}

/// Converts any JSON-shaped Python value into a `std.json.Value`, the way the
/// JSON binding would have sent it (non-finite floats as `{"$num": ...}`).
fn toJsonValue(a: Allocator, o: Obj, depth: usize) Fail!json.Value {
    if (depth > 200) return error.TypeMismatch;
    if (isNone(o)) return .null;
    if (isBool(o)) return .{ .bool = o == ty._Py_TrueStruct };
    if (isA(o, ty.PyFloat_Type)) {
        const x = api.PyFloat_AsDouble(o);
        if (!std.math.isFinite(x)) {
            var obj: json.ObjectMap = .empty;
            try obj.put(a, "$num", .{ .string = if (std.math.isNan(x)) "NaN" else if (x > 0) "Infinity" else "-Infinity" });
            return .{ .object = obj };
        }
        return .{ .float = x };
    }
    if (isA(o, ty.PyLong_Type)) {
        const x = api.PyLong_AsLongLong(o);
        if (x == -1 and api.PyErr_Occurred() != null) {
            // Too big for i64: JSON would carry the digits.
            api.PyErr_Clear();
            const s = api.PyObject_Str(o) orelse return error.Py;
            defer api.Py_DecRef(s);
            return .{ .number_string = try a.dupe(u8, try getString(false, a, s)) };
        }
        return .{ .integer = x };
    }
    if (isA(o, ty.PyUnicode_Type)) return .{ .string = try getString(false, a, o) };
    if (Seq.of(o)) |seq| {
        var arr: json.Array = .init(a);
        try arr.ensureTotalCapacity(seq.len);
        for (0..seq.len) |i| arr.appendAssumeCapacity(try toJsonValue(a, try seq.get(i), depth + 1));
        return .{ .array = arr };
    }
    if (isA(o, ty.PyDict_Type)) {
        var obj: json.ObjectMap = .empty;
        var pos: Ssize = 0;
        var k: ?Obj = null;
        var v: ?Obj = null;
        while (api.PyDict_Next(o, &pos, &k, &v) != 0) {
            const key = if (isA(k.?, ty.PyUnicode_Type)) try getString(false, a, k.?) else blk: {
                const s = api.PyObject_Str(k.?) orelse return error.Py;
                defer api.Py_DecRef(s);
                break :blk try a.dupe(u8, try getString(false, a, s));
            };
            try obj.put(a, key, try toJsonValue(a, v.?, depth + 1));
        }
        return .{ .object = obj };
    }
    return error.TypeMismatch;
}

// ---------------------------------------------------------------- Zig -> Python

fn newString(s: []const u8) Fail!Obj {
    return orFail(api.PyUnicode_FromStringAndSize(s.ptr, @intCast(s.len)));
}

fn newList(items: anytype) Fail!Obj {
    const list = try orFail(api.PyList_New(@intCast(items.len)));
    errdefer api.Py_DecRef(list);
    for (items, 0..) |item, i| _ = api.PyList_SetItem(list, @intCast(i), try toPy(item));
    return list;
}

fn newInt(x: anytype) Fail!Obj {
    const T = @TypeOf(x);
    if (T == comptime_int) return newInt(@as(if (x < 0) i64 else u64, x));
    if (std.math.cast(c_longlong, x)) |v| return orFail(api.PyLong_FromLongLong(v));
    if (std.math.cast(c_ulonglong, x)) |v| return orFail(api.PyLong_FromUnsignedLongLong(v));
    var buf: [64]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, "{d}", .{x}, 0) catch unreachable;
    return orFail(api.PyLong_FromString(s.ptr, null, 10));
}

/// Converts a port return value (any type `rt.encode` accepts) into a new
/// Python reference. Floats stay floats and tuples become lists.
pub fn toPy(value: anytype) Fail!Obj {
    const T = @TypeOf(value);
    if (T == json.Value) return jsonToPy(value);
    switch (@typeInfo(T)) {
        .void, .null => return newRef(ty._Py_NoneStruct),
        .bool => return orFail(api.PyBool_FromLong(@intFromBool(value))),
        .int, .comptime_int => return newInt(value),
        .float, .comptime_float => return orFail(api.PyFloat_FromDouble(@floatCast(value))),
        .optional => return if (value) |inner| toPy(inner) else newRef(ty._Py_NoneStruct),
        .@"enum" => return newString(@tagName(value)),
        .pointer => |p| switch (p.size) {
            .slice => return if (p.child == u8) newString(value) else newList(value),
            .one => switch (@typeInfo(p.child)) {
                .array => |arr| return if (arr.child == u8) newString(value) else newList(value),
                else => return toPy(value.*),
            },
            else => @compileError("cannot return " ++ @typeName(T)),
        },
        .array => |arr| return if (arr.child == u8) newString(&value) else newList(&value),
        .@"struct" => |s| {
            if (s.is_tuple) {
                const list = try orFail(api.PyList_New(s.field_names.len));
                errdefer api.Py_DecRef(list);
                inline for (s.field_names, 0..) |name, i| _ = api.PyList_SetItem(list, i, try toPy(@field(value, name)));
                return list;
            }
            const dict = try orFail(api.PyDict_New());
            errdefer api.Py_DecRef(dict);
            inline for (s.field_names) |name| try setItem(dict, name, try toPy(@field(value, name)));
            return dict;
        },
        else => @compileError("cannot return " ++ @typeName(T)),
    }
}

/// `dict[key] = v`, taking ownership of `v`.
fn setItem(dict: Obj, key: []const u8, v: Obj) Fail!void {
    defer api.Py_DecRef(v);
    const k = try newString(key);
    defer api.Py_DecRef(k);
    if (api.PyDict_SetItem(dict, k, v) != 0) return error.Py;
}

fn jsonToPy(v: json.Value) Fail!Obj {
    switch (v) {
        .null => return newRef(ty._Py_NoneStruct),
        .bool => |b| return toPy(b),
        .integer => |i| return newInt(i),
        .float => |f| return toPy(f),
        .number_string => |s| {
            var buf: [128]u8 = undefined;
            if (std.mem.indexOfAny(u8, s, ".eE") == null) if (std.fmt.bufPrintSentinel(&buf, "{s}", .{s}, 0)) |z| {
                if (api.PyLong_FromString(z.ptr, null, 10)) |o| return o;
                api.PyErr_Clear();
            } else |_| {};
            return toPy(std.fmt.parseFloat(f64, s) catch std.math.nan(f64));
        },
        .string => |s| return newString(s),
        .array => |arr| return newList(arr.items),
        .object => |obj| {
            if (obj.count() == 1) if (obj.get("$num")) |tag| if (tag == .string) {
                const x: ?f64 = if (std.mem.eql(u8, tag.string, "NaN")) std.math.nan(f64) else if (std.mem.eql(u8, tag.string, "Infinity")) std.math.inf(f64) else if (std.mem.eql(u8, tag.string, "-Infinity")) -std.math.inf(f64) else null;
                if (x) |n| return toPy(n);
            };
            const dict = try orFail(api.PyDict_New());
            errdefer api.Py_DecRef(dict);
            for (obj.keys(), obj.values()) |k, item| try setItem(dict, k, try jsonToPy(item));
            return dict;
        },
    }
}

// ---------------------------------------------------------------- the module

var port_error: ?Obj = null;

/// Raises the error the port returned as the builtin exception with the same
/// name when one exists (`ValueError`, `ZeroDivisionError`, ...), otherwise
/// as `ZigPortError`.
fn raisePortError(name: [:0]const u8) void {
    var cls: Obj = port_error orelse exc.PyExc_TypeError;
    if (api.PyEval_GetBuiltins()) |builtins| if (api.PyDict_GetItemString(builtins, name.ptr)) |candidate| {
        if (isA(candidate, ty.PyType_Type) and api.PyObject_IsSubclass(candidate, exc.PyExc_Exception) == 1) cls = candidate;
        api.PyErr_Clear();
    };
    var buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrintSentinel(&buf, "{s} (from the Zig port)", .{name}, 0) catch name;
    api.PyErr_SetString(cls, msg.ptr);
}

fn isInjected(comptime P: type) bool {
    return P == Allocator or P == *Io.Writer;
}

fn dataArity(comptime F: type) comptime_int {
    var n: comptime_int = 0;
    for (@typeInfo(F).@"fn".param_types) |P| {
        if (!isInjected(P.?)) n += 1;
    }
    return n;
}

fn isMutableSlice(comptime P: type) bool {
    return switch (@typeInfo(P)) {
        .pointer => |p| p.size == .slice and !p.attrs.@"const" and p.child != u8,
        .optional => |o| isMutableSlice(o.child),
        else => false,
    };
}

fn NonOptional(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |o| o.child,
        else => T,
    };
}

fn describe(comptime T: type) []const u8 {
    if (T == json.Value) return "a JSON value";
    return switch (@typeInfo(T)) {
        .bool => "a bool",
        .int => "an int",
        .float => "a float",
        .optional => |o| describe(o.child) ++ " or None",
        .pointer => |p| if (p.child == u8) "a str" else if (!p.attrs.@"const") "a list or a writable buffer of " ++ @typeName(p.child) else "a list, tuple or buffer",
        .@"enum" => "one of the allowed strings",
        .@"struct" => "a dict",
        else => "a supported value",
    };
}

/// The extension module for port function `f`. The generated
/// src/bridge_py.zig exports `init` as `PyInit__zaport`.
pub fn Module(comptime f: anytype) type {
    const F = @TypeOf(f);
    const params = @typeInfo(F).@"fn".param_types;
    const R = @typeInfo(F).@"fn".return_type.?;
    const arity = dataArity(F);
    const arity_msg = std.fmt.comptimePrint("zig-anything bridge: the port takes {d} argument(s)", .{arity});

    return struct {
        const gpa: Allocator = std.heap.smp_allocator;
        threadlocal var state: std.heap.ArenaAllocator.State = .init;
        const keep_bytes = 1 << 20;

        const methods = [_]MethodDef{
            .{ .name = "call", .meth = @ptrCast(&call), .flags = meth_fastcall, .doc = "call(*args): one call of the port" },
            .{ .name = "call_batch", .meth = @ptrCast(&callBatch), .flags = meth_o, .doc = "call_batch(calls): one call per argument list" },
            .{ .name = null, .meth = null, .flags = 0, .doc = null },
        };
        var def: ModuleDef = .{ .m_name = "_zaport", .m_methods = &methods };

        pub fn init() callconv(.c) ?Obj {
            if (!loadApi(@returnAddress())) return null;
            const m = api.PyModule_Create2(&def, 3) orelse return null;
            if (port_error == null) port_error = api.PyErr_NewException("zig_anything.ZigPortError", null, null);
            const e = port_error orelse {
                api.Py_DecRef(m);
                return null;
            };
            api.Py_IncRef(e);
            if (api.PyModule_AddObject(m, "ZigPortError", e) != 0) {
                api.Py_DecRef(e);
                api.Py_DecRef(m);
                return null;
            }
            return m;
        }

        fn call(_: ?Obj, args: [*]const Obj, nargs: Ssize) callconv(.c) ?Obj {
            if (nargs != arity) {
                api.PyErr_SetString(exc.PyExc_TypeError, arity_msg);
                return null;
            }
            var arena = state.promote(gpa);
            defer {
                _ = arena.reset(.{ .retain_with_limit = keep_bytes });
                state = arena.state;
            }
            return invoke(arena.allocator(), args[0..arity]);
        }

        fn callBatch(_: ?Obj, calls: Obj) callconv(.c) ?Obj {
            return batch(calls) catch |err| {
                raise(err, "zig-anything bridge: expected an iterable of argument lists");
                return null;
            };
        }

        fn batch(calls: Obj) Fail!?Obj {
            const it = try orFail(api.PyObject_GetIter(calls));
            defer api.Py_DecRef(it);
            const out = try orFail(api.PyList_New(0));
            errdefer api.Py_DecRef(out);
            var arena = state.promote(gpa);
            defer {
                _ = arena.reset(.{ .retain_with_limit = keep_bytes });
                state = arena.state;
            }
            var argv: [@max(arity, 1)]Obj = undefined;
            while (api.PyIter_Next(it)) |item| {
                defer api.Py_DecRef(item);
                defer _ = arena.reset(.retain_capacity);
                const seq = Seq.of(item) orelse return error.TypeMismatch;
                if (seq.len != arity) {
                    api.PyErr_SetString(exc.PyExc_TypeError, arity_msg);
                    return error.Py;
                }
                for (argv[0..arity], 0..) |*slot, j| slot.* = try seq.get(j);
                const r = invoke(arena.allocator(), argv[0..arity]) orelse return error.Py; // exception set
                defer api.Py_DecRef(r);
                if (api.PyList_Append(out, r) != 0) return error.Py;
            }
            if (api.PyErr_Occurred() != null) return error.Py; // the iterator raised
            return out;
        }

        /// Converts the arguments, calls the port, copies mutated lists back
        /// and converts the result. Null means a Python exception is set.
        fn invoke(a: Allocator, argv: []const Obj) ?Obj {
            var discard: Io.Writer.Discarding = .init(&.{});
            var held: Held = .{ .a = a };
            defer held.release();
            var tuple: std.meta.ArgsTuple(F) = undefined;
            var origins: [@max(params.len, 1)]Origin = @splat(.none);
            comptime var j: usize = 0;
            inline for (params, 0..) |P, i| {
                if (P.? == Allocator) {
                    tuple[i] = a;
                } else if (P.? == *Io.Writer) {
                    tuple[i] = &discard.writer;
                } else {
                    tuple[i] = fromPy(P.?, &held, argv[j], &origins[i]) catch |err| {
                        raise(err, comptime std.fmt.comptimePrint("zig-anything bridge: argument {d} must be {s}", .{ j + 1, describe(P.?) }));
                        return null;
                    };
                    j += 1;
                }
            }
            const result = @call(.auto, f, tuple);
            writeBack(tuple, &origins, argv) catch |err| {
                raise(err, "zig-anything bridge: cannot copy a mutated argument back");
                return null;
            };
            const ok = if (comptime @typeInfo(R) == .error_union) result catch |err| {
                raisePortError(@errorName(err));
                return null;
            } else result;
            // Converted before `held` is released: the result may point into
            // a borrowed argument.
            return toPy(ok) catch |err| {
                raise(err, "zig-anything bridge: cannot convert the result");
                return null;
            };
        }

        fn writeBack(tuple: std.meta.ArgsTuple(F), origins: []const Origin, argv: []const Obj) Fail!void {
            inline for (params, 0..) |P, i| {
                if (comptime !isInjected(P.?) and isMutableSlice(P.?)) {
                    const list = argv[comptime argIndex(i)];
                    const maybe: ?NonOptional(P.?) = tuple[i];
                    if (origins[i] == .list) if (maybe) |slice| {
                        for (slice, 0..) |item, k| {
                            // A float element stays a float when the port
                            // writes an integer into it, as in Python.
                            const v = if (comptime kindOf(@TypeOf(item)) == .signed or kindOf(@TypeOf(item)) == .unsigned) blk: {
                                const old = api.PyList_GetItem(list, @intCast(k)) orelse return error.Py;
                                break :blk if (typeOf(old) == ty.PyFloat_Type) try orFail(api.PyFloat_FromDouble(@floatFromInt(item))) else try toPy(item);
                            } else try toPy(item);
                            if (api.PyList_SetItem(list, @intCast(k), v) != 0) return error.Py;
                        }
                    };
                }
            }
        }

        /// Position among the Python arguments of the port's parameter `i`.
        fn argIndex(comptime i: usize) usize {
            var j: usize = 0;
            for (params[0..i]) |P| {
                if (!isInjected(P.?)) j += 1;
            }
            return j;
        }
    };
}

test "buffer formats map to element kinds" {
    try std.testing.expectEqual(Kind.float, formatKind("d").?);
    try std.testing.expectEqual(Kind.float, formatKind("<f").?);
    try std.testing.expectEqual(Kind.signed, formatKind("=q").?);
    try std.testing.expectEqual(Kind.unsigned, formatKind("@I").?);
    try std.testing.expectEqual(Kind.unsigned, formatKind("").?);
    try std.testing.expectEqual(@as(?Kind, null), formatKind("2d"));
    try std.testing.expectEqual(@as(?Kind, null), formatKind("?"));
    try std.testing.expectEqual(Kind.signed, kindOf(i32).?);
    try std.testing.expectEqual(Kind.float, kindOf(f64).?);
    try std.testing.expect(isMutableSlice([]f64));
    try std.testing.expect(!isMutableSlice([]const f64));
    try std.testing.expectEqual(2, dataArity(fn (Allocator, []const u8, i64) i64));
    // PyModuleDef: PyObject_HEAD, m_init, m_index, m_copy, then the fields.
    try std.testing.expectEqual(@as(usize, 5 * @sizeOf(usize)), @offsetOf(ModuleDef, "m_name"));
    // Py_buffer: four words, two ints, five words (80 bytes on 64-bit).
    try std.testing.expectEqual(@as(usize, 9 * @sizeOf(usize) + 2 * @sizeOf(c_int)), @sizeOf(Buffer));
}

test "module compiles for a representative signature" {
    const S = struct { x: f64, tag: ?[]const u8 = null };
    const E = enum { a, b };
    const port = struct {
        fn f(a: Allocator, s: []const u8, xs: []f64, ys: []const i32, p: S, e: E, j: json.Value) !struct { []const u8, f64, u64 } {
            _ = a;
            _ = p;
            _ = e;
            _ = j;
            if (xs.len == 0) return error.Empty;
            return .{ s, xs[0], @intCast(ys.len) };
        }
    };
    _ = &Module(port.f).init;
}
