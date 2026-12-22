// ZigAnything recorder for Java and Kotlin (JDK 11+), compiled next to the original.
// usage: java ZaRecord <run|bench> <source> <method> <cases.jsonl> <out> [iterations]
// The protocol and the ZA_* variables are described in docs/ARCHITECTURE.md.
import java.io.*;
import java.lang.invoke.*;
import java.lang.reflect.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.util.*;
import java.util.regex.*;

public final class ZaRecord {
    static final class Fail extends RuntimeException {
        Fail(String m) { super(m, null, false, false); }
    }

    static void fail(String msg) {
        System.err.println("zig-anything recorder: " + msg);
        System.err.flush();
        Runtime.getRuntime().halt(86);
    }

    // ------------------------------------------------------------ JSON in

    /** Parses to null, Boolean, Long, Double, String, List and Map. */
    static final class Parser {
        final String s;
        int i;

        Parser(String s) { this.s = s; }

        void ws() { while (i < s.length() && s.charAt(i) <= ' ') i++; }

        Object value() {
            ws();
            char c = s.charAt(i);
            switch (c) {
                case '{': {
                    Map<String, Object> m = new LinkedHashMap<>();
                    i++;
                    for (ws(); s.charAt(i) != '}'; ws()) {
                        if (s.charAt(i) == ',') { i++; ws(); }
                        String k = string();
                        ws();
                        i++; // ':'
                        m.put(k, value());
                    }
                    i++;
                    if (m.size() == 1 && m.containsKey("$num")) return Double.valueOf((String) m.get("$num"));
                    return m;
                }
                case '[': {
                    List<Object> l = new ArrayList<>();
                    i++;
                    for (ws(); s.charAt(i) != ']'; ws()) {
                        if (s.charAt(i) == ',') i++;
                        l.add(value());
                    }
                    i++;
                    return l;
                }
                case '"': return string();
                case 't': i += 4; return Boolean.TRUE;
                case 'f': i += 5; return Boolean.FALSE;
                case 'n': i += 4; return null;
                default: {
                    int from = i;
                    while (i < s.length() && "+-0123456789.eE".indexOf(s.charAt(i)) >= 0) i++;
                    String n = s.substring(from, i);
                    try { return Long.valueOf(n); } catch (NumberFormatException e) { return Double.valueOf(n); }
                }
            }
        }

        String string() {
            StringBuilder b = new StringBuilder();
            for (i++; s.charAt(i) != '"'; i++) {
                char c = s.charAt(i);
                if (c != '\\') { b.append(c); continue; }
                c = s.charAt(++i);
                switch (c) {
                    case 'n': b.append('\n'); break;
                    case 't': b.append('\t'); break;
                    case 'r': b.append('\r'); break;
                    case 'b': b.append('\b'); break;
                    case 'f': b.append('\f'); break;
                    case 'u': b.append((char) Integer.parseInt(s.substring(i + 1, i + 5), 16)); i += 4; break;
                    default: b.append(c);
                }
            }
            i++;
            return b.toString();
        }
    }

    // ----------------------------------------------------------- JSON out

