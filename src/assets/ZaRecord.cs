// ZigAnything recorder for C# (.NET 6+), compiled together with the original.
// usage: ZaRecord <run|bench> <source> <method> <cases.jsonl> <out> [iterations]
// The protocol and the ZA_* variables are described in docs/ARCHITECTURE.md.
#nullable disable
using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Linq.Expressions;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading.Tasks;

public static class ZaRecord
{
    sealed class Fail : Exception { public Fail(string m) : base(m) { } }

    static void Die(string msg)
    {
        Console.Error.WriteLine("zig-anything recorder: " + msg);
        Console.Error.Flush();
        Environment.Exit(86);
    }

    // ---------------------------------------------------------------- output

    static void Text(StringBuilder b, string s)
    {
        for (int i = 0; i < s.Length; i++)
        {
            if (!char.IsSurrogate(s[i])) continue;
            if (char.IsHighSurrogate(s[i]) && i + 1 < s.Length && char.IsLowSurrogate(s[i + 1])) { i++; continue; }
            Bytes(b, s); // half a surrogate pair is not Unicode text
            return;
        }
        b.Append('"');
        foreach (char c in s)
        {
            if (c == '"' || c == '\\') b.Append('\\').Append(c);
            else if (c < 0x20) b.Append("\\u").Append(((int)c).ToString("x4"));
            else b.Append(c);
        }
        b.Append('"');
    }

    // {"$bytes":[...]}: the string's bytes, lone surrogates as WTF-8.
    static void Bytes(StringBuilder b, string s)
    {
        var o = new List<int>();
        for (int i = 0; i < s.Length; i++)
        {
            int c = s[i];
            if (char.IsHighSurrogate(s[i]) && i + 1 < s.Length && char.IsLowSurrogate(s[i + 1]))
                foreach (byte x in Encoding.UTF8.GetBytes(s.Substring(i++, 2))) o.Add(x);
            else if (char.IsSurrogate(s[i])) { o.Add(0xE0 | c >> 12); o.Add(0x80 | c >> 6 & 63); o.Add(0x80 | c & 63); }
            else foreach (byte x in Encoding.UTF8.GetBytes(s, i, 1)) o.Add(x);
        }
        b.Append("{\"$bytes\":[").Append(string.Join(",", o)).Append("]}");
    }

    static void Encode(StringBuilder b, object v, int depth = 0)
    {
        if (depth > 200) { b.Append("{\"$opaque\":\"depth\"}"); return; }
        switch (v)
        {
            case null: b.Append("null"); return;
            case bool x: b.Append(x ? "true" : "false"); return;
            case string x: Text(b, x); return;
            case char x: Text(b, x.ToString()); return;
            case float x: Encode(b, (double)x, depth); return;
            case double x:
                if (double.IsNaN(x)) b.Append("{\"$num\":\"NaN\"}");
                else if (double.IsInfinity(x)) b.Append(x > 0 ? "{\"$num\":\"Infinity\"}" : "{\"$num\":\"-Infinity\"}");
                else b.Append(x.ToString("R", CultureInfo.InvariantCulture));
                return;
            case Enum x: Text(b, x.ToString()); return;
            case sbyte or byte or short or ushort or int or uint or long or ulong or nint or nuint or decimal or System.Numerics.BigInteger:
                b.Append(((IFormattable)v).ToString(null, CultureInfo.InvariantCulture)); return;
            case Delegate or Type: b.Append("{\"$opaque\":\"").Append(v.GetType().Name).Append("\"}"); return;
            case StringBuilder x: Text(b, x.ToString()); return;
            case IDictionary d:
                b.Append('{');
                string sep = "";
                foreach (DictionaryEntry e in d)
                {
                    b.Append(sep);
                    Text(b, Convert.ToString(e.Key, CultureInfo.InvariantCulture));
                    b.Append(':');
                    Encode(b, e.Value, depth + 1);
                    sep = ",";
                }
                b.Append('}');
                return;
            case ITuple t: Items(b, Enumerable.Range(0, t.Length).Select(i => t[i]), depth); return;
            case IEnumerable e: Items(b, e, depth); return;
        }
        var type = v.GetType();
        if (type.Namespace == "System") { Text(b, Convert.ToString(v, CultureInfo.InvariantCulture)); return; }
        // Records, structs and classes: public properties and fields.
        b.Append('{');
        string comma = "";
        const BindingFlags pub = BindingFlags.Public | BindingFlags.Instance;
        foreach (var p in type.GetProperties(pub).Where(p => p.GetIndexParameters().Length == 0).Select(p => (p.Name, p.GetValue(v)))
            .Concat(type.GetFields(pub).Select(f => (f.Name, f.GetValue(v)))))
        {
            b.Append(comma);
            Text(b, p.Item1);
            b.Append(':');
            Encode(b, p.Item2, depth + 1);
            comma = ",";
        }
        b.Append('}');
    }

