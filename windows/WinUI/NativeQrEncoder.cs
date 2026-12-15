using System.Text;

namespace AfterTake;

/// <summary>Small byte-mode QR Model 2 encoder, error correction level L, versions 1 through 6.</summary>
public static class NativeQrEncoder
{
    private static readonly int[] DataCodewords = [17, 32, 55, 80, 108, 136];
    private static readonly int[] EccPerBlock = [7, 10, 15, 20, 26, 18];

    public static bool[,] Encode(string value)
    {
        byte[] payload = Encoding.UTF8.GetBytes(value);
        int version = Enumerable.Range(1, 6).FirstOrDefault(v => 12 + payload.Length * 8 <= DataCodewords[v - 1] * 8);
        if (version == 0) throw new ArgumentException("The pairing text is too long for QR versions 1–6.", nameof(value));
        byte[] codewords = MakeCodewords(payload, version);
        bool[,] function = BuildFunctions(version, out bool[,] reserved);
        bool[,]? best = null;
        int bestScore = int.MaxValue;
        for (int mask = 0; mask < 8; mask++)
        {
            bool[,] candidate = (bool[,])function.Clone();
            DrawData(candidate, reserved, codewords, mask);
            DrawFormat(candidate, reserved, mask);
            int score = Penalty(candidate);
            if (score < bestScore) { bestScore = score; best = candidate; }
        }
        return best!;
    }

    private static byte[] MakeCodewords(byte[] payload, int version)
    {
        int cap = DataCodewords[version - 1] * 8;
        var bits = new List<bool>(cap);
        Append(bits, 0b0100, 4); // byte mode
        Append(bits, payload.Length, 8);
        foreach (byte b in payload) Append(bits, b, 8);
        for (int i = 0; i < Math.Min(4, cap - bits.Count); i++) bits.Add(false);
        while ((bits.Count & 7) != 0) bits.Add(false);
        var data = new List<byte>(DataCodewords[version - 1]);
        for (int i = 0; i < bits.Count; i += 8)
        {
            int b = 0; for (int j = 0; j < 8; j++) b = (b << 1) | (bits[i + j] ? 1 : 0); data.Add((byte)b);
        }
        for (int pad = 0; data.Count < DataCodewords[version - 1]; pad++) data.Add((byte)((pad & 1) == 0 ? 0xEC : 0x11));

        int blockCount = version == 6 ? 2 : 1;
        int blockData = data.Count / blockCount;
        int eccCount = EccPerBlock[version - 1];
        var blocks = new byte[blockCount][];
        for (int block = 0; block < blockCount; block++)
        {
            byte[] part = data.Skip(block * blockData).Take(blockData).ToArray();
            blocks[block] = [.. part, .. ReedSolomon(part, eccCount)];
        }
        var result = new List<byte>(data.Count + blockCount * eccCount);
        for (int i = 0; i < blockData; i++) for (int b = 0; b < blockCount; b++) result.Add(blocks[b][i]);
        for (int i = 0; i < eccCount; i++) for (int b = 0; b < blockCount; b++) result.Add(blocks[b][blockData + i]);
        return result.ToArray();
    }

    private static void Append(List<bool> bits, int value, int count)
    {
        for (int i = count - 1; i >= 0; i--) bits.Add(((value >> i) & 1) != 0);
    }

    private static byte[] ReedSolomon(byte[] data, int degree)
    {
        var generator = new byte[] { 1 };
        for (int i = 0; i < degree; i++)
        {
            var next = new byte[generator.Length + 1];
            byte root = Exp(i);
            for (int j = 0; j < generator.Length; j++)
            {
                next[j] ^= generator[j];
                next[j + 1] ^= Multiply(generator[j], root);
            }
            generator = next;
        }
        var rem = new byte[degree];
        foreach (byte b in data)
        {
            byte factor = (byte)(b ^ rem[0]);
            Array.Copy(rem, 1, rem, 0, degree - 1);
            rem[^1] = 0;
            for (int i = 0; i < degree; i++) rem[i] ^= Multiply(generator[i + 1], factor);
        }
        return rem;
    }

    private static byte Exp(int power)
    {
        int x = 1;
        for (int i = 0; i < power; i++) { x <<= 1; if ((x & 0x100) != 0) x ^= 0x11D; }
        return (byte)x;
    }

    private static byte Multiply(byte a, byte b)
    {
        int product = 0, x = a, y = b;
        while (y != 0) { if ((y & 1) != 0) product ^= x; y >>= 1; x <<= 1; if ((x & 0x100) != 0) x ^= 0x11D; }
        return (byte)product;
    }

