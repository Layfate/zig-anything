using System.Collections.Generic;
using System.Text;
using System.Threading.Tasks;

namespace Acme.Tools
{
    /// <summary>Sample functions, the same in every language under tests/langs.</summary>
    public static class Text
    {
        /// <summary>ASCII letters and digits in lower case; everything else becomes one dash.</summary>
        public static string slugify(string text)
        {
            var output = new StringBuilder();
            foreach (char c in text)
            {
                if (char.IsAsciiLetterOrDigit(c)) output.Append(char.ToLowerInvariant(c));
                else if (output.Length > 0 && output[^1] != '-') output.Append('-');
            }
            return output.ToString().TrimEnd('-');
        }

        public static double mean(IReadOnlyList<double> xs)
        {
            if (xs.Count == 0) throw new ArgumentException("no values");
            double sum = 0;
            foreach (double x in xs) sum += x;
            return sum / xs.Count;
        }

        public static void scale(double[] xs, double by)
        {
            for (int i = 0; i < xs.Length; i++) xs[i] *= by;
        }

        internal static string? Longest(List<string> words)
        {
            string? best = null;
            foreach (var w in words) if (best == null || w.Length > best.Length) best = w;
            Console.WriteLine($"longest: {best}");
            return best;
        }

        public static async Task<int> CountChar(string text, char wanted, bool ignoreCase = false)
        {
            await Task.Yield();
            return text.Count(c => c == wanted || ignoreCase && char.ToLower(c) == char.ToLower(wanted));
        }

        public static int Half(int? n) => (n ?? 100) / 2;

        public static string Half(string s) => s.Substring(s.Length / 2);

        /// <summary>Ends the whole program for one input.</summary>
        public static byte Limited(byte n)
        {
            if (n == 0) Environment.FailFast(null);
            return checked((byte)(n + 1));
        }
    }

    public static class Program
    {
        public static void Main() => Console.WriteLine(Text.slugify("Hello, World!"));
    }
}