    static void Items(StringBuilder b, IEnumerable items, int depth)
    {
        var parts = new List<string>();
        foreach (object x in items) { var o = new StringBuilder(); Encode(o, x, depth + 1); parts.Add(o.ToString()); }
        var t = items.GetType();
        if (t.IsGenericType && t.GetGenericTypeDefinition() == typeof(HashSet<>)) parts.Sort(string.CompareOrdinal);
        b.Append('[').Append(string.Join(",", parts)).Append(']');
    }

    static string Encode(object v) { var b = new StringBuilder(); Encode(b, v); return b.ToString(); }

    // ------------------------------------------------------------- arguments

    static object Decode(Type t, JsonElement v)
    {
        var inner = Nullable.GetUnderlyingType(t);
        if (v.ValueKind == JsonValueKind.Null)
        {
            if (t.IsValueType && inner == null) throw new Fail("cannot pass null as " + t.Name);
            return null;
        }
        if (inner != null) return Decode(inner, v);
        if (t == typeof(object)) return Natural(v);
        if (t == typeof(string) && v.ValueKind == JsonValueKind.String) return v.GetString();
        if (t == typeof(bool) && (v.ValueKind == JsonValueKind.True || v.ValueKind == JsonValueKind.False)) return v.GetBoolean();
        if (t == typeof(char) && v.ValueKind == JsonValueKind.String && v.GetString().Length == 1) return v.GetString()[0];
        if (t == typeof(double) || t == typeof(float))
        {
            if (v.ValueKind == JsonValueKind.Object && v.TryGetProperty("$num", out var tag))
            {
                double d = tag.GetString() == "NaN" ? double.NaN : tag.GetString() == "Infinity" ? double.PositiveInfinity : double.NegativeInfinity;
                return t == typeof(float) ? (object)(float)d : d;
            }
            if (v.ValueKind == JsonValueKind.Number) return t == typeof(float) ? (object)(float)v.GetDouble() : v.GetDouble();
        }
        if (t.IsEnum && v.ValueKind == JsonValueKind.String) return Enum.Parse(t, v.GetString(), true);
        if (t.IsPrimitive || t == typeof(decimal))
        {
            if (v.ValueKind == JsonValueKind.Number)
            {
                try
                {
                    decimal n = v.TryGetDecimal(out var m) ? m : (decimal)v.GetDouble();
                    if (t == typeof(decimal)) return n;
                    if (n == decimal.Truncate(n)) return Convert.ChangeType(n, t, CultureInfo.InvariantCulture);
                }
                catch (OverflowException) { throw new Fail(v + " does not fit " + t.Name); }
            }
            throw new Fail("cannot pass " + v + " as " + t.Name);
        }
        if (v.ValueKind == JsonValueKind.Array)
        {
            var elem = t.IsArray ? t.GetElementType() : t.IsGenericType ? t.GetGenericArguments()[0] : typeof(object);
            var arr = Array.CreateInstance(elem, v.GetArrayLength());
            int i = 0;
            foreach (var x in v.EnumerateArray()) arr.SetValue(Decode(elem, x), i++);
            if (t.IsInstanceOfType(arr)) return arr;
            return Activator.CreateInstance(t, arr); // List<T>, HashSet<T>, Queue<T>, ...
        }
        if (v.ValueKind == JsonValueKind.Object && t.IsGenericType && t.GetGenericArguments().Length == 2 && t.GetGenericArguments()[0] == typeof(string))
        {
            var d = (IDictionary)Activator.CreateInstance(typeof(Dictionary<,>).MakeGenericType(t.GetGenericArguments()));
            foreach (var p in v.EnumerateObject()) d[p.Name] = Decode(t.GetGenericArguments()[1], p.Value);
            if (t.IsInstanceOfType(d)) return d;
        }
        throw new Fail("cannot pass " + v + " as " + t.Name);
    }