    private static bool[,] BuildFunctions(int version, out bool[,] reserved)
    {
        int size = 17 + version * 4;
        var modules = new bool[size, size]; reserved = new bool[size, size];
        bool[,] used = reserved;
        void Set(int x, int y, bool dark) { modules[y, x] = dark; used[y, x] = true; }
        void Finder(int cx, int cy)
        {
            for (int dy = -1; dy <= 7; dy++) for (int dx = -1; dx <= 7; dx++)
            {
                int x = cx + dx, y = cy + dy;
                if (x < 0 || y < 0 || x >= size || y >= size) continue;
                bool inside = dx is >= 0 and <= 6 && dy is >= 0 and <= 6;
                bool dark = inside && (dx == 0 || dx == 6 || dy == 0 || dy == 6 || (dx is >= 2 and <= 4 && dy is >= 2 and <= 4));
                Set(x, y, dark);
            }
        }
        Finder(0, 0); Finder(size - 7, 0); Finder(0, size - 7);
        for (int i = 8; i < size - 8; i++) { Set(6, i, (i & 1) == 0); Set(i, 6, (i & 1) == 0); }
        int[] centers = version switch { 1 => [], 2 => [18], 3 => [22], 4 => [26], 5 => [30], _ => [6, 34] };
        foreach (int cy in centers) foreach (int cx in centers)
        {
            if (used[cy, cx]) continue;
            for (int dy = -2; dy <= 2; dy++) for (int dx = -2; dx <= 2; dx++)
                Set(cx + dx, cy + dy, Math.Max(Math.Abs(dx), Math.Abs(dy)) != 1);
        }
        // Reserve both format-information strips and the fixed dark module.
        for (int i = 0; i <= 5; i++) used[i, 8] = true;
        used[7, 8] = used[8, 8] = used[8, 7] = true;
        for (int i = 9; i < 15; i++) used[8, 14 - i] = true;
        for (int i = 0; i < 8; i++) used[8, size - 1 - i] = true;
        for (int i = 8; i < 15; i++) used[size - 15 + i, 8] = true;
        Set(8, size - 8, true);
        return modules;
    }

    private static void DrawData(bool[,] matrix, bool[,] reserved, byte[] codewords, int mask)
    {
        int size = matrix.GetLength(0), bit = 0;
        bool upward = true;
        for (int right = size - 1; right >= 1; right -= 2)
        {
            if (right == 6) right = 5;
            for (int vert = 0; vert < size; vert++)
            {
                int y = upward ? size - 1 - vert : vert;
                for (int offset = 0; offset < 2; offset++)
                {
                    int x = right - offset;
                    if (reserved[y, x]) continue;
                    bool value = bit < codewords.Length * 8 && ((codewords[bit >> 3] >> (7 - (bit & 7))) & 1) != 0;
                    if (Mask(mask, x, y)) value = !value;
                    matrix[y, x] = value; bit++;
                }
            }
            upward = !upward;
        }
    }

    private static bool Mask(int mask, int x, int y) => mask switch
    {
        0 => (x + y) % 2 == 0,
        1 => y % 2 == 0,
        2 => x % 3 == 0,
        3 => (x + y) % 3 == 0,
        4 => (y / 2 + x / 3) % 2 == 0,
        5 => x * y % 2 + x * y % 3 == 0,
        6 => (x * y % 2 + x * y % 3) % 2 == 0,
        _ => ((x + y) % 2 + x * y % 3) % 2 == 0
    };

    private static void DrawFormat(bool[,] matrix, bool[,] reserved, int mask)
    {
        int size = matrix.GetLength(0);
        int data = (0b01 << 3) | mask; // L error correction level
        int rem = data;
        for (int i = 0; i < 10; i++) rem = (rem << 1) ^ (((rem >> 9) & 1) * 0x537);
        int bits = ((data << 10) | rem) ^ 0x5412;
        bool At(int i) => ((bits >> i) & 1) != 0;
        for (int i = 0; i <= 5; i++) matrix[i, 8] = At(i);
        matrix[7, 8] = At(6); matrix[8, 8] = At(7); matrix[8, 7] = At(8);
        for (int i = 9; i < 15; i++) matrix[8, 14 - i] = At(i);
        for (int i = 0; i < 8; i++) matrix[8, size - 1 - i] = At(i);
        for (int i = 8; i < 15; i++) matrix[size - 15 + i, 8] = At(i);
        matrix[size - 8, 8] = true;
    }

    private static int Penalty(bool[,] m)
    {
        int n = m.GetLength(0), score = 0, dark = 0;
        for (int y = 0; y < n; y++) for (int x = 0; x < n; x++) if (m[y, x]) dark++;
        for (int axis = 0; axis < 2; axis++)
        {
            for (int line = 0; line < n; line++)
            {
                int run = 1;
                for (int i = 1; i < n; i++)
                {
                    bool a = axis == 0 ? m[line, i - 1] : m[i - 1, line];
                    bool b = axis == 0 ? m[line, i] : m[i, line];
                    if (a == b) run++;
                    else { if (run >= 5) score += 3 + run - 5; run = 1; }
                }
                if (run >= 5) score += 3 + run - 5;
                for (int i = 0; i <= n - 11; i++)
                {
                    bool before = true, after = true;
                    for (int j = 0; j < 11; j++)
                    {
                        bool actual = axis == 0 ? m[line, i + j] : m[i + j, line];
                        bool hasFinder = j is 0 or 2 or 3 or 4 or 6;
                        bool hasQuietFinder = j is 4 or 6 or 7 or 8 or 10;
                        if (actual != hasFinder) before = false;
                        if (actual != hasQuietFinder) after = false;
                    }
                    if (before || after) score += 40;
                }
            }
        }
        for (int y = 0; y < n - 1; y++) for (int x = 0; x < n - 1; x++)
            if (m[y, x] == m[y, x + 1] && m[y, x] == m[y + 1, x] && m[y, x] == m[y + 1, x + 1]) score += 3;
        int percent = dark * 100 / (n * n);
        score += Math.Abs(percent - 50) / 5 * 10;
        return score;
    }
}