    static void text(StringBuilder b, String s) {
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            if (!Character.isSurrogate(c)) continue;
            if (Character.isHighSurrogate(c) && i + 1 < s.length() && Character.isLowSurrogate(s.charAt(i + 1))) { i++; continue; }
            bytes(b, s); // half a surrogate pair is not Unicode text
            return;
        }
        b.append('"');
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            if (c == '"' || c == '\\') b.append('\\').append(c);
            else if (c < 0x20) b.append(String.format("\\u%04x", (int) c));
            else b.append(c);
        }
        b.append('"');
    }

    /** {"$bytes":[...]}: the string's bytes, lone surrogates as WTF-8. */
    static void bytes(StringBuilder b, String s) {
        List<Integer> out = new ArrayList<>();
        for (int i = 0; i < s.length(); i++) {
            int cp = s.codePointAt(i);
            if (cp >= 0x10000) i++;
            if (cp >= 0xD800 && cp <= 0xDFFF) {
                out.add(0xE0 | cp >> 12);
                out.add(0x80 | cp >> 6 & 63);
                out.add(0x80 | cp & 63);
            } else for (byte x : new String(Character.toChars(cp)).getBytes(StandardCharsets.UTF_8)) out.add(x & 255);
        }
        b.append("{\"$bytes\":").append(out.toString().replace(" ", "")).append('}');
    }

    static void encode(StringBuilder b, Object v, int depth) throws IllegalAccessException {
        if (depth > 200) { b.append("{\"$opaque\":\"depth\"}"); return; }
        if (v == null || v instanceof Boolean || v instanceof Integer || v instanceof Long || v instanceof Short || v instanceof Byte
                || v instanceof java.math.BigInteger) {
            b.append(v);
        } else if (v instanceof Double || v instanceof Float) {
            double d = ((Number) v).doubleValue();
            if (Double.isNaN(d)) b.append("{\"$num\":\"NaN\"}");
            else if (Double.isInfinite(d)) b.append(d > 0 ? "{\"$num\":\"Infinity\"}" : "{\"$num\":\"-Infinity\"}");
            else b.append(d);
        } else if (v instanceof CharSequence || v instanceof Character) {
            text(b, v.toString());
        } else if (v instanceof Number) {
            encode(b, ((Number) v).doubleValue(), depth);
        } else if (v instanceof Enum) {
            text(b, ((Enum<?>) v).name());
        } else if (v instanceof Optional) {
            encode(b, ((Optional<?>) v).orElse(null), depth + 1);
        } else if (v.getClass().isArray()) {
            b.append('[');
            for (int i = 0, n = Array.getLength(v); i < n; i++) {
                if (i > 0) b.append(',');
                encode(b, Array.get(v, i), depth + 1);
            }
            b.append(']');
        } else if (v instanceof Map) {
            b.append('{');
            String sep = "";
            for (Map.Entry<?, ?> e : ((Map<?, ?>) v).entrySet()) {
                b.append(sep);
                text(b, String.valueOf(e.getKey()));
                b.append(':');
                encode(b, e.getValue(), depth + 1);
                sep = ",";
            }
            b.append('}');
        } else if (v instanceof Iterable || v instanceof java.util.stream.BaseStream) {
            Iterator<?> it = v instanceof Iterable ? ((Iterable<?>) v).iterator() : ((java.util.stream.BaseStream<?, ?>) v).iterator();
            List<String> items = new ArrayList<>();
            while (it.hasNext()) {
                StringBuilder x = new StringBuilder();
                encode(x, it.next(), depth + 1);
                items.add(x.toString());
            }
            if (v instanceof Set && !(v instanceof LinkedHashSet) && !(v instanceof SortedSet)) Collections.sort(items);
            b.append('[').append(String.join(",", items)).append(']');
        } else if (v.getClass().getName().equals("kotlin.Unit")) {
            b.append("null");
        } else {
            // Records, data classes and plain objects: their fields.
            List<Field> fields = new ArrayList<>();
            for (Class<?> k = v.getClass(); k != null && k != Object.class; k = k.getSuperclass())
                for (Field f : k.getDeclaredFields()) if (!Modifier.isStatic(f.getModifiers()) && !f.isSynthetic()) fields.add(f);
            StringBuilder o = new StringBuilder("{");
            try {
                for (Field f : fields) {
                    f.setAccessible(true);
                    if (o.length() > 1) o.append(',');
                    text(o, f.getName());
                    o.append(':');
                    encode(o, f.get(v), depth + 1);
                }
                b.append(o).append('}');
            } catch (RuntimeException e) { // a JDK class that is closed to reflection
                b.append("{\"$opaque\":\"").append(v.getClass().getSimpleName()).append("\"}");
            }
        }
    }

    static String encode(Object v) throws IllegalAccessException {
        StringBuilder b = new StringBuilder();
        encode(b, v, 0);
        return b.toString();
    }

    // ---------------------------------------------------------- arguments

    static long integer(Object v, long lo, long hi, Type t) {
        double d = v instanceof Number ? ((Number) v).doubleValue() : Double.NaN;
        if (!(v instanceof Number) || d != Math.rint(d)) throw new Fail("cannot pass " + v + " as " + t.getTypeName());
        long n = ((Number) v).longValue();
        if (n < lo || n > hi) throw new Fail(n + " does not fit " + t.getTypeName());
        return n;
    }

    /** A JSON value as an argument of declared type t. */
    static Object decode(Type t, Object v) {
        if (t instanceof WildcardType) return decode(((WildcardType) t).getUpperBounds()[0], v);
        if (t instanceof TypeVariable) return v;
        if (t instanceof GenericArrayType) return array(((GenericArrayType) t).getGenericComponentType(), Object.class, v);
        Class<?> c = (Class<?>) (t instanceof ParameterizedType ? ((ParameterizedType) t).getRawType() : t);
        if (v == null) {
            if (c.isPrimitive()) throw new Fail("cannot pass null as " + c.getName());
            return null;
        }
        if (c == int.class || c == Integer.class) return (int) integer(v, Integer.MIN_VALUE, Integer.MAX_VALUE, c);
        if (c == long.class || c == Long.class) return integer(v, Long.MIN_VALUE, Long.MAX_VALUE, c);
        if (c == short.class || c == Short.class) return (short) integer(v, Short.MIN_VALUE, Short.MAX_VALUE, c);
        if (c == byte.class || c == Byte.class) return (byte) integer(v, Byte.MIN_VALUE, Byte.MAX_VALUE, c);
        if ((c == double.class || c == Double.class) && v instanceof Number) return ((Number) v).doubleValue();
        if ((c == float.class || c == Float.class) && v instanceof Number) return ((Number) v).floatValue();
        if ((c == boolean.class || c == Boolean.class) && v instanceof Boolean) return v;
        if ((c == char.class || c == Character.class) && v instanceof String && ((String) v).length() == 1) return ((String) v).charAt(0);
        if (c.isArray()) return array(c.getComponentType(), c.getComponentType(), v);
        if (v instanceof List && c.isAssignableFrom(ArrayList.class) || v instanceof List && Collection.class.isAssignableFrom(c)) {
            Type e = t instanceof ParameterizedType ? ((ParameterizedType) t).getActualTypeArguments()[0] : Object.class;
            Collection<Object> out = Set.class.isAssignableFrom(c) ? new LinkedHashSet<>() : c.isAssignableFrom(ArrayList.class) ? new ArrayList<>() : new ArrayDeque<>();
            for (Object x : (List<?>) v) out.add(decode(e, x));
            if (c.isInstance(out)) return out;
        }
        if (v instanceof Map && c.isAssignableFrom(LinkedHashMap.class)) {
            if (!(t instanceof ParameterizedType)) return v;
            Map<Object, Object> out = new LinkedHashMap<>();
            for (Map.Entry<?, ?> e : ((Map<?, ?>) v).entrySet()) out.put(e.getKey(), decode(((ParameterizedType) t).getActualTypeArguments()[1], e.getValue()));
            return out;
        }
        if (c.isInstance(v)) return v;
        throw new Fail("cannot pass " + v + " as " + t.getTypeName());
    }

    static Object array(Type elem, Class<?> raw, Object v) {
        if (!(v instanceof List)) throw new Fail("cannot pass " + v + " as an array");
        List<?> l = (List<?>) v;
        Object out = Array.newInstance(raw, l.size());
        for (int i = 0; i < l.size(); i++) Array.set(out, i, decode(elem, l.get(i)));
        return out;
    }

    // ----------------------------------------------------- finding methods

    /** "java.util.List<Integer>" -> "list", "Int?" -> "int", "int..." -> "int[]". */
    static String simple(String t) {
        t = t.replaceAll("<.*>", "").replace("...", "[]").replace("?", "").replaceAll("^.*\\.", "").toLowerCase(Locale.ROOT);
        if (t.startsWith("vararg ")) t = t.substring(7) + "[]";
        if (t.endsWith("array") && t.length() > 5) t = t.substring(0, t.length() - 5) + "[]";
        return t.equals("integer") ? "int" : t.equals("character") ? "char" : t;
    }

    static Method resolve(Path src, String name, int arity) throws IOException {
        String text = new String(Files.readAllBytes(src), StandardCharsets.UTF_8);
        Matcher p = Pattern.compile("(?m)^\\s*package\\s+([\\w.`]+)").matcher(text);
        String pkg = p.find() ? p.group(1).replace("`", "") + "." : "";
        String file = src.getFileName().toString();
        String stem = file.substring(0, file.lastIndexOf('.'));
        List<String> names = new ArrayList<>();
        if (file.endsWith(".kt")) {
            Matcher j = Pattern.compile("@file:(?:\\[\\s*)?JvmName\\(\\s*(?:name\\s*=\\s*)?\"(\\w+)\"").matcher(text);
            String s = stem.replaceAll("[^\\w$]", "_");
            names.add(j.find() ? j.group(1) : (Character.isDigit(s.charAt(0)) ? "_" + s : Character.toUpperCase(s.charAt(0)) + s.substring(1)) + "Kt");
        } else {
            names.add(stem);
            Matcher c = Pattern.compile("\\b(?:class|interface|enum|record)\\s+(\\w+)").matcher(text);
            while (c.find()) names.add(c.group(1));
        }
        String[] want = Optional.ofNullable(System.getenv("ZA_PARAM_TYPES")).orElse("").split(";");
        Method best = null;
        int bestScore = -1;
        for (String n : names) {
            Class<?> c;
            try {
                c = Class.forName(pkg + n);
            } catch (ClassNotFoundException e) {
                continue;
            } catch (Throwable e) {
                Throwable cause = e.getCause() == null ? e : e.getCause();
                fail("cannot load " + pkg + n + ": " + cause);
                return null;
            }
            for (Method m : c.getDeclaredMethods()) {
                if (!m.getName().equals(name) || !Modifier.isStatic(m.getModifiers()) || m.getParameterCount() != arity || m.isSynthetic()) continue;
                int score = 0;
                for (int i = 0; i < arity && i < want.length; i++) if (simple(want[i]).equals(simple(m.getParameterTypes()[i].getSimpleName()))) score++;
                if (score > bestScore) { best = m; bestScore = score; }
            }
            if (best != null) return best;
        }
        fail("no static method '" + name + "' with " + arity + " parameter(s) in " + src);
        return null;
    }

    // --------------------------------------------------------------- main

    static Object[] args(Method m, List<?> raw, int line) {
        Type[] types = m.getGenericParameterTypes();
        Object[] out = new Object[types.length];
        if (raw.size() != types.length) fail("case " + line + ": " + raw.size() + " argument(s) for " + types.length + " parameter(s)");
        for (int i = 0; i < out.length; i++) {
            try {
                out[i] = decode(types[i], raw.get(i));
            } catch (Fail e) {
                fail("case " + line + ", argument " + (i + 1) + ": " + e.getMessage());
            }
        }
        return out;
    }

    public static void main(String[] argv) throws Throwable {
        if (argv.length < 5) fail("usage: ZaRecord <run|bench> <source> <method> <cases> <out> [iterations]");
        String mode = argv[0];
        List<List<?>> raws = new ArrayList<>();
        for (String line : Files.readAllLines(Paths.get(argv[3]), StandardCharsets.UTF_8))
            if (!line.trim().isEmpty()) raws.add((List<?>) ((Map<?, ?>) new Parser(line).value()).get("args"));
        PrintStream err = System.err;
        System.setOut(err); // user code may print
        Method m = resolve(Paths.get(argv[1]), argv[2], raws.isEmpty() ? 0 : raws.get(0).size());
        m.setAccessible(true);
        Path out = Paths.get(argv[4]);

        if (mode.equals("run")) {
            boolean effects = "1".equals(System.getenv("ZA_EFFECTS"));
            String start = System.getenv("ZA_START");
            int first = start == null || start.isEmpty() ? 0 : Integer.parseInt(start);
            Files.write(out.resolveSibling("runtime.txt"), ("java " + System.getProperty("java.version") + "\n").getBytes(StandardCharsets.UTF_8));
            try (OutputStream w = new FileOutputStream(out.toFile(), first > 0)) {
                for (int i = first; i < raws.size(); i++) {
                    Object[] a = args(m, raws.get(i), i + 1);
                    String before = effects ? encode(a) : "";
                    ByteArrayOutputStream printed = new ByteArrayOutputStream();
                    if (effects) System.setOut(new PrintStream(printed, true, "UTF-8"));
                    StringBuilder rec = new StringBuilder();
                    try {
                        rec.append("{\"ok\":").append(encode(m.invoke(null, a)));
                    } catch (InvocationTargetException e) {
                        Throwable t = e.getCause();
                        String msg = String.valueOf(t.getMessage());
                        rec = new StringBuilder("{\"err\":");
                        text(rec, t.getClass().getSimpleName().isEmpty() ? "Exception" : t.getClass().getSimpleName());
                        rec.append(",\"msg\":");
                        text(rec, msg.length() > 200 ? msg.substring(0, 200) : msg);
                    }
                    if (effects) {
                        System.out.flush();
                        System.setOut(err);
                        String after = encode(a);
                        if (!after.equals(before)) rec.append(",\"mut\":").append(after);
                        if (printed.size() > 0) text(rec.append(",\"out\":"), printed.toString("UTF-8"));
                    }
                    w.write(rec.append("}\n").toString().getBytes(StandardCharsets.UTF_8));
                }
            }
        } else if (mode.equals("bench")) {
            int iters = argv.length > 5 ? Integer.parseInt(argv[5]) : 1;
            Object[][] cases = new Object[raws.size()][];
            for (int i = 0; i < cases.length; i++) cases[i] = args(m, raws.get(i), i + 1);
            // A method handle costs a few nanoseconds per call, less than reflection.
            MethodHandle h = MethodHandles.lookup().unreflect(m).asFixedArity();
            h = h.asSpreader(Object[].class, m.getParameterCount()).asType(MethodType.methodType(Object.class, Object[].class));
            long sink = pass(h, cases); // untimed warm-up
            long t0 = System.nanoTime();
            for (int i = 0; i < iters; i++) sink += pass(h, cases);
            long ns = System.nanoTime() - t0;
            Files.write(out, ("{\"cases\":" + cases.length + ",\"iterations\":" + iters + ",\"ns\":" + ns + ",\"sink\":" + sink + "}\n").getBytes(StandardCharsets.UTF_8));
        } else fail("unknown mode '" + mode + "'");
        System.err.flush();
        Runtime.getRuntime().halt(0); // threads the original started do not keep us here
    }

    static long pass(MethodHandle h, Object[][] cases) {
        long sink = 0;
        for (Object[] a : cases) {
            try {
                Object r = (Object) h.invokeExact(a);
                if (r != null) sink++;
            } catch (Throwable e) {
                sink--;
            }
        }
        return sink;
    }
}