    static object Natural(JsonElement v) => v.ValueKind switch
    {
        JsonValueKind.String => v.GetString(),
        JsonValueKind.True => true,
        JsonValueKind.False => false,
        JsonValueKind.Number => v.TryGetInt32(out var i) ? i : v.TryGetInt64(out var l) ? l : v.GetDouble(),
        JsonValueKind.Array => v.EnumerateArray().Select(Natural).ToArray(),
        JsonValueKind.Object => v.TryGetProperty("$num", out _) ? Decode(typeof(double), v) : v.EnumerateObject().ToDictionary(p => p.Name, p => Natural(p.Value)),
        _ => null,
    };

    // --------------------------------------------------------------- resolve

    static readonly Dictionary<string, string> Alias = new()
    {
        ["int"] = "int32", ["long"] = "int64", ["short"] = "int16", ["byte"] = "byte", ["sbyte"] = "sbyte", ["uint"] = "uint32", ["ulong"] = "uint64",
        ["ushort"] = "uint16", ["float"] = "single", ["bool"] = "boolean",
    };

    static string Simple(string t)
    {
        t = Regex.Replace(t.Replace("params ", "").Replace("?", ""), "<.*>|`\\d+", "").ToLowerInvariant();
        t = t.Substring(t.LastIndexOf('.') + 1);
        string elem = t.EndsWith("[]") ? t.Substring(0, t.Length - 2) : t;
        return (Alias.TryGetValue(elem, out var full) ? full : elem) + t.Substring(elem.Length);
    }

    static MethodInfo Resolve(string src, string name, int arity)
    {
        var declared = Regex.Matches(File.ReadAllText(src), @"\b(?:class|struct|interface|record)\s+(\w+)").Select(m => m.Groups[1].Value).ToHashSet();
        var want = (Environment.GetEnvironmentVariable("ZA_PARAM_TYPES") ?? "").Split(';');
        var found = typeof(ZaRecord).Assembly.GetTypes()
            .Where(t => t != typeof(ZaRecord) && declared.Contains(t.Name.Split('`')[0]) && !t.ContainsGenericParameters)
            .SelectMany(t => t.GetMethods(BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.DeclaredOnly))
            .Where(m => m.Name == name && !m.IsGenericMethodDefinition && m.GetParameters().Length == arity)
            .OrderByDescending(m => m.GetParameters().Select((p, i) => i < want.Length && Simple(want[i]) == Simple((Nullable.GetUnderlyingType(p.ParameterType) ?? p.ParameterType).Name) ? 1 : 0).Sum())
            .FirstOrDefault();
        if (found == null) Die($"no static method '{name}' with {arity} parameter(s) in a non-generic type of {src}");
        return found;
    }

    // ------------------------------------------------------------------ main

    static object[] Args(MethodInfo m, JsonElement raw, int line)
    {
        var ps = m.GetParameters();
        var a = new object[ps.Length];
        for (int i = 0; i < a.Length; i++)
        {
            try { a[i] = Decode(ps[i].ParameterType, raw[i]); }
            catch (Exception e) { Die($"case {line}, argument {i + 1}: {e.Message}"); }
        }
        return a;
    }

    // The awaited result of a task; other values as they are.
    static object Settle(object v)
    {
        if (v == null) return null;
        var t = v.GetType();
        if (t.IsGenericType && t.GetGenericTypeDefinition() == typeof(ValueTask<>)) v = t.GetMethod("AsTask").Invoke(v, null);
        if (v is ValueTask vt) v = vt.AsTask();
        if (v is not Task task) return v;
        task.GetAwaiter().GetResult();
        var r = task.GetType().GetProperty("Result");
        return r == null || r.PropertyType.Name == "VoidTaskResult" ? null : r.GetValue(task);
    }

