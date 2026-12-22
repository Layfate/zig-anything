public static class Helper
{
    public static string Exclaim(int times) => new string((char)33, Math.Clamp(times, 0, 3));
}