    public static int Main(string[] argv)
    {
        if (argv.Length < 5) Die("usage: ZaRecord <run|bench> <source> <method> <cases> <out> [iterations]");
        CultureInfo.CurrentCulture = CultureInfo.InvariantCulture;
        var utf8 = new UTF8Encoding(false);
        Console.SetError(new StreamWriter(Console.OpenStandardError(), utf8) { AutoFlush = true });
        Console.SetOut(Console.Error); // user code may print
        var raws = File.ReadAllLines(argv[3]).Where(l => l.Trim().Length > 0).Select(l => JsonDocument.Parse(l).RootElement.GetProperty("args")).ToArray();
        var m = Resolve(argv[1], argv[2], raws.Length == 0 ? 0 : raws[0].GetArrayLength());
        var output = argv[4];

        if (argv[0] == "run")
        {
            bool effects = Environment.GetEnvironmentVariable("ZA_EFFECTS") == "1";
            int.TryParse(Environment.GetEnvironmentVariable("ZA_START"), out int first);
            try { File.WriteAllText(Path.Combine(Path.GetDirectoryName(output), "runtime.txt"), "dotnet " + Environment.Version + "\n"); }
            catch (IOException) { } // a parallel run is writing the same text
            using var w = new StreamWriter(output, first > 0, utf8) { NewLine = "\n", AutoFlush = true };
            for (int i = first; i < raws.Length; i++)
            {
                var a = Args(m, raws[i], i + 1);
                string before = effects ? Encode(a) : "";
                var printed = new StringWriter { NewLine = "\n" }; // the same on every platform
                if (effects) Console.SetOut(printed);
                var rec = new StringBuilder();
                try
                {
                    string ok = Encode(Settle(m.Invoke(null, BindingFlags.DoNotWrapExceptions, null, a, null)));
                    rec.Append("{\"ok\":").Append(ok);
                }
                catch (Exception e)
                {
                    rec.Clear().Append("{\"err\":");
                    Text(rec, e.GetType().Name);
                    rec.Append(",\"msg\":");
                    Text(rec, e.Message.Length > 200 ? e.Message.Substring(0, 200) : e.Message);
                }
                Console.SetOut(Console.Error);
                if (effects)
                {
                    string after = Encode(a);
                    if (after != before) rec.Append(",\"mut\":").Append(after);
                    if (printed.ToString().Length > 0) Text(rec.Append(",\"out\":"), printed.ToString());
                }
                w.WriteLine(rec.Append('}').ToString());
            }
        }
        else if (argv[0] == "bench")
        {
            int iters = argv.Length > 5 ? int.Parse(argv[5]) : 1;
            var cases = raws.Select((r, i) => Args(m, r, i + 1)).ToArray();
            // A compiled delegate, so reflection is not part of the timing.
            var p = Expression.Parameter(typeof(object[]));
            var call = Expression.Call(m, m.GetParameters().Select((q, i) => Expression.Convert(Expression.ArrayIndex(p, Expression.Constant(i)), q.ParameterType)));
            bool isTask = typeof(Task).IsAssignableFrom(m.ReturnType) || m.ReturnType.Name.StartsWith("ValueTask");
            Action<object[]> f;
            if (isTask)
            {
                var g = Expression.Lambda<Func<object[], object>>(Expression.Convert(call, typeof(object)), p).Compile();
                f = a => Settle(g(a));
            }
            else f = Expression.Lambda<Action<object[]>>(call, p).Compile();
            void Pass() { foreach (var a in cases) { try { f(a); } catch (Exception) { } } }
            Pass(); // untimed warm-up
            var watch = Stopwatch.StartNew();
            for (int i = 0; i < iters; i++) Pass();
            watch.Stop();
            long ns = (long)(watch.ElapsedTicks * (1e9 / Stopwatch.Frequency));
            File.WriteAllText(output, $"{{\"cases\":{cases.Length},\"iterations\":{iters},\"ns\":{ns}}}\n");
        }
        else Die("unknown mode '" + argv[0] + "'");
        Environment.Exit(0); // threads the original started do not keep us here
        return 0;
    }
}
