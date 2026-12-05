# game_subtitle_overlay - subtitle window. Stage 1: stepped by global hotkeys.
# Stage 2: reads the game text under the window (Windows OCR) and follows it automatically.
# Target: Windows 11, Windows PowerShell 5.1 (built in). Start with run_overlay.bat.
# Keep this file ASCII only: PowerShell 5.1 reads a .ps1 without BOM as ANSI.
# Korean text comes only from data\*.json, which is read as UTF-8.
# -Test (v43, test_marks.bat): read the saved pictures in marks\ (or -TestDir) two ways, write ocr_test.txt, quit.

param([switch]$Test, [string]$TestDir = '')

$ErrorActionPreference = 'Stop'

try {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    # Small C# form: no border, never takes focus from the game, always on top, global hotkeys.
    # C# 5 syntax only (the compiler that ships with Windows).
    $cs = @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public class OverlayForm : Form
{
    [DllImport("user32.dll")] static extern bool RegisterHotKey(IntPtr hWnd, int id, uint mods, uint vk);
    [DllImport("user32.dll")] static extern bool UnregisterHotKey(IntPtr hWnd, int id);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] static extern bool SetWindowDisplayAffinity(IntPtr hWnd, uint affinity);

    // Leave this window out of screen captures, so the game text under it can be read (Windows 10 2004+).
    public bool HideFromCapture() { return SetWindowDisplayAffinity(Handle, 0x00000011); }
    // v54: capture mode, to take a screenshot with the subtitle in it (the reading is paused meanwhile).
    public bool ShowToCapture() { return SetWindowDisplayAffinity(Handle, 0x00000000); }

    [StructLayout(LayoutKind.Sequential)] struct RECT { public int L, T, R, B; }
    [StructLayout(LayoutKind.Sequential)] struct POINT { public int X, Y; }
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern bool GetClientRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] static extern bool ClientToScreen(IntPtr h, ref POINT p);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] static extern bool IsWindow(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);

    public static IntPtr Foreground() { return GetForegroundWindow(); }

    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
    // Give the keyboard back to a window (the game) after a dialog of ours had it.
    public static bool FocusWindow(IntPtr h) { return h != IntPtr.Zero && SetForegroundWindow(h); }

    public static int ProcessIdOf(IntPtr h)
    {
        uint pid;
        GetWindowThreadProcessId(h, out pid);
        return (int)pid;
    }

    // { x, y, width, height } of the inside of a window in screen pixels, or null (closed / minimized).
    public static int[] ClientBox(IntPtr h)
    {
        if (h == IntPtr.Zero || !IsWindow(h) || IsIconic(h)) return null;
        RECT r;
        if (!GetClientRect(h, out r)) return null;
        POINT p = new POINT();
        if (!ClientToScreen(h, ref p)) return null;
        return new int[] { p.X, p.Y, r.R - r.L, r.B - r.T };
    }

    // Edit distance.
    public static int Lev(string a, string b)
    {
        int n = a.Length, m = b.Length;
        if (n == 0) return m;
        if (m == 0) return n;
        int[] prev = new int[m + 1];
        int[] cur = new int[m + 1];
        for (int j = 0; j <= m; j++) prev[j] = j;
        for (int i = 1; i <= n; i++)
        {
            cur[0] = i;
            for (int j = 1; j <= m; j++)
            {
                int cost = a[i - 1] == b[j - 1] ? 0 : 1;
                int v = prev[j] + 1;
                if (cur[j - 1] + 1 < v) v = cur[j - 1] + 1;
                if (prev[j - 1] + cost < v) v = prev[j - 1] + cost;
                cur[j] = v;
            }
            int[] t = prev; prev = cur; cur = t;
        }
        return prev[m];
    }

    // Near-white pixels (all of R, G, B >= thr) in the rows fy0..fy1 (fractions of the height) of a picture,
    // as a share of that part (0..1). Every 2nd pixel in both directions is looked at.
    // The game's text is white: this tells "something is written" even for "......" that OCR cannot read.
    public static double BrightShare(Bitmap b, double fy0, double fy1, int thr)
    {
        int y0 = (int)(b.Height * fy0), y1 = (int)(b.Height * fy1);
        if (y1 <= y0 || b.Width < 2) return 0;
        Rectangle r = new Rectangle(0, y0, b.Width, y1 - y0);
        BitmapData d = b.LockBits(r, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        int n = 0, all = 0;
        try
        {
            int stride = d.Stride;
            byte[] row = new byte[Math.Abs(stride)];
            for (int y = 0; y < r.Height; y += 2)
            {
                Marshal.Copy(new IntPtr(d.Scan0.ToInt64() + (long)y * stride), row, 0, row.Length);
                for (int x = 0; x < r.Width; x += 2)
                {
                    int i = x * 4;
                    if (row[i] >= thr && row[i + 1] >= thr && row[i + 2] >= thr) n++;
                    all++;
                }
            }
        }
        finally { b.UnlockBits(d); }
        return all == 0 ? 0 : (double)n / all;
    }

    // The rows fy0..fy1 of a picture as black text on white, `scale` times bigger, with a white margin:
    // near-white pixels become black, everything else white. For reading a very short line once more.
    public static Bitmap WhiteTextOnly(Bitmap b, double fy0, double fy1, int thr, int scale)
    {
        int y0 = (int)(b.Height * fy0), h = Math.Max(1, (int)(b.Height * (fy1 - fy0))), w = b.Width;
        Bitmap mono = new Bitmap(w, h, PixelFormat.Format32bppArgb);
        BitmapData ds = b.LockBits(new Rectangle(0, y0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        BitmapData dm = mono.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.WriteOnly, PixelFormat.Format32bppArgb);
        try
        {
            byte[] src = new byte[Math.Abs(ds.Stride)];
            byte[] dst = new byte[Math.Abs(dm.Stride)];
            for (int y = 0; y < h; y++)
            {
                Marshal.Copy(new IntPtr(ds.Scan0.ToInt64() + (long)y * ds.Stride), src, 0, src.Length);
                for (int x = 0; x < w; x++)
                {
                    int i = x * 4;
                    byte v = (src[i] >= thr && src[i + 1] >= thr && src[i + 2] >= thr) ? (byte)0 : (byte)255;
                    dst[i] = v; dst[i + 1] = v; dst[i + 2] = v; dst[i + 3] = 255;
                }
                Marshal.Copy(dst, 0, new IntPtr(dm.Scan0.ToInt64() + (long)y * dm.Stride), dst.Length);
            }
        }
        finally { b.UnlockBits(ds); mono.UnlockBits(dm); }
        int m = 12 * scale;
        Bitmap big = new Bitmap(w * scale + 2 * m, h * scale + 2 * m, PixelFormat.Format32bppArgb);
        using (Graphics g = Graphics.FromImage(big))
        {
            g.Clear(Color.White);
            g.InterpolationMode = InterpolationMode.HighQualityBicubic;
            g.DrawImage(mono, new Rectangle(m, m, w * scale, h * scale));
        }
        mono.Dispose();
        return big;
    }

    // v43: the near-white pixels of rows fy0..fy1 as black text on white, cut to where they are, with a white
    // margin; 2x when they are lower than lowH pixels (one line of text), else as they are. null when there are
    // almost none (nothing to read). The game's text is pure white; what is drawn behind it mostly is not, so it
    // drops out (marks in 1-3, 1-5, 1-10, 1-11: a robot's red ring read as "6", painted marks as junk letters,
    // or nothing read at all, while the white text alone is clean).
    // v44: where the last WhiteTextBox found the white letters, in pixels of the picture it was given (BoxW 0: none).
    public static int BoxX, BoxY, BoxW, BoxH;
    public static Bitmap WhiteTextBox(Bitmap b, double fy0, double fy1, int thr, int lowH)
    {
        BoxX = 0; BoxY = 0; BoxW = 0; BoxH = 0;
        int y0 = Math.Max(0, (int)(b.Height * fy0)), y1 = Math.Min(b.Height, (int)(b.Height * fy1)), w = b.Width;
        if (y1 - y0 < 2 || w < 2) return null;
        int h = y1 - y0;
        bool[] lit = new bool[w * h];
        int n = 0, bx0 = w, by0 = h, bx1 = -1, by1 = -1;
        BitmapData ds = b.LockBits(new Rectangle(0, y0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            byte[] src = new byte[Math.Abs(ds.Stride)];
            for (int y = 0; y < h; y++)
            {
                Marshal.Copy(new IntPtr(ds.Scan0.ToInt64() + (long)y * ds.Stride), src, 0, src.Length);
                for (int x = 0; x < w; x++)
                {
                    int i = x * 4;
                    if (src[i] >= thr && src[i + 1] >= thr && src[i + 2] >= thr)
                    {
                        lit[y * w + x] = true;
                        n++;
                        if (x < bx0) bx0 = x;
                        if (x > bx1) bx1 = x;
                        if (y < by0) by0 = y;
                        if (y > by1) by1 = y;
                    }
                }
            }
        }
        finally { b.UnlockBits(ds); }
        if (n < 8) return null;
        int cw = bx1 - bx0 + 1, ch = by1 - by0 + 1;
        BoxX = bx0; BoxY = y0 + by0; BoxW = cw; BoxH = ch;
        Bitmap mono = new Bitmap(cw, ch, PixelFormat.Format32bppArgb);
        BitmapData dm = mono.LockBits(new Rectangle(0, 0, cw, ch), ImageLockMode.WriteOnly, PixelFormat.Format32bppArgb);
        try
        {
            byte[] dst = new byte[Math.Abs(dm.Stride)];
            for (int y = 0; y < ch; y++)
            {
                int row = (by0 + y) * w + bx0;
                for (int x = 0; x < cw; x++)
                {
                    byte v = lit[row + x] ? (byte)0 : (byte)255;
                    int i = x * 4;
                    dst[i] = v; dst[i + 1] = v; dst[i + 2] = v; dst[i + 3] = 255;
                }
                Marshal.Copy(dst, 0, new IntPtr(dm.Scan0.ToInt64() + (long)y * dm.Stride), dst.Length);
            }
        }
        finally { mono.UnlockBits(dm); }
        int s = (ch < lowH) ? 2 : 1;
        int m = 12 * s;
        Bitmap big = new Bitmap(cw * s + 2 * m, ch * s + 2 * m, PixelFormat.Format32bppArgb);
        using (Graphics g = Graphics.FromImage(big))
        {
            g.Clear(Color.White);
            g.InterpolationMode = InterpolationMode.HighQualityBicubic;
            g.DrawImage(mono, new Rectangle(m, m, cw * s, ch * s));
        }
        mono.Dispose();
        return big;
    }

    // ---- subtitle text with wider line spacing (DrawString cannot change it): wrap, then draw line by line ----
    static float TextWidth(Graphics g, string s, Font f, StringFormat sf)
    {
        return g.MeasureString(s, f, PointF.Empty, sf).Width;
    }

    // Break the text into lines that fit the width: at spaces, a word longer than a line by letters,
    // and at the line breaks already in the text.
    public static string[] WrapText(Graphics g, string s, Font f, float width)
    {
        List<string> outp = new List<string>();
        using (StringFormat sf = new StringFormat(StringFormat.GenericTypographic))
        {
            foreach (string para in (s ?? "").Replace("\r", "").Split('\n'))
            {
                string line = "";
                foreach (string w0 in para.Split(' '))
                {
                    string w = w0;
                    string cand = line.Length == 0 ? w : line + " " + w;
                    if (TextWidth(g, cand, f, sf) <= width) { line = cand; continue; }
                    if (line.Length > 0) { outp.Add(line); line = ""; }
                    while (w.Length > 1 && TextWidth(g, w, f, sf) > width)
                    {
                        int n = w.Length - 1;
                        while (n > 1 && TextWidth(g, w.Substring(0, n), f, sf) > width) n--;
                        outp.Add(w.Substring(0, n));
                        w = w.Substring(n);
                    }
                    line = w;
                }
                outp.Add(line);
            }
        }
        return outp.ToArray();
    }

    // Height of wrapped lines drawn `pitch` pixels apart.
    public static float LinesHeight(Graphics g, string[] lines, Font f, float pitch)
    {
        if (lines.Length == 0) return 0;
        return (lines.Length - 1) * pitch + f.GetHeight(g);
    }

    // Draw wrapped lines `pitch` pixels apart with a shadow `off` pixels down-right,
    // showing only the first maxChars letters (typing along with the game).
    public static void DrawLines(Graphics g, string[] lines, Font f, Brush b, Brush shadow, float x, float y, float pitch, int maxChars, float off)
    {
        using (StringFormat sf = new StringFormat(StringFormat.GenericTypographic))
        {
            int left = maxChars;
            for (int i = 0; i < lines.Length && left > 0; i++)
            {
                string t = lines[i].Length <= left ? lines[i] : lines[i].Substring(0, left);
                left -= lines[i].Length;
                float yy = y + i * pitch;
                g.DrawString(t, f, shadow, x + off, yy + off, sf);
                g.DrawString(t, f, b, x, yy, sf);
            }
        }
    }

    // v52: like DrawLines, but showing a fractional number of letters: the first floor(shown) in full, the next one
    // faded in by the fraction left (letters come in softly instead of popping up).
    public static void DrawLinesPart(Graphics g, string[] lines, Font f, Brush b, Brush shadow, float x, float y, float pitch, float shown, float off)
    {
        int full = (int)Math.Floor(shown);
        float frac = shown - full;
        DrawLines(g, lines, f, b, shadow, x, y, pitch, full, off);
        if (frac <= 0.02f) return;
        SolidBrush sb = b as SolidBrush;
        SolidBrush ss = shadow as SolidBrush;
        if (sb == null || ss == null) return;
        int left = full;
        for (int i = 0; i < lines.Length; i++)
        {
            if (left < lines[i].Length)
            {
                using (StringFormat sf = new StringFormat(StringFormat.GenericTypographic))
                {
                    sf.FormatFlags |= StringFormatFlags.MeasureTrailingSpaces;
                    string pre = lines[i].Substring(0, left);
                    string ch = lines[i].Substring(left, 1);
                    float dx = pre.Length > 0 ? TextWidth(g, pre, f, sf) : 0f;
                    float yy = y + i * pitch;
                    using (SolidBrush fs = new SolidBrush(Color.FromArgb((int)(ss.Color.A * frac), ss.Color)))
                    using (SolidBrush fb = new SolidBrush(Color.FromArgb((int)(sb.Color.A * frac), sb.Color)))
                    {
                        g.DrawString(ch, f, fs, x + dx + off, yy + off, sf);
                        g.DrawString(ch, f, fb, x + dx, yy, sf);
                    }
                }
                return;
            }
            left -= lines[i].Length;
        }
    }

    // Width of a text as drawn by DrawLines.
    public static float LineWidth(Graphics g, string s, Font f)
    {
        using (StringFormat sf = new StringFormat(StringFormat.GenericTypographic)) { return TextWidth(g, s, f, sf); }
    }

    // Share of letters two texts have in common, whatever their order (0..1).
    // For a line whose pieces were read in the wrong order.
    public static double BagSim(string a, string b)
    {
        if (a.Length == 0 || b.Length == 0) return 0;
        Dictionary<char, int> d = new Dictionary<char, int>();
        foreach (char ch in a) { int v; d.TryGetValue(ch, out v); d[ch] = v + 1; }
        int common = 0;
        foreach (char ch in b)
        {
            int v;
            if (d.TryGetValue(ch, out v) && v > 0) { d[ch] = v - 1; common++; }
        }
        return (double)common / Math.Max(a.Length, b.Length);
    }

    // Similarity 0..1 of two whole texts.
    public static double SimFull(string a, string b)
    {
        int n = Math.Max(a.Length, b.Length);
        if (n == 0 || a.Length == 0 || b.Length == 0) return 0;
        return 1.0 - (double)Lev(a, b) / n;
    }

    // Similarity 0..1 of screen text x to a known line c. While the game is still typing the line,
    // x is shorter than c: then x is compared with the start of c (needs at least minPrefix characters).
    public static double Sim(string x, string c, int minPrefix)
    {
        if (x.Length == 0 || c.Length == 0) return 0;
        if (x.Length >= c.Length) return 1.0 - (double)Lev(x, c) / x.Length;
        if (x.Length < minPrefix) return 0;
        return 1.0 - (double)Lev(x, c.Substring(0, x.Length)) / x.Length;
    }

    public int LastHotkey;
    // Set before the window is first shown: mouse clicks go through to the game underneath.
    public bool ClickThrough;
    public event EventHandler HotkeyPressed;

    public OverlayForm()
    {
        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        StartPosition = FormStartPosition.Manual;
        AutoScaleMode = AutoScaleMode.None;
        DoubleBuffered = true;
        ResizeRedraw = true;
    }

    protected override bool ShowWithoutActivation { get { return true; } }

    protected override CreateParams CreateParams
    {
        get
        {
            CreateParams cp = base.CreateParams;
            // WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW | WS_EX_TOPMOST
            cp.ExStyle |= 0x08000000 | 0x00000080 | 0x00000008;
            // WS_EX_LAYERED | WS_EX_TRANSPARENT
            if (ClickThrough) cp.ExStyle |= 0x00080000 | 0x00000020;
            return cp;
        }
    }

    // Switch click-through after the window exists (the styles are worked out again from CreateParams).
    public void SetClickThrough(bool on) { ClickThrough = on; if (IsHandleCreated) UpdateStyles(); }

    // v76: a click in the game window, for the small turning mark while the next line is being read (asked by the
    // user: "was the click taken?"). Looked at every 20 ms with GetAsyncKeyState, not with a mouse hook: a hook
    // would hold up the mouse of the whole system while the screen reading keeps this thread busy. Only the window
    // that called WatchClicks looks, and only for the window in ClickGame while it is in front.
    [DllImport("user32.dll")] static extern short GetAsyncKeyState(int vk);
    [DllImport("user32.dll")] static extern bool GetCursorPos(out POINT p);
    [DllImport("user32.dll")] static extern int GetSystemMetrics(int i);
    public IntPtr ClickGame = IntPtr.Zero;
    public event EventHandler GameClicked;
    System.Windows.Forms.Timer clickPoll;
    bool clickDown;
    public void WatchClicks()
    {
        if (clickPoll != null) return;
        clickPoll = new System.Windows.Forms.Timer();
        clickPoll.Interval = 20;
        clickPoll.Tick += PollClick;
        clickPoll.Start();
    }
    void PollClick(object sender, EventArgs e)
    {
        int vk = GetSystemMetrics(23) != 0 ? 0x02 : 0x01;   // SM_SWAPBUTTON: the main button is the right one
        int st = GetAsyncKeyState(vk);
        bool down = (st & 0x8000) != 0;
        bool press = (st & 1) != 0 || (down && !clickDown);   // pressed since the last look, or down now and not before
        clickDown = down;
        if (!press || ClickGame == IntPtr.Zero || GetForegroundWindow() != ClickGame) return;
        int[] b = ClientBox(ClickGame);
        POINT p;
        if (b == null || !GetCursorPos(out p)) return;
        if (p.X < b[0] || p.Y < b[1] || p.X >= b[0] + b[2] || p.Y >= b[1] + b[3]) return;
        EventHandler h = GameClicked;
        if (h != null) h(this, EventArgs.Empty);
    }

    public bool AddHotkey(int id, uint mods, uint vk) { return RegisterHotKey(Handle, id, mods, vk); }
    public void RemoveHotkey(int id) { UnregisterHotKey(Handle, id); }

    // Put the window back on top without activating it.
    public void Raise() { SetWindowPos(Handle, new IntPtr(-1), 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0010); }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == 0x0312) // WM_HOTKEY
        {
            LastHotkey = m.WParam.ToInt32();
            EventHandler h = HotkeyPressed;
            if (h != null) h(this, EventArgs.Empty);
            return;
        }
        base.WndProc(ref m);
    }
}
'@
    Add-Type -TypeDefinition $cs -ReferencedAssemblies System.Windows.Forms, System.Drawing -IgnoreWarnings

    # Use real pixels so the window lines up with the game on scaled displays.
    [void][OverlayForm]::SetProcessDPIAware()

    $root = Split-Path -Parent $MyInvocation.MyCommand.Path
    $dataDir = Join-Path $root 'data'
    $settingsPath = Join-Path $root 'settings.json'
    $utf8 = New-Object System.Text.UTF8Encoding($false)

    function Read-JsonFile($path) {
        return ([System.IO.File]::ReadAllText($path, $utf8) | ConvertFrom-Json)
    }

    # ---- settings (window place, font size, last position) ----
    $settings = $null
    if (Test-Path $settingsPath) {
        try { $settings = Read-JsonFile $settingsPath } catch { $settings = $null }
    }
    # v51: stage names of the chapter screen learned to be a main or a hidden story ("stageAlias" in settings.json:
    # "<chapter>-<stage> <name letters>" -> story id). Loaded here, before anything can save the settings.
    # v53: developer mode ("dev": true in settings.json, set by hand): the problem marks (Ctrl+M, screenshots), the
    # reading-area outlines and the full ocr_log.txt. Off in the release: the full log holds the text read on screen
    # (with the game window unknown, other windows' text too) and the names of the programs in front.
    $script:devOn = ($settings -and $settings.dev -eq $true)
    $script:stageAlias = @{}
    if ($settings -and $settings.stageAlias) {
        foreach ($p in $settings.stageAlias.PSObject.Properties) { $script:stageAlias[$p.Name] = [string]$p.Value }
    }

    # ---- pick a chapter file ----
    $files = @(Get-ChildItem -Path $dataDir -Filter '*.json' -ErrorAction SilentlyContinue | Sort-Object Name)
    if ($files.Count -eq 0) {
        Write-Host "No subtitle file found in: $dataDir"
        exit 1
    }
    # The chapter title of every file, from the start of the file only (fast): {"order_no":1,"title":"01 ...",
    # Used to switch to the chapter shown on the game screen (see Invoke-ChapterCheck).
    $chapterList = New-Object System.Collections.ArrayList
    foreach ($f in $files) {
        $t = ''; $cat = -1; $who = ''
        try {
            $fs = [System.IO.File]::OpenRead($f.FullName)
            $buf = New-Object byte[] 600
            $nr = $fs.Read($buf, 0, 600)
            $fs.Dispose()
            $head = $utf8.GetString($buf, 0, $nr)
            $m = [regex]::Match($head, '"title"\s*:\s*"([^"]*)"')
            if ($m.Success) { $t = $m.Groups[1].Value }
            # v67: the category number of the chapter (1 main, 3 side, 5 golden, 6 event, 8 sub, 11 festival ...)
            $m = [regex]::Match($head, '"cat"\s*:\s*(\d+)')
            if ($m.Success) { $cat = [int]$m.Groups[1].Value }
            # v68: the frame of a side story ("who", side stories only), shown dim on the right in the chapter list.
            $m = [regex]::Match($head, '"who"\s*:\s*"([^"]*)"')
            if ($m.Success) { $who = $m.Groups[1].Value }
        } catch { }
        [void]$chapterList.Add([pscustomobject]@{ file = $f; title = $t; cat = $cat; who = $who })
    }
    # Start with the chapter used last time (no question any more: the chapter on the game screen is followed).
    $pick = $files[0]
    if ($settings) { foreach ($f in $files) { if ($settings.file -eq $f.Name) { $pick = $f } } }
    if ($files.Count -gt 1) {
        Write-Host 'Subtitle files:'
        foreach ($c in $chapterList) { Write-Host ('  {0}  {1}' -f $c.file.Name, $c.title) }
    }
    # ---- the commander's name (v71) ----
    # The subtitle files keep the game's name slot "[player name]" (as in the official Korean text). With a name
    # set in the status panel ("playerName" in settings.json) the slot is filled when a chapter file is read. In the
    # official text ("o", "so") only the name goes in (the game shows the real name there, so the reading matches
    # better; a particle written both ways stays, Get-Key drops the brackets). In the shown text ("t", "s") the
    # particle written both ways after the slot ("eun(neun)", "(i)ga", "(eu)ro" ...) is chosen by the last letter
    # of the name. A form not in the table, or a name not ending in a Hangul syllable: the particle stays as written.
    $nameSlot = '[player name]'
    $nameSlotRx = '\[player name\](?:([\uAC00-\uD7A3])\(([\uAC00-\uD7A3])\)|\(([\uAC00-\uD7A3])\)([\uAC00-\uD7A3]))?'
    function Get-CleanName($s) {
        # No quotes, backslashes, brackets or control characters (the name goes into JSON texts and the slot form).
        $n = [regex]::Replace([string]$s, '["\\\[\]\p{C}]', '').Trim()
        if ($n.Length -gt 16) { $n = $n.Substring(0, 16).Trim() }
        return $n
    }
    $script:playerName = ''
    if ($settings -and $settings.playerName) { $script:playerName = Get-CleanName $settings.playerName }
    # Particle letters (written as code points: this file stays ASCII).
    $josaCh = @{}
    foreach ($jp in @(@('eun', 0xC740), @('neun', 0xB294), @('i', 0xC774), @('ga', 0xAC00), @('eul', 0xC744), @('reul', 0xB97C),
            @('gwa', 0xACFC), @('wa', 0xC640), @('e', 0xC5D0), @('ge', 0xAC8C), @('eu', 0xC73C), @('ro', 0xB85C),
            @('yeot', 0xC600), @('eot', 0xC5C8))) { $josaCh[$jp[0]] = [string][char]$jp[1] }
    # Chosen by a final consonant: [with, without], either order in the text ("eun(neun)" and "(neun)eun" alike).
    $josaPairs = @{}
    foreach ($jp in @(@('eun', 'neun'), @('i', 'ga'), @('eul', 'reul'), @('gwa', 'wa'))) {
        $josaW = $josaCh[$jp[0]]; $josaN = $josaCh[$jp[1]]
        $josaPairs[$josaW + $josaN] = @($josaW, $josaN); $josaPairs[$josaN + $josaW] = @($josaW, $josaN)
    }
    # The particle for the name: x(y) when $parenFirst is false, (x)y when true. $null: leave it as written.
    function Get-JosaFor($name, $x, $y, $parenFirst) {
        $c = [int][char]$name[$name.Length - 1]
        if ($c -lt 0xAC00 -or $c -gt 0xD7A3) { return $null }
        $jong = ($c - 0xAC00) % 28
        $has = ($jong -ne 0)
        $k = $x + $y
        if ($josaPairs.ContainsKey($k)) { if ($has) { return $josaPairs[$k][0] } else { return $josaPairs[$k][1] } }
        # "e(ge)", "(e)ge": always "ege" (to a person).
        if ($k -eq ($josaCh.e + $josaCh.ge)) { return $k }
        # "(eu)ro", "eu(ro)": "euro" after a final consonant other than rieul (jong 8), else "ro".
        if ($k -eq ($josaCh.eu + $josaCh.ro)) { if ($has -and $jong -ne 8) { return $k } else { return $josaCh.ro } }
        # "(i)ya", "(i)rago", "(i)da" ...: the "i" only after a final consonant; "(i)yeot" -> "ieot" / "yeot".
        if ($parenFirst -and $x -eq $josaCh.i) {
            if ($y -eq $josaCh.yeot) { if ($has) { return $josaCh.i + $josaCh.eot } else { return $y } }
            if ($has) { return $k } else { return $y }
        }
        return $null
    }
    # One text with the name filled in ($withJosa: choose the particles too). No name set: as it is.
    function Set-NameIn($s, $withJosa) {
        $s = [string]$s
        if (-not $script:playerName -or $s.IndexOf($nameSlot) -lt 0) { return $s }
        if (-not $withJosa) { return $s.Replace($nameSlot, $script:playerName) }
        return [regex]::Replace($s, $nameSlotRx, [System.Text.RegularExpressions.MatchEvaluator]{
            param($m)
            $plName = $script:playerName
            if ($m.Groups[1].Success) { $jo = Get-JosaFor $plName $m.Groups[1].Value $m.Groups[2].Value $false }
            elseif ($m.Groups[3].Success) { $jo = Get-JosaFor $plName $m.Groups[3].Value $m.Groups[4].Value $true }
            else { return $plName }
            if ($null -eq $jo) { return $plName + $m.Value.Substring($nameSlot.Length) }
            return $plName + $jo
        })
    }
    # All texts of a chapter read from its file: official ("o", "so") name only, shown ("t", "s") with particles.
    function Set-NamesInChapter($ch) {
        foreach ($sy in @($ch.stories)) {
            foreach ($st in @($sy.steps)) {
                $obs = @($st)
                if ($st.opts) { $obs += @($st.opts) }
                foreach ($ob in $obs) {
                    foreach ($pn in @('o', 'so', 't', 's')) {
                        $pp = $ob.PSObject.Properties[$pn]
                        if ($pp -and ($pp.Value -is [string]) -and $pp.Value.Contains($nameSlot)) {
                            $pp.Value = Set-NameIn $pp.Value ($pn -eq 't' -or $pn -eq 's')
                        }
                    }
                }
            }
        }
    }

    # Load one chapter file (at start, and when the game shows another chapter).
    function Load-Chapter($f) {
        $raw = [System.IO.File]::ReadAllText($f.FullName, $utf8)
        $ch = $raw | ConvertFrom-Json
        if ($script:playerName -and $raw.Contains($nameSlot)) { Set-NamesInChapter $ch }
        $st = @($ch.stories)
        if ($st.Count -eq 0) { throw ('The subtitle file has no stories: ' + $f.Name) }
        $script:pick = $f
        $script:chapter = $ch
        $script:stories = $st
    }
    Load-Chapter $pick

    # ---- state ----
    $script:si = 0   # story index
    $script:li = 0   # step index in the story
    if ($settings -and $settings.file -eq $pick.Name) {
        for ($i = 0; $i -lt $stories.Count; $i++) {
            if ($stories[$i].id -eq $settings.story) {
                $script:si = $i
                $max = @($stories[$i].steps).Count - 1
                $script:li = [Math]::Max(0, [Math]::Min([int]$settings.step, $max))
            }
        }
    }

    # ---- where the subtitle window sits ----
    # Two layouts, each as fractions of the inside of the game window: x, y, width, height, text size.
    #   cover: on top of the game's name plate and text, hiding them (default since v16)
    #   below: under the game's own text, which stays visible
    # Measured on a 1920x1080 screenshot: the name starts at 70.4% of the height, the text ends at 87%,
    # left edge 18.7%, the line under the name ends at 89.3% of the width. The part below 89% is empty.
    $script:place = @{
        below = @(0.17, 0.90, 0.75, 0.10, 0.025)
        cover = @(0.175, 0.69, 0.73, 0.205, 0.031)
    }
    $script:mode = 'cover'
    # Settings from before v16 (no 'ver'): the cover window was too small (the name stayed visible).
    # Use the new cover place and switch to the cover layout once.
    $script:settingsVer = 23
    $oldSettings = ($settings -and -not $settings.ver)
    # Settings from before v23: "type along" and "choice translation" were off by default; turn them on once.
    $preV23 = ($settings -and ([int]$settings.ver -lt 23))
    $script:gameProc = ''                  # process name of the game, learned with Ctrl+Home
    $script:gameHwnd = [IntPtr]::Zero
    $script:gameBox = $null
    # Fit the subtitle window to the game window (place and text size follow its size / resolution).
    $script:fitOn = $true
    # v43: also read the text rows as white text only (see Read-Region). Kept in settings.json as "whiteBand";
    # false there turns it off (the reading is then as in v42). No row in the status panel.
    $script:whiteBandOn = $true
    # v55: how often the screen is read, in seconds (settings.json "interval", 0.15 to 0.5; 0.25 when missing).
    # The rules count time, not readings (Get-Steps), so they mean the same at any interval. Checked by replay:
    # 0.25 and 0.15. At 0.2 a short line is taken as typed out only after 0.4 s (two readings), later than now.
    $script:readEvery = 0.25
    if ($settings) {
        if ($settings.game) { $script:gameProc = [string]$settings.game }
        if ($settings.fit -eq $false) { $script:fitOn = $false }
        if ($settings.whiteBand -eq $false) { $script:whiteBandOn = $false }
        if ($null -ne $settings.interval) {
            try { $script:readEvery = [Math]::Min(0.5, [Math]::Max(0.15, [double]$settings.interval)) } catch { }
        }
        foreach ($m in @('below', 'cover')) {
            $v = @($settings.$m)
            # (0.905 / 0.095 was the default before the name row was added: let the new default replace it.)
            $oldDefault = ($m -eq 'below' -and $v.Count -eq 5 -and [Math]::Abs([double]$v[1] - 0.905) -lt 0.0005 -and [Math]::Abs([double]$v[3] - 0.095) -lt 0.0005)
            if ($m -eq 'cover' -and $oldSettings) { $oldDefault = $true }
            if ($v.Count -eq 5 -and -not $oldDefault) { $script:place[$m] = @([double]$v[0], [double]$v[1], [double]$v[2], [double]$v[3], [double]$v[4]) }
        }
    }
    function Use-Mode($m) {
        $script:mode = $m
        $v = $script:place[$m]
        $script:rx = $v[0]; $script:ry = $v[1]; $script:rw = $v[2]; $script:rh = $v[3]; $script:rf = $v[4]
    }
    $savedMode = ''
    if ($settings -and -not $oldSettings -and ($settings.mode -eq 'below' -or $settings.mode -eq 'cover')) { $savedMode = [string]$settings.mode }
    if ($savedMode) { Use-Mode $savedMode } else { Use-Mode 'cover' }

    # First place: on the main screen, as if the game filled it. Ctrl+Home fits it to the real game window.
    $screen = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $script:fontPx = [int][Math]::Round($screen.Height * $script:rf)
    $bx = [int]($screen.X + $screen.Width * $script:rx)
    $by = [int]($screen.Y + $screen.Height * $script:ry)
    $bw = [int]($screen.Width * $script:rw)
    $bh = [int]($screen.Height * $script:rh)
    # A place saved by this version (it has the layout name) wins.
    if ($savedMode -and $settings.w) {
        $bx = [int]$settings.x; $by = [int]$settings.y; $bw = [int]$settings.w; $bh = [int]$settings.h
        if ($settings.font) { $script:fontPx = [int]$settings.font }
    }

    # Not learned yet: the PC version of Punishing: Gray Raven runs as "PGR" (seen in the logs), so look for it.
    if (-not $script:gameProc) { $script:gameProc = 'PGR' }

    function Find-Game {
        if (-not $script:gameProc) { return $false }
        $p = Get-Process -Name $script:gameProc -ErrorAction SilentlyContinue |
            Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } | Select-Object -First 1
        if ($p) { $script:gameHwnd = $p.MainWindowHandle; return $true }
        return $false
    }

    # Put the subtitle window on the game window using the fractions.
    # Put the subtitle window into the box { x, y, width, height } using the fractions of the layout.
    function Set-ToBox($b) {
        $form.Bounds = New-Object System.Drawing.Rectangle(
            [int]($b[0] + $b[2] * $script:rx), [int]($b[1] + $b[3] * $script:ry),
            [int]($b[2] * $script:rw), [int]($b[3] * $script:rh))
        $script:baseH = $form.Height
        $script:fontPx = [Math]::Max(12, [int][Math]::Round($b[3] * $script:rf))
        Set-Fonts
        Update-SubsHeight $null
        $form.Invalidate()
    }

    # Put the subtitle window on the game window.
    function Set-ToGame {
        $b = [OverlayForm]::ClientBox($script:gameHwnd)
        if (-not $b -or $b[2] -lt 320 -or $b[3] -lt 200) { return $false }
        $script:gameBox = $b
        Set-ToBox $b
        return $true
    }

    # After the user moved / resized the window or changed the text size: remember it as fractions.
    function Update-Ratios {
        if (-not $script:gameBox) { return }
        $b = [OverlayForm]::ClientBox($script:gameHwnd)
        if (-not $b -or $b[2] -lt 320 -or $b[3] -lt 200) { return }
        $script:gameBox = $b
        $script:rx = ($form.Left - $b[0]) / $b[2]; $script:ry = ($form.Top - $b[1]) / $b[3]
        $script:rw = $form.Width / $b[2]; $script:rh = $script:baseH / $b[3]   # the set height, not a grown one
        $script:rf = $script:fontPx / $b[3]
        $script:place[$script:mode] = @($script:rx, $script:ry, $script:rw, $script:rh, $script:rf)
    }

    function Save-Settings {
        # The -Test run only reads pictures: it may fit the window to a screen without the game; keep settings.json.
        if ($Test) { return }
        try {
            $o = [ordered]@{
                file = $pick.Name; story = $stories[$script:si].id; step = $script:li
                x = $form.Left; y = $form.Top; w = $form.Width; h = $script:baseH; font = $script:fontPx
                game = $script:gameProc; fit = $script:fitOn
                typing = $script:typeOn; choice = $script:choiceOn; panel = $script:panelOn; panelFree = $script:panelFree
                mode = $script:mode; below = $script:place['below']; cover = $script:place['cover']; ver = $script:settingsVer
                whiteBand = $script:whiteBandOn; stageAlias = $script:stageAlias; dev = [bool]$script:devOn
                interval = $script:readEvery; playerName = $script:playerName
            }
            [System.IO.File]::WriteAllText($settingsPath, ($o | ConvertTo-Json), $utf8)
        } catch { }
    }

    # ---- fonts and colors ----
    $script:fontText = $null; $script:fontName = $null; $script:fontInfo = $null; $script:fontNameSmall = $null
    $script:fitKey = ''; $script:fitFont = $null
    function Set-Fonts {
        # The fitted font (see Get-FitFont) may be one of the old fonts: forget it first.
        if ($script:fitFont -and -not [object]::ReferenceEquals($script:fitFont, $script:fontText)) { $script:fitFont.Dispose() }
        $script:fitKey = ''; $script:fitFont = $null
        foreach ($f in @($script:fontText, $script:fontName, $script:fontInfo, $script:fontNameSmall)) { if ($f) { $f.Dispose() } }
        $bold = [System.Drawing.FontStyle]::Bold
        $reg = [System.Drawing.FontStyle]::Regular
        $px = [System.Drawing.GraphicsUnit]::Pixel
        # Subtitle text in regular weight (v19: bold was too thick to read); the speaker name stays bold.
        $script:fontText = New-Object System.Drawing.Font('Malgun Gothic', [single]$script:fontPx, $reg, $px)
        $script:fontName = New-Object System.Drawing.Font('Malgun Gothic', [single]($script:fontPx * 1.1), $bold, $px)
        $script:fontNameSmall = New-Object System.Drawing.Font('Malgun Gothic', [single]($script:fontPx * 0.8), $bold, $px)
        $script:fontInfo = New-Object System.Drawing.Font('Malgun Gothic', [single]([Math]::Max(11, $script:fontPx * 0.45)), $reg, $px)
    }
    Set-Fonts
    $brushText = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
    $brushShadow = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(170, 0, 0, 0))
    $brushInfo = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(140, 146, 156))
    $brushSpeaker = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 206, 120))
    # v49: the progress bar yellow while the game types, green when the line is out (asked by the user: the white bar
    # of v46 was hard to see), a little thicker; the track behind it a faint white.
    $brushTrack = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(45, 255, 255, 255))
    $brushBarTyping = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(250, 210, 70))
    $brushBarDone = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(80, 210, 120))
    # v46 (sketch C, "follow the game's shade"): no box edge, square corners, neutral black. The game has no text
    # box; it darkens the bottom of the screen. That darkening was measured on two scenes (1-11 and 9-13,
    # 1920x1080; median brightness of each row over the text width, mean of the two scenes): 26 at 69% of the
    # game height (top of the cover window), 23 at 72%, 18 at 75%, 14 at 78%, 11 at 81-87%, 9 at 89.5%.
    # The cover window (69% to 89.5%) is filled with the same levels; the "below" layout gets 11 to 9.
    $bgStops = @(0.0, 0.15, 0.29, 0.44, 0.58, 0.88, 1.0)
    $bgLevels = @(26, 23, 18, 14, 11, 11, 9)
    $colorBgBottom = [System.Drawing.Color]::FromArgb(9, 9, 9)
    $penMove = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(255, 206, 120), 2)
    $penMove.DashStyle = [System.Drawing.Drawing2D.DashStyle]::Dash
    # Does the subtitle match what the game shows? ok / lost (screen changed, no line found) / none (nothing read)
    $script:sync = 'none'
    $script:lastRead = ''
    # How much of the current line the game has typed so far (0..1), and whether the subtitle types along.
    $script:progress = 1.0
    # Smooth showing: the share of the translation on screen moves toward the game's progress a little every
    # 30 ms (not in steps of one reading), and a new line fades in. speedP: how fast the game types (share/second).
    $script:shownP = 1.0
    $script:speedP = 0.8
    # v52: the game's typing speed in letters (of the official text) per second: about 16 in real logs, whatever the line.
    $script:speedC = 16.0
    $script:progT = [DateTime]::Now
    $script:paintedKey = ''
    $script:fadeT0 = [DateTime]::Now
    $fadeMs = 200.0
    $script:typeOn = $true
    if ($settings -and -not $preV23 -and $settings.typing -eq $false) { $script:typeOn = $false }
    $brushTyping = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(90, 160, 255))
    $brushSyncOk = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(80, 210, 120))
    $brushSyncLost = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(235, 180, 60))
    $brushSyncNone = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(110, 114, 122))
    # (v79) the three dots while a click waits for the next line (v76~v78: a turning ring); its color is set per dot
    $brushDot = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
    $penLine = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(90, 96, 106), 1)
    $fmtFar = New-Object System.Drawing.StringFormat
    $fmtFar.Alignment = [System.Drawing.StringAlignment]::Far

    # ---- window ----
    $form = New-Object OverlayForm
    $form.BackColor = $colorBgBottom
    # A little see-through, and clicks go through to the game (so it never blocks the game, also in battle).
    # Both are set before the window exists. Moving / resizing needs "move mode" (a row in the status panel).
    # Solid (v18, both layouts). Not 1.0: at 1.0 WinForms drops the layered style the click-through needs,
    # and a layered window without its alpha is not drawn. 0.999 is alpha 254 of 255.
    function Set-ModeOpacity { $form.Opacity = 0.999 }
    Set-ModeOpacity
    $form.ClickThrough = $true
    $form.Bounds = New-Object System.Drawing.Rectangle($bx, $by, $bw, $bh)
    # The set height of the window. A long line makes the window taller (downward) for a while; this stays.
    $script:baseH = $bh
    $script:sizedKey = ''
    $grip = 18   # bottom-right corner size for resizing
    $script:moveOn = $false      # move mode: the window takes the mouse and shows its frame
    $script:userHidden = $false  # hidden with Ctrl+Up
    $script:away = $false        # hidden by itself: the game left the story (battle, menu)
    $script:aside = $false       # v48: stepped aside: new text on screen that fits no line (the aside rule, v48)

    # Rounded corners.
    function Get-RoundPath($x, $y, $w, $h, $r) {
        $p = New-Object System.Drawing.Drawing2D.GraphicsPath
        $d = [single]([Math]::Max(2, [Math]::Min($r * 2, [Math]::Min($w, $h))))
        $p.AddArc([single]$x, [single]$y, $d, $d, [single]180, [single]90)
        $p.AddArc([single]($x + $w - $d), [single]$y, $d, $d, [single]270, [single]90)
        $p.AddArc([single]($x + $w - $d), [single]($y + $h - $d), $d, $d, [single]0, [single]90)
        $p.AddArc([single]$x, [single]($y + $h - $d), $d, $d, [single]90, [single]90)
        $p.CloseFigure()
        return $p
    }
    # v46: "cover the text only". In the cover layout the window still spans the game's name plate (it starts at
    # 69% of the game height), but the top band is cut away with the window region (not drawn: the game's own
    # name, voice mark and thin line show through) on every line except those whose speaker was renamed in the
    # new translation (subtitle file: "s" differs from the official "so", 80 of 9,683 lines in v42). On those the
    # whole window shows and hides the official name with the new one. So the visible box starts just under the
    # game's thin line (76%) and only grows up for a renamed speaker. The window itself never moves or changes size
    # for this: the reading places, the saved place and the reading under the window stay as they were.
    # Top band height: down to 76% of the game height, just under the game's thin line (75.2% at 1080p), measured
    # from where the window is now (it may have been moved or the text size changed). With no game window: the
    # main screen, as elsewhere. At most 60% of the set height (the default is 7 of 20.5% of the game height).
    function Get-NameBand {
        $gb = $script:gameBox
        if (-not $gb -or $gb[3] -le 0) { $sb = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds; $gb = @($sb.X, $sb.Y, $sb.Width, $sb.Height) }
        $b = [int][Math]::Round($gb[1] + $gb[3] * 0.76 - $form.Top)
        return [int][Math]::Max(0, [Math]::Min($b, [int]($script:baseH * 0.6)))
    }
    # Pixels cut away at the top for the current line (0 = the whole window shows).
    function Get-TopCut {
        if ($script:mode -ne 'cover' -or $script:moveOn) { return 0 }
        $st = @($stories[$script:si].steps)[$script:li]
        if ($st -and $st.k -ne 'choice' -and [string]$st.s -ne [string]$st.so) { return 0 }
        return (Get-NameBand)
    }
    $script:regionKey = ''
    $script:cutNow = -1; $script:cutLogged = -1   # for the log line in the paint code
    function Set-SubsRegion {
        $w = $form.ClientSize.Width; $h = $form.ClientSize.Height
        if ($w -lt 4 -or $h -lt 4) { return }
        $cut = [int][Math]::Max(0, [Math]::Min((Get-TopCut), $h - 4))
        $script:cutNow = $cut
        $k = '{0}|{1}|{2}' -f $w, $h, $cut
        if ($k -eq $script:regionKey) { return }
        $script:regionKey = $k
        $old = $form.Region
        $form.Region = New-Object System.Drawing.Region((New-Object System.Drawing.Rectangle(0, $cut, $w, ($h - $cut))))
        if ($old) { $old.Dispose() }
        $form.Invalidate()
    }
    $form.add_Resize({ Set-SubsRegion; $form.Invalidate() })
    Set-SubsRegion

    # Text with a soft shadow under it, so it reads well on any background.
    function Draw-Text($g, $s, $font, $brush, $rect, $shadow) {
        $off = [single]([Math]::Max(1, $script:fontPx * 0.06))
        $rs = New-Object System.Drawing.RectangleF([single]($rect.X + $off), [single]($rect.Y + $off), [single]$rect.Width, [single]$rect.Height)
        $g.DrawString($s, $font, $shadow, $rs)
        $g.DrawString($s, $font, $brush, $rect)
    }

    # Largest text size (100% down to 72% of the set size) at which the whole text fits the box,
    # wrapped and drawn with lines $pitchK x the text size apart.
    function Get-FitFont($g, $s, $wAvail, $hAvail, $pitchK) {
        $k = '{0}|{1}|{2}|{3}|{4}' -f $script:fontPx, [int]$wAvail, [int]$hAvail, $pitchK, $s
        if ($k -eq $script:fitKey -and $script:fitFont) { return $script:fitFont }
        $best = $script:fontText
        $ls = [OverlayForm]::WrapText($g, $s, $best, [single]$wAvail)
        if ([OverlayForm]::LinesHeight($g, $ls, $best, [single]($best.Size * $pitchK)) -gt $hAvail) {
            foreach ($sc in @(0.92, 0.85, 0.78, 0.72)) {
                $f = New-Object System.Drawing.Font('Malgun Gothic', [single]($script:fontPx * $sc), [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
                if (-not [object]::ReferenceEquals($best, $script:fontText)) { $best.Dispose() }
                $best = $f
                $ls = [OverlayForm]::WrapText($g, $s, $f, [single]$wAvail)
                if ([OverlayForm]::LinesHeight($g, $ls, $f, [single]($f.Size * $pitchK)) -le $hAvail) { break }
            }
        }
        if ($script:fitFont -and -not [object]::ReferenceEquals($script:fitFont, $script:fontText)) { $script:fitFont.Dispose() }
        $script:fitKey = $k; $script:fitFont = $best
        return $best
    }

    # Brush of the same color with its strength scaled by a (0..1), for fading in.
    function Get-FadeBrush($b, $a) {
        $c = $b.Color
        return (New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb([int]($c.A * $a), $c.R, $c.G, $c.B)))
    }

    # v46 background: the measured levels ($bgLevels at $bgStops) over the set height of the window; a window
    # grown downward for a long line gets the bottom level under that.
    function Fill-SubsBack($g, $w, $h) {
        $gh = [int][Math]::Max(2, [Math]::Min($h, $script:baseH))
        $n = $bgStops.Count
        $cs = New-Object 'System.Drawing.Color[]' $n
        $ps = New-Object 'single[]' $n
        for ($i = 0; $i -lt $n; $i++) {
            if ($script:mode -eq 'below') { $v = [int][Math]::Round(11 - 2 * $bgStops[$i]) } else { $v = [int]$bgLevels[$i] }
            $cs[$i] = [System.Drawing.Color]::FromArgb($v, $v, $v)
            $ps[$i] = [single]$bgStops[$i]
        }
        $cb = New-Object System.Drawing.Drawing2D.ColorBlend($n)
        $cb.Colors = $cs; $cb.Positions = $ps
        # (one pixel larger on both ends: a gradient brush may wrap a thin line of the far color at its edge)
        $bg = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
            (New-Object System.Drawing.Rectangle(0, -1, $w, ($gh + 2))), $cs[0], $cs[$n - 1],
            [System.Drawing.Drawing2D.LinearGradientMode]::Vertical)
        $bg.InterpolationColors = $cb
        $g.FillRectangle($bg, 0, 0, $w, $gh)
        $bg.Dispose()
        if ($h -gt $gh) {
            $sb = New-Object System.Drawing.SolidBrush($colorBgBottom)
            $g.FillRectangle($sb, 0, $gh, $w, ($h - $gh))
            $sb.Dispose()
        }
    }

    $form.add_Paint({
        param($s, $e)
        $g = $e.Graphics
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
        # (v84) while a new place is held back, the line shown before it
        $vsi = $script:si; $vli = $script:li
        $held = (Test-Hold)
        if ($held) { $vsi = $script:holdSi; $vli = $script:holdLi }
        $story = $stories[$vsi]
        $steps = @($story.steps)
        $step = $steps[$vli]
        # A new line: first make the window as tall as the line needs (see Update-SubsHeight).
        $lk = '{0}:{1}' -f $vsi, $vli
        if ($lk -ne $script:sizedKey) { $script:sizedKey = $lk; Update-SubsHeight $g }
        # (v46: also here, cheap when nothing changed: a new chapter or text size may keep the same si:li)
        Set-SubsRegion
        # v46: the subtitle window never shows in a screenshot (it is left out of captures), so log where the
        # visible box starts each time the top band shows or is cut away.
        if ($script:cutNow -ne $script:cutLogged) {
            $script:cutLogged = $script:cutNow
            $lb = $script:gameBox
            if (-not $lb -or $lb[3] -le 0) { $sb = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds; $lb = @($sb.X, $sb.Y, $sb.Width, $sb.Height) }
            $state = 'shown'; if ($script:cutNow -gt 0) { $state = 'cut' }
            Write-OcrLog ('box ({0}): name band {1}, visible from {2:N1}% of the game height' -f $script:mode, $state, (($form.Top + $script:cutNow - $lb[1]) * 100.0 / $lb[3]))
        }
        $w = $form.ClientSize.Width; $h = $form.ClientSize.Height
        $pad = [single]($script:fontPx * 0.7)

        # A new line: fade it in (and with typing along, start from the beginning).
        $lineKey = '{0}:{1}' -f $vsi, $vli
        if ($lineKey -ne $script:paintedKey) {
            $script:paintedKey = $lineKey
            $script:fadeT0 = [DateTime]::Now
            $script:shownP = 0.0
            $script:progT = [DateTime]::Now
            Reset-TypeStats
            Start-Anim
        }
        $fade = [Math]::Min(1.0, ([DateTime]::Now - $script:fadeT0).TotalMilliseconds / $fadeMs)
        $rise = [single]((1.0 - $fade) * (1.0 - $fade) * $pad * 0.5)   # moves up a little while fading in
        # v46: in the cover layout a name is drawn only for a renamed speaker (the top band shows, see Get-TopCut),
        # in white like the game's own names. The "below" layout keeps its light orange name.
        $cover = ($script:mode -ne 'below')
        $cut = [single](Get-TopCut)
        $bN0 = $brushSpeaker
        if ($cover) { $bN0 = $brushText }
        $bT = $brushText; $bN = $bN0; $bS = $brushShadow; $tmp = @()
        if ($fade -lt 1) {
            $bT = Get-FadeBrush $brushText $fade; $bN = Get-FadeBrush $bN0 $fade; $bS = Get-FadeBrush $brushShadow $fade
            $tmp = @($bT, $bN, $bS)
        }

        # background (v46): neutral black following the game's own shade, square, no edge
        Fill-SubsBack $g $w $h

        $info = ('{0}   {1}/{2}' -f $story.title, ($vli + 1), $steps.Count)
        if ($script:auto) { $info = 'AUTO   ' + $info }
        if ($step.k -eq 'choice') {
            $name = ''
            $lines = @()
            $n = 1
            foreach ($o in @($step.opts)) { $lines += ('{0}. {1}' -f $n, $o.t); $n++ }
            $text = ($lines -join "`n")
        } else {
            $name = [string]$step.s
            $text = [string]$step.t
        }

        $fullText = $text

        # Like the game's own text box (v27, "plan 2"): the speaker's name (light orange), a small voice mark,
        # a thin line across, then the text with wider line spacing (1.55 x the text size; 1.3 in the low
        # "below" layout, which has little height).
        if ($script:mode -eq 'below') { $fName = $script:fontNameSmall; $yName = [single]($pad * 0.45); $pitchK = 1.3; $gapK = 0.2 }
        else { $fName = $script:fontName; $yName = [single]($pad * 0.6); $pitchK = 1.55; $gapK = 0.35 }
        $off = [single]([Math]::Max(1, $script:fontPx * 0.06))
        $yText = [single]($yName + $script:fontPx * 0.1)
        # v45: a narration line (dialog with no speaker) is laid out like the others, as the game shows it: the name
        # is left out, the voice mark starts where the name would, the thin line and the text stay where they are
        # (before, the text went to the top of the window and jumped up and down between narration and speech).
        # v46: in the cover layout the name row is drawn only when the top band shows (renamed speaker); the text
        # always starts at the same place, just under the band, where the game's own text starts (77.9%).
        $showName = ($name -or $step.k -eq 'dialog')
        if ($cover -and ($step.k -eq 'choice' -or $cut -gt 0)) { $showName = $false }
        if ($showName) {
            $mx = [single]$pad
            if ($name) {
                $one = New-Object 'string[]' 1
                $one[0] = $name
                [OverlayForm]::DrawLines($g, $one, $fName, $bN, $bS, [single]$pad, [single]($yName + $rise), [single]0, [int]::MaxValue, $off)
                $nameW = [OverlayForm]::LineWidth($g, $name, $fName)
                $mx = [single]($pad + $nameW + $script:fontPx * 0.55)
            }
            # voice mark: six thin bars and a dotted tail, after the name
            $mid = [single]($yName + $rise + $fName.Size * 0.62)
            $bwid = [single]([Math]::Max(1.0, $script:fontPx * 0.07)); $bgap = [single]($script:fontPx * 0.12)
            $wave = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb([int](200 * $fade), 255, 255, 255))
            foreach ($hk in @(0.30, 0.70, 1.00, 0.55, 0.85, 0.40)) {
                $bh2 = [single]($fName.Size * 0.5 * $hk)
                $g.FillRectangle($wave, $mx, [single]($mid - $bh2 / 2), $bwid, $bh2)
                $mx = [single]($mx + $bwid + $bgap)
            }
            $dot = [single]([Math]::Max(1.0, $script:fontPx * 0.06))
            for ($dk = 0; $dk -lt 9; $dk++) {
                $g.FillRectangle($wave, [single]($mx + $script:fontPx * 0.1 + $dk * $script:fontPx * 0.2), [single]($mid - $dot / 2), $dot, $dot)
            }
            $wave.Dispose()
            # thin line across under the name (v46 cover: as measured on the game, white about 18%, 2 px at 1080p)
            $yLine = [single]($yName + $rise + $fName.Size * 1.35)
            $ruleA = 82; $ruleW = [single]1
            if ($cover) { $ruleA = 46; $ruleW = [single]([Math]::Max(1.0, [Math]::Round($script:fontPx * 0.06))) }
            $penRule = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb([int]($ruleA * $fade), 255, 255, 255), $ruleW)
            $g.DrawLine($penRule, [single]$pad, $yLine, [single]($w - $pad), $yLine)
            $penRule.Dispose()
            $yText = [single]($yName + $fName.Size * 1.35 + $script:fontPx * $gapK)
        }
        if ($cover) { $yText = [single]((Get-NameBand) + $script:fontPx * 0.55) }
        $wText = [single]($w - 2 * $pad); $hText = [single]([Math]::Max(1, $h - $yText - $pad * 0.4 - 4))
        # Long line: smaller text so all of it shows (sized for the whole line, so it does not change while typing).
        $fText = Get-FitFont $g $fullText $wText $hText $pitchK
        $tLines = [OverlayForm]::WrapText($g, $fullText, $fText, $wText)
        if ($script:auto -and $script:typeOn -and $step.k -ne 'choice' -and $script:shownP -lt 1 -and -not $held) {
            # Type along with the game: show the same share of the translation (moved smoothly, see the timer).
            # The whole line is wrapped first, so words do not jump to the next line while it types.
            # (v52: a fractional number of letters, the next one fading in)
            $tot = 0; foreach ($tl in $tLines) { $tot += $tl.Length }
            [OverlayForm]::DrawLinesPart($g, $tLines, $fText, $bT, $bS, [single]$pad, [single]($yText + $rise), [single]($fText.Size * $pitchK), [single]($tot * $script:shownP), $off)
        } else {
            [OverlayForm]::DrawLines($g, $tLines, $fText, $bT, $bS, [single]$pad, [single]($yText + $rise), [single]($fText.Size * $pitchK), [int]::MaxValue, $off)
        }
        foreach ($b in $tmp) { $b.Dispose() }

        # v76: a small mark while a click waits for the next line. v78 (chosen by the user from four on a sketch page):
        # right after the last letter of the line, where the eye is when the click is made and where the game puts its
        # own "next" mark (v76~v77: in the margin before the first letter). v79 (asked by the user: "the three dots
        # looked big and easy to see, use that"; v76~v78 a turning ring): three white dots that light up in turn, as on
        # the sketch: dots 0.18 x the text size, 0.15 apart, 0.36 after the last letter; each fades between 25% and 95%
        # in 1.05 s, the next one 0.18 s later. When the last row is too full for them, they stand upright in the
        # right margin instead (never over a letter). v80 (chosen by the user from size and color sketches: "10px",
        # "white, 25%"): dots 0.30 x the text size (10 px at 1080p), 0.24 apart, 0.48 after the last letter.
        if (($script:clickWait -or $held) -and $tLines.Count -gt 0) {   # (v84: also while a new line is held back)
            $dotD = [single]([Math]::Max(5, $script:fontPx * 0.30))
            $dotGap = [single]($script:fontPx * 0.24)
            $groupW = [single](3 * $dotD + 2 * $dotGap)
            $lastRow = $tLines.Count - 1
            $endX = [single]($pad + [OverlayForm]::LineWidth($g, [string]$tLines[$lastRow], $fText))
            $rowMid = [single]($yText + $rise + $lastRow * $fText.Size * $pitchK + $fText.Size * 0.62)
            $startX = [single]($endX + $script:fontPx * 0.48)
            $across = (($startX + $groupW) -le ($w - 3))
            $el = ([DateTime]::Now - $script:clickAt).TotalSeconds
            $smOld = $g.SmoothingMode
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            for ($dk = 0; $dk -lt 3; $dk++) {
                $ph = ($el - $dk * 0.18) % 1.05
                if ($ph -lt 0) { $ph += 1.05 }
                $ph = $ph / 1.05
                if ($ph -lt 0.35) { $u = $ph / 0.35 } else { $u = (1 - $ph) / 0.65 }
                $u = $u * $u * (3 - 2 * $u)
                $brushDot.Color = [System.Drawing.Color]::FromArgb([int](255 * (0.25 + 0.7 * $u)), 255, 255, 255)
                if ($across) { $dx = [single]($startX + $dk * ($dotD + $dotGap)); $dy = [single]($rowMid - $dotD / 2) }
                else { $dx = [single]($w - $pad * 0.5 - $dotD / 2); $dy = [single]($rowMid - $groupW / 2 + $dk * ($dotD + $dotGap)) }
                $g.FillEllipse($brushDot, $dx, $dy, $dotD, $dotD)
            }
            $g.SmoothingMode = $smOld
        }

        # The game shows something else: what was read, small, at the bottom (cover layout only).
        if ($script:mode -ne 'below' -and $script:auto -and $script:sync -eq 'lost' -and $script:lastRead) {
            $ih = $script:fontInfo.Height + 2
            $rRead = New-Object System.Drawing.RectangleF($pad, [single]($h - $ih - 6), [single]($w - 2 * $pad - 16), [single]$ih)
            $g.DrawString($script:lastRead, $script:fontInfo, $brushSyncLost, $rRead)
        }

        # bar at the bottom: how much of the line the game has typed. Full = a click goes on.
        # (v49: yellow while typing, green when full, 0.14 x the text size thick (5 px at 1080p); v46-v48 a faint
        # white 3 px bar, v45 and before blue / green)
        if ($script:auto -and $script:sync -eq 'ok' -and $step.k -ne 'choice') {
            $pbh = [single]([Math]::Max(3, [Math]::Round($script:fontPx * 0.14)))
            $bx0 = [single]$pad; $bw0 = [single]($w - 2 * $pad); $by0 = [single]($h - $pbh - 3)
            $g.FillRectangle($brushTrack, $bx0, $by0, $bw0, $pbh)
            if ($script:progress -ge 1) { $g.FillRectangle($brushBarDone, $bx0, $by0, $bw0, $pbh) }
            else { $g.FillRectangle($brushBarTyping, $bx0, $by0, [single]($bw0 * $script:progress), $pbh) }
        }

        # small dot in the top-right corner of the visible box, only when the subtitle does not match the game
        # text (v46: hidden while it matches; yellow = no line matches, grey = nothing read)
        if ($script:auto -and $script:sync -ne 'ok') {
            $bs = $brushSyncNone
            if ($script:sync -eq 'lost') { $bs = $brushSyncLost }
            $dd = [single]([Math]::Max(6, $script:fontPx * 0.22))
            $g.FillEllipse($bs, [single]($w - $dd - $pad * 0.6), [single]($cut + $pad * 0.5), $dd, $dd)
        }

        # move mode: dashed frame (the whole window, the top band included), where we are, and the resize mark
        if ($script:moveOn) {
            $g.DrawRectangle($penMove, 1, 1, ($w - 3), ($h - 3))
            $rInfo = New-Object System.Drawing.RectangleF($pad, [single]($h - $script:fontInfo.Height - 8), [single]($w - 2 * $pad - 14), [single]($script:fontInfo.Height + 2))
            $g.DrawString($info, $script:fontInfo, $brushInfo, $rInfo, $fmtFar)
            $g.DrawLine($penMove, ($w - 6), ($h - 16), ($w - 16), ($h - 6))
            $g.DrawLine($penMove, ($w - 6), ($h - 10), ($w - 10), ($h - 6))
        }
    })

    # Height the current line needs at the set text size, laid out as in the paint code above
    # (name row, thin line, wrapped text with its line spacing, bottom margin).
    function Get-NeededHeight($g) {
        $step = @($stories[$script:si].steps)[$script:li]
        if ($step.k -eq 'choice') {
            $name = ''
            $ls = @(); $n = 1
            foreach ($o in @($step.opts)) { $ls += ('{0}. {1}' -f $n, $o.t); $n++ }
            $text = ($ls -join "`n")
        } else { $name = [string]$step.s; $text = [string]$step.t }
        $pad = [single]($script:fontPx * 0.7)
        if ($script:mode -eq 'below') { $fName = $script:fontNameSmall; $yName = [single]($pad * 0.45); $pitchK = 1.3; $gapK = 0.2 }
        else { $fName = $script:fontName; $yName = [single]($pad * 0.6); $pitchK = 1.55; $gapK = 0.35 }
        $yText = [single]($yName + $script:fontPx * 0.1)
        # (v45: narration lines too, as in the paint code)
        if ($name -or $step.k -eq 'dialog') { $yText = [single]($yName + $fName.Size * 1.35 + $script:fontPx * $gapK) }
        # (v46: the cover layout's text always starts under the top band)
        if ($script:mode -ne 'below') { $yText = [single]((Get-NameBand) + $script:fontPx * 0.55) }
        $wText = [single]($form.ClientSize.Width - 2 * $pad)
        $tl = [OverlayForm]::WrapText($g, $text, $script:fontText, $wText)
        $th = [OverlayForm]::LinesHeight($g, $tl, $script:fontText, [single]($script:fontText.Size * $pitchK))
        return ($yText + $th + $pad * 0.4 + 6)
    }

    # v33: a long line makes the window taller, downward, into the empty part under the game's text, at most
    # to just above the bottom of the game (98.5%); the text keeps its size (it gets smaller only if even that
    # is not enough). A short line brings it back to the set height. The "below" layout has no room under it.
    function Update-SubsHeight($g) {
        if ($script:drag) { return }
        $h = $script:baseH
        if ($script:mode -eq 'cover') {
            $own = $false
            if (-not $g) { $g = $form.CreateGraphics(); $own = $true }
            try { $need = [int][Math]::Ceiling((Get-NeededHeight $g)) } finally { if ($own) { $g.Dispose() } }
            # (the game box measured last; Get-GameBox is defined further down and this also runs at start)
            $gb = $script:gameBox
            if (-not $gb) { $sb = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds; $gb = @($sb.X, $sb.Y, $sb.Width, $sb.Height) }
            $maxH = [int]($gb[1] + $gb[3] * 0.985 - $form.Top)
            $h = [Math]::Max($script:baseH, [Math]::Min($need, $maxH))
        }
        if ($form.Height -ne $h) { $form.Height = $h }
        # (v46: a new line may show or cut away the top band; Resize does this too, but the height may not change)
        Set-SubsRegion
    }

    # Show the subtitle window unless it was hidden with Ctrl+Up or hid itself (move mode always shows it).
    # v48: it also steps aside (hides) while new text is on screen that fits no line (see Update-Aside).
    function Update-SubsVisible {
        $v = (-not $script:userHidden) -and ($script:moveOn -or (-not $script:away -and -not $script:aside -and -not ($script:holdHide -and (Test-Hold))))
        if ($form.Visible -ne $v) { $form.Visible = $v }
        if ($script:stripOn) { Update-Strip }   # (v85)
    }
    # ---- v84: a new line is shown only when the next reading keeps it (card 41; the user 2026-12-05: "show it after
    # the second check; showing a wrong one is more unpleasant than being a little late"). 2026-12-05 log 17:31:52:
    # line 65 was placed, the next reading ("Liv / Commander" with the speaker's name in the text rows) went back to
    # 64 for 0.2 s, the one after that to 65 again, and the window showed 64 - 65 - 64 - 65. Now the reading rules
    # still decide at once (they work from the place they chose), but a place chosen by them (Invoke-AutoMatch) is
    # held back: the window keeps the line it shows (or stays hidden, if it was) until a reading 0.25 s later
    # moves nowhere, then the new line fades in. Going back to the line shown drops the hold. Places set by hand
    # (find button, chapter list, Ctrl+Left/Right) show at once. A place that keeps moving at every reading
    # (very fast clicking) is shown after 1 s anyway.
    $script:holdKey = ''; $script:holdSi = 0; $script:holdLi = 0; $script:holdHide = $false
    $script:holdAt = [DateTime]::MinValue; $script:inMatch = $false; $script:matchMoved = $false
    function Test-Hold { return ($script:holdKey -ne '' -and $script:holdKey -eq ('{0}:{1}' -f $script:si, $script:li)) }
    function Clear-Hold($why) {
        if ($script:holdKey -eq '') { return }
        $script:holdKey = ''; $script:holdHide = $false
        if ($why) { Write-OcrLog ('  hold: ' + $why) }
        Update-SubsVisible
        $form.Invalidate()
    }
    # v76 (asked by the user: "while the subtitle is being read, a small loading mark, so I know the click was taken
    # and the subtitle is moving on"; chosen: from the click, at the front of the text): a click in the game window
    # while the subtitle follows the game shows a small turning mark before the first letter, until the next line
    # is placed (Move-To), or a reading started 0.2 s or more after the click still shows the same line (the click
    # only finished the typing, or was not on the story), or after 2 s, or when the subtitle hides. "Still shows the
    # same line" is only the reading that matched the current line by its text ("same line, score", sameAt): readings
    # that wait ("two lines start alike", "short line") or read too little leave the old state as it was, and the
    # first letters of the next line would look like the same line.
    $script:clickWait = $false; $script:clickAt = [DateTime]::MinValue; $script:clickLine = -1; $script:sameAt = [DateTime]::MinValue
    function Update-ClickWait {
        if (-not $script:clickWait) { return }
        $why = ''
        if (([DateTime]::Now - $script:clickAt).TotalSeconds -ge 2.0) { $why = 'no new line within 2 s' }
        elseif ($script:userHidden -or $script:away -or $script:aside -or -not $script:auto) { $why = 'subtitle hidden' }
        elseif (($script:sameAt - $script:clickAt).TotalSeconds -ge 0.2 -and
                $flatIndex[('{0}:{1}' -f $script:si, $script:li)] -eq $script:clickLine) { $why = 'same line read on screen' }
        if ($why) {
            $script:clickWait = $false
            Write-OcrLog ('  click: mark off, ' + $why)
            $form.Invalidate()
        }
    }
    function Set-Aside($v, $why) {
        if ($script:aside -eq $v) { return }
        $script:aside = $v
        $script:asideLost = $false   # (v86)
        if ($v) { $script:asideKey = [string]$script:lastAll }
        if ($v) { Write-OcrLog ('subtitle steps aside: ' + $why) } else { Write-OcrLog 'subtitle back' }
        Update-SubsVisible
    }
    # v48: the new text seen since the last move is accounted for (a line fits, or the user moved, or hidden).
    function Clear-Fresh {
        $script:boxFresh = $false; $script:boxSame = 0; $script:widthLogged = $false
        Set-Aside $false ''
    }
    function Set-Away($v, $why) {
        # (v48: a line fits again, or the story is left: no new text pending; leaving forgets the boxes seen.
        # Leaving while stepped aside: drop the aside flag directly, so the window is not shown for a moment
        # before the hiding below.)
        if ($v) {
            $script:boxFresh = $false; $script:boxSame = 0; $script:widthLogged = $false; $script:boxSeen = $false
            $script:aside = $false; $script:asideLost = $false
        } else { Clear-Fresh }
        if ($script:away -eq $v) { return }
        $script:away = $v
        if ($v) { $script:barLeft = $false; $script:barHits = 0; $script:barNoted = $false; $script:seekN = 0 }   # (v85: seekN only here; the call
        # with "other text on screen" comes again at every reading of a line that fits nowhere and must not reset it)
        if ($v) { Write-OcrLog ('subtitle hidden: ' + $why) } else { Write-OcrLog 'subtitle shown' }
        Update-SubsVisible
    }

    # ---- smooth showing: fade-in of a new line, typing along without jumps ----
    $animTimer = New-Object System.Windows.Forms.Timer
    $animTimer.Interval = 16   # (v52: was 30)
    $script:animLast = [DateTime]::Now
    # (v81) The clock of the last frame is set only when the timer starts. While it runs, the next frame must move
    # the typing by all the time that passed: v52~v80 set it again on every new reading, so the time the reading
    # took was lost and made up later in a rush.
    function Start-Anim { if (-not $animTimer.Enabled) { $script:animLast = [DateTime]::Now; $animTimer.Start() } }

    # (v81) For the log: how evenly a line typed, written when all of it is shown (see Step-Anim).
    function Reset-TypeStats {
        $script:tyOn = $false; $script:tyT0 = [DateTime]::Now; $script:tyGaps = 0; $script:tyGapMax = 0.0
        $script:tyPace = New-Object 'System.Collections.Generic.List[double]'; $script:tyWait = 0; $script:tyTickMax = 0
    }
    Reset-TypeStats
    function Write-TypeStats {
        $script:tyOn = $false
        $v = $script:tyPace.ToArray(); [Array]::Sort($v)
        $n = $v.Length
        if ($n -lt 5) { return }
        $secs = ([DateTime]::Now - $script:tyT0).TotalSeconds
        $paceTxt = '{0:N0} / {1:N0} / {2:N0}' -f $v[[int]($n * 0.1)], $v[[int]($n * 0.5)], $v[[int]($n * 0.9)]
        $msg = '  typing: {0:N1} s, {1} frames ({2} drawn while reading), {3} gaps over 40 ms (longest {4:N0} ms)' -f $secs, $n, $script:tyWait, $script:tyGaps, $script:tyGapMax
        Write-OcrLog ($msg + (', pace {0} letters a second (slow 10% / middle / fast 10%), longest reading {1} ms' -f $paceTxt, $script:tyTickMax))
    }

    # One step of the showing: the typing and the fade-in. Returns $true while something still moves.
    function Step-Anim {
        $now = [DateTime]::Now
        $gapMs = ($now - $script:animLast).TotalMilliseconds
        $dt = [Math]::Min(0.1, $gapMs / 1000.0); $script:animLast = $now
        $more = (($now - $script:fadeT0).TotalMilliseconds -lt $fadeMs)
        if ($script:auto -and $script:typeOn -and $script:shownP -lt 1) {
            # v52: the game's pace in letters per second turned into this line's share, so a new line starts at the right
            # speed. Ahead of the last reading: slow down smoothly, to a stop 0.35 s of typing ahead (it was a hard stop
            # 0.3 s ahead). Behind: close the gap smoothly in about a quarter of a second (it jumped 30% of the gap per
            # step). Replay of two real logs (2026-11-30): pauses of 0.12 s or more 8 -> 0, steps of 2 letters or more
            # 272 -> 0, about 0.6 letters later on average.
            # v81 (the user: "the words come out one by one, as if thrown"): the last reading is carried forward at the
            # game's pace for up to 0.5 s after it grew, and "ahead" and "behind" are counted from there. v52~v80
            # counted from the reading itself, so the typing slowed to about half by the next reading and then
            # rushed, four times a second: about a word at a time. Replay of three real logs (2026-11-30, 12-04,
            # dev/type_sim.py) with this, frames drawn while reading (Step-WhileReading) and the clock kept
            # (Start-Anim): gaps between letters over 2.2 times the usual 10.0% -> 2.7%, while typing on average 6.2 ->
            # 4.0 letters behind the game and not ahead of it (0.1 letters in the worst 2%). Near the end of a line it
            # may finish a little before a reading shows the game's line complete.
            $cl = Get-CurTextLen
            $rate = 5.0
            if ($cl -gt 0) { $rate = $script:speedC / $cl }
            $target = $script:progress
            if ($target -ge 1) { $vel = [Math]::Max(3 * $rate, (1 - $script:shownP) * 6) }
            else {
                $carry = [Math]::Max(0.0, [Math]::Min(0.5, ($now - $script:progT).TotalSeconds))
                $target = [Math]::Min(1.0, $target + $rate * $carry)
                $lead = $script:shownP - $target
                $fk = 1.0
                if ($lead -gt 0) { $fk = [Math]::Max(0.0, 1 - $lead / ($rate * 0.35)) }
                $vel = $rate * $fk + [Math]::Max(0.0, $target - $script:shownP) * 4
                # (v81) for the log
                $script:tyOn = $true
                $script:tyPace.Add($vel * [Math]::Max(1, $cl))
                if ($gapMs -gt 40) { $script:tyGaps++ }
                if ($gapMs -gt $script:tyGapMax) { $script:tyGapMax = $gapMs }
            }
            if ($vel -gt 0.0001) {
                $script:shownP = [Math]::Min(1.0, $script:shownP + $vel * $dt)
                $more = $true
            }
            if ($script:shownP -ge 1 -and $script:tyOn) { Write-TypeStats }
        } elseif ($script:shownP -lt 1 -and -not ($script:auto -and $script:typeOn)) {
            $script:shownP = 1.0
        }
        return $more
    }

    $animTimer.add_Tick({
        $more = Step-Anim
        if ($script:clickWait) { Update-ClickWait; if ($script:clickWait) { $more = $true } }   # (v76) the turning mark
        if (Test-Hold) { $more = $true }   # (v84) the dots while a new line is held back
        $form.Invalidate()
        if (-not $more) { $animTimer.Stop() }
    })

    # (v81) One frame while the regular reading waits for the recognizer (Await): move the typing and the fade-in and
    # paint at once. Update paints this window only and runs no other message, so no hotkey or click comes in the
    # middle of a reading. v52~v80 drew nothing while a reading ran (about 0.05 s, four times a second).
    # A mistake here is logged once and does not count as a reading error.
    function Step-WhileReading {
        if (-not $animTimer.Enabled -or -not $form.Visible) { return }
        if (([DateTime]::Now - $script:animLast).TotalMilliseconds -lt 15) { return }
        try {
            [void](Step-Anim)
            $script:tyWait++
            $form.Invalidate()
            $form.Update()
        } catch {
            if (-not $script:drawWaitErr) {
                $script:drawWaitErr = $true
                Write-OcrLog ('ERROR (drawing while reading): ' + ($_ | Out-String))
            }
        }
    }

    # ---- move / resize with the mouse (move mode only: otherwise clicks go through to the game) ----
    $script:drag = $null
    $form.add_MouseDown({
        param($s, $e)
        if (-not $script:moveOn -or $e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
        if ($e.X -ge ($form.ClientSize.Width - $grip) -and $e.Y -ge ($form.ClientSize.Height - $grip)) { $script:drag = 'size' }
        else { $script:drag = 'move' }
        $script:m0 = [System.Windows.Forms.Cursor]::Position
        $script:b0 = $form.Bounds
    })
    $form.add_MouseMove({
        param($s, $e)
        if ($script:drag) {
            $p = [System.Windows.Forms.Cursor]::Position
            $dx = $p.X - $script:m0.X; $dy = $p.Y - $script:m0.Y
            if ($script:drag -eq 'move') {
                $form.Location = New-Object System.Drawing.Point(($script:b0.X + $dx), ($script:b0.Y + $dy))
            } else {
                $nw = [Math]::Max(240, $script:b0.Width + $dx)
                $nh = [Math]::Max(80, $script:b0.Height + $dy)
                $form.Size = New-Object System.Drawing.Size($nw, $nh)
            }
        } elseif ($e.X -ge ($form.ClientSize.Width - $grip) -and $e.Y -ge ($form.ClientSize.Height - $grip)) {
            $form.Cursor = [System.Windows.Forms.Cursors]::SizeNWSE
        } else {
            $form.Cursor = [System.Windows.Forms.Cursors]::SizeAll
        }
    })
    $form.add_MouseUp({
        if (-not $script:drag) { return }
        # A resize by hand sets the height; a long line may still make it taller for a while.
        if ($script:drag -eq 'size') { $script:baseH = $form.Height }
        $script:drag = $null
        Update-Ratios; Save-Settings
    })

    # ---- stepping ----
    function Step-Line($d) {
        $script:boxSeen = $false   # (v48)
        $count = @($stories[$script:si].steps).Count
        $n = $script:li + $d
        if ($n -ge $count) {
            if ($script:si -lt $stories.Count - 1) { $script:si++; $script:li = 0 }
        } elseif ($n -lt 0) {
            if ($script:si -gt 0) { $script:si--; $script:li = @($stories[$script:si].steps).Count - 1 }
        } else {
            $script:li = $n
        }
    }
    function Step-Story($d) {
        $script:boxSeen = $false   # (v48)
        $n = $script:si + $d
        if ($n -ge 0 -and $n -lt $stories.Count) { $script:si = $n; $script:li = 0 }
        elseif ($d -lt 0) { $script:li = 0 }
    }

    # ---- global hotkeys: id, modifiers (Ctrl=2, Shift=4), virtual key, label ----
    $hotkeys = @(
        @(1, 2, 0x27, 'Ctrl+Right     next line'),
        @(2, 2, 0x25, 'Ctrl+Left      previous line'),
        @(3, 2, 0x22, 'Ctrl+PageDown  next story'),
        @(4, 2, 0x21, 'Ctrl+PageUp    previous story'),
        @(5, 2, 0x26, 'Ctrl+Up        hide / show'),
        @(6, 2, 0xBB, 'Ctrl+=         bigger text'),
        @(7, 2, 0xBD, 'Ctrl+-         smaller text'),
        @(8, 6, 0x51, 'Ctrl+Shift+Q   quit'),
        @(9, 2, 0x28, 'Ctrl+Down      auto follow on / off'),
        @(10, 2, 0x24, 'Ctrl+Home      fit to the game window (press while the game is in front)'),
        @(11, 2, 0x23, 'Ctrl+End       subtitle under the game text / on top of it'),
        @(12, 2, 0x2D, 'Ctrl+Insert    status panel show / hide'),
        @(13, 2, 0x4D, 'Ctrl+M         mark a problem: a MARK line in ocr_log.txt and a screenshot in marks\'),
        @(14, 2, 0x7B, 'Ctrl+F12       screenshot: game window, subtitle and panel only, into screenshots\ and the clipboard')
    )
    # (v53: Ctrl+M, the problem mark, only in developer mode)
    if (-not $script:devOn) { $hotkeys = @($hotkeys | Where-Object { $_[0] -ne 13 }) }
    Write-Host ("Chapter: {0} ({1})" -f $chapter.title, $pick.Name)
    # (Not in the -Test run: it only reads pictures, and the overlay may be running and own the keys.)
    if (-not $Test) {
        foreach ($k in $hotkeys) {
            $ok = $form.AddHotkey([int]$k[0], [uint32]$k[1], [uint32]$k[2])
            if ($ok) { Write-Host ("  " + $k[3]) } else { Write-Host ("  FAILED (used by another program): " + $k[3]) }
        }
    }
    Write-Host 'To move or resize the subtitle window: turn on "Move subtitle window" in the status panel,'
    Write-Host '  drag it (bottom-right corner: size), then click that row again. Otherwise clicks go through to the game.'
    Write-Host 'Keep this console open while playing. Closing it also quits.'

    # Ctrl+Up / the panel row: the main switch. Off: no subtitle and no reading of the screen.
    # On: subtitle shown and auto follow running again (if it was on). Also shows a window that hid by itself.
    # v28: a plain on / off. "Waiting" (on, but hidden by itself because no story text is on screen) counts as
    # on, so a click turns it off (before, a click there showed the window again, which was confusing).
    function Switch-Subs {
        if (-not $script:userHidden) {
            $script:userHidden = $true
            $script:autoResume = $script:auto
            if ($script:auto) { $script:auto = $false; Hide-Choice }
            Reset-ChapterNote 'subtitles off'   # (v83)
            Clear-Hold ''   # (v84)
            Write-OcrLog 'subtitles off'
        } else {
            $script:userHidden = $false; $script:away = $false
            $script:boxSeen = $false; Clear-Fresh
            if (-not $script:gameBox) {
                # Game not found yet: the window in front is most likely the game (the panel never takes the focus).
                if (-not ((Find-Game) -and (Use-GameBox))) { [void](Set-GameFromFront $true) }
            }
            if ($script:autoResume -and $script:ocr -and -not $script:auto) { $script:auto = $true; $script:lastAll = $null }
            $script:autoResume = $false
            Reset-ChapterNote 'subtitles on'   # (v83)
            Clear-Hold ''   # (v84)
            Write-OcrLog 'subtitles on'
        }
        Update-SubsVisible
    }

    # v59: a screenshot with the subtitle in one press (asked by the user: "a screenshot with the subtitle; the whole
    # screen is fine"; chosen by the user: press once, in place of the v54 capture mode, which showed the subtitle in
    # captures for 10 s while the user took the picture with another tool). The subtitle window and the choice cover
    # are normally left out of screen captures (so the reading never reads them). Here they show in captures for a
    # moment while the whole monitor of the game is copied, then they are left out again; the screen reading waits
    # meanwhile. The picture goes to the "screenshots" folder and to the clipboard. The reading-area outlines stay out.
    # v60 (asked by the user: "only the game window, the subtitle and the panel"): in place of the whole monitor, the
    # game window, the subtitle window, the choice cover and the panel (those shown) are copied each from the screen
    # into one picture as big as all of them; what lies between them (desktop, other programs) is plain dark grey.
    $script:shotN = 0
    $script:shotT = [DateTime]::MinValue
    $script:shotOk = $true
    $script:shotNow = $false
    function Save-SubShot {
        if ($script:shotNow -or $script:noteOpen -or $script:pickOpen) { return }
        $script:shotNow = $true
        $wasBusy = $script:busy
        $script:busy = $true
        $bmp = $null
        $err = ''
        try {
            if ($script:ocr) { [void]$form.ShowToCapture(); [void]$cform.ShowToCapture(); [void]$pform.ShowToCapture() }
            # (the desktop shows the change from its next frame)
            Start-Sleep -Milliseconds 150
            $gb = Get-GameBox
            $parts = @(, (New-Object System.Drawing.Rectangle([int]$gb[0], [int]$gb[1], [int][Math]::Max(1, $gb[2]), [int][Math]::Max(1, $gb[3]))))
            foreach ($w in @($form, $cform, $pform)) {
                if ($w.Visible -and $w.Width -gt 0 -and $w.Height -gt 0) { $parts += , $w.Bounds }
            }
            $u = $parts[0]
            foreach ($r in $parts) { $u = [System.Drawing.Rectangle]::Union($u, $r) }
            $bmp = New-Object System.Drawing.Bitmap([int]$u.Width, [int]$u.Height)
            $g = [System.Drawing.Graphics]::FromImage($bmp)
            try {
                $g.Clear([System.Drawing.Color]::FromArgb(24, 26, 32))
                foreach ($r in $parts) { $g.CopyFromScreen([int]$r.X, [int]$r.Y, [int]($r.X - $u.X), [int]($r.Y - $u.Y), $r.Size) }
            } finally { $g.Dispose() }
        } catch {
            $err = $_.Exception.Message
        } finally {
            if ($script:ocr) { [void]$form.HideFromCapture(); [void]$cform.HideFromCapture(); [void]$pform.HideFromCapture() }
            $script:lastAll = $null
            $script:busy = $wasBusy
        }
        $script:shotN++
        $script:shotT = [DateTime]::Now
        if ($bmp) {
            try {
                $dir = Join-Path $root 'screenshots'
                if (-not (Test-Path $dir)) { [void](New-Item -ItemType Directory -Path $dir) }
                $fn = ('shot_{0}_{1}.png' -f (Get-Date).ToString('yyyyMMdd_HHmmss'), $script:shotN)
                $bmp.Save((Join-Path $dir $fn), [System.Drawing.Imaging.ImageFormat]::Png)
                $clip = 'clipboard'
                try { [System.Windows.Forms.Clipboard]::SetImage($bmp) } catch { $clip = 'no clipboard: ' + $_.Exception.Message }
                Write-OcrLog ('screenshot: screenshots\{0} ({1}x{2}), {3}' -f $fn, $bmp.Width, $bmp.Height, $clip)
            } catch { $err = $_.Exception.Message }
            $bmp.Dispose()
        }
        $script:shotOk = (-not $err)
        if ($err) { Write-OcrLog ('ERROR (screenshot): ' + $err) }
        $script:shotNow = $false
        if ($pform.Visible) { Update-Panel }
    }

    # Move mode: the window takes the mouse so it can be dragged; otherwise clicks go through to the game.
    function Switch-Move {
        $script:moveOn = -not $script:moveOn
        $form.SetClickThrough(-not $script:moveOn)
        Set-SubsRegion   # (v46: the whole window shows while it is being moved)
        Update-SubsVisible
        if (-not $script:moveOn) { Update-Ratios; Save-Settings }
        $form.Invalidate()
    }

    function Switch-Layout {
        if ($script:mode -eq 'below') { Use-Mode 'cover' } else { Use-Mode 'below' }
        Set-ModeOpacity
        if (-not (Set-ToGame)) { Set-ToBox (Get-GameBox) }
        $script:lastAll = $null
        Set-Away $false ''
        Write-Host ('Layout: ' + $script:mode)
    }

    function Switch-Auto {
        if ($script:ocr -and $script:userHidden) {
            # Subtitles are off: do not start reading, only change what happens when they are switched on.
            $script:autoResume = -not $script:autoResume
        } elseif ($script:ocr) {
            $script:auto = -not $script:auto; $script:lastAll = $null
            if (-not $script:auto) { Hide-Choice; Set-Away $false '' }
        }
        else { Write-Host 'Auto follow is not available (see the message above).' }
    }

    function Switch-Typing { $script:typeOn = -not $script:typeOn }

    # Mark a problem: one MARK line in ocr_log.txt with where we are and what is on screen,
    # and a screenshot of the game window in the marks folder (the overlay windows are not in it).
    $script:markN = 0
    $script:markT = [DateTime]::MinValue
    # A small dialog for a note about the mark: Enter saves, Esc skips. Placed at the upper left of the game,
    # away from the text lines and the choices that are read.
    $script:noteOpen = $false
    function Read-MarkNote($n) {
        $px = [System.Drawing.GraphicsUnit]::Pixel
        $fp = [Math]::Max(15, [int]($script:panelPx * 1.05))
        $font = New-Object System.Drawing.Font('Malgun Gothic', [single]$fp, [System.Drawing.FontStyle]::Regular, $px)
        $dlg = New-Object System.Windows.Forms.Form
        $dlg.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
        $dlg.Font = $font
        $dlg.Text = ($ui.noteTitle -f $n)
        $dlg.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
        $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
        $dlg.TopMost = $true; $dlg.ShowInTaskbar = $false
        $dlg.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
        $cw = $fp * 30; $m = [int]($fp * 0.7)
        $lbl = New-Object System.Windows.Forms.Label
        $lbl.Text = $ui.noteHelp
        $lbl.AutoSize = $false
        $lbl.Bounds = New-Object System.Drawing.Rectangle($m, $m, ($cw - 2 * $m), [int]($fp * 2.8))
        $tb = New-Object System.Windows.Forms.TextBox
        $tb.Multiline = $true; $tb.AcceptsReturn = $false; $tb.WordWrap = $true
        $tb.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
        $tb.Bounds = New-Object System.Drawing.Rectangle($m, ($lbl.Bottom + $m), ($cw - 2 * $m), [int]($fp * 5))
        $bw = [int]($fp * 6.5); $bh = [int]($fp * 2.2)
        $ok = New-Object System.Windows.Forms.Button
        $ok.Text = $ui.noteOk; $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
        $ok.Bounds = New-Object System.Drawing.Rectangle(($cw - $m - 2 * $bw - $m), ($tb.Bottom + $m), $bw, $bh)
        $skip = New-Object System.Windows.Forms.Button
        $skip.Text = $ui.noteSkip; $skip.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
        $skip.Bounds = New-Object System.Drawing.Rectangle(($cw - $m - $bw), ($tb.Bottom + $m), $bw, $bh)
        $dlg.Controls.AddRange(@($lbl, $tb, $ok, $skip))
        $dlg.AcceptButton = $ok; $dlg.CancelButton = $skip
        $dlg.ClientSize = New-Object System.Drawing.Size($cw, ($ok.Bottom + $m))
        $gb = Get-GameBox
        $dlg.Location = New-Object System.Drawing.Point([int]($gb[0] + $gb[2] * 0.04), [int]($gb[1] + $gb[3] * 0.12))
        $dlg.add_Shown({ $dlg.Activate(); [void]$tb.Focus() })
        $text = ''
        try {
            if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $text = $tb.Text.Trim() }
        } finally {
            $dlg.Dispose(); $font.Dispose()
        }
        return $text
    }

    function Add-Mark {
        if ($script:noteOpen -or $script:pickOpen) { return }
        $front = [OverlayForm]::Foreground()
        $script:markN++
        $script:markT = [DateTime]::Now
        $st = @($stories[$script:si].steps)[$script:li]
        $shot = ''
        try {
            $dir = Join-Path $root 'marks'
            if (-not (Test-Path $dir)) { [void](New-Item -ItemType Directory -Path $dir) }
            $gb = Get-GameBox
            $fn = ('mark_{0}_{1}.png' -f (Get-Date).ToString('yyyyMMdd_HHmmss'), $script:markN)
            $bmp = New-Object System.Drawing.Bitmap([int]$gb[2], [int]$gb[3])
            $mg = [System.Drawing.Graphics]::FromImage($bmp)
            $mg.CopyFromScreen([int]$gb[0], [int]$gb[1], 0, 0, $bmp.Size)
            $mg.Dispose()
            $bmp.Save((Join-Path $dir $fn), [System.Drawing.Imaging.ImageFormat]::Png)
            $bmp.Dispose()
            $shot = 'marks\' + $fn
        } catch { $shot = 'no screenshot: ' + $_.Exception.Message }
        Write-OcrLog ('MARK {0}: at {1} {2} | official: {3} | shown: {4} | last read: {5} | sync {6}, auto {7}, hidden {8}, ink {9} {10:N5} | {11}' -f
            $script:markN, $stories[$script:si].id, ($script:li + 1), [string]$st.o, [string]$st.t, $script:lastRead,
            $script:sync, $script:auto, (-not $form.Visible), $script:inkState, $script:inkShare, $shot)
        Write-Host ('Mark {0}: {1}' -f $script:markN, $shot)

        # A note about what was wrong: in the log, and in a text file next to the screenshot (kept after restart).
        $n = $script:markN
        $note = ''
        $script:noteOpen = $true
        try { $note = Read-MarkNote $n } catch { Write-Host ('Note window failed: ' + $_.Exception.Message) }
        finally { $script:noteOpen = $false }
        $note1 = ($note -replace '\r?\n', ' / ')
        if ($note1) { Write-OcrLog ('NOTE {0}: {1}' -f $n, $note1) } else { Write-OcrLog ('NOTE {0}: (none)' -f $n) }
        if ($shot.StartsWith('marks\')) {
            try {
                $txt = ('MARK {0}  {1} {2}' -f $n, $stories[$script:si].id, ($script:li + 1)) + "`r`n" +
                    ('official: ' + [string]$st.o) + "`r`n" + ('shown: ' + [string]$st.t) + "`r`n" +
                    ('last read: ' + $script:lastRead) + "`r`n" + ('note: ' + $note) + "`r`n"
                [System.IO.File]::WriteAllText((Join-Path $root ($shot -replace '\.png$', '.txt')), $txt, $utf8)
            } catch { }
        }
        $script:markT = [DateTime]::Now
        # Back to the game.
        [void][OverlayForm]::FocusWindow($front)
    }

    function Switch-Choice {
        $script:choiceOn = -not $script:choiceOn
        if (-not $script:choiceOn) { Hide-Choice }
    }

    # Learn which window is the game: the one in front right now.
    # The game window is known: remember its size, and with "fit to resolution" on, put the subtitle there.
    function Use-GameBox {
        if ($script:fitOn) { return (Set-ToGame) }
        $b = [OverlayForm]::ClientBox($script:gameHwnd)
        if (-not $b -or $b[2] -lt 320 -or $b[3] -lt 200) { return $false }
        $script:gameBox = $b
        return $true
    }

    # Learn which window is the game: the one in front right now ($quiet: no message when it is not a game).
    function Set-GameFromFront($quiet) {
        $h = [OverlayForm]::Foreground()
        $name = ''
        try { $name = (Get-Process -Id ([OverlayForm]::ProcessIdOf($h)) -ErrorAction Stop).ProcessName } catch { }
        $skip = @('powershell', 'conhost', 'cmd', 'WindowsTerminal', 'OpenConsole', 'explorer', 'SearchHost', 'ShellExperienceHost', 'StartMenuExperienceHost', 'SnippingTool')
        if (-not $name -or $h -eq $form.Handle -or ($skip -contains $name)) {
            if (-not $quiet) { Write-Host 'Game window: click the game first, then press Ctrl+Home (or the panel row) again.' }
            return $false
        }
        $old = $script:gameHwnd
        $script:gameHwnd = $h
        if (Use-GameBox) {
            $script:gameProc = $name
            Write-Host ("Game window: {0} ({1}x{2})" -f $name, $script:gameBox[2], $script:gameBox[3])
            Write-OcrLog ('game window: {0} {1}x{2}' -f $name, $script:gameBox[2], $script:gameBox[3])
            return $true
        }
        $script:gameHwnd = $old
        if (-not $quiet) { Write-Host ("Game window: could not measure the window of '{0}'." -f $name) }
        return $false
    }

    # Fit to resolution on / off. Off: the subtitle window stays where it is when the game window changes.
    function Switch-Fit {
        $script:fitOn = -not $script:fitOn
        if ($script:fitOn -and $script:gameBox) { [void](Set-ToGame) }
    }

    # At start: look for the game window now (it is also found later, when the game starts).
    if ((Find-Game) -and (Use-GameBox)) { Write-Host ("Game window found: {0}" -f $script:gameProc) }
    else { Write-Host ("Game window not found yet ({0}). It is found when the game runs, or click the game and press Ctrl+Home." -f $script:gameProc) }

    $form.add_HotkeyPressed({
        switch ($form.LastHotkey) {
            1 { Step-Line 1; $script:progress = 1.0; Set-Away $false '' }
            2 { Step-Line -1; $script:progress = 1.0; Set-Away $false '' }
            3 { Step-Story 1; $script:progress = 1.0; Set-Away $false '' }
            4 { Step-Story -1; $script:progress = 1.0; Set-Away $false '' }
            5 { Switch-Subs }
            6 { $script:fontPx = [Math]::Min(120, $script:fontPx + 2); Set-Fonts; Update-SubsHeight $null; Update-Ratios }
            7 { $script:fontPx = [Math]::Max(12, $script:fontPx - 2); Set-Fonts; Update-SubsHeight $null; Update-Ratios }
            8 { $form.Close(); return }
            9 { Switch-Auto }
            10 { [void](Set-GameFromFront $false) }
            11 { Switch-Layout }
            12 { $script:panelOn = -not $script:panelOn }
            13 { Add-Mark }
            14 { Save-SubShot }
        }
        $form.Invalidate()
        Save-Settings
        Update-Panel
    })

    # Some games push themselves above other windows; put the overlay back on top now and then.
    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 2000
    $script:frontHwnd = [IntPtr]::Zero
    $timer.add_Tick({
        # (v58: not while the chapter and story window is open; it would be covered)
        if ($form.Visible -and -not $script:pickOpen) { $form.Raise() }
        # reading-area outlines stay above the subtitle window
        if ($script:regionsOn -and $rform.Visible -and -not $script:pickOpen) { $rform.Raise() }
        # Note in the log when another program comes to the front (to tell why the game stopped taking input).
        if ($script:ocr) {
            $fh = [OverlayForm]::Foreground()
            if ($fh -ne $script:frontHwnd) {
                $script:frontHwnd = $fh
                $fn = '?'
                try { $fn = (Get-Process -Id ([OverlayForm]::ProcessIdOf($fh)) -ErrorAction Stop).ProcessName } catch { }
                Write-OcrLog ('front: ' + $fn)
            }
        }
        # Keep the window on the game: when the game window appears, moves or changes size (resolution),
        # measure it again, and with "fit to resolution" on, put the subtitle window back on it.
        if (-not $script:gameProc -or $script:drag) { return }
        try {
            $b = [OverlayForm]::ClientBox($script:gameHwnd)
            if (-not $b) {
                $script:gameBox = $null
                if ((Find-Game) -and (Use-GameBox)) { Save-Settings }
            } elseif (-not $script:gameBox -or (($b -join ',') -ne ($script:gameBox -join ','))) {
                if (Use-GameBox) { Save-Settings }
            }
        } catch { }
    })
    $timer.Start()

    # ================= stage 2: follow the game text automatically =================
    # Letters and digits only: spaces and punctuation are unreliable in OCR.
    function Get-Key($s) { return ([regex]::Replace([string]$s, '[^\p{L}\p{Nd}]', '')) }

    # Flat list of every step in the chapter, with the official (on-screen) text as the key.
    # v48: about how wide the game draws a line, in game heights: a letter 0.031 (Hangul; 33 px at 1080p), a space
    # 0.018, a dash 0.021, other punctuation 0.011. Checked on 1920x1080 logs and screens: "a..." 77 px,
    # "myeot cho hu" 125, "sere-na..." 134, "kkeut-in-gayo?" 173 (0.9 to 1.2 times this). Short lines only.
    function Get-WidthEst($s) {
        $w = 0.0
        foreach ($ch in ([string]$s).ToCharArray()) {
            if ([char]::IsLetterOrDigit($ch)) { $w += 0.031 }
            elseif ($ch -eq ' ') { $w += 0.018 }
            elseif ($ch -eq '-' -or $ch -eq [char]0x2014 -or $ch -eq [char]0x2015 -or $ch -eq [char]0x2500) { $w += 0.021 }
            else { $w += 0.011 }
        }
        return $w
    }
    function Build-Flat {
        $fl = New-Object System.Collections.ArrayList
        $fi = @{}
        for ($i = 0; $i -lt $stories.Count; $i++) {
            $sts = @($stories[$i].steps)
            for ($j = 0; $j -lt $sts.Count; $j++) {
                $st = $sts[$j]
                $isDialog = ($st.k -eq 'dialog')
                $nm = ''; $tx = ''; $we = 0.0
                if ($isDialog) { $nm = Get-Key $st.so; $tx = Get-Key $st.o }
                if ($isDialog -and $tx.Length -ge 1 -and $tx.Length -le 5) { $we = Get-WidthEst $st.o }
                $fi[('{0}:{1}' -f $i, $j)] = $fl.Count
                [void]$fl.Add([pscustomobject]@{ si = $i; li = $j; ok = $isDialog; name = $nm; text = $tx; choice = ($st.k -eq 'choice'); w = $we })
            }
        }
        $script:flat = $fl
        $script:flatIndex = $fi
    }
    Build-Flat

    $script:ocr = $null
    $script:auto = $false
    $script:busy = $false
    $script:lastAll = $null
    # stable: how long the same text has been read, in readings' worth of time (Get-Steps); stablePrev: its value
    # at the reading before (-1: this reading is new text); stableAt: when this text was first read.
    $script:stable = 0
    $script:stablePrev = -1
    $script:stableAt = [DateTime]::Now
    # v55: the time of this reading (set at the start of each tick of the reading timer).
    $script:tickAt = [DateTime]::Now
    # The rules were tuned for a reading every 0.25 s and counted readings ("two readings in a row" = 0.25 s,
    # eight = 2 s). They now count time in steps of 0.25 s, so a shorter interval does not make them hurry.
    # 0.03 s below each step: the Windows clock moves in 16 ms steps, so a reading 0.25 s later may measure 0.234 s.
    $ruleStep = 0.25
    function Get-Steps($since) {
        return [int][Math]::Floor((($script:tickAt - $since).TotalSeconds + 0.03) / $ruleStep)
    }
    # The same text has just reached k steps at this reading (it may jump past k when a reading is late).
    function Test-Crossed($k) {
        return ($script:stablePrev -lt $k -and $script:stable -ge $k)
    }
    $script:ocrErrors = 0
    $script:lastOcrMs = 0
    $script:drawWhileReading = $false; $script:drawWaitErr = $false
    $script:mainOcrMs = 0
    $logPath = Join-Path $root 'ocr_log.txt'
    # The -Test run keeps the last real log (it is cleared at start): its few lines go to a file of its own.
    if ($Test) { $logPath = Join-Path $root 'ocr_test_log.txt' }

    function Write-OcrLog($msg) {
        # (v53: without developer mode only start, errors, chapter switches, the game window, on / off and learned
        # stage names; see devOn)
        if (-not $script:devOn -and -not ([string]$msg -match '^(start:|ERROR|chapter switched|chapter chosen by hand|find the subtitle:|game window|subtitles (on|off)|stage name remembered|chapter note)')) { return }
        # (v65) error texts carry the script's path, inside the Windows user's own folder (its name is the user's
        # name): write that folder as
        # %USERPROFILE%, so a log shown to others (an issue on the public page) does not give the name away.
        $msg = [string]$msg
        $home0 = [string]$env:USERPROFILE
        if ($home0.Length -gt 3) {
            $msg = [regex]::Replace($msg, [regex]::Escape($home0), '%USERPROFILE%', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        }
        try { [System.IO.File]::AppendAllText($logPath, ((Get-Date).ToString('HH:mm:ss.fff') + ' ' + $msg + "`r`n"), $utf8) } catch { }
    }

    # Wait for a Windows Runtime async call.
    function Await($op, $resultType) {
        $asTask = $script:asTaskGeneric.MakeGenericMethod($resultType)
        $task = $asTask.Invoke($null, @($op))
        # Never wait forever: a stuck call would freeze the window and the hotkeys.
        # (v81) In the regular reading (the reading timer), draw the subtitle meanwhile: Step-WhileReading.
        if ($script:drawWhileReading) {
            $waitSw = [System.Diagnostics.Stopwatch]::StartNew()
            while (-not $task.Wait(5)) {
                if ($waitSw.ElapsedMilliseconds -ge 3000) { throw 'Text recognition did not answer within 3 seconds.' }
                [void](Step-WhileReading)   # nothing it gives may join what Await returns
            }
        } elseif (-not $task.Wait(3000)) { throw 'Text recognition did not answer within 3 seconds.' }
        return $task.Result
    }

    try {
        Add-Type -AssemblyName System.Runtime.WindowsRuntime
        $script:asTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
            $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
        })[0]
        $null = [Windows.Media.Ocr.OcrEngine, Windows.Foundation, ContentType = WindowsRuntime]
        $null = [Windows.Media.Ocr.OcrResult, Windows.Foundation, ContentType = WindowsRuntime]
        $null = [Windows.Globalization.Language, Windows.Globalization, ContentType = WindowsRuntime]
        $null = [Windows.Graphics.Imaging.BitmapDecoder, Windows.Graphics, ContentType = WindowsRuntime]
        $null = [Windows.Graphics.Imaging.SoftwareBitmap, Windows.Graphics, ContentType = WindowsRuntime]
        $null = [Windows.Storage.Streams.RandomAccessStream, Windows.Storage.Streams, ContentType = WindowsRuntime]

        $engine = $null
        try {
            $lang = New-Object Windows.Globalization.Language('ko')
            $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage($lang)
        } catch { $engine = $null }
        if (-not $engine) {
            # Fallback: the engine for the Windows user languages, if that is Korean.
            try {
                $e2 = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages()
                if ($e2 -and ([string]$e2.RecognizerLanguage.LanguageTag).StartsWith('ko')) { $engine = $e2 }
            } catch { }
        }
        if (-not $engine) {
            Write-Host ''
            Write-Host 'AUTO FOLLOW OFF: Korean text recognition (OCR) is not installed in Windows.'
            Write-Host '  Install it: open PowerShell as administrator and run'
            Write-Host '    Add-WindowsCapability -Online -Name "Language.OCR~~~ko-KR~0.0.1.0"'
            Write-Host '  Hotkeys still work.'
        } elseif (-not $form.HideFromCapture()) {
            Write-Host ''
            Write-Host 'AUTO FOLLOW OFF: this Windows cannot hide the subtitle window from screen capture.'
            Write-Host '  Hotkeys still work.'
        } else {
            $script:ocr = $engine
            $script:auto = $true
            [System.IO.File]::WriteAllText($logPath, '', $utf8)
            Write-OcrLog ('start: {0}, at {1} {2}, layout {3}, game {4}' -f $pick.Name, $stories[$script:si].id, ($script:li + 1), $script:mode, $script:gameProc)
            Write-OcrLog ('reading every {0:N2} s' -f $script:readEvery)
            # (v77) the click mark needs administrator rights when the game has them (run_overlay.bat asks for them)
            $admin = $false
            try { $admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } catch { }
            if ($admin) { Write-OcrLog 'administrator rights: yes' }
            else { Write-OcrLog 'administrator rights: no (clicks in a game that runs as administrator are not seen: no click mark)' }
            Write-Host 'Auto follow: ON (reads the game text under the subtitle window).'
            Write-Host '  The subtitle window will not appear in screenshots or recordings.'
        }
    } catch {
        Write-Host ''
        Write-Host 'AUTO FOLLOW OFF: could not start text recognition. Hotkeys still work.'
        Write-Host ($_ | Out-String)
    }

    # Capture a part of the screen and return the recognized lines (top to bottom),
    # each with its text and its box inside the captured part.
    # Recognize the text lines of a picture (top to bottom), each with its text and its box in the picture.
    function Get-OcrLines($bmp) {
        $ms = New-Object System.IO.MemoryStream
        $sb = $null
        try {
            # BMP, not PNG: no compression to do (it is decoded again right away), much less work per reading.
            $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Bmp)
            $ms.Position = 0
            $ras = [System.IO.WindowsRuntimeStreamExtensions]::AsRandomAccessStream($ms)
            $dec = Await ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($ras)) ([Windows.Graphics.Imaging.BitmapDecoder])
            $sb = Await ($dec.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
            $res = Await ($script:ocr.RecognizeAsync($sb)) ([Windows.Media.Ocr.OcrResult])
            # v41: the angle the engine thinks the text is turned by (degrees; none: 0). When it is not 0 the
            # boxes it gives are of the turned picture, so the lines seem to sit higher or lower than they are.
            $script:ocrAngle = 0.0
            try { $ta = $res.TextAngle; if ($null -ne $ta) { $script:ocrAngle = [double]$ta } } catch { }
            $out = @()
            foreach ($l in $res.Lines) {
                $x0 = [double]::MaxValue; $y0 = [double]::MaxValue; $x1 = 0.0; $y1 = 0.0
                foreach ($wd in $l.Words) {
                    $r = $wd.BoundingRect
                    if ($r.X -lt $x0) { $x0 = $r.X }
                    if ($r.Y -lt $y0) { $y0 = $r.Y }
                    if (($r.X + $r.Width) -gt $x1) { $x1 = $r.X + $r.Width }
                    if (($r.Y + $r.Height) -gt $y1) { $y1 = $r.Y + $r.Height }
                }
                if ($x1 -le 0) { $x0 = 0.0; $y0 = 0.0 }
                $out += [pscustomobject]@{ text = [string]$l.Text; x = $x0; y = $y0; w = ($x1 - $x0); h = ($y1 - $y0) }
            }
            return , $out
        } finally {
            # (v65) also when the reading fails or takes too long (it was let go only after a good reading)
            if ($sb) { $sb.Dispose() }
            $ms.Dispose()
        }
    }

    # Capture a part of the screen and return the recognized lines (top to bottom),
    # each with its text and its box inside the captured part.
    # $story: this is the story text area. Then also measure the white "ink" of the text rows ($script:inkShare),
    # and when nothing was read but there is ink and $retry is set, read once more as black text on white, 2x.
    function Read-Region($x, $y, $w, $h, $story, $retry, $label) {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        # Remember where was read and when, for "show reading areas" (v30).
        if ($label) {
            $script:regions[$label] = @([int]$x, [int]$y, [int]$w, [int]$h, [DateTime]::Now)
            if ($script:regionsOn) { $rform.Invalidate() }
        }
        $bmp = New-Object System.Drawing.Bitmap([int]$w, [int]$h)
        try {
            $g = [System.Drawing.Graphics]::FromImage($bmp)
            $g.CopyFromScreen([int]$x, [int]$y, 0, 0, $bmp.Size)
            $g.Dispose()
            if ($story) { $script:inkShare = [OverlayForm]::BrightShare($bmp, $inkRow0, $inkRow1, $inkLevel) }
            $out = Get-OcrLines $bmp
            $script:readAgain = $false
            if ($story) { $script:regionAngle = $script:ocrAngle; $script:tiltRead = $null; $script:whiteRead = $null; $script:whiteBox = $null }
            # v43: the text rows once more on their own, as white text only, cut to the white letters
            # (WhiteTextBox). Invoke-AutoMatch uses whichever of the two readings fits a line better.
            # Only with the game window known (the rows are fractions of the story area). It takes the place of
            # the two narrower readings below ("read again" for short lines, v25; "turned", v41).
            $band = ($story -and $script:whiteBandOn -and $script:gameBox)
            if ($band) {
                try {
                    $wb = [OverlayForm]::WhiteTextBox($bmp, $bandRow0, $bandRow1, $inkLevel, [int]($bmp.Height / $areas.story[3] * 0.06))
                    # v44: where the white letters are (pixels of the story area), for the log.
                    $script:whiteBox = @([OverlayForm]::BoxX, [OverlayForm]::BoxY, [OverlayForm]::BoxW, [OverlayForm]::BoxH)
                    if ($wb) { try { $script:whiteRead = Get-OcrLines $wb } finally { $wb.Dispose() } }
                    else { $script:whiteRead = @() }
                } catch {
                    $script:whiteRead = $null
                    if (-not $script:whiteErrNoted) {
                        $script:whiteErrNoted = $true
                        Write-OcrLog ('ERROR (white text rows): ' + ($_ | Out-String))
                    }
                }
            }
            # Only when the ink changed since the last try (not again and again while the same line stays).
            if ($story -and -not $band -and $retry -and $out.Count -eq 0 -and $script:inkShare -ge $inkOn -and
                [Math]::Abs($script:inkShare - $script:inkRetryShare) -gt 0.00002) {
                $script:inkRetryShare = $script:inkShare
                $mono = [OverlayForm]::WhiteTextOnly($bmp, $inkRow0, $inkRow1, $inkLevel, 2)
                try { $out2 = Get-OcrLines $mono } finally { $mono.Dispose() }
                if ($out2.Count -gt 0) { $out = $out2; $script:readAgain = $true }
            }
            # v41: the text was taken as turned and only one line was read (2-12 line 39: only the name, the
            # text behind which a character's chains and spikes are drawn was not read): read the text rows once
            # more as black text on white. Invoke-AutoMatch uses it only when the first reading has no real text.
            if ($story -and -not $band -and -not $script:readAgain -and -not $script:away -and $out.Count -eq 1 -and
                [Math]::Abs($script:regionAngle) -ge 1 -and $script:inkShare -ge $inkOn) {
                $mono = [OverlayForm]::WhiteTextOnly($bmp, $inkRow0, $inkRow1, $inkLevel, 2)
                try { $out3 = Get-OcrLines $mono } finally { $mono.Dispose() }
                if ($out3.Count -gt 0) { $script:tiltRead = $out3 }
            }
            $script:lastOcrMs = [int]$sw.ElapsedMilliseconds
            return , $out
        } finally {
            $bmp.Dispose()
        }
    }

    function Set-Sync($v) {
        if ($script:sync -ne $v) { $script:sync = $v; $form.Invalidate() }
    }

    # Share of the line $c that is on screen, from the screen text $x that matched it.
    function Get-Progress($x, $c) {
        if ($c.text.Length -eq 0 -or ($x.Length + 2) -ge $c.text.Length) { return 1.0 }
        return ($x.Length / $c.text.Length)
    }
    # Letters of the current line's official text (the progress is a share of it).
    function Get-CurTextLen {
        $ci = $flatIndex[('{0}:{1}' -f $script:si, $script:li)]
        if ($null -eq $ci) { return 0 }
        return $flat[$ci].text.Length
    }
    function Set-Progress($v) {
        if ([Math]::Abs($script:progress - $v) -gt 0.001) {
            $now = [DateTime]::Now
            if ($v -gt $script:progress -and $v -lt 1) {
                $dt = ($now - $script:progT).TotalSeconds
                if ($dt -gt 0.05 -and $dt -lt 1.5) {
                    $sp = ($v - $script:progress) / $dt
                    $script:speedP = [Math]::Max(0.15, [Math]::Min(4.0, 0.6 * $script:speedP + 0.4 * $sp))
                    # (v52) the same in letters per second, kept from line to line
                    $cl = Get-CurTextLen
                    if ($cl -gt 0) { $script:speedC = [Math]::Max(5.0, [Math]::Min(40.0, 0.7 * $script:speedC + 0.3 * $sp * $cl)) }
                }
            }
            $script:progT = $now
            $script:progress = $v; $form.Invalidate(); Start-Anim
        }
    }

    # ---- v83: a note when the story on screen is not in the loaded chapter (card 41). v82 searched all the
    # chapter files by itself (about 1 s) and had to tell story screens from menus and battles by the buttons at
    # the top right, which cannot be read on bright scenes (2026-12-05 log: 2 of 2 failed mid-story). The user:
    # "turn it back to like v81, and show a note when the chapter is different". Nothing is searched: two
    # different long lines in a row (10 letters or more) that fit nowhere in the loaded file, each
    # with a speaker's name read on the name plate (a name of the subtitle files, a little OCR noise after it
    # allowed): an amber note in the box and amber frames on the find and the chapter buttons. Lines without a
    # name (narration, menus, battles) do not count (old logs: 946 long texts that fit nowhere outside stories,
    # none with a speaker's name, once the name is at most 2 letters longer than the speaker's). The note goes
    # when a line fits by its letters, the place is found by the button, a story is chosen by hand, or the
    # subtitles are turned off and on.
    $script:chNote = $false; $script:chMiss = 0; $script:chMissKey = ''
    $script:speakers = $null   # letters-only official speaker names of all the chapter files (2 letters and more)
    function Get-Speakers {
        if ($null -ne $script:speakers) { return $script:speakers }
        $set = New-Object 'System.Collections.Generic.HashSet[string]'
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        foreach ($c in $chapterList) {
            try {
                $txt = [System.IO.File]::ReadAllText($c.file.FullName, $utf8)
                $raw = New-Object 'System.Collections.Generic.HashSet[string]'
                foreach ($m in [regex]::Matches($txt, '"so":"((?:[^"\\]|\\.)*)"')) { [void]$raw.Add($m.Groups[1].Value) }
                foreach ($r in $raw) {
                    $sk = Get-Key (Set-NameIn ([regex]::Unescape($r)) $false)
                    if ($sk.Length -ge 2) { [void]$set.Add($sk) }
                }
            } catch { }
        }
        $script:speakers = @($set | Sort-Object -Property Length -Descending)
        Write-OcrLog ('  speaker names: {0} from {1} files [{2}ms]' -f $script:speakers.Count, $chapterList.Count, $sw.ElapsedMilliseconds)
        return $script:speakers
    }
    # The name plate read ($nk, letters only) is a speaker's name, maybe with up to 2 letters of noise after it.
    function Test-Speaker($nk) {
        if ($nk.Length -lt 2) { return $false }
        foreach ($sk in (Get-Speakers)) {
            if ($sk.Length -le $nk.Length -and ($nk.Length - $sk.Length) -le 2 -and $nk.StartsWith($sk, [System.StringComparison]::Ordinal)) { return $true }
        }
        return $false
    }
    function Reset-ChapterNote($why) {
        $script:chMiss = 0; $script:chMissKey = ''
        if ($script:chNote) {
            $script:chNote = $false
            Write-OcrLog ('chapter note: off, ' + $why)
            Update-Panel
        }
    }
    # A reading that fits no line of the loaded file ($all: its letters).
    function Note-ChapterMiss($all) {
        if ($script:chNote -or -not $script:auto -or $script:userHidden) { return }
        # 10 letters, like the "lost" rule: a shorter line fits nowhere also in the right chapter when the place
        # is stale (2026-12-05 log 16:18), and must not count.
        if ($all.Length -lt 10) { return }
        $k = $all.Substring(0, 6)
        if ($k -eq $script:chMissKey) { return }
        if (-not (Test-Speaker (Get-Key $script:nameRead))) { return }
        $script:chMissKey = $k; $script:chMiss++
        if ($script:chMiss -lt 2) { return }
        $script:chNote = $true
        Write-OcrLog ('chapter note: on, {0} lines with a speaker name fit nowhere in {1} (last: {2})' -f $script:chMiss, $pick.Name, $script:nameRead)
        Update-Panel
    }

    function Move-To($idx, $why) {
        $script:sync = 'ok'
        if ($script:clickWait) {
            $script:clickWait = $false
            Write-OcrLog ('  click: next line after {0:N2} s' -f ([DateTime]::Now - $script:clickAt).TotalSeconds)
        }
        # (v51: a line of the chosen story placed by its text: that story it was; remember it for the stage name)
        if ($script:altLo -ge 0 -and $flat[$idx].si -eq $script:altMain -and ($why -like 'score*' -or $why -like 'start of the next line*')) {
            Save-StageAlias $flat[$idx].si
        }
        $script:altLo = -1; $script:altHi = -1; $script:altLabel = ''   # (v50: a line was placed: the stage's story is settled)
        $script:boxSeen = $false   # (v48: the next box is this line's own text)
        $script:progT = [DateTime]::Now
        $c = $flat[$idx]
        # (v84) placed by the reading rules: hold the new line back until the next reading keeps it
        if ($script:inMatch) {
            $script:matchMoved = $true
            if (-not (Test-Hold)) {
                $script:holdSi = $script:si; $script:holdLi = $script:li
                $script:holdHide = (-not $form.Visible)
                $script:holdAt = [DateTime]::Now
            }
            $script:holdKey = ('{0}:{1}' -f $c.si, $c.li)
            if (-not $script:holdHide -and $c.si -eq $script:holdSi -and $c.li -eq $script:holdLi) {
                $script:holdKey = ''
                Write-OcrLog '  hold: dropped, back to the line shown'
            }
        } else { Clear-Hold '' }
        # (v84: the place first, then showing: a held place keeps the window hidden if it was)
        $script:si = $c.si; $script:li = $c.li
        Set-Away $false ''
        Update-SubsVisible
        if ($script:holdKey -ne '' -and -not $script:holdHide) { Start-Anim }
        $script:stageMiss = ''
        Write-OcrLog ('  -> {0} {1}/{2} ({3})' -f $stories[$c.si].id, ($c.li + 1), @($stories[$c.si].steps).Count, $why)
        $form.Invalidate()
        if ($pform.Visible) { $pform.Invalidate() }
        Save-Settings
    }

    # Best fitting line among flat[$lo..$hi] for what is on screen.
    # $near: prefer lines close after the current one (normal play). Otherwise: the best fit anywhere.
    # Returns best index (-1: none), its score, the best score of any other line, and the screen text used.
    # $nk (v32): the speaker's name read on the name plate (letters only), or ''. A line of that speaker gets a
    # little more (0.05) when several lines fit the same text ("Ne." said by different people); a wrong
    # reading of the name never takes anything away.
    function Find-Line($first, $rest, $all, $lo, $hi, $minScore, $minPrefix, $cur, $near, $nk) {
        $best = -1; $bestAdj = -1.0; $bestRaw = 0.0; $rival = 0.0; $bestX = ''
        for ($i = $lo; $i -le $hi; $i++) {
            $c = $flat[$i]
            if (-not $c.ok -or $c.text.Length -eq 0) { continue }
            # Normally everything on screen is the text (real logs: the name plate is not read).
            # If the first screen line looks like the speaker's name, also try without it and keep the better.
            # (Do not simply drop it: a text can begin with the speaker's own name.)
            $x = $all
            $raw = [OverlayForm]::Sim($all, $c.text, $minPrefix)
            if ($c.name.Length -gt 0 -and $rest.Length -gt 0 -and [OverlayForm]::Sim($c.name, $first, 1) -ge 0.6) {
                $r2 = [OverlayForm]::Sim($rest, $c.text, $minPrefix)
                if ($r2 -gt $raw) { $raw = $r2; $x = $rest }
            }
            if ($raw -lt $minScore) { continue }
            $d = $i - $cur
            if (-not $near) { $adj = $raw - 0.00001 * [Math]::Abs($d) }
            elseif ($d -ge 0) { $adj = $raw - 0.004 * $d }
            else { $adj = $raw - 0.05 + 0.02 * $d }
            if ($nk -and $c.name.Length -gt 0 -and (Get-NameSim $c.name) -ge 0.6) { $adj += 0.05 }
            if ($adj -gt $bestAdj) {
                if ($bestRaw -gt $rival) { $rival = $bestRaw }
                $best = $i; $bestAdj = $adj; $bestRaw = $raw; $bestX = $x
            } elseif ($raw -gt $rival) { $rival = $raw }
        }
        return [pscustomobject]@{ idx = $best; raw = $bestRaw; rival = $rival; x = $bestX }
    }

    # v43: how well a reading of the text rows (OCR lines) fits the lines near flat[$cur] (3 back .. 30 ahead,
    # as in normal play), 0..1; 0 when it has no letters. Used to choose between the two readings.
    function Get-ReadScore($objs, $cur) {
        $ls = @($objs | ForEach-Object { $_.text })
        $a = Get-Key ($ls -join '')
        if ($a.Length -eq 0) { return 0.0 }
        $f = ''; $r = ''
        if ($ls.Count -ge 1) { $f = Get-Key $ls[0] }
        if ($ls.Count -ge 2) { $r = Get-Key ($ls[1..($ls.Count - 1)] -join '') }
        $m = Find-Line $f $r $a ([Math]::Max(0, $cur - 3)) ([Math]::Min($flat.Count - 1, $cur + 30)) 0.0 6 $cur $true ''
        return [double]$m.raw
    }

    # One line in the log saying where we are and what was decided (only when the screen text changed).
    function Write-Decision($isNew, $msg) {
        if ($isNew) { Write-OcrLog ('  at {0} {1}: {2} [{3}ms]' -f $stories[$script:si].id, ($script:li + 1), $msg, $script:mainOcrMs) }
    }

    # Lines this short (letters only) may not be read at all; they are stepped to when the screen goes empty.
    $shortMax = 2

    # How well the short screen text $x matches the start of line text $t (0..1; 0 if $t is shorter).
    function Get-StartSim($x, $t) {
        if ($t.Length -lt $x.Length -or $x.Length -eq 0) { return 0.0 }
        return (1.0 - [OverlayForm]::Lev($x, $t.Substring(0, $x.Length)) / $x.Length)
    }

    # The next dialog line of the same story after flat[$i], skipping choice steps (up to 3 steps ahead);
    # -1 if there is none. (v26: "the next line" used to be the very next step, which after a choice is the
    # choice itself: 1-7 line 29 "Ne." right after a choice was never stepped to.)
    function Get-NextDialog($i) {
        $si0 = $flat[$i].si
        for ($k = $i + 1; $k -lt $flat.Count -and $k -le $i + 3; $k++) {
            if ($flat[$k].si -ne $si0) { return -1 }
            if ($flat[$k].ok) { return $k }
        }
        return -1
    }

    # Is flat[$i] the last line of its story that can be read (no dialog line after it in the same story)?
    function Test-StoryEnd($i) {
        $si0 = $flat[$i].si
        for ($k = $i + 1; $k -lt $flat.Count -and $flat[$k].si -eq $si0; $k++) { if ($flat[$k].ok) { return $false } }
        return $true
    }

    # ---- the areas read, as fractions of the game window: x, y, width, height ----
    # v31: set by the user by dragging boxes on screenshots (a page of screenshots, 2026-11-24).
    # Before: story 0.17 0.72 0.73 0.20, choice 0.50 0.12 0.50 0.58, chapter 0.00 0.05 0.65 0.55.
    # The story area now starts above the name plate and reaches the bottom of the game.
    # v35: story moved by the user again (v31..v34: 0.151 0.679 0.749 0.321).
    $areas = @{
        story   = @(0.166, 0.677, 0.750, 0.315)
        choice  = @(0.502, 0.120, 0.498, 0.536)
        chapter = @(0.000, 0.050, 0.464, 0.461)
        stage   = @(0.550, 0.050, 0.450, 0.270)
        bar     = @(0.380, 0.015, 0.610, 0.100)
    }
    # Text lines whose middle is above this (fraction of the game height) are the speaker's name plate
    # (1920x1080: name 70.4%..73.6%, the line under it 75.2%, text from 77.6%; 2035x1271: name 73%..77%,
    # text from 80%). They are kept apart: not compared with the lines, only logged.
    $nameBandEnd = 0.765

    # "Ink": near-white pixels in the text rows of the story area: 77%..89.6% of the game height (below the
    # name plate, down to the end of the text), turned into rows of the story area. The share is tiny for
    # "......" (a few dots), so the limits are low; on / off have a gap so it does not flicker.
    # Logged as "ink: on / off (share)" to tune them.
    $inkRow0 = (0.77 - $areas.story[1]) / $areas.story[3]
    $inkRow1 = (0.896 - $areas.story[1]) / $areas.story[3]
    $inkLevel = 220
    $inkOn = 0.0002; $inkOff = 0.00005
    $script:inkShare = 0.0
    $script:inkState = 'off'
    $script:inkRetryShare = -1.0
    # Reading areas: label -> @(x, y, w, h, time read) in screen pixels; drawn when "show reading areas" is on.
    $script:regions = @{}
    $script:regionsOn = $false
    $script:readAgain = $false
    $script:ocrAngle = 0.0      # text angle of the last reading of any area
    $script:regionAngle = 0.0   # text angle of the last first reading of the story area
    $script:tiltRead = $null    # v41: the text rows read again because the text was taken as turned
    $script:nameRead = ''
    # v43: the text rows read on their own as white text only (Read-Region): from the end of the name plate band
    # (76.5%) down to 95% of the game height (1920x1080: the text starts at 77.9%, two lines end near 87%,
    # a third would end near 93%), as rows of the story area.
    $bandRow0 = ($nameBandEnd - $areas.story[1]) / $areas.story[3]
    $bandRow1 = (0.95 - $areas.story[1]) / $areas.story[3]
    $script:whiteRead = $null       # the last such reading (OCR lines), $null when not made
    $script:whiteErrNoted = $false
    $script:otherRead = ''          # for the log: the reading that was not used, when the two differ
    $script:whiteBox = $null        # v44: @(x, y, w, h) of the white letters in the story area (pixels), w 0: none
    $script:boxNote = ''; $script:lastBoxNote = ''

    # ---- test: read saved pictures two ways (v43, test_marks.bat -> overlay.ps1 -Test) ----
    # Each marks\*.png is the inside of the game window (Ctrl+M). Read the story area as it is (name plate band
    # and text rows apart, as Invoke-AutoMatch does), then the text rows and the name plate band as white text
    # only, and write it all to ocr_test.txt (UTF-8), with the MARK / official / note lines of the .txt beside
    # the picture. Nothing else is changed; no window is shown.
    function Invoke-MarksTest($dir) {
        if (-not $dir) { $dir = Join-Path $root 'marks' }
        $outPath = Join-Path $root 'ocr_test.txt'
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine(('ocr test {0}, v43, folder {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $dir))
        if (-not $script:ocr) {
            [void]$sb.AppendLine('no OCR engine (see the window for why)')
        } else {
            $files = @(Get-ChildItem -LiteralPath $dir -Filter '*.png' -ErrorAction SilentlyContinue | Sort-Object Name)
            [void]$sb.AppendLine(('{0} pictures' -f $files.Count))
            Write-Host ('Reading {0} pictures in {1} ...' -f $files.Count, $dir)
            foreach ($f in $files) {
                [void]$sb.AppendLine('')
                [void]$sb.AppendLine('== ' + $f.Name)
                try {
                    $txtPath = [System.IO.Path]::ChangeExtension($f.FullName, '.txt')
                    if (Test-Path -LiteralPath $txtPath) {
                        foreach ($l in [System.IO.File]::ReadAllLines($txtPath, $utf8)) {
                            if ($l.StartsWith('MARK') -or $l.StartsWith('official:') -or $l.StartsWith('note:')) { [void]$sb.AppendLine('  ' + $l) }
                        }
                    }
                    $img = [System.Drawing.Image]::FromFile($f.FullName)
                    try { $full = New-Object System.Drawing.Bitmap($img) } finally { $img.Dispose() }
                    try {
                        $W = $full.Width; $H = $full.Height
                        $a = $areas.story
                        $rect = New-Object System.Drawing.Rectangle([int]($W * $a[0]), [int]($H * $a[1]), [int]($W * $a[2]), [int]($H * $a[3]))
                        $area = $full.Clone($rect, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
                        try {
                            [void]$sb.AppendLine(('  picture {0}x{1}' -f $W, $H))
                            $sw = [System.Diagnostics.Stopwatch]::StartNew()
                            $objs = Get-OcrLines $area
                            $ms = $sw.ElapsedMilliseconds
                            $nm = @(); $tx = @()
                            foreach ($o in $objs) {
                                $cy = $a[1] + (([double]$o.y + [double]$o.h / 2) / $H)
                                if ($cy -lt $nameBandEnd) { $nm += [string]$o.text } else { $tx += [string]$o.text }
                            }
                            [void]$sb.AppendLine(('  as is [{0}ms]: [{1}] {2}' -f $ms, ($nm -join ' '), ($tx -join ' / ')))
                            $lowH = [int]($H * 0.06)
                            $sw.Restart()
                            $wt = '(no white letters)'
                            $wb = [OverlayForm]::WhiteTextBox($area, $bandRow0, $bandRow1, $inkLevel, $lowH)
                            if ($wb) {
                                try { $ls = Get-OcrLines $wb; $wt = (@($ls | ForEach-Object { $_.text }) -join ' / ') } finally { $wb.Dispose() }
                            }
                            [void]$sb.AppendLine(('  white text rows [{0}ms]: {1}' -f $sw.ElapsedMilliseconds, $wt))
                            $nt = '(no white letters)'
                            $nb = [OverlayForm]::WhiteTextBox($area, 0.0, $bandRow0, $inkLevel, $lowH)
                            if ($nb) {
                                try { $ls = Get-OcrLines $nb; $nt = (@($ls | ForEach-Object { $_.text }) -join ' / ') } finally { $nb.Dispose() }
                            }
                            [void]$sb.AppendLine('  white name plate: ' + $nt)
                        } finally { $area.Dispose() }
                    } finally { $full.Dispose() }
                } catch {
                    [void]$sb.AppendLine('  ERROR: ' + $_.Exception.Message)
                }
            }
        }
        [System.IO.File]::WriteAllText($outPath, $sb.ToString(), $utf8)
        Write-Host ('Wrote ' + $outPath)
    }
    if ($Test) {
        Invoke-MarksTest $TestDir
        exit 0
    }

    # ---- the speaker's name (v32) ----
    # When the text cannot be read ("......", "Ne.", breaking letters) the name plate often still can be.
    # Test-NameStep: the name has been read the same twice in a row, and it is more like the speaker of the
    # next dialog line than the speaker of the current line (at least 0.6): the game went on to that line.
    $script:lastNameKey = ''
    $script:nameStable = 0
    $script:nameAt = [DateTime]::Now
    # v36: the voice mark drawn right after the name (bars and dots) is read as junk letters after a space
    # ("Liv" + 3 junk letters in a real log). A short name with junk after it was too unlike the name (0.4),
    # so the name step never fired. The reading is now also cut after each word: "Liv", "Liv+junk".
    # Whole words only, so "Lee" (1 letter) is not taken for "Liv..." (2 letters starting the same way).
    $script:nameKeys = @()
    function Set-NameKeys($raw) {
        $ks = @(); $acc = ''
        foreach ($wd in ([string]$raw -split '\s+')) {
            $k = Get-Key $wd
            if (-not $k) { continue }
            $acc += $k
            $ks += $acc
        }
        $script:nameKeys = $ks
    }
    # How much the name plate reading is like a speaker's name (letters only): the best of the cut readings.
    function Get-NameSim($name) {
        $b = 0.0
        if (-not $name) { return $b }
        foreach ($k in $script:nameKeys) {
            $s = [OverlayForm]::SimFull($k, $name)
            if ($s -gt $b) { $b = $s }
        }
        return $b
    }
    function Test-NameStep($i, $nk) {
        if ($nk.Length -lt 1 -or $script:nameStable -lt 1) { return -1 }
        $simCur = 0.0
        if ($flat[$i].name.Length -gt 0) { $simCur = Get-NameSim $flat[$i].name }
        # v41: also past lines that cannot be read (3 letters or less), up to the 3rd dialog line ahead.
        # (2-12: line 27 "Lee ssi!" -> 28 "......" by Lee -> 29 "ppi!!!" by another speaker: the name plate
        # showed the speaker of line 29, but only line 28 was looked at, so it stayed on 27.)
        # v44: longer lines too (1-6: choice 11, its two answers 12 and 13 both by Lee, then 14 "Ne..." by Liv;
        # after 12 the game skips 13, the branch not chosen, and Liv's 1-letter line cannot be read). This step
        # runs only when the text rows show 3 letters or less, so a long line on screen would have been read.
        $n = Get-NextDialog $i
        for ($hop = 0; $hop -lt 3 -and $n -ge 0; $hop++) {
            if ($flat[$n].name.Length -gt 0) {
                $simNext = Get-NameSim $flat[$n].name
                if ($simNext -ge 0.6 -and $simNext -gt $simCur) { return $n }
            }
            $n = Get-NextDialog $n
        }
        return -1
    }

    # v40: the line (flat index) whose own text was last read ("same line"); -1: none yet.
    $script:seenLine = -1
    # v44: the line whose text had been read when the screen then went blank; -1: none. If the same text is
    # typed again and the next line has the same text by the same speaker, the game is on that next line.
    $script:blankAt = -1
    # v48: short lines that cannot be read, told by the width of their white letters, and stepping aside.
    # boxNow: @(width, height) of the white letters in the text rows (fractions of the game width / height), or
    # $null. boxSeen: a box was seen since the last move (the first one after a move is that line's own text).
    # boxFresh: new text started since (after a wiped screen, dots only, two rows, or a wider box). boxSame:
    # readings' worth of time (Get-Steps, v55) with the fresh box unchanged (typing over), since boxAt.
    # freshAt: when it started.
    $script:boxNow = $null; $script:boxSeen = $false; $script:boxFresh = $false; $script:boxSame = 0
    $script:boxAt = [DateTime]::Now
    $script:freshAt = [DateTime]::MinValue; $script:widthLogged = $false; $script:widthNote = ''
    function Update-BoxFresh {
        $gb = $script:gameBox
        if (-not $gb -or $script:away) { $script:boxNow = $null; return }
        $b = $null
        if ($script:whiteBox -and $script:whiteBox[2] -gt 0) { $b = @(($script:whiteBox[2] / $gb[2]), ($script:whiteBox[3] / $gb[3])) }
        $prev = $script:boxNow
        $script:boxNow = $b
        if (-not $b) { return }
        $small = ($b[1] -ge 0.02 -and $b[1] -le 0.048 -and $b[0] -le 0.15)
        $dots = ($b[1] -le 0.012)
        if ($small -and $script:boxSeen -and (-not $prev -or $prev[1] -le 0.012 -or $prev[1] -gt 0.05 -or $prev[0] -gt ($b[0] + 0.03))) {
            # (each new text restarts the wait, also when the last one was never placed)
            $script:freshAt = [DateTime]::Now
            $script:boxFresh = $true; $script:boxSame = 0; $script:boxAt = $script:tickAt; $script:widthLogged = $false
        } elseif ($script:boxFresh -and $prev -and [Math]::Abs($prev[0] - $b[0]) -le 0.005 -and [Math]::Abs($prev[1] - $b[1]) -le 0.005) {
            $script:boxSame = Get-Steps $script:boxAt
        } elseif ($script:boxFresh) { $script:boxSame = 0; $script:boxAt = $script:tickAt }
        # Dots only count as this line's own text when the line has no letters ("......"): a line that starts with dots
        # and then letters ("......eung.") would otherwise take its own letters for new text (review 2026-11-30).
        if (-not $dots) { $script:boxSeen = $true }
        else {
            $ci = $flatIndex[('{0}:{1}' -f $script:si, $script:li)]
            if ($null -ne $ci -and $flat[$ci].text.Length -eq 0) { $script:boxSeen = $true }
        }
    }
    # The next dialog line when a fresh short box has stopped growing and its width fits that line (0.6 to 1.6 times
    # Get-WidthEst), the next line has 1 to 5 letters, and the current line was read or is short itself; else -1.
    function Test-ShortByWidth($i) {
        if (-not $script:boxFresh -or $script:boxSame -lt 1 -or -not $script:boxNow) { return -1 }
        $b = $script:boxNow
        if ($b[1] -lt 0.02 -or $b[1] -gt 0.048 -or $b[0] -gt 0.15) { return -1 }
        if (-not ($script:seenLine -eq $i -or $flat[$i].text.Length -le 5)) { return -1 }
        $n = Get-NextDialog $i
        if ($n -lt 0) { return -1 }
        $nx = $flat[$n]
        if ($nx.text.Length -lt 1 -or $nx.text.Length -gt 5 -or $nx.w -le 0) { return -1 }
        $gb = $script:gameBox
        $wh = $b[0] * $gb[2] / $gb[3]
        $r = $wh / $nx.w
        $script:widthNote = ('width {0:N3} of the game height, {1:N3} expected, {2:N2}x' -f $wh, $nx.w, $r)
        if ($r -lt 0.6 -or $r -gt 1.6) {
            if (-not $script:widthLogged) { $script:widthLogged = $true; Write-OcrLog ('  short new text, width does not fit the next line: ' + $script:widthNote) }
            return -1
        }
        return $n
    }
    # Step aside when new short text (one row, at most 15% of the width, typed out) has been on screen for 0.5 s and no
    # line was found for it: the game's own text shows (short lines mostly keep the official words). When the next line
    # is a long one, wait 1 s: in a real log (2026-11-30_b) long lines sometimes showed their first letter or two for
    # about 0.5 s before going on (22:05:35, 22:06:56, 22:07:25, 22:07:39); with 1 s none of them would step aside.
    function Update-Aside {
        if ($script:away -or -not $script:auto) { return }
        $b = $script:boxNow
        $wait = 0.5
        $nI = Get-NextDialog $flatIndex[('{0}:{1}' -f $script:si, $script:li)]
        if ($nI -ge 0 -and $flat[$nI].text.Length -gt 5) { $wait = 1.0 }
        if ($script:boxFresh -and -not $script:aside -and $script:boxSame -ge 1 -and $b -and $b[0] -le 0.15 -and $b[1] -le 0.048 -and
            ([DateTime]::Now - $script:freshAt).TotalSeconds -ge $wait) {
            Set-Aside $true ('new short text that fits no line, width {0:N1}% of the game' -f ($b[0] * 100))
        }
    }
    $script:lastYNote = ''
    $script:lastGbNote = ''

    # ---- the story screen's buttons (v40) ----
    # A story screen has five buttons at the top right (bookmark C, hide H, look back R, auto P, SKIP G;
    # 1920x1080 screenshot: x 40.8%..96.9%, y 3.4%..8.3%). Battles and menus do not. Two of the five words
    # read there = a story screen is showing. Used only around a story whose first line cannot be read
    # ("......" after a battle), where the white ink alone looks the same as a battle (real logs: ink on at
    # 0.0005 with nothing read, for seconds, in the middle of a battle).
    # The words are Korean, written as character codes (this file stays ASCII).
    $barWords = @(
        (-join ([char[]]@(0xCC45, 0xAC08, 0xD53C))),
        (-join ([char[]]@(0xC228, 0xAE30, 0xAE30))),
        (-join ([char[]]@(0xB3CC, 0xC544, 0xBCF4, 0xAE30))),
        (-join ([char[]]@(0xC790, 0xB3D9))),
        'SKIP'
    )
    $script:barOn = $false     # last reading of the buttons (for the log)
    $script:barLeft = $false   # since the subtitle hid itself, the buttons have been gone at least once
    $script:barHits = 0
    $script:barNoted = $false  # the "not seen" note was written for this hiding
    $script:barText = ''       # what was last read where the buttons are
    $script:barLine = -1       # the line shown because of the buttons (flat index); watched until left
    $script:barFrom = -1       # where we were before that
    $script:barMiss = 0
    $script:barAt = [DateTime]::Now
    # v41: a word of 3 letters or more also counts with one wrong letter (a real log read 2 of the 5 right,
    # just enough; a third had one wrong letter).
    function Test-BarWord($k, $w) {
        if ($k.Contains($w)) { return $true }
        if ($w.Length -lt 3) { return $false }
        for ($i = 0; ($i + $w.Length) -le $k.Length; $i++) {
            if ([OverlayForm]::Lev($k.Substring($i, $w.Length), $w) -le 1) { return $true }
        }
        return $false
    }
    function Test-StoryBar {
        $gb = Get-GameBox
        $a = $areas.bar
        $objs = Read-Region ($gb[0] + $gb[2] * $a[0]) ($gb[1] + $gb[3] * $a[1]) ($gb[2] * $a[2]) ($gb[3] * $a[3]) $false $false 'bar'
        $txt = (@($objs | ForEach-Object { $_.text }) -join ' ')
        $script:barText = $txt
        $k = (Get-Key $txt).ToUpperInvariant()
        $n = 0
        foreach ($w in $barWords) { if (Test-BarWord $k $w) { $n++ } }
        $on = ($n -ge 2)
        if ($on -ne $script:barOn) {
            $script:barOn = $on
            $st = 'off'
            if ($on) { $st = 'on' }
            Write-OcrLog ('story buttons: {0} ({1} of 5 read: {2})' -f $st, $n, $txt)
        }
        return $on
    }
    # The first dialog line of story number $si0 (flat index), or -1.
    function Get-FirstDialog($si0) {
        if ($si0 -lt 0) { return -1 }
        $k = $flatIndex[('{0}:{1}' -f $si0, 0)]
        if ($null -eq $k) { return -1 }
        while ($k -lt $flat.Count -and $flat[$k].si -eq $si0) {
            if ($flat[$k].ok) { return $k }
            $k++
        }
        return -1
    }

    function Invoke-AutoMatch {
        # Read once more (black text on white, 2x) when nothing is read: only around very short lines,
        # where OCR misses most ("Ne.", "Euk!"; not "......", which has no letters).
        $curR = $flatIndex[('{0}:{1}' -f $script:si, $script:li)]
        $retry = ($flat[$curR].ok -and $flat[$curR].text.Length -le 3)
        $nrI = Get-NextDialog $curR
        if (-not $retry -and $nrI -ge 0) { $retry = ($flat[$nrI].text.Length -le 3) }
        $yNote = ''
        if ($script:mode -eq 'cover' -and -not $script:gameBox) {
            # Game window unknown and the subtitle window covers the text: read what is under the window,
            # without its top part where the name is (the name is not used, and the tested reading started
            # below it: 72% of the game height, the window starts at 69%).
            $cut = [int]($form.Height * 0.146)
            $objs = Read-Region $form.Left ($form.Top + $cut) $form.Width ($form.Height - $cut) $true $retry 'story'
            $script:nameRead = ''
            $script:otherRead = ''
            $script:boxNote = ''
        } else {
            # The game's name plate and text lines (fractions of the game window, see $areas).
            $gb = Get-GameBox
            $a = $areas.story
            $objs = Read-Region ($gb[0] + $gb[2] * $a[0]) ($gb[1] + $gb[3] * $a[1]) ($gb[2] * $a[2]) ($gb[3] * $a[3]) $true $retry 'story'
            # Lines in the name plate band: the speaker's name, kept apart from the text.
            # v40: where each line was read (middle, % of the game height; "n" = taken as the name plate),
            # to see why the name and the text sometimes land on the wrong side of the limit (2-12 lines 36-39).
            $kept = @(); $nameLines = @(); $ys = @()
            foreach ($o in $objs) {
                $cy = $a[1] + (([double]$o.y + [double]$o.h / 2) / $gb[3])
                if ($cy -lt $nameBandEnd) { $nameLines += [string]$o.text; $ys += ('{0:N0}n' -f ($cy * 100)) }
                else { $kept += $o; $ys += ('{0:N0}' -f ($cy * 100)) }
            }
            $objs = $kept
            $script:nameRead = ($nameLines -join ' ')
            $yNote = ($ys -join ' ')
            if ([Math]::Abs($script:regionAngle) -ge 1) { $yNote += (' angle {0:N0}' -f $script:regionAngle) }
            # v41: taken as turned, and the first reading has no real text (3 letters or less, or just the name
            # of this or the next line's speaker): use the second reading of the text rows if it has more.
            if ($script:tiltRead) {
                $k0 = Get-Key (@($kept | ForEach-Object { $_.text }) -join '')
                $k1 = Get-Key (@($script:tiltRead | ForEach-Object { $_.text }) -join '')
                $poor = ($k0.Length -le 3)
                if (-not $poor) {
                    foreach ($ix in @($curR, $nrI)) {
                        if ($ix -ge 0 -and $flat[$ix].name.Length -gt 0 -and [OverlayForm]::SimFull($k0, $flat[$ix].name) -ge 0.75) { $poor = $true }
                    }
                }
                if ($poor -and $k1.Length -ge 4 -and $k1.Length -gt $k0.Length) {
                    $objs = $script:tiltRead
                    $yNote += ' (text rows read again: white text only)'
                }
            }
            # v43: two readings of the text rows: the story area as it is (name plate band cut off above) and the
            # rows alone as white text only. The white one is used only when it really fits a nearby line (0.6, the
            # normal-play limit) and at least as well as the other; else the reading as it is stays, also when it
            # read nothing: the rules for lines that cannot be read ("......", "Euk!") need that emptiness, and
            # the white one may read the dots of "......" as junk letters.
            $script:otherRead = ''
            if ($null -ne $script:whiteRead) {
                $kR = Get-Key (@($objs | ForEach-Object { $_.text }) -join '')
                $kW = Get-Key (@($script:whiteRead | ForEach-Object { $_.text }) -join '')
                if ($kW -ne $kR) {
                    $useW = $false
                    if ($kW.Length -gt 0) {
                        $sW = Get-ReadScore $script:whiteRead $curR
                        $sR = Get-ReadScore $objs $curR
                        $useW = ($sW -ge 0.6 -and $sW -ge $sR)
                    }
                    if ($useW) {
                        $script:otherRead = '(white text only; as is: ' + (@($objs | ForEach-Object { $_.text }) -join ' / ') + ')'
                        $objs = $script:whiteRead
                    } else {
                        $script:otherRead = '(as is; white text only: ' + (@($script:whiteRead | ForEach-Object { $_.text }) -join ' / ') + ')'
                    }
                }
            }
            # v44: where the white letters of the text rows are, in % of the game window, to half a percent:
            # to tune a rule for lines too short to be read (by their width). Logged when it changes.
            $script:boxNote = ''
            if ($script:whiteBox) {
                $wbx = $script:whiteBox
                if ($wbx[2] -gt 0) {
                    $bxp = [Math]::Round(($a[0] + $wbx[0] / $gb[2]) * 200) / 2
                    $byp = [Math]::Round(($a[1] + $wbx[1] / $gb[3]) * 200) / 2
                    $bwp = [Math]::Round($wbx[2] / $gb[2] * 200) / 2
                    $bhp = [Math]::Round($wbx[3] / $gb[3] * 200) / 2
                    $script:boxNote = ('x {0:N1} y {1:N1} w {2:N1} h {3:N1}' -f $bxp, $byp, $bwp, $bhp)
                } else { $script:boxNote = 'none' }
            }
            $gbNote = ('{0}x{1}' -f [int]$gb[2], [int]$gb[3])
            if ($gbNote -ne $script:lastGbNote) { $script:lastGbNote = $gbNote; Write-OcrLog ('game box: ' + $gbNote) }
        }
        Set-NameKeys $script:nameRead
        $script:mainOcrMs = $script:lastOcrMs
        if ($script:readAgain) { Write-OcrLog ('read again (white text only, 2x): ' + (@($objs | ForEach-Object { $_.text }) -join ' / ')) }
        # Ink on / off. "newInk": the text rows were empty and now something is written (a new line started).
        $prevInk = $script:inkState
        if ($script:inkShare -ge $inkOn) { $script:inkState = 'on' } elseif ($script:inkShare -lt $inkOff) { $script:inkState = 'off' }
        $newInk = ($prevInk -eq 'off' -and $script:inkState -eq 'on')
        if ($prevInk -ne $script:inkState) { Write-OcrLog ('ink: {0} ({1:N5})' -f $script:inkState, $script:inkShare) }
        $lines = @($objs | ForEach-Object { $_.text })
        $all = Get-Key ($lines -join '')
        $first = ''; $rest = ''
        if ($lines.Count -ge 1) { $first = Get-Key $lines[0] }
        if ($lines.Count -ge 2) { $rest = Get-Key ($lines[1..($lines.Count - 1)] -join '') }

        $isNew = ($all -ne $script:lastAll)
        if (-not $isNew) { $script:stablePrev = $script:stable; $script:stable = Get-Steps $script:stableAt }
        else {
            $script:stable = 0; $script:stablePrev = -1; $script:stableAt = $script:tickAt; $script:lastAll = $all
            $nm = ''
            if ($script:nameRead) { $nm = '[' + $script:nameRead + '] ' }
            Write-OcrLog ('read: ' + $nm + ($lines -join ' / '))
            # v43: the other reading of the text rows, when the two differ (which one was used comes first).
            if ($script:otherRead) { Write-OcrLog ('  ' + $script:otherRead) }
        }
        if ($yNote -ne $script:lastYNote) {
            $script:lastYNote = $yNote
            if ($yNote) { Write-OcrLog ('  y: ' + $yNote) }
        }
        # (Not while hidden: in battle the white numbers and buttons would fill the log.)
        if (-not $script:away -and $script:boxNote -ne $script:lastBoxNote) {
            $script:lastBoxNote = $script:boxNote
            if ($script:boxNote) { Write-OcrLog ('  white box: ' + $script:boxNote) }
        }
        Update-BoxFresh
        $script:lastRead = ($lines -join ' ')
        $cur0 = $flatIndex[('{0}:{1}' -f $script:si, $script:li)]
        $atEnd = Test-StoryEnd $cur0
        # Speaker's name: read the same twice in a row?
        $nameKey = Get-Key $script:nameRead
        if ($nameKey -eq $script:lastNameKey) { $script:nameStable = Get-Steps $script:nameAt }
        else {
            $script:nameStable = 0; $script:lastNameKey = $nameKey; $script:nameAt = $script:tickAt
            if ($nameKey -and -not $isNew) { Write-OcrLog ('name: ' + $script:nameRead) }
        }
        # v40: hidden (battle, menus), and the line to come back with is the first line of a story and cannot be
        # read ("......" with no speaker: 1-12 after the battle; "Euk..."): no rule below can see it, they all
        # look at the next line of the same story or need letters. The story screen's buttons tell it instead:
        # gone at least once since hiding, now read twice in a row (1 s) with ink in the text rows and no letters.
        # The line is the story's first dialog line when we are on it or before it (stage chosen on the chapter screen),
        # or the first of the next story when the current one is the last of its story.
        if ($script:away -and $script:gameBox) {
            $tg = -1
            $fdI = Get-FirstDialog $flat[$cur0].si
            if ($fdI -ge $cur0) { $tg = $fdI }
            elseif ($atEnd) { $tg = Get-FirstDialog ($flat[$cur0].si + 1) }
            if ($tg -ge 0 -and $flat[$tg].text.Length -le 3) {
                # Little extra reading in battle (v24: less work there): the buttons are read every time only
                # until they are first seen gone; after that only when there are no letters and there is ink.
                $cand = ($all.Length -eq 0 -and $script:inkState -eq 'on')
                if (-not $script:barLeft) {
                    if (-not (Test-StoryBar)) { $script:barLeft = $true }
                    $script:barHits = 0
                } elseif ($cand) {
                    if (Test-StoryBar) {
                        $script:barHits++
                        if ($script:barHits -ge 2) {
                            $script:barHits = 0
                            $script:progress = 1.0
                            Move-To $tg 'story screen again, its first line cannot be read'
                            $script:barFrom = $cur0; $script:barLine = $tg; $script:barMiss = 0; $script:barAt = $script:tickAt
                            return
                        }
                    } else {
                        $script:barHits = 0
                        # Once per hiding: what was read there, to see whether the buttons can be read at all.
                        if (-not $script:barNoted) {
                            $script:barNoted = $true
                            Write-OcrLog ('story buttons not seen (no letters, ink {0:N5}), read there: {1}' -f $script:inkShare, $script:barText)
                        }
                    }
                } else { $script:barHits = 0 }
            }
        } elseif ($script:barLine -ge 0) {
            # Shown because of the buttons: while still on that line, look at them every other reading (0.5 s).
            # Gone four times in a row (2 s): it was not a story screen (or it was left): back and hide again.
            if ($script:barLine -ne $cur0 -or -not $script:gameBox) { $script:barLine = -1 }
            else {
                # (v55: by time, 0.5 s with a little room, not every 2nd reading)
                if (($script:tickAt - $script:barAt).TotalSeconds -ge 0.42) {
                    $script:barAt = $script:tickAt
                    if (Test-StoryBar) { $script:barMiss = 0 }
                    else {
                        $script:barMiss++
                        if ($script:barMiss -ge 4) {
                            $bf = $flat[$script:barFrom]
                            $script:si = $bf.si; $script:li = $bf.li
                            $script:barLine = -1
                            Set-Away $true 'the story screen is gone'
                            $script:barLeft = $true
                            $form.Invalidate()
                            if ($pform.Visible) { $pform.Invalidate() }
                            return
                        }
                    }
                }
            }
        }
        # The text cannot be read (nothing, or 1-3 letters), but the name plate shows the next line's speaker.
        if ($all.Length -le 3) {
            $nsI = Test-NameStep $cur0 $nameKey
            if ($nsI -ge 0) {
                $script:progress = 1.0
                Move-To $nsI ('the name plate shows the next speaker: ' + $script:nameRead)
                return
            }
            # v48: new short text, typed out, that cannot be read: the next line if its width fits.
            $wsI = Test-ShortByWidth $cur0
            if ($wsI -ge 0) {
                $script:progress = 1.0
                Move-To $wsI ('short new text by its width: ' + $script:widthNote)
                return
            }
        }
        if ($all.Length -eq 0) {
            if ($script:seenLine -eq $cur0) { $script:blankAt = $cur0 }
            # No letters on screen. Lines made only of punctuation (like "......") read as nothing, and very
            # short lines ("Ne.", 1-2 letters) are often not read either: if we were on the right line,
            # the text is gone for two readings, and the very next line of the same story is such a line, go to it.
            # (Between two normal lines the screen is empty for one reading only.)
            $c0 = $flat[$cur0]
            # The text rows were wiped and something new is being written that cannot be read: when the next
            # dialog line is a short one ("......", "Ne."), that is it. Works for two short lines in a row too
            # (the screen never shows letters, only the ink comes and goes), and after a choice.
            $nxI = Get-NextDialog $cur0
            if ($newInk -and $nxI -ge 0 -and $flat[$nxI].text.Length -le 3) {
                $script:progress = 1.0
                Move-To $nxI 'new text that cannot be read'
                return
            }
            if ($c0.ok -and $c0.text.Length -le $shortMax) {
                Set-Sync 'ok'
                # A short last line: the screen stays empty in battle too. Hide after about 2 seconds.
                if ($atEnd -and $script:stable -ge 8) { Set-Away $true 'end of the story, nothing on screen' }
                return
            }
            if ((Test-Crossed 1) -and $script:sync -eq 'ok' -and $nxI -ge 0 -and $flat[$nxI].text.Length -le $shortMax) {
                $script:progress = 1.0
                Move-To $nxI 'no letters on screen'
                return
            }
            if ($script:stable -ge 1) {
                Set-Sync 'none'
                if ($atEnd) { Set-Away $true 'end of the story, nothing on screen' }
            }
            return
        }
        # v40: the text rows show only the name of the next line's speaker, for about a second (the 4th
        # reading the same), nothing in the name plate band, and the current line's own text was read before:
        # the game is on the next line, whose text cannot be read. (2-12 line 39 "ji... hwigwannim..." by
        # Tipa: for 10 s only "Tipa" was read, in the text rows. Why the name sits there and why the text is
        # not read is not known yet, see the "y:" lines of the log. Replay of ten real logs: only that line moves.)
        if ((Test-Crossed 3) -and $nameKey.Length -eq 0 -and $script:seenLine -eq $cur0) {
            $nlI = Get-NextDialog $cur0
            if ($nlI -ge 0 -and $flat[$nlI].name.Length -gt 0 -and $flat[$cur0].text.Length -ge 4 -and
                $all.Length -le ($flat[$nlI].name.Length + 1) -and
                [OverlayForm]::SimFull($all, $flat[$nlI].name) -ge 0.75 -and
                [OverlayForm]::Sim($all, $flat[$cur0].text, 1) -lt 0.6) {
                $script:progress = 1.0
                Move-To $nlI ('only the speaker name is left in the text rows: ' + $script:lastRead)
                return
            }
        }
        # Same text as last time and already handled: nothing to do (the first repeat is still used below).
        # (v55: the repeat that reaches one step, 0.22 s; repeats before it, at a short interval, are skipped too.)
        if ($script:stablePrev -ge 0 -and -not (Test-Crossed 1)) { return }

        $cur = $flatIndex[('{0}:{1}' -f $script:si, $script:li)]

        # 1) Normal play: the next lines (3 back .. 30 ahead).
        $m = Find-Line $first $rest $all ([Math]::Max(0, $cur - 3)) ([Math]::Min($flat.Count - 1, $cur + 30)) 0.6 6 $cur $true $nameKey
        if ($m.idx -ge 0) {
            if ($m.idx -eq $cur) {
                # v44: the same text typed again after a blank screen, and the next dialog line has the same text
                # (4 letters or more) by the same speaker: the game is on that line (hidden 9-2 YC00902BA lines 3
                # and 4 are the same; the 1-letter line 5 after them could not be reached from line 3).
                if ($script:blankAt -eq $cur -and $script:seenLine -eq $cur) {
                    $agI = Get-NextDialog $cur
                    $c0 = $flat[$cur]
                    if ($agI -ge 0 -and $c0.text.Length -ge 4 -and $flat[$agI].text -eq $c0.text -and $flat[$agI].name -eq $c0.name) {
                        $script:blankAt = -1
                        $script:seenLine = $agI
                        $script:progress = Get-Progress $m.x $flat[$agI]
                        Move-To $agI 'the same text again, the next line is the same'
                        return
                    }
                }
                $script:blankAt = -1
                if ($script:altLo -ge 0) { Save-StageAlias $flat[$cur].si }   # (v51)
                $script:altLo = -1; $script:altHi = -1; $script:altLabel = ''   # (v50: the chosen story is the one on screen)
                $script:sameAt = $script:tickAt   # (v76: for the click mark, see Update-ClickWait)
                $script:seenLine = $cur; Reset-ChapterNote 'a line fits'; Set-Away $false ''; Set-Sync 'ok'; Set-Progress (Get-Progress $m.x $flat[$cur]); Write-Decision $isNew ('same line, score {0:N2}' -f $m.raw); return
            }
            $c = $flat[$m.idx]
            # Still typing and another line starts the same way: wait for more text.
            $typing = (($m.x.Length + 2) -lt $c.text.Length)
            if ($typing -and $m.rival -ge ($m.raw - 0.08)) {
                Write-Decision $isNew 'waiting: two lines start alike'
                $script:stable = 0; $script:lastAll = $null; return
            }
            # A short line can look like the start of a longer one: move only once the text has stopped changing.
            if (-not $typing -and $c.text.Length -lt 10 -and $script:stable -lt 1) { Write-Decision $isNew 'waiting: short line'; return }
            $script:progress = Get-Progress $m.x $c
            Reset-ChapterNote 'a line fits'   # (v83)
            Move-To $m.idx ('score {0:N2}' -f $m.raw)
            return
        }

        # 1a) v50: a stage chosen on the chapter screen whose number has a main and a hidden story, and the name did
        # not tell which: the first lines of the other one are tried too (normal-play limits).
        if ($script:altLo -ge 0) {
            $ma = Find-Line $first $rest $all $script:altLo $script:altHi 0.6 6 $script:altLo $true $nameKey
            if ($ma.idx -ge 0) {
                $c = $flat[$ma.idx]
                $typing = (($ma.x.Length + 2) -lt $c.text.Length)
                if (-not ($typing -and $ma.rival -ge ($ma.raw - 0.08)) -and ($typing -or $c.text.Length -ge 10 -or $script:stable -ge 1)) {
                    $script:progress = Get-Progress $ma.x $c
                    Save-StageAlias $c.si   # (v51)
                    Reset-ChapterNote 'a line fits'   # (v83)
                    Move-To $ma.idx ('the other story of this stage number, score {0:N2}' -f $ma.raw)
                    return
                }
            }
        }

        # 1b) The very first reading of a new line, while the game starts typing it (2 to 5 letters), is exactly
        # the start of the next line of the same story, of no other line ahead and not of the current line: go there.
        # (Some lines come out broken after the first letters, e.g. a hidden speaker's voice effect on a red
        # background in 1-3: "i mang hal... in gan deul..." read right only as its first two letters.)
        # (v18: from 3 letters one wrong letter is allowed: the same line was first read as "0 mang hal...".)
        $nsI = Get-NextDialog $cur
        if ($all.Length -ge 2 -and $all.Length -le 5 -and $nsI -ge 0) {
            $nx = $flat[$nsI]
            $thr = 1.0
            if ($all.Length -ge 3) { $thr = 0.66 }
            if ((Get-StartSim $all $nx.text) -ge $thr -and (Get-StartSim $all $flat[$cur].text) -lt $thr) {
                $other = $false
                # Only lines close ahead count (v23: 30 lines blocked 1-5 line 36 "hihi..." because line 49
                # starts the same way; the case this guards against, an unchosen branch, is 2 lines ahead).
                for ($i = $nsI + 1; $i -le [Math]::Min($flat.Count - 1, $nsI + 5); $i++) {
                    if ($flat[$i].ok -and (Get-StartSim $all $flat[$i].text) -ge $thr) { $other = $true; break }
                }
                if (-not $other) {
                    $script:progress = Get-Progress $all $nx
                    Move-To $nsI 'start of the next line'
                    return
                }
            }
        }

        # 2) Lines made only of punctuation (like "......") cannot be read. If the screen has shown just a
        # speaker name twice in a row, step to the next such line of that speaker (at most 3 ahead).
        if ($script:stable -ge 1 -and $first.Length -gt 0 -and $rest.Length -le 1) {
            $c0 = $flat[$cur]
            if ($c0.ok -and $c0.text.Length -eq 0 -and $c0.name.Length -gt 0 -and [OverlayForm]::Sim($c0.name, $first, 1) -ge 0.6) { Set-Away $false ''; Set-Sync 'ok'; return }
            for ($i = $cur + 1; $i -le [Math]::Min($flat.Count - 1, $cur + 3); $i++) {
                $c = $flat[$i]
                if ($c.ok -and $c.text.Length -eq 0 -and $c.name.Length -gt 0 -and [OverlayForm]::Sim($c.name, $first, 1) -ge 0.6) {
                    $script:progress = 1.0
                    Move-To $i 'name only'
                    return
                }
            }
        }

        # 3) Same letters as the current line, but the pieces came in another order or a few are missing
        # (something bright behind the text can break a line in two): still the current line.
        $c0 = $flat[$cur]
        if ($c0.ok -and $c0.text.Length -ge 10 -and $all.Length -ge 10) {
            $bs = [OverlayForm]::BagSim($all, $c0.text)
            if ($bs -ge 0.8) {
                Reset-ChapterNote 'a line fits'; Set-Away $false ''; Set-Sync 'ok'; Set-Progress 1.0
                Write-Decision $isNew ('same line, letters match in another order {0:N2}' -f $bs)
                return
            }
        }

        # 4) Lost (started at another place, skipped a scene, replayed an old one): look in the whole chapter.
        # Stricter than normal play: a clear fit (0.8), at least 10 characters, and no other line as good.
        $m = Find-Line $first $rest $all 0 ($flat.Count - 1) 0.8 10 $cur $false $nameKey
        if ($m.idx -ge 0 -and $m.idx -ne $cur) {
            $c = $flat[$m.idx]
            $typing = (($m.x.Length + 2) -lt $c.text.Length)
            $unclear = ($typing -and $m.rival -ge ($m.raw - 0.08))
            if (-not $unclear -and ($typing -or $c.text.Length -ge 10)) {
                $script:progress = Get-Progress $m.x $c
                Reset-ChapterNote 'a line fits'   # (v83)
                Move-To $m.idx ('found elsewhere, score {0:N2}' -f $m.raw)
                return
            }
        }

        Write-Decision $isNew 'no line fits'
        Note-ChapterMiss $all   # (v83)
        if ($script:away -and $all.Length -ge 2 -and (Test-Speaker (Get-Key $script:nameRead))) { $script:seekHit = $true; $script:seekKey = $all }   # (v85)
        # (v86) Stepped aside, and another text has stopped on screen that fits no line either: the place is taken as
        # wrong (the strip turns amber and asks for the find button). Not the same letters again ("nanami?" three lines
        # in a row) and not the start of them (the next reading while it types).
        if ($script:aside -and -not $script:asideLost -and $script:stable -ge 1 -and $all.Length -ge 2 -and
            $all -ne $script:asideKey -and -not ([string]$script:asideKey).StartsWith($all, [System.StringComparison]::Ordinal)) {
            $script:asideLost = $true
            Write-OcrLog ('  aside: the next text fits no line either, place taken as wrong: ' + $script:lastRead)
        }
        # Text is on screen, it has stopped changing, and no line fits it.
        if ($script:stable -ge 1) {
            # A very short line can be read as other letters (1-5 line 44 "pu-heup..." read as two Chinese
            # letters). The line before was right, 1 to 3 letters have stopped on screen, and the next line of
            # the same story has at most 3 letters: go to it.
            $ngI = Get-NextDialog $cur
            # A new text stays on screen that fits no line, but has much in common with the next dialog line
            # (letters in any order): voices with breaking letters (1-10 line 2 "hihi... domang?" read as
            # "6 hi.. do (Chinese letter)?", 1-11 line 14 read with "...sulga:" in front). At least 2 letters and
            # 40% in common, more than with the current line, and between half and twice its length.
            if ((Test-Crossed 1) -and $ngI -ge 0 -and $all.Length -ge 2) {
                $nt = $flat[$ngI].text
                if ($nt.Length -gt 0 -and $all.Length -ge $nt.Length * 0.5 -and $all.Length -le $nt.Length * 2) {
                    $bn = [OverlayForm]::BagSim($all, $nt)
                    $cn = [Math]::Round($bn * [Math]::Max($all.Length, $nt.Length))
                    $bc = 0.0
                    if ($flat[$cur].text.Length -gt 0) { $bc = [OverlayForm]::BagSim($all, $flat[$cur].text) }
                    if ($cn -ge 2 -and $bn -ge 0.4 -and $bn -gt $bc) {
                        $script:progress = 1.0
                        Move-To $ngI ('looks like the next line, letters in common {0:N2}' -f $bn)
                        return
                    }
                }
            }
            if ((Test-Crossed 1) -and $script:sync -eq 'ok' -and $all.Length -le 3 -and $ngI -ge 0 -and
                $flat[$ngI].text.Length -ge 1 -and $flat[$ngI].text.Length -le 3) {
                $script:progress = 1.0
                Move-To $ngI 'short line read as other letters'
                return
            }
            Set-Sync 'lost'
            # After the last line of a story the game goes to battle (or a menu): get out of the way.
            if ($atEnd) { Set-Away $true 'end of the story, other text on screen' }
        }
    }

    # ---- choices: white boxes with the translated options, drawn over the game's choice boxes ----
    # Clicks go through this window, so the game's own boxes are still clicked.
    $cform = New-Object OverlayForm
    $cform.ClickThrough = $true
    $keyColor = [System.Drawing.Color]::FromArgb(1, 2, 3)   # this color is see-through
    $cform.BackColor = $keyColor
    $cform.TransparencyKey = $keyColor
    $script:choiceBoxes = @()
    $script:choiceMiss = 0
    $script:choiceMissAt = [DateTime]::Now
    $script:choiceOn = $true
    if ($settings -and -not $preV23 -and $settings.choice -eq $false) { $script:choiceOn = $false }
    $script:choiceFontPx = 20
    $brushBox = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
    $brushDark = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(24, 24, 28))
    $fmtMid = New-Object System.Drawing.StringFormat
    $fmtMid.LineAlignment = [System.Drawing.StringAlignment]::Center
    if ($script:ocr) { [void]$cform.Handle; [void]$cform.HideFromCapture() }

    $cform.add_Paint({
        param($s, $e)
        $g = $e.Graphics
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
        $reg = [System.Drawing.FontStyle]::Regular
        $px = [System.Drawing.GraphicsUnit]::Pixel
        foreach ($b in $script:choiceBoxes) {
            $g.FillRectangle($brushBox, [int]$b.x, [int]$b.y, [int]$b.w, [int]$b.h)
            $pad = [int]($script:choiceFontPx * 0.6)
            $avail = [Math]::Max(10, $b.w - 2 * $pad)
            $f = New-Object System.Drawing.Font('Malgun Gothic', [single]$script:choiceFontPx, $reg, $px)
            # Long text: smaller letters, so that two lines fit in the box.
            if ($g.MeasureString($b.text, $f).Width -gt $avail) {
                $f.Dispose()
                $f = New-Object System.Drawing.Font('Malgun Gothic', [single]($script:choiceFontPx * 0.78), $reg, $px)
            }
            $r = New-Object System.Drawing.RectangleF([single]($b.x + $pad), [single]$b.y, [single]$avail, [single]$b.h)
            $g.DrawString($b.text, $f, $brushDark, $r, $fmtMid)
            $f.Dispose()
        }
    })

    # ---- "show reading areas" (v30): outlines of the areas read, over the game ----
    # Same kind of window as the choice cover: clicks go through, the key color is see-through, and it is left
    # out of screen captures (so the outlines are never read). The area just read is bright and thick,
    # the others thin, dim and dashed, with how long ago they were read.
    $rform = New-Object OverlayForm
    $rform.ClickThrough = $true
    $rform.BackColor = $keyColor
    $rform.TransparencyKey = $keyColor
    if ($script:ocr) { [void]$rform.Handle; [void]$rform.HideFromCapture() }
    $regionColors = @{
        story = [System.Drawing.Color]::FromArgb(79, 211, 138); choice = [System.Drawing.Color]::FromArgb(255, 180, 84)
        chapter = [System.Drawing.Color]::FromArgb(106, 168, 255); stage = [System.Drawing.Color]::FromArgb(213, 140, 255)
    }
    $rform.add_Paint({
        param($s, $e)
        $g = $e.Graphics
        # no smoothing: soft edges would mix with the see-through color
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::SingleBitPerPixelGridFit
        $now = [DateTime]::Now
        $fpx = [Math]::Max(12, [int]($script:panelPx * 0.95))
        $f = New-Object System.Drawing.Font('Malgun Gothic', [single]$fpx, [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
        $dark = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(20, 22, 28))
        $names = @{ story = $ui.rStory; choice = $ui.rChoice; chapter = $ui.rChapter; stage = $ui.rStage }
        foreach ($k in @('chapter', 'stage', 'choice', 'story')) {
            $r = $script:regions[$k]
            if (-not $r) { continue }
            $age = ($now - $r[4]).TotalSeconds
            $hot = ($age -lt 0.45)
            $c = $regionColors[$k]
            if (-not $hot) { $c = [System.Drawing.Color]::FromArgb([int]($c.R * 0.6), [int]($c.G * 0.6), [int]($c.B * 0.6)) }
            $pw = 1
            if ($hot) { $pw = 3 }
            $pen = New-Object System.Drawing.Pen($c, [single]$pw)
            if (-not $hot) { $pen.DashStyle = [System.Drawing.Drawing2D.DashStyle]::Dash }
            $x = $r[0] - $rform.Left; $y = $r[1] - $rform.Top
            $g.DrawRectangle($pen, [int]$x, [int]$y, [int]($r[2] - 1), [int]($r[3] - 1))
            if ($k -eq 'story') {
                # the rows where the white text ("ink") is counted
                $penInk = New-Object System.Drawing.Pen($c, [single]1)
                $penInk.DashStyle = [System.Drawing.Drawing2D.DashStyle]::Dot
                $g.DrawRectangle($penInk, [int]($x + 3), [int]($y + $r[3] * $inkRow0), [int]($r[2] - 7), [int]($r[3] * ($inkRow1 - $inkRow0)))
                $penInk.Dispose()
            }
            $pen.Dispose()
            if ($hot) { $when = $ui.rNow } elseif ($age -lt 60) { $when = ($ui.rAgo -f [int]$age) } else { $when = $ui.rLong }
            $txt = ('{0} - {1}' -f $names[$k], $when)
            $sz = $g.MeasureString($txt, $f)
            $ly = $y - $sz.Height - 1
            if ($ly -lt 0) { $ly = $y + 2 }
            $lb = New-Object System.Drawing.SolidBrush($c)
            $g.FillRectangle($lb, [single]$x, [single]$ly, [single]($sz.Width + 6), [single]$sz.Height)
            $g.DrawString($txt, $f, $dark, [single]($x + 3), [single]$ly)
            $lb.Dispose()
        }
        $f.Dispose(); $dark.Dispose()
    })
    # Keep the outline window on the game window (called with the panel, about once a second).
    function Update-Regions {
        if (-not $script:regionsOn) { if ($rform.Visible) { $rform.Visible = $false }; return }
        $gb = Get-GameBox
        $nb = New-Object System.Drawing.Rectangle($gb[0], $gb[1], $gb[2], $gb[3])
        if ($rform.Bounds -ne $nb) { $rform.Bounds = $nb }
        if (-not $rform.Visible) { $rform.Visible = $true }
        $rform.Raise()
        $rform.Invalidate()
    }
    function Switch-Regions {
        $script:regionsOn = -not $script:regionsOn
        Update-Regions
    }

    # ---- v85: the strip. While the subtitle is out of the way, a small band just above the game's name plate says
    # why, so the program does not look stopped (asked by the user 2026-12-05: "with short lines, or after going to
    # another chapter, nothing shows and I cannot tell whether it stopped or is working"; chosen on a sketch page:
    # the strip and the big button's second line both). Three kinds:
    #   aside: the subtitle stepped aside for new short text that fits no line (the game's own text shows); v86 (asked by
    #          the user: "I cannot tell from it whether I may click on"; chosen on a sketch page): no dots, words that say
    #          what to do ("short line, no subtitle for it - just go on")
    #   lost:  (v86) still aside and the next text fits no line either: amber, "the place is wrong - click find"
    #   seek:  hidden (story over), and story text with a known speaker's name plate fits no line, 2 readings
    #   note:  the chapter note is on (v83), while the subtitle shows or story text is on screen; amber, no dots
    # Clicks go through it and screen readings do not see it (like the choice cover).
    $sform = New-Object OverlayForm
    $sform.ClickThrough = $true
    $sform.BackColor = [System.Drawing.Color]::FromArgb(12, 14, 18)
    $sform.Opacity = 0.86
    if ($script:ocr) { [void]$sform.Handle; [void]$sform.HideFromCapture() }
    $script:stripKind = ''; $script:stripText = ''; $script:stripAt = [DateTime]::Now; $script:stripBox = ''
    $script:seekN = 0; $script:seekHit = $false; $script:seekAt = [DateTime]::MinValue; $script:seekKey = ''
    $script:asideLost = $false; $script:asideKey = ''
    $script:stripFont = $null; $script:stripFontPx = 0
    $brushStrip = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
    $penStrip = New-Object System.Drawing.Pen([System.Drawing.Color]::White, 1)
    $colorStripWarn = [System.Drawing.Color]::FromArgb(235, 180, 60)
    $stripTimer = New-Object System.Windows.Forms.Timer
    $stripTimer.Interval = 40
    $stripTimer.add_Tick({ if ($sform.Visible -and $script:stripKind -eq 'seek') { $sform.Invalidate() } else { $stripTimer.Stop() } })
    function Get-StripKind {
        if (-not $script:ocr -or -not $script:auto -or $script:userHidden -or $script:moveOn) { return '' }
        $seeking = ($script:away -and $script:seekN -ge 2 -and ([DateTime]::Now - $script:seekAt).TotalSeconds -lt 1.6)
        if ($script:chNote -and (-not $script:away -or $seeking)) { return 'note' }
        if ($script:aside -and -not $script:away) {
            if ($script:asideLost) { return 'lost' }
            return 'aside'
        }
        if ($seeking) { return 'seek' }
        return ''
    }
    function Update-Strip {
        $k = Get-StripKind
        if ($k -ne $script:stripKind) {
            $kn = $k
            if (-not $kn) { $kn = 'off' }
            Write-OcrLog ('  strip: ' + $kn)
            $script:stripKind = $k; $script:stripAt = [DateTime]::Now
            $pform.Invalidate()
        }
        if ($k -eq '') {
            if ($sform.Visible) { $sform.Visible = $false }
            $stripTimer.Stop()
            return
        }
        $t = [string]$ui.stripNote
        if ($k -eq 'aside') { $t = [string]$ui.stripAside }
        elseif ($k -eq 'lost') { $t = [string]$ui.stripLost }
        elseif ($k -eq 'seek') { $t = ([string]$ui.stripSeek -f [string]$script:chapter.title) }
        # 1920x1080: letters 20 px, the band 40 px tall, its bottom at 67.2% of the game height (the name plate
        # starts at 70.4%), its left edge where the cover layout's window starts (17.5%).
        $gb = Get-GameBox
        $fpx = [Math]::Max(12, [int][Math]::Round($gb[3] * 0.0185))
        if ($fpx -ne $script:stripFontPx) {
            if ($script:stripFont) { $script:stripFont.Dispose() }
            $script:stripFont = New-Object System.Drawing.Font('Malgun Gothic', [single]$fpx, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
            $script:stripFontPx = $fpx
        }
        $sh = [int]($fpx * 2)
        $sw = [int]($fpx * 1.2) + [System.Windows.Forms.TextRenderer]::MeasureText($t, $script:stripFont).Width
        if ($k -eq 'seek') { $sw += [int]($fpx * 2.45) }   # (v86: dots only while looking)
        $sx = [int]($gb[0] + $gb[2] * 0.175)
        $sy = [int]($gb[1] + $gb[3] * 0.672) - $sh
        $key = ('{0},{1},{2},{3},{4}' -f $sx, $sy, $sw, $sh, $t)
        if ($key -ne $script:stripBox) {
            $script:stripBox = $key
            $script:stripText = $t
            $sform.Bounds = New-Object System.Drawing.Rectangle($sx, $sy, $sw, $sh)
            $rp = Get-RoundPath 0 0 $sw $sh ([int]($sh * 0.25))
            $oldR = $sform.Region
            $sform.Region = New-Object System.Drawing.Region($rp)
            $rp.Dispose()
            if ($oldR) { $oldR.Dispose() }
            $sform.Invalidate()
        }
        if (-not $sform.Visible) { $sform.Visible = $true; $sform.Raise() }
        if ($k -eq 'seek' -and -not $stripTimer.Enabled) { $stripTimer.Start() }
    }
    $sform.add_Paint({
        param($s, $e)
        $g = $e.Graphics
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $sw = $sform.ClientSize.Width; $sh = $sform.ClientSize.Height
        $fpx = $script:stripFontPx
        $warn = ($script:stripKind -eq 'note' -or $script:stripKind -eq 'lost')
        if ($warn) { $penStrip.Color = $colorStripWarn; $penStrip.Width = [single][Math]::Max(1.5, $fpx * 0.08) }
        else { $penStrip.Color = [System.Drawing.Color]::FromArgb(80, 255, 255, 255); $penStrip.Width = [single]1 }
        $bp = Get-RoundPath 0 0 ($sw - 1) ($sh - 1) ([int]($sh * 0.25))
        $g.DrawPath($penStrip, $bp)
        $bp.Dispose()
        $tx = [single]($fpx * 0.6)
        if ($script:stripKind -eq 'seek') {
            # three dots as after a click (v80): 0.45 x the letters, 0.3 apart, each 25% to 95% in 1.05 s
            $dd = [single]($fpx * 0.45); $dg = [single]($fpx * 0.3)
            $el = ([DateTime]::Now - $script:stripAt).TotalSeconds
            for ($dk = 0; $dk -lt 3; $dk++) {
                $ph = ($el - $dk * 0.18) % 1.05
                if ($ph -lt 0) { $ph += 1.05 }
                $ph = $ph / 1.05
                if ($ph -lt 0.35) { $u = $ph / 0.35 } else { $u = (1 - $ph) / 0.65 }
                $u = $u * $u * (3 - 2 * $u)
                $brushStrip.Color = [System.Drawing.Color]::FromArgb([int](255 * (0.25 + 0.7 * $u)), 255, 255, 255)
                $g.FillEllipse($brushStrip, [single]($tx + $dk * ($dd + $dg)), [single](($sh - $dd) / 2), $dd, $dd)
            }
            $tx = [single]($tx + 3 * $dd + 2 * $dg + $fpx * 0.5)
        }
        $tc = [System.Drawing.Color]::White
        if ($warn) { $tc = $colorStripWarn }
        if ($script:stripFont) {
            $ty = [int](($sh - [System.Windows.Forms.TextRenderer]::MeasureText('A', $script:stripFont).Height) / 2)
            [System.Windows.Forms.TextRenderer]::DrawText($g, $script:stripText, $script:stripFont, (New-Object System.Drawing.Point([int]$tx, $ty)), $tc)
        }
    })

    function Hide-Choice {
        if ($cform.Visible) { $cform.Visible = $false; Write-OcrLog 'choice: hidden' }
        $script:choiceBoxes = @()
    }

    # The inside of the game window; the whole main screen if the game window is not known.
    function Get-GameBox {
        $b = $null
        if ($script:gameProc) { $b = [OverlayForm]::ClientBox($script:gameHwnd) }
        if (-not $b) {
            $sb = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
            $b = @($sb.X, $sb.Y, $sb.Width, $sb.Height)
        }
        return , $b
    }

    # If the next step is a choice, read the right side of the game. When the official option texts are
    # there, cover each of them (at the place where it was read) with its translation.
    function Invoke-ChoiceCheck {
        $cur = $flatIndex[('{0}:{1}' -f $script:si, $script:li)]
        $k = -1
        for ($i = $cur; $i -le [Math]::Min($flat.Count - 1, $cur + 2); $i++) {
            if ($flat[$i].choice) { $k = $i; break }
        }
        if ($k -lt 0 -or -not $script:choiceOn) { $script:choiceMiss = 0; Hide-Choice; return }

        $gb = Get-GameBox
        # Part of the game that can hold choice boxes: right half, between the top menu and the dialogue.
        $a = $areas.choice
        $rx0 = [int]($gb[0] + $gb[2] * $a[0]); $ry0 = [int]($gb[1] + $gb[3] * $a[1])
        $rw0 = [int]($gb[2] * $a[2]); $rh0 = [int]($gb[3] * $a[3])
        $objs = Read-Region $rx0 $ry0 $rw0 $rh0 $false $false 'choice'

        $opts = @(@($stories[$flat[$k].si].steps)[$flat[$k].li].opts)
        $n = $opts.Count
        $ys = New-Object 'double[]' $n
        $found = New-Object 'bool[]' $n
        $left = [double]::MaxValue
        $hit = 0
        for ($j = 0; $j -lt $n; $j++) {
            $want = Get-Key $opts[$j].o
            $bestS = 0.0; $bestO = $null
            foreach ($o in $objs) {
                $sc = [OverlayForm]::SimFull((Get-Key $o.text), $want)
                if ($sc -gt $bestS) { $bestS = $sc; $bestO = $o }
            }
            if ($bestO -and $bestS -ge 0.6) {
                $found[$j] = $true; $hit++
                $ys[$j] = $bestO.y + $bestO.h / 2
                if ($bestO.x -lt $left) { $left = $bestO.x }
            }
        }
        if ($hit -eq 0) {
            # Not there (yet), or already chosen. Hide after two misses in a row, 0.22 s apart or more (v55).
            if ($script:choiceMiss -eq 0) { $script:choiceMissAt = $script:tickAt }
            $script:choiceMiss++
            if ($script:choiceMiss -ge 2 -and (Get-Steps $script:choiceMissAt) -ge 1) { Hide-Choice }
            return
        }
        $script:choiceMiss = 0

        # Options that were not read: place them from a read neighbour (boxes are evenly spaced).
        $pitch = $gb[3] * 0.1165
        $firstJ = -1; $lastJ = -1
        for ($j = 0; $j -lt $n; $j++) { if ($found[$j]) { if ($firstJ -lt 0) { $firstJ = $j }; $lastJ = $j } }
        if ($lastJ -gt $firstJ) { $pitch = ($ys[$lastJ] - $ys[$firstJ]) / ($lastJ - $firstJ) }
        for ($j = 0; $j -lt $n; $j++) {
            if ($found[$j]) { continue }
            $m = $firstJ
            for ($q = 0; $q -lt $n; $q++) { if ($found[$q] -and [Math]::Abs($q - $j) -lt [Math]::Abs($m - $j)) { $m = $q } }
            $ys[$j] = $ys[$m] + ($j - $m) * $pitch
        }

        $bh = [int]($gb[3] * 0.080)
        $bx = [int][Math]::Max(0, $left - $gb[2] * 0.018)
        $boxes = @()
        for ($j = 0; $j -lt $n; $j++) {
            $boxes += [pscustomobject]@{ x = $bx; y = [int]($ys[$j] - $bh / 2); w = ($rw0 - $bx); h = $bh; text = [string]$opts[$j].t }
        }

        # Redraw only when something really changed (the read position jitters by a pixel or two).
        $changed = ($boxes.Count -ne @($script:choiceBoxes).Count)
        if (-not $changed) {
            for ($j = 0; $j -lt $n; $j++) {
                $old = $script:choiceBoxes[$j]
                if ($old.text -ne $boxes[$j].text -or [Math]::Abs($old.y - $boxes[$j].y) -gt 6 -or [Math]::Abs($old.x - $boxes[$j].x) -gt 6) { $changed = $true }
            }
        }
        if ($changed) {
            $script:choiceBoxes = $boxes
            $script:choiceFontPx = [Math]::Max(12, [int]($gb[3] * 0.026))
            $cform.Bounds = New-Object System.Drawing.Rectangle($rx0, $ry0, $rw0, $rh0)
            $cform.Invalidate()
            Write-OcrLog ('choice: {0}/{1} options read at step {2}' -f $hit, $n, ($flat[$k].li + 1))
        }
        if (-not $cform.Visible) { $cform.Visible = $true }
        $cform.Raise()
    }

    # ---- which chapter: the chapter screen shows its number and name big near the upper left ----
    # (one 1920x1080 screenshot: "18 <name>" at x 7%..29%, y 17%..24%; other chapters may put it elsewhere,
    # so a wide area is read: x 0%..65%, y 5%..60%, leaving out the text lines at the bottom and the choices
    # at the right). About once a second while no story line is on screen. Of the lines that look like
    # "<number> <name with Korean letters>", the tallest is taken (the chapter name is the biggest text).
    # The same chapter must be read twice in a row before the subtitle file is switched.
    $script:seenChapter = ''      # chapter read on the game screen, like "18 <name>"
    $script:seenChapterOk = $true # a subtitle file for it exists
    $script:chapCand = ''         # chapter read last time (to switch only when read twice)
    # The stage chosen on the chapter screen shows big at the right: "1-5<name>" (1920x1080 screenshot:
    # x 60%..77%, y 13%..17%). Read x 55%..100%, y 5%..32%; when a stage is read (once, since v37), put the
    # subtitle at the start of that story, so it is ready when the story begins.
    $script:stageCand = ''
    $script:chapFlip = $false
    # v47: when a chapter or stage name was last read on screen (the chapter screen is up). For 15 s after that the
    # names are read about once a second each even while the subtitle is away (otherwise every 4 s: less work in
    # battle). In a real log a stage was started 4-5 s after it was chosen, so a 4 s pace could miss it.
    $script:menuSeenAt = [DateTime]::MinValue
    function Set-MenuSeen {
        if ($script:away -and ([DateTime]::Now - $script:menuSeenAt).TotalSeconds -ge 15) {
            Write-OcrLog 'chapter screen seen: chapter and stage names read about once a second'
        }
        $script:menuSeenAt = [DateTime]::Now
    }
    $script:seenStage = ''
    # v36: the stage check no longer writes the chapter label. Both checks run in turn, so the label (and the
    # log) flipped between "1 <chapter>" and "1-10 <stage>" every half second. The panel shows the chapter
    # read and the story being followed; a stage read on screen that has no subtitles is kept here instead.
    $script:stageMiss = ''
    # Result of the last stage reading for the "find the place now" button (v39): @(kind, text), kind ok / warn.
    # Left $null when no stage name was on screen.
    $script:stageRes = $null
    # A chapter label of another chapter number is stale once a stage of chapter $cn was read: forget it.
    function Clear-SeenChapterIfNot($cn) {
        if ($script:seenChapter -and -not $script:seenChapter.StartsWith(('{0} ' -f $cn))) {
            $script:seenChapter = ''; $script:seenChapterOk = $true
        }
    }
    function Set-StageMiss($label) {
        if ($script:stageMiss -eq $label) { return }
        $script:stageMiss = $label
        if ($pform.Visible) { $pform.Invalidate() }
    }
    function Set-SeenChapter($label, $ok, $fileName) {
        if ($script:seenChapter -eq $label -and $script:seenChapterOk -eq $ok) { return }
        $script:seenChapter = $label; $script:seenChapterOk = $ok
        if ($ok) { Write-OcrLog ('chapter on screen: {0} -> {1}' -f $label, $fileName) }
        else { Write-OcrLog ('chapter on screen: {0} -> no subtitle file' -f $label) }
        if ($pform.Visible) { $pform.Invalidate() }
    }
    function Switch-Chapter($f) {
        Clear-Hold ''   # (v84) the held line belongs to the chapter before
        Load-Chapter $f
        Build-Flat
        $script:altLo = -1; $script:altHi = -1; $script:altLabel = ''   # (v50: the line numbers changed)
        $script:si = 0; $script:li = 0; $script:lastAll = $null; $script:progress = 1.0; $script:stable = 0
        $script:boxSeen = $false; Clear-Fresh   # (v48)
        $script:seenLine = -1; $script:barLine = -1
        $script:stageMiss = ''
        Hide-Choice
        Write-OcrLog ('chapter switched: {0} ({1})' -f $f.Name, $chapter.title)
        Write-Host ('Chapter: {0} ({1})' -f $chapter.title, $f.Name)
        $form.Invalidate()
        Save-Settings
    }
    # Number of a chapter file's title ("01 <name>" -> 1), or -1.
    function Get-ChapterNo($c) {
        $cm = [regex]::Match([string]$c.title, '^(\d{1,3})')
        if ($cm.Success) { return [int]$cm.Groups[1].Value }
        return -1
    }
    # v57: choose the chapter by hand (asked by the user: side and event stories were never found, their names on
    # the screen have no chapter number). v58 (asked by the user: "as easy to see as the subtitle on / off button,
    # stories too, user friendly"; mock-ups chosen by the user: a two-pane window, a big button): a big blue button
    # under the subtitle button opens a window with the chapters on the left (story order, a number tag for main
    # chapters, "side" for the others, a green dot on the one in use) and the stories of the chapter chosen on the
    # right (number, a hidden tag, "after the battle" and such in grey, "now" on the one being followed).
    # Double-click a story, Enter or "start from this story": the subtitle goes to line 1 of that story (in another
    # chapter file, that file is loaded first). Esc or "close" keeps everything. Screen reading waits while the
    # window is open (it sits over the game, and the reading would go on in the modal loop).
    $script:pickOpen = $false
    $script:pickCache = @{}
    # Story titles of a chapter file: the loaded one from memory, the others read once and kept.
    function Get-PickStories($c) {
        if ($c.file.Name -eq $pick.Name) { return , @(@($stories) | ForEach-Object { [string]$_.title }) }
        if ($script:pickCache.ContainsKey($c.file.Name)) { return , $script:pickCache[$c.file.Name] }
        # The "title" keys of the file in order: the chapter first, then one per story (steps have no "title";
        # checked on the 30 files of v56). Reading the whole file as JSON is slow in PowerShell 5.1.
        $t = @()
        try {
            $txt = [System.IO.File]::ReadAllText($c.file.FullName, $utf8)
            $ms = [regex]::Matches($txt, '"title"\s*:\s*"((?:[^"\\]|\\.)*)"')
            $t = @(for ($k = 1; $k -lt $ms.Count; $k++) { [regex]::Unescape($ms[$k].Groups[1].Value) })
        }
        catch { Write-OcrLog ('ERROR (choose the chapter): ' + $_.Exception.Message) }
        $script:pickCache[$c.file.Name] = $t
        return , $t
    }
    # Chapter -> tag, name, filled tag or not, category number. v67: the tag is the category of the chapter file
    # ("cat", ui text catN: "main", "side", "event", "sub" ...). v70: the name keeps its number as in the game's
    # story archive ("01 ...", "EX00 ...", "ER00 ..."; v67~v69 moved it into the tag and lost the "00" of EX00).
    # Files without "cat": tag "01", "EX", else "side", as before v67.
    function Get-PickTag($c) {
        $title = [string]$c.title
        $lab = ''
        if ($c.cat -ge 0 -and $ui.ContainsKey('cat' + $c.cat)) { $lab = [string]$ui['cat' + $c.cat] }
        $fill = ($c.cat -eq 1)
        if ($lab) { return , @($lab, $title, $fill, [int]$c.cat) }
        $m = [regex]::Match($title, '^(\d{2}) (.+)$')
        if ($m.Success) {
            $tag = $m.Groups[1].Value
            return , @($tag, $m.Groups[2].Value, ($fill -or $c.cat -lt 0), [int]$c.cat)
        }
        $m = [regex]::Match($title, '^EX\d* (.+)$')
        if ($m.Success) {
            $tag = 'EX'
            return , @($tag, $m.Groups[1].Value, ($fill -or $c.cat -lt 0), [int]$c.cat)
        }
        return , @($ui.pickSide, $title, $fill, [int]$c.cat)
    }
    # Story title -> hidden tag (the word "hidden" at the start, in Korean), name, part on the right (none now).
    # v69: the "(before the battle)" / "(after the battle)" at the end stays in the name, as bright as the name
    # (v58~v68 drew it dim on the right; build_subtitles.py writes both since v69).
    function Get-PickStory($title) {
        $t = [string]$title; $hid = ''; $sub = ''
        $m = [regex]::Match($t, '^(\uD788\uB4E0) (.+)$')
        if ($m.Success) { $hid = $m.Groups[1].Value; $t = $m.Groups[2].Value }
        return , @($hid, $t, $sub)
    }
    function Pick-Chapter {
        if ($script:pickOpen -or $script:noteOpen) { return }
        $script:pickOpen = $true
        $front = [OverlayForm]::Foreground()
        $wasBusy = $script:busy
        $script:busy = $true
        $selC = -1; $selS = -1
        $px = [System.Drawing.GraphicsUnit]::Pixel
        $fp = [Math]::Max(15, [int]($script:panelPx * 1.05))
        $res = New-Object System.Collections.ArrayList   # fonts, brushes, pens, formats: disposed at the end
        $fN = New-Object System.Drawing.Font('Malgun Gothic', [single]$fp, [System.Drawing.FontStyle]::Regular, $px)
        $fBd = New-Object System.Drawing.Font('Malgun Gothic', [single]$fp, [System.Drawing.FontStyle]::Bold, $px)
        $fSm = New-Object System.Drawing.Font('Malgun Gothic', [single]([Math]::Max(11, $fp * 0.82)), [System.Drawing.FontStyle]::Regular, $px)
        $fSmB = New-Object System.Drawing.Font('Malgun Gothic', [single]([Math]::Max(11, $fp * 0.82)), [System.Drawing.FontStyle]::Bold, $px)
        $fTag = New-Object System.Drawing.Font('Malgun Gothic', [single]([Math]::Max(10, $fp * 0.72)), [System.Drawing.FontStyle]::Bold, $px)
        $cBg = [System.Drawing.Color]::FromArgb(16, 18, 24)
        $cBar = [System.Drawing.Color]::FromArgb(11, 13, 18)
        $cLine = [System.Drawing.Color]::FromArgb(30, 36, 48)
        $cText = [System.Drawing.Color]::FromArgb(230, 233, 239)
        $cDim = [System.Drawing.Color]::FromArgb(154, 163, 178)
        $brBg = New-Object System.Drawing.SolidBrush($cBg)
        $brText = New-Object System.Drawing.SolidBrush($cText)
        $brDim = New-Object System.Drawing.SolidBrush($cDim)
        $brSel = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(26, 38, 60))
        $penSel = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(84, 136, 210), [single][Math]::Max(1.0, $fp * 0.08))
        $brGreen = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(80, 210, 120))
        $brOrange = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 190, 120))
        $brTagMain = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(59, 44, 16))
        $brTagMainT = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(242, 196, 109))
        $penTagSide = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(58, 66, 82), [single]1)
        $brTagSideT = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(180, 188, 202))
        # v67: outline and text colour of the category tags (filled gold: main chapters). Others: the side colours.
        $tagPen = @{}; $tagBr = @{}
        foreach ($kv in @(@(5, 96, 74, 30, 236, 190, 92), @(6, 40, 72, 104, 120, 192, 240), @(8, 40, 88, 62, 140, 214, 170),
                @(11, 104, 50, 78, 240, 150, 190))) {
            $tagPen[$kv[0]] = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb($kv[1], $kv[2], $kv[3]), [single]1)
            $tagBr[$kv[0]] = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb($kv[4], $kv[5], $kv[6]))
            [void]$res.Add($tagPen[$kv[0]]); [void]$res.Add($tagBr[$kv[0]])
        }
        $brHid = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(46, 33, 64))
        $brHidT = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(210, 178, 245))
        $fmtPkMid = New-Object System.Drawing.StringFormat
        $fmtPkMid.Alignment = [System.Drawing.StringAlignment]::Center
        $fmtPkMid.LineAlignment = [System.Drawing.StringAlignment]::Center
        $fmtPkMid.FormatFlags = [System.Drawing.StringFormatFlags]::NoWrap
        $fmtL = New-Object System.Drawing.StringFormat
        $fmtL.LineAlignment = [System.Drawing.StringAlignment]::Center
        $fmtL.FormatFlags = [System.Drawing.StringFormatFlags]::NoWrap
        $fmtL.Trimming = [System.Drawing.StringTrimming]::EllipsisCharacter
        $fmtR = New-Object System.Drawing.StringFormat
        $fmtR.Alignment = [System.Drawing.StringAlignment]::Far
        $fmtR.LineAlignment = [System.Drawing.StringAlignment]::Center
        $fmtR.FormatFlags = [System.Drawing.StringFormatFlags]::NoWrap
        foreach ($o in @($fN, $fBd, $fSm, $fSmB, $fTag, $brBg, $brText, $brDim, $brSel, $penSel, $brGreen, $brOrange,
                $brTagMain, $brTagMainT, $penTagSide, $brTagSideT, $brHid, $brHidT, $fmtPkMid, $fmtL, $fmtR)) { [void]$res.Add($o) }
        # Changed by the event handlers (a hashtable, so the handlers change this one and not a copy of their own).
        $pk = @{ eps = @() }
        $chTags = @()
        foreach ($c in $chapterList) {
            $tg = Get-PickTag $c
            $chTags += , [pscustomobject]@{ tag = $tg[0]; name = $tg[1]; main = $tg[2]; cat = $tg[3]; who = [string]$c.who; file = $c.file.Name }
        }
        $dlg = New-Object System.Windows.Forms.Form
        try {
            $dlg.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
            $dlg.Font = $fN
            $dlg.Text = $ui.pickTitle
            $dlg.BackColor = $cBg
            $dlg.ForeColor = $cText
            $dlg.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
            $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
            $dlg.TopMost = $true; $dlg.ShowInTaskbar = $false
            $dlg.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
            $wa = [System.Windows.Forms.Screen]::FromPoint($pform.Location).WorkingArea
            $W = [int][Math]::Min($fp * 52, $wa.Width - 40)
            $H = [int][Math]::Min($fp * 37, $wa.Height - 80)
            $m = [int]($fp * 0.6)
            $topH = [int]($fp * 3.2); $botH = [int]($fp * 4.2); $hdH = [int]($fp * 2.0)
            $leftW = [int]($fp * 25)
            $listY = $topH + $hdH
            $listH = $H - $botH - $listY - $m

            # Where the subtitle is now: chapter, story, line.
            $top = New-Object System.Windows.Forms.Panel
            $top.Bounds = New-Object System.Drawing.Rectangle(0, 0, $W, $topH)
            $top.BackColor = $cBg
            $top.add_Paint({
                param($s, $e)
                $g = $e.Graphics
                $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
                $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
                $h = $top.ClientSize.Height
                $d = [int]($fp * 0.62)
                $x = [single]($fp * 1.0)
                $g.FillEllipse($brGreen, [single]$x, [single](($h - $d) / 2), [single]$d, [single]$d)
                $x += $d + $fp * 0.6
                $st = $stories[$script:si]
                $parts = @(@($ui.pickNow, $fSm, $brDim), @([string]$chapter.title, $fBd, $brText),
                    @(('{0}. {1}' -f ($script:si + 1), (Get-PickStory $st.title)[1]), $fBd, $brOrange))
                $lineTxt = ($ui.line -f ($script:li + 1), @($st.steps).Count)
                $rw = [single]($g.MeasureString($lineTxt, $fSm).Width + $fp)
                foreach ($p in $parts) {
                    $room = $top.ClientSize.Width - $rw - $x
                    if ($room -le $fp) { break }
                    $pw = [single][Math]::Min($g.MeasureString([string]$p[0], $p[1]).Width, $room)
                    $g.DrawString([string]$p[0], $p[1], $p[2], (New-Object System.Drawing.RectangleF([single]$x, [single]0, [single]$pw, [single]$h)), $fmtL)
                    $x += $pw + $fp * 0.5
                }
                $g.DrawString($lineTxt, $fSm, $brDim, (New-Object System.Drawing.RectangleF([single]0, [single]0, [single]($top.ClientSize.Width - $fp), [single]$h)), $fmtR)
                $lp = New-Object System.Drawing.Pen($cLine, [single]1)
                $g.DrawLine($lp, 0, ($h - 1), $top.ClientSize.Width, ($h - 1))
                $lp.Dispose()
            })

            $hdC = New-Object System.Windows.Forms.Label
            $hdC.Text = $ui.pickChapters
            $hdC.Font = $fSm; $hdC.ForeColor = $cDim; $hdC.BackColor = $cBg
            $hdC.TextAlign = [System.Drawing.ContentAlignment]::BottomLeft
            $hdC.Bounds = New-Object System.Drawing.Rectangle(($m + [int]($fp * 0.4)), $topH, ($leftW - 2 * $m - [int]($fp * 0.4)), ($hdH - [int]($fp * 0.3)))
            $hdS = New-Object System.Windows.Forms.Label
            $hdS.Font = $fSmB; $hdS.ForeColor = $cText; $hdS.BackColor = $cBg
            $hdS.TextAlign = [System.Drawing.ContentAlignment]::BottomLeft
            $hdS.AutoEllipsis = $true
            $hdS.Bounds = New-Object System.Drawing.Rectangle(($leftW + $m + [int]($fp * 0.4)), $topH, ($W - $leftW - 2 * $m), ($hdH - [int]($fp * 0.3)))
            $sep = New-Object System.Windows.Forms.Panel
            $sep.BackColor = $cLine
            $sep.Bounds = New-Object System.Drawing.Rectangle($leftW, $topH, 1, ($H - $botH - $topH))

            $lbC = New-Object System.Windows.Forms.ListBox
            $lbS = New-Object System.Windows.Forms.ListBox
            foreach ($lb in @($lbC, $lbS)) {
                $lb.DrawMode = [System.Windows.Forms.DrawMode]::OwnerDrawFixed
                $lb.ItemHeight = [int]($fp * 2.7)
                $lb.IntegralHeight = $false
                $lb.BorderStyle = [System.Windows.Forms.BorderStyle]::None
                $lb.BackColor = $cBg
                $lb.ForeColor = $cText
            }
            $lbC.Bounds = New-Object System.Drawing.Rectangle($m, $listY, ($leftW - 2 * $m), $listH)
            $lbS.Bounds = New-Object System.Drawing.Rectangle(($leftW + $m), $listY, ($W - $leftW - 2 * $m), $listH)
            for ($i = 0; $i -lt $chTags.Count; $i++) { [void]$lbC.Items.Add($i) }

            $lbC.add_DrawItem({
                param($s, $e)
                if ($e.Index -lt 0 -or $e.Index -ge $chTags.Count) { return }
                $it = $chTags[$e.Index]
                $g = $e.Graphics
                $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
                $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
                $r = $e.Bounds
                $g.FillRectangle($brBg, $r)
                if (($e.State -band [System.Windows.Forms.DrawItemState]::Selected) -ne 0) {
                    $p = Get-RoundPath ($r.X + 1) ($r.Y + 2) ($r.Width - 3) ($r.Height - 4) ([int]($fp * 0.4))
                    $g.FillPath($brSel, $p); $g.DrawPath($penSel, $p); $p.Dispose()
                }
                if (-not $pk.tagW) {
                    # v67: one width for every tag (the widest one), so the names start in one column.
                    $wMax = 0
                    foreach ($q in $chTags) { $wq = $g.MeasureString([string]$q.tag, $fTag).Width; if ($wq -gt $wMax) { $wMax = $wq } }
                    $pk.tagW = [int][Math]::Max($fp * 2.6, $wMax + $fp * 0.9)
                }
                $tw = $pk.tagW; $th = [int]($fp * 1.5)
                $tx = $r.X + [int]($fp * 0.6); $ty = $r.Y + [int](($r.Height - $th) / 2)
                $tp = Get-RoundPath $tx $ty $tw $th ([int]($fp * 0.25))
                if ($it.main) { $g.FillPath($brTagMain, $tp); $tb = $brTagMainT }
                elseif ($tagPen.ContainsKey($it.cat)) { $g.DrawPath($tagPen[$it.cat], $tp); $tb = $tagBr[$it.cat] }
                else { $g.DrawPath($penTagSide, $tp); $tb = $brTagSideT }
                $tp.Dispose()
                $g.DrawString([string]$it.tag, $fTag, $tb, (New-Object System.Drawing.RectangleF([single]$tx, [single]$ty, [single]$tw, [single]$th)), $fmtPkMid)
                $nx = $tx + $tw + [int]($fp * 0.6)
                $right = $r.Right - [int]($fp * 0.8)
                if ($it.file -eq $pick.Name) {
                    $d = [int]($fp * 0.5)
                    $g.FillEllipse($brGreen, ($right - $d), ($r.Y + [int](($r.Height - $d) / 2)), $d, $d)
                    $right -= $d + [int]($fp * 0.5)
                }
                if ($it.who) {
                    $sw = [single]($g.MeasureString([string]$it.who, $fSm).Width)
                    $g.DrawString([string]$it.who, $fSm, $brDim, (New-Object System.Drawing.RectangleF([single]($right - $sw), [single]$r.Y, $sw, [single]$r.Height)), $fmtR)
                    $right -= [int]($sw + $fp * 0.5)
                }
                $g.DrawString([string]$it.name, $fN, $brText, (New-Object System.Drawing.RectangleF([single]$nx, [single]$r.Y, [single]([Math]::Max(1, $right - $nx)), [single]$r.Height)), $fmtL)
            })
            $lbS.add_DrawItem({
                param($s, $e)
                if ($e.Index -lt 0 -or $e.Index -ge $pk.eps.Count) { return }
                $it = $pk.eps[$e.Index]
                $g = $e.Graphics
                $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
                $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
                $r = $e.Bounds
                $g.FillRectangle($brBg, $r)
                if (($e.State -band [System.Windows.Forms.DrawItemState]::Selected) -ne 0) {
                    $p = Get-RoundPath ($r.X + 1) ($r.Y + 2) ($r.Width - 3) ($r.Height - 4) ([int]($fp * 0.4))
                    $g.FillPath($brSel, $p); $g.DrawPath($penSel, $p); $p.Dispose()
                }
                $x = $r.X + [int]($fp * 0.4)
                $nw = [int]($fp * 1.7)
                $g.DrawString([string]($e.Index + 1), $fSm, $brDim, (New-Object System.Drawing.RectangleF([single]$x, [single]$r.Y, [single]$nw, [single]$r.Height)), $fmtR)
                $x += $nw + [int]($fp * 0.7)
                if ($it.hid) {
                    $tw = [int]($g.MeasureString([string]$it.hid, $fTag).Width + $fp * 0.5); $th = [int]($fp * 1.4)
                    $ty = $r.Y + [int](($r.Height - $th) / 2)
                    $tp = Get-RoundPath $x $ty $tw $th ([int]($fp * 0.25))
                    $g.FillPath($brHid, $tp); $tp.Dispose()
                    $g.DrawString([string]$it.hid, $fTag, $brHidT, (New-Object System.Drawing.RectangleF([single]$x, [single]$ty, [single]$tw, [single]$th)), $fmtPkMid)
                    $x += $tw + [int]($fp * 0.5)
                }
                $right = $r.Right - [int]($fp * 0.8)
                if ($it.cur) {
                    $cw = [single]($g.MeasureString($ui.pickNow, $fSmB).Width)
                    $g.DrawString($ui.pickNow, $fSmB, $brGreen, (New-Object System.Drawing.RectangleF([single]($right - $cw), [single]$r.Y, $cw, [single]$r.Height)), $fmtR)
                    $right -= [int]($cw + $fp * 0.6)
                }
                if ($it.sub) {
                    $sw = [single]($g.MeasureString([string]$it.sub, $fSm).Width)
                    $g.DrawString([string]$it.sub, $fSm, $brDim, (New-Object System.Drawing.RectangleF([single]($right - $sw), [single]$r.Y, $sw, [single]$r.Height)), $fmtR)
                    $right -= [int]($sw + $fp * 0.5)
                }
                $g.DrawString([string]$it.name, $fN, $brText, (New-Object System.Drawing.RectangleF([single]$x, [single]$r.Y, [single]([Math]::Max(1, $right - $x)), [single]$r.Height)), $fmtL)
            })

            # Bottom bar: hint, close, start.
            $bot = New-Object System.Windows.Forms.Panel
            $bot.BackColor = $cBar
            $bot.Bounds = New-Object System.Drawing.Rectangle(0, ($H - $botH), $W, $botH)
            $bw1 = [int]($fp * 5); $bw2 = [int]($fp * 8.5); $bh = [int]($fp * 2.8)
            $by = [int](($botH - $bh) / 2)
            $okB = New-Object System.Windows.Forms.Button
            $okB.Text = $ui.pickOk
            $okB.Font = $fBd
            $okB.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
            $okB.FlatAppearance.BorderSize = 0
            $okB.UseVisualStyleBackColor = $false
            $okB.BackColor = [System.Drawing.Color]::FromArgb(30, 125, 70)
            $okB.ForeColor = [System.Drawing.Color]::White
            $okB.DialogResult = [System.Windows.Forms.DialogResult]::OK
            $okB.Bounds = New-Object System.Drawing.Rectangle(($W - $m - $bw2), $by, $bw2, $bh)
            $noB = New-Object System.Windows.Forms.Button
            $noB.Text = $ui.pickCancel
            $noB.Font = $fN
            $noB.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
            $noB.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(62, 66, 78)
            $noB.UseVisualStyleBackColor = $false
            $noB.BackColor = [System.Drawing.Color]::FromArgb(35, 38, 47)
            $noB.ForeColor = $cText
            $noB.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
            $noB.Bounds = New-Object System.Drawing.Rectangle(($W - $m - $bw2 - $m - $bw1), $by, $bw1, $bh)
            $hint = New-Object System.Windows.Forms.Label
            $hint.Text = $ui.pickHelp
            $hint.Font = $fSm; $hint.ForeColor = $cDim; $hint.BackColor = $cBar
            $hint.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
            $hint.AutoEllipsis = $true
            $hint.Bounds = New-Object System.Drawing.Rectangle(($m + [int]($fp * 0.4)), 0, [Math]::Max(10, ($W - 4 * $m - $bw1 - $bw2)), $botH)
            $bot.Controls.AddRange(@($hint, $noB, $okB))

            # A chapter chosen on the left: its stories on the right (the story being followed, else the first, selected).
            $lbC.add_SelectedIndexChanged({
                $ci = $lbC.SelectedIndex
                if ($ci -lt 0) { return }
                $cc = $chapterList[$ci]
                $dlg.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
                $titles = Get-PickStories $cc
                $dlg.Cursor = [System.Windows.Forms.Cursors]::Default
                $isCur = ($cc.file.Name -eq $pick.Name)
                $list = @()
                for ($k = 0; $k -lt $titles.Count; $k++) {
                    $ps = Get-PickStory $titles[$k]
                    $list += , [pscustomobject]@{ hid = $ps[0]; name = $ps[1]; sub = $ps[2]; cur = ($isCur -and $k -eq $script:si) }
                }
                $pk.eps = $list
                $lbS.BeginUpdate()
                $lbS.Items.Clear()
                for ($k = 0; $k -lt $list.Count; $k++) { [void]$lbS.Items.Add($k) }
                $lbS.EndUpdate()
                $hn = $chTags[$ci].name
                if ($chTags[$ci].who) { $hn = $hn + ' (' + $chTags[$ci].who + ')' }
                $hdS.Text = ($ui.pickStories -f $hn, $list.Count)
                if ($isCur -and $script:si -lt $list.Count) { $lbS.SelectedIndex = $script:si }
                elseif ($list.Count -gt 0) { $lbS.SelectedIndex = 0 }
                if ($lbS.SelectedIndex -ge 0) { $lbS.TopIndex = [Math]::Max(0, $lbS.SelectedIndex - 3) }
                $okB.Enabled = ($list.Count -gt 0)
            })
            $lbS.add_DoubleClick({ if ($lbS.SelectedIndex -ge 0) { $dlg.DialogResult = [System.Windows.Forms.DialogResult]::OK } })

            $dlg.Controls.AddRange(@($top, $hdC, $hdS, $sep, $lbC, $lbS, $bot))
            $dlg.AcceptButton = $okB; $dlg.CancelButton = $noB
            $dlg.ClientSize = New-Object System.Drawing.Size($W, $H)
            # Start on the chapter in use.
            $cur = 0
            for ($i = 0; $i -lt $chTags.Count; $i++) { if ($chTags[$i].file -eq $pick.Name) { $cur = $i } }
            if ($chTags.Count -gt 0) {
                $lbC.SelectedIndex = $cur
                $lbC.TopIndex = [Math]::Max(0, $cur - 3)
            }
            # Next to the panel (where it was clicked), kept on that screen.
            $x0 = [Math]::Max($wa.Left, [Math]::Min($pform.Left, $wa.Right - $dlg.Width))
            $y0 = [Math]::Max($wa.Top, [Math]::Min($pform.Top, $wa.Bottom - $dlg.Height))
            $dlg.Location = New-Object System.Drawing.Point([int]$x0, [int]$y0)
            $dlg.add_Shown({
                $dlg.Activate()
                if ($lbC.SelectedIndex -ge 0) { $lbC.TopIndex = [Math]::Max(0, $lbC.SelectedIndex - 3) }
                if ($lbS.SelectedIndex -ge 0) { $lbS.TopIndex = [Math]::Max(0, $lbS.SelectedIndex - 3) }
                [void]$lbS.Focus()
            })
            if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $selC = $lbC.SelectedIndex; $selS = $lbS.SelectedIndex }
        } finally {
            $dlg.Dispose()
            foreach ($o in $res) { try { $o.Dispose() } catch { } }
            $script:busy = $wasBusy
            $script:pickOpen = $false
        }
        if ($selC -ge 0 -and $selS -ge 0) {
            Reset-ChapterNote 'chosen by hand'   # (v83)
            $c = $chapterList[$selC]
            if ($c.file.Name -ne $pick.Name) {
                Write-OcrLog ('chapter chosen by hand: {0} ({1})' -f $c.file.Name, $c.title)
                Switch-Chapter $c.file
                # the chapter name read last belongs to the screen before; read it anew
                $script:seenChapter = ''; $script:seenChapterOk = $false; $script:chapCand = ''
                $script:seenStage = ''
            }
            if ($selS -lt $stories.Count -and ($script:si -ne $selS -or $script:li -ne 0)) {
                $script:si = $selS; $script:li = 0; $script:lastAll = $null; $script:progress = 1.0; $script:stable = 0
                $script:boxSeen = $false; Clear-Fresh
                $script:seenLine = -1; $script:barLine = -1
                $script:altLo = -1; $script:altHi = -1; $script:altLabel = ''
                Set-StageMiss ''
                Write-OcrLog ('chapter chosen by hand: {0} 1/{1}' -f $stories[$selS].id, @($stories[$selS].steps).Count)
                $form.Invalidate()
                Save-Settings
            }
        }
        # Back to the game.
        [void][OverlayForm]::FocusWindow($front)
    }
    # v50: how alike a stage name read on the chapter screen ($rk, letters only) is to a story title of the file
    # (without "hidden", the number and a "(...)" at the end): the better of edit distance and letters in common.
    $script:altLo = -1; $script:altHi = -1
    # v51: the stage name (alias key) whose main / hidden choice the story text will tell, and its first story index.
    $script:altLabel = ''; $script:altMain = -1
    function Save-StageAlias($si0) {
        if (-not $script:altLabel) { return }
        $id = [string]$stories[$si0].id
        if ($script:stageAlias[$script:altLabel] -ne $id) {
            $script:stageAlias[$script:altLabel] = $id
            Write-OcrLog ('stage name remembered: {0} -> {1}' -f $script:altLabel, $id)
            Save-Settings
        }
        $script:altLabel = ''
    }
    function Get-StageNameSim($rk, $title) {
        $t = [regex]::Replace([string]$title, '^(\uD788\uB4E0 )?\d+-\d+\s*', '')
        $t = [regex]::Replace($t, '\s*\(.*\)$', '')
        $tk = Get-Key $t
        if (-not $rk -or -not $tk) { return 0.0 }
        return [Math]::Max([OverlayForm]::SimFull($rk, $tk), [OverlayForm]::BagSim($rk, $tk))
    }
    function Invoke-StageCheck {
        $gb = Get-GameBox
        $a = $areas.stage
        $objs = Read-Region ($gb[0] + $gb[2] * $a[0]) ($gb[1] + $gb[3] * $a[1]) ($gb[2] * $a[2]) ($gb[3] * $a[3]) $false $false 'stage'
        $pickM = $null; $pickH = -1.0
        foreach ($o in $objs) {
            $m = [regex]::Match(([string]$o.text).Trim(), '^(\d{1,3})\s*-\s*(\d{1,3})\s*(.*)$')
            if (-not $m.Success) { continue }
            # Big text only (the stage name was 4.6% of the game height; the small stage labels on the map are 2%).
            if ([double]$o.h -lt $gb[3] * 0.03) { continue }
            if ([double]$o.h -gt $pickH) { $pickH = [double]$o.h; $pickM = $m }
        }
        if (-not $pickM) { return }
        Set-MenuSeen
        $cn = [int]$pickM.Groups[1].Value; $sn = [int]$pickM.Groups[2].Value
        $label = ('{0}-{1} {2}' -f $cn, $sn, $pickM.Groups[3].Value.Trim()).Trim()
        # v37: acted on at the first reading (asked by the user). Read twice in a row (about 2 s) missed a
        # stage chosen and started right away (1-11 in a real log).
        $script:stageCand = $label
        # v57: a chapter whose title has no number (side and event stories, EX; chosen by hand with "choose the
        # chapter") is kept: the stage number read here cannot point to it, and switching to the main chapter of
        # that number undid the choice. A main chapter comes back with its chapter name (Invoke-ChapterCheck).
        if ((Get-ChapterNo ([pscustomobject]@{ title = $chapter.title })) -lt 0) {
            if ($script:seenStage -ne $label) {
                $script:seenStage = $label
                Write-OcrLog ('stage on screen: {0} -> kept {1} (a chapter without a number)' -f $label, $pick.Name)
            }
            $script:stageRes = @('warn', ($ui.pickKept -f [string]$chapter.title))
            return
        }
        # The chapter: switch the subtitle file when another chapter's file has that number.
        if ((Get-ChapterNo ([pscustomobject]@{ title = $chapter.title })) -ne $cn) {
            $hit = $null
            foreach ($c in $chapterList) { if ((Get-ChapterNo $c) -eq $cn) { $hit = $c } }
            if ($hit) { Switch-Chapter $hit.file }
            else {
                if ($script:seenStage -ne $label) { $script:seenStage = $label; Write-OcrLog ('stage on screen: {0} -> no subtitle file' -f $label) }
                Clear-SeenChapterIfNot $cn
                Set-StageMiss $label
                $script:stageRes = @('warn', ($ui.noFile -f $label))
                return
            }
        }
        Clear-SeenChapterIfNot $cn
        # The story: the first one whose title starts with "<chapter>-<stage> " (the one before the battle).
        $idx = -1
        for ($i = 0; $i -lt $stories.Count; $i++) {
            if ([regex]::IsMatch([string]$stories[$i].title, ('^{0}-{1}(\D|$)' -f $cn, $sn))) { $idx = $i; break }
        }
        # v50: the hidden story of the same number ("hidden <chapter>-<stage> ...", in Korean, at the end of the file).
        # The chapter screen shows the same number for both; the name read decides when it clearly fits one of the
        # two titles (the screen shows stage names, which are often not the story titles of the file: 9-1 hidden is
        # "sinho eungdap" on screen, "eungdap sinho" in the file). Else the main story, and the first lines of the
        # hidden one are tried too when the story starts ($script:altLo .. altHi, see Invoke-AutoMatch).
        $hIdx = -1
        for ($i = 0; $i -lt $stories.Count; $i++) {
            if ([regex]::IsMatch([string]$stories[$i].title, ('^\uD788\uB4E0 {0}-{1}(\D|$)' -f $cn, $sn))) { $hIdx = $i; break }
        }
        $alt = -1; $pickWhy = ''; $unsure = $false
        # v51: a name told before by the story text (learned, settings.json) decides at once.
        $aliasKey = ('{0}-{1} {2}' -f $cn, $sn, (Get-Key $pickM.Groups[3].Value))
        $remembered = -1
        if ($script:stageAlias.ContainsKey($aliasKey)) {
            for ($i = 0; $i -lt $stories.Count; $i++) { if ([string]$stories[$i].id -eq $script:stageAlias[$aliasKey]) { $remembered = $i; break } }
        }
        if ($remembered -ge 0) {
            # (the other story of the number stays a candidate: a wrong memory is put right by the text, and learned again)
            if ($hIdx -ge 0) { if ($remembered -eq $hIdx) { $alt = $idx } else { $alt = $hIdx } }
            $idx = $remembered; $pickWhy = ', remembered'
        } elseif ($hIdx -ge 0) {
            $rk = Get-Key $pickM.Groups[3].Value
            $ms = -1.0
            if ($idx -ge 0) { $ms = Get-StageNameSim $rk $stories[$idx].title }
            $hs = Get-StageNameSim $rk $stories[$hIdx].title
            if ($idx -lt 0 -or ($hs -ge 0.6 -and $hs -ge ($ms + 0.3))) {
                $alt = $idx; $idx = $hIdx; $pickWhy = (', hidden: name {0:N2} vs main {1:N2}' -f $hs, $ms)
            } elseif ($ms -ge 0.6 -and $ms -ge ($hs + 0.3)) {
                $pickWhy = (', main: name {0:N2} vs hidden {1:N2}' -f $ms, $hs)
            } else {
                $alt = $hIdx; $unsure = $true
                $pickWhy = (', main or hidden? name {0:N2} vs hidden {1:N2}; hidden first lines tried too' -f $ms, $hs)
            }
        }
        if ($idx -lt 0) {
            if ($script:seenStage -ne $label) { $script:seenStage = $label; Write-OcrLog ('stage on screen: {0} -> not in the subtitle file' -f $label) }
            Set-StageMiss $label
            $script:stageRes = @('warn', ($ui.noFile -f $label))
            return
        }
        Set-StageMiss ''
        $script:stageRes = @('ok', ($ui.locateMoved -f [string]$stories[$idx].title))
        if ($unsure) { $script:stageRes = @('ok', ($ui.locateUnsure -f $label)) }
        if ($script:seenStage -ne $label) {
            $script:seenStage = $label
            Write-OcrLog ('stage on screen: {0} -> {1}{2}' -f $label, $stories[$idx].id, $pickWhy)
        }
        # (v50) the other story of this number: its first lines (up to 7 steps) are tried while this one has not started
        $script:altLo = -1; $script:altHi = -1; $script:altLabel = ''; $script:altMain = -1
        if ($alt -ge 0) {
            $script:altLo = $flatIndex[('{0}:0' -f $alt)]
            $script:altHi = $script:altLo + [Math]::Min(6, @($stories[$alt].steps).Count - 1)
            # (v51: the story text will tell which one it was: remember it for this name)
            $script:altLabel = $aliasKey; $script:altMain = $idx
        }
        if ($script:si -ne $idx -or $script:li -ne 0) {
            $script:si = $idx; $script:li = 0; $script:lastAll = $null; $script:progress = 1.0; $script:stable = 0
            $script:boxSeen = $false; Clear-Fresh   # (v48)
            Write-OcrLog ('  -> {0} 1/{1} (stage chosen on the chapter screen)' -f $stories[$idx].id, @($stories[$idx].steps).Count)
            $form.Invalidate()
            if ($pform.Visible) { $pform.Invalidate() }
            Save-Settings
        }
    }

    function Invoke-ChapterCheck {
        $gb = Get-GameBox
        $a = $areas.chapter
        $objs = Read-Region ($gb[0] + $gb[2] * $a[0]) ($gb[1] + $gb[3] * $a[1]) ($gb[2] * $a[2]) ($gb[3] * $a[3]) $false $false 'chapter'
        $pickM = $null; $pickH = -1.0
        foreach ($o in $objs) {
            # "<number> <name>": a space after the number, and the name does not start with "-" or a digit
            # (so a stage label like "18-1" is not taken).
            $m = [regex]::Match(([string]$o.text).Trim(), '^(\d{1,3})\s+([^\d\-].*)$')
            if (-not $m.Success) { continue }
            $nameKey = Get-Key $m.Groups[2].Value
            # A chapter name has Korean letters (not a clock or a counter).
            if ($nameKey.Length -lt 2 -or -not [regex]::IsMatch($nameKey, '\p{IsHangulSyllables}')) { continue }
            # Big text only: the chapter name was 6.3% of the game height, story text and labels about 3%.
            if ([double]$o.h -lt $gb[3] * 0.04) { continue }
            if ([double]$o.h -gt $pickH) { $pickH = [double]$o.h; $pickM = $m }
        }
        if (-not $pickM) { return }
        Set-MenuSeen
        $num = [int]$pickM.Groups[1].Value
        $nameKey = Get-Key $pickM.Groups[2].Value
        $label = ('{0} {1}' -f $num, $pickM.Groups[2].Value.Trim())
        $best = $null; $bs = 0.0
        foreach ($c in $chapterList) {
            $cm = [regex]::Match([string]$c.title, '^(\d{1,3})\s*(.*)$')
            if ($cm.Success) { $ck = Get-Key $cm.Groups[2].Value } else { $ck = Get-Key $c.title }
            $sc = [OverlayForm]::SimFull($nameKey, $ck)
            if ($cm.Success -and [int]$cm.Groups[1].Value -eq $num) { $sc += 0.2 }
            if ($sc -gt $bs) { $bs = $sc; $best = $c }
        }
        # Only when read the same twice in a row.
        $again = ($script:chapCand -eq $label)
        $script:chapCand = $label
        if (-not $again) { return }
        if ($best -and $bs -ge 0.7) {
            Set-SeenChapter $label $true $best.file.Name
            if ($best.file.Name -ne $pick.Name) { Switch-Chapter $best.file }
        } else {
            Set-SeenChapter $label $false ''
        }
    }

    $ocrTimer = New-Object System.Windows.Forms.Timer
    $ocrTimer.Interval = [int][Math]::Round($script:readEvery * 1000)
    # v55: the extra readings below go by time, not by counting ticks, so their pace does not change with the
    # interval: 0.42 s = "every 0.5 s" with room for a late tick (at 0.15 s: every 3rd tick, 0.45 s).
    $script:awayAt = [DateTime]::MinValue
    $script:chapAt = [DateTime]::MinValue
    # "Find the place" (v34): while the story text is not followed (subtitles off), still read the chapter
    # name and the stage name, in turn, about once a second each, so a stage chosen on the chapter screen
    # sets the subtitle to its first line before the subtitles are switched on.
    # v39: always on (asked by the user; the on / off row is gone, a saved "locate": false is ignored).
    # The "find the place now" button under the game screen box asks for one reading at once.
    # v61 (asked by the user: "keep finding the subtitle by itself when it is on, take out finding the chapter and
    # story"): the chapter name and the stage name on the chapter screen are no longer read, in the background or by
    # the "find the place now" button (gone). The chapter and story are chosen with the "chapter and story" button;
    # inside that chapter the story text is followed as before (into the next story, and the whole chapter when lost).
    # Invoke-ChapterCheck and Invoke-StageCheck stay in the file, not called.

    # v62: "find the subtitle" button under the game screen box (asked by the user: a chapter or story chosen by
    # mistake should be easy to put right; placed by the user under the box, where "find the place now" was).
    # On a click the story text on screen is read once and looked for in all the chapter files, not only the one
    # loaded. A clear fit (0.8 and 10 letters while the line is still being typed, like the "lost" rule) in one
    # place, with no other text nearly as good (0.08), moves the subtitle there, loading that file first; a text
    # also in the loaded file keeps that file. Less than 6 letters (......, "Ne.") is not tried: found everywhere.
    $script:findReq = $false
    $script:findRes = $null    # @(kind, text, time): busy / ok / warn, shown in the button for 5 s
    $script:findCache = @{}    # file name -> dialog lines (letters only) of a chapter file that is not loaded
    function Request-FindNow {
        if (-not $script:ocr) { return }
        $script:findReq = $true
        $script:findRes = @('busy', $ui.findBusy, [DateTime]::Now)
    }
    # Official text and speaker of the dialog lines of a chapter file, letters only. The steps that
    # build_subtitles.py writes begin with the keys "a", "k" (= "dialog"), "so", "s", "o" in this order (the same as reading the files
    # as JSON on all 30 files of v56; that is slow in PowerShell 5.1). When this finds nothing: the slow way.
    function Get-FindLines($fi) {
        if ($script:findCache.ContainsKey($fi.Name)) { return $script:findCache[$fi.Name] }
        $tx = New-Object System.Collections.Generic.List[string]
        $nm = New-Object System.Collections.Generic.List[string]
        $txt = [System.IO.File]::ReadAllText($fi.FullName, $utf8)
        $ms = [regex]::Matches($txt, '\x7B"a":-?\d+,"k":"dialog","so":"((?:[^"\\]|\\.)*)","s":"(?:[^"\\]|\\.)*","o":"((?:[^"\\]|\\.)*)"')
        if ($ms.Count -gt 0) {
            foreach ($m in $ms) {
                # (v71) the commander's name in the official text, as in Load-Chapter
                $nm.Add((Get-Key (Set-NameIn ([regex]::Unescape($m.Groups[1].Value)) $false)))
                $tx.Add((Get-Key (Set-NameIn ([regex]::Unescape($m.Groups[2].Value)) $false)))
            }
        } else {
            foreach ($s in @((Read-JsonFile $fi.FullName).stories)) {
                foreach ($st in @($s.steps)) {
                    if ($st.k -eq 'dialog') { $nm.Add((Get-Key (Set-NameIn $st.so $false))); $tx.Add((Get-Key (Set-NameIn $st.o $false))) }
                }
            }
        }
        $r = [pscustomobject]@{ t = $tx.ToArray(); n = $nm.ToArray() }
        $script:findCache[$fi.Name] = $r
        return $r
    }
    function Set-FindRes($kind, $text, $logText) {
        $script:findRes = @($kind, $text, [DateTime]::Now)
        Write-OcrLog ('find the subtitle: ' + $logText)
    }
    # (v64) PowerShell variable names ignore case: $fb was $fB (the bold font of the panel), $t was $T. Names
    # that differ only by case must not meet in one function or handler (dev/order_check.py looks).
    function Invoke-FindNow {
        if (-not $script:gameBox) { Set-FindRes 'warn' $ui.findNoGame 'game window not known'; return }
        $gb = Get-GameBox
        $a = $areas.story
        $objs = Read-Region ($gb[0] + $gb[2] * $a[0]) ($gb[1] + $gb[3] * $a[1]) ($gb[2] * $a[2]) ($gb[3] * $a[3]) $true $false 'story'
        # Two readings, as in normal play: the story area as it is (name plate band cut off) and the white text only.
        $kept = @()
        foreach ($o in $objs) {
            $cy = $a[1] + (([double]$o.y + [double]$o.h / 2) / $gb[3])
            if ($cy -ge $nameBandEnd) { $kept += $o }
        }
        $reads = @(, $kept)
        if ($null -ne $script:whiteRead) { $reads += , @($script:whiteRead) }
        $cands = @()
        $seen = @()
        foreach ($rd in $reads) {
            $ls = @($rd | ForEach-Object { [string]$_.text })
            $al = Get-Key ($ls -join '')
            $seen += ($ls -join ' / ')
            if ($al.Length -lt 6) { continue }
            $f = ''; $r = ''
            if ($ls.Count -ge 1) { $f = Get-Key $ls[0] }
            if ($ls.Count -ge 2) { $r = Get-Key ($ls[1..($ls.Count - 1)] -join '') }
            $cands += , @($f, $r, $al)
        }
        Write-OcrLog ('find the subtitle, read: ' + ($seen -join ' | '))
        if ($cands.Count -eq 0) { Set-FindRes 'warn' $ui.findShort 'too short or nothing read'; return }
        # The loaded file from memory, then the others. Every fit of 0.6 or more is kept: (score, text, file, reading).
        $sets = @()
        $ct = New-Object System.Collections.Generic.List[string]
        $cn = New-Object System.Collections.Generic.List[string]
        foreach ($c in $flat) { if ($c.ok -and $c.text.Length -gt 0) { $ct.Add($c.text); $cn.Add($c.name) } }
        $sets += , @($pick, $ct.ToArray(), $cn.ToArray())
        foreach ($ch in $chapterList) {
            if ($ch.file.Name -eq $pick.Name) { continue }
            $fl = Get-FindLines $ch.file
            $sets += , @($ch.file, $fl.t, $fl.n)
        }
        $hits = New-Object System.Collections.ArrayList
        foreach ($set in $sets) {
            $lineT = $set[1]; $lineN = $set[2]
            for ($i = 0; $i -lt $lineT.Length; $i++) {
                $lt = $lineT[$i]
                if ($lt.Length -eq 0) { continue }
                for ($k = 0; $k -lt $cands.Count; $k++) {
                    $cd = $cands[$k]
                    $raw = [OverlayForm]::Sim($cd[2], $lt, 10)
                    if ($lineN[$i].Length -gt 0 -and $cd[1].Length -gt 0 -and [OverlayForm]::Sim($lineN[$i], $cd[0], 1) -ge 0.6) {
                        $r2 = [OverlayForm]::Sim($cd[1], $lt, 10)
                        if ($r2 -gt $raw) { $raw = $r2 }
                    }
                    if ($raw -ge 0.6) { [void]$hits.Add(@($raw, $lt, $set[0], $k)) }
                }
            }
        }
        $best = $null
        foreach ($h in $hits) { if ($null -eq $best -or $h[0] -gt $best[0]) { $best = $h } }
        if ($null -eq $best -or $best[0] -lt 0.8) {
            $bs = 0.0; if ($best) { $bs = $best[0] }
            Set-FindRes 'warn' $ui.findNone ('no line fits (best {0:N2})' -f $bs); return
        }
        $rival = 0.0
        $files = @{}
        foreach ($h in $hits) {
            if ($h[1] -eq $best[1]) { if ($h[0] -ge $best[0] - 0.02) { $files[$h[2].Name] = $h[2] } }
            elseif ($h[0] -gt $rival) { $rival = $h[0] }
        }
        if ($rival -ge $best[0] - 0.08) {
            Set-FindRes 'warn' $ui.findMany ('more than one text fits ({0:N2} and {1:N2})' -f $best[0], $rival); return
        }
        $target = $null
        if ($files.ContainsKey($pick.Name)) { $target = $pick }
        elseif ($files.Count -eq 1) { $target = @($files.Values)[0] }
        else {
            Set-FindRes 'warn' $ui.findMany ('the same text in {0} chapter files' -f $files.Count); return
        }
        $cd = $cands[$best[3]]
        if ($target.Name -ne $pick.Name) {
            Switch-Chapter $target
            $script:seenChapter = ''; $script:seenChapterOk = $false; $script:chapCand = ''; $script:seenStage = ''
        }
        $curI = $flatIndex[('{0}:{1}' -f $script:si, $script:li)]
        if ($null -eq $curI) { $curI = 0 }
        $m = Find-Line $cd[0] $cd[1] $cd[2] 0 ($flat.Count - 1) 0.8 10 $curI $false ''
        if ($m.idx -lt 0) { Set-FindRes 'warn' $ui.findNone 'the line was not found again in its file'; return }
        $c = $flat[$m.idx]
        $script:progress = Get-Progress $m.x $c
        $script:lastAll = $null; $script:stable = 0
        $script:boxSeen = $false; Clear-Fresh
        $script:seenLine = -1; $script:barLine = -1
        Set-StageMiss ''
        Reset-ChapterNote 'found by the find button'   # (v83)
        Move-To $m.idx ('found by the find button, score {0:N2}' -f $m.raw)
        Set-FindRes 'ok' ($ui.findOk -f [string]$stories[$c.si].title, ($c.li + 1)) ('{0} {1} {2}/{3}, score {4:N2}' -f $pick.Name, $stories[$c.si].id, ($c.li + 1), @($stories[$c.si].steps).Count, $m.raw)
    }
    $ocrTimer.add_Tick({
        if ($script:busy) { return }
        $script:tickAt = [DateTime]::Now
        # (v76) clicks count only in the game window and only while the subtitle follows the game
        if ($script:auto -and $script:gameBox) { $form.ClickGame = [IntPtr]$script:gameHwnd } else { $form.ClickGame = [IntPtr]::Zero }
        if ($script:findReq) {
            $script:findReq = $false
            $script:busy = $true
            try {
                Invoke-FindNow
            } catch {
                Write-OcrLog ('ERROR (find the subtitle): ' + ($_ | Out-String))
                $script:findRes = @('warn', $ui.findErr, [DateTime]::Now)
            } finally {
                $script:busy = $false
            }
            if ($pform.Visible) { $pform.Invalidate() }
            return
        }
        # (v61: subtitles off = nothing is read; v34~v60 read the chapter and stage names meanwhile)
        if (-not $script:auto) { return }
        # Story over (battle, menus; the subtitle hid itself): read only every other time (0.5 s), less work.
        if ($script:away) {
            if (($script:tickAt - $script:awayAt).TotalSeconds -lt 0.42) { return }
            $script:awayAt = $script:tickAt
        }
        $script:busy = $true
        $tickSw = [System.Diagnostics.Stopwatch]::StartNew()
        $script:drawWhileReading = $true   # (v81) only here: not for "find", the commander name or -Test
        try {
            $script:inMatch = $true; $script:matchMoved = $false; $script:seekHit = $false
            try { Invoke-AutoMatch } finally { $script:inMatch = $false }
            # (v85) the strip's "looking" count: readings in a row (gaps under 1.6 s) that fit no line while hidden.
            # The same text read again is skipped by the matcher after its first repeat (v55), so a reading that is
            # still that text counts here.
            if ($script:seekHit) { $script:seekN++; $script:seekAt = [DateTime]::Now }
            elseif ($script:away -and $script:seekN -gt 0 -and $script:seekKey -ne '' -and $script:lastAll -eq $script:seekKey) {
                $script:seekN++; $script:seekAt = [DateTime]::Now
            }
            elseif (([DateTime]::Now - $script:seekAt).TotalSeconds -ge 1.6) { $script:seekN = 0 }
            # (v84) a held place: shown when this reading moved nowhere, or after 1 s of moving at every reading
            if ($script:holdKey -ne '') {
                if (-not (Test-Hold)) { Clear-Hold 'dropped, the place was set elsewhere' }
                elseif (-not $script:matchMoved -or ([DateTime]::Now - $script:holdAt).TotalSeconds -ge 1.0) {
                    $why = 'the next reading kept it'
                    if ($script:matchMoved) { $why = 'still moving after 1 s' }
                    Clear-Hold ('shown {0} {1} after {2:N2} s, {3}' -f $stories[$script:si].id, ($script:li + 1), ([DateTime]::Now - $script:holdAt).TotalSeconds, $why)
                }
            }
            Invoke-ChoiceCheck
            Update-Aside
            Update-ClickWait
            Update-Strip   # (v85)
            # Typing along: when the reading has not grown for 1.2 s, the line is out (or cannot be read further,
            # like 1-5 line 23 whose letters break up): show all of it.
            if ($script:progress -lt 1 -and ([DateTime]::Now - $script:progT).TotalSeconds -gt 1.2) { Set-Progress 1.0 }
            # (v61: the chapter and stage names are no longer read here; v21~v60 read them in turn when the text did
            # not fit or the story was over)
            $script:ocrErrors = 0
        } catch {
            $script:ocrErrors++
            Write-OcrLog ('ERROR: ' + ($_ | Out-String))
            if ($script:ocrErrors -ge 5) {
                $script:auto = $false
                Hide-Choice
                Set-Away $false ''
                Write-Host 'Auto follow stopped after repeated errors (see ocr_log.txt). Hotkeys still work.'
                Write-Host ($_ | Out-String)
                $form.Invalidate()
            }
        } finally {
            $script:drawWhileReading = $false
            $script:busy = $false
            if ($script:shownP -lt 1 -and $tickSw.ElapsedMilliseconds -gt $script:tyTickMax) { $script:tyTickMax = [int]$tickSw.ElapsedMilliseconds }
        }
    })
    # (v76) a click in the game: the turning mark, until the next line is placed (see Update-ClickWait)
    $form.add_GameClicked({
        if (-not $script:auto -or $script:userHidden -or $script:away -or $script:aside -or $script:moveOn -or -not $form.Visible) { return }
        $script:clickAt = [DateTime]::Now
        $script:clickLine = $flatIndex[('{0}:{1}' -f $script:si, $script:li)]
        if (-not $script:clickWait) { Write-OcrLog '  click: mark on' }
        $script:clickWait = $true
        Start-Anim
    })
    $form.WatchClicks()
    $ocrTimer.Start()

    # ================= status panel: what is on / off, at the left edge of the game =================
    # Texts come from ui_ko.json (UTF-8); English is used if the file is missing.
    $ui = @{
        screen = 'Where we are'; noFile = '{0} - no subtitle file'; chapFile = 'chapter: {0}'
        regions = 'Show reading areas'; regionsOnTxt = 'ON - outlines over the game'
        rStory = 'story text'; rChoice = 'choices'; rChapter = 'chapter name'; rStage = 'stage name'
        rNow = 'reading now'; rAgo = '{0} s ago'; rLong = 'over a minute ago'
        locateBtn = 'Find the place now'; locateIdle = 'choose a stage on the chapter screen, then click'
        locateBusy = 'reading...'; locateMoved = '{0} - set to line 1'; locateUnsure = '{0} - main or hidden: told by the story text'; locateNone = 'no stage name found - click on the stage screen'
        locateErr = 'could not read - click again'
        fit = 'Follow the game window size'; fitOnTxt = 'ON - follows the game window size'; fitOffTxt = 'OFF - stays where it is'
        gameFound = '{0} - {1}x{2}'
        pickBtn = 'Chapter and story'; pickBtnSub = 'click for the list - side stories too'; pickTitle = 'Choose the chapter and story'
        pickNow = 'now'; pickChapters = 'Chapters (story order)'; pickStories = 'Stories - {0} - {1}'; pickSide = 'side'
        pickHelp = 'Double-click a story to start - Esc: close'; pickOk = 'Start from this story'; pickCancel = 'Close'
        cat1 = 'main'; cat3 = 'side'; cat5 = 'golden'; cat6 = 'event'; cat7 = 'border'; cat8 = 'sub'; cat10 = 'collab'
        cat11 = 'festival'; cat12 = 'unison'; cat13 = 'multi'; cat14 = 'ER'; cat15 = 'corridor'; cat16 = 'palette'
        cat17 = 'cosmos'; cat1000 = 'promise'
        pickKept = '{0} kept (chosen by hand)'
        findBtn = 'Find the place by the line on screen'; findIdle = 'click while a line is on screen - all chapters'; findBusy = 'looking...'
        findOk = '{0} - line {1}'; findShort = 'line too short or not read - click on a longer one'
        findNone = 'no line fits - maybe a chapter without subtitles'; findMany = 'fits in more than one place - click on the next line'
        findNoGame = 'game window not known - click the bottom line of the box'; findErr = 'could not read - click again'
        chNote = 'not in the loaded chapter - find on a long line, or choose the story'
        findIdleWarn = 'click while a long line is on screen'; pickBtnSubWarn = 'if that fails, choose here'
        title = 'Subtitle helper'; auto = 'Follow the story text'; typing = 'Type along with the game'; choice = 'Choice translation'; layout = 'Subtitle place'
        subs = 'Subtitle window'; game = 'Game window'; on = 'ON'; off = 'OFF'; unavailable = 'not available'
        below = 'under the text'; cover = 'on top of the text'; shown = 'shown'; hidden = 'hidden'
        away = 'hidden by itself (no story text)'; move = 'Move subtitle window'; moveOn = 'ON - drag it, then click here'
        capture = 'Screenshot with the subtitle'; shotIdle = 'click: game window, subtitle and panel only'
        shotSaved = 'saved ({0}) - screenshots folder and clipboard'; shotErr = 'not taken - see ocr_log.txt'
        noteTitle = 'Mark {0} - what was wrong?'; noteHelp = 'Write what was wrong (optional). Enter: save - Esc: skip'
        noteOk = 'Save'; noteSkip = 'Skip'
        btnOn = 'Subtitles ON'; btnOnSub = 'click to turn off - Ctrl+Up'; btnAwaySub = 'hidden for now: no story text'
        btnWait = 'Subtitles WAITING'; btnWaitSub = 'shows with the next story line - click to turn off'
        btnAsideSub = 'short line skipped - just go on'; btnSeekSub = 'line read - looking in the loaded chapter'
        btnLostSub = 'out of place - click the button below'
        stripLost = 'the subtitle is out of place - on a long line, click "find by the current line"'
        btnNoteSub = 'not in the loaded chapter - fix it below'
        stripAside = 'a short line, no subtitle for it - just go on'
        stripSeek = 'line read - looking for it in the loaded chapter ({0})'
        stripNote = 'not in the loaded chapter - panel: find by the current line'
        btnOff = 'Subtitles OFF'; btnOffSub = 'click to start - Ctrl+Up'
        subsOff = 'OFF - click to start'; mark = 'Mark a problem'; markIdle = 'log line + screenshot'; marked = 'mark {0} saved'; line = 'line {0} / {1}'
        found = 'found'; notfound = 'unknown - click the game, Ctrl+Home'
        hint = 'Ctrl+Left/Right: line - Ctrl+Up: subtitles on/off - Ctrl+End: subtitle place - Ctrl+F12: screenshot - Ctrl+Insert: hide this - right-click this window: back beside the game'
        pname = 'Commander name'; pnameNone = 'empty - click to enter'; pnameTitle = 'Commander name'
        pnameHelp = 'Your name in the game. It goes where the subtitles have [player name] (empty: left as it is). Enter: save - Esc: cancel'
        pnameCancel = 'Cancel'
        pauseSubs = 'resting - subtitles are off'; pauseAuto = 'resting - follow the story text is off'; pauseResume = 'resting - reads again when subtitles are on'
        grpSubs = 'Subtitle'; grpLines = 'Dialogue'; grpTool = 'Tool'; grpDev = 'Developer'; shotBtn = 'take'; markBtn = 'leave'
        gameLine = 'Game window {0} - {1}x{2}'; gameMissing = 'Game window not found - click the game, then here'
    }
    try {
        $uiFile = Join-Path $root 'ui_ko.json'
        if (Test-Path $uiFile) {
            $j = Read-JsonFile $uiFile
            foreach ($key in @($ui.Keys)) { if ($j.$key) { $ui[$key] = [string]$j.$key } }
        }
    } catch { }

    # (v71) A small dialog for the commander's name, like Read-MarkNote: Enter saves, Esc cancels ($null).
    function Read-PlayerName {
        $px = [System.Drawing.GraphicsUnit]::Pixel
        $fp = [Math]::Max(15, [int]($script:panelPx * 1.05))
        $font = New-Object System.Drawing.Font('Malgun Gothic', [single]$fp, [System.Drawing.FontStyle]::Regular, $px)
        $dlg = New-Object System.Windows.Forms.Form
        $dlg.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
        $dlg.Font = $font
        $dlg.Text = $ui.pnameTitle
        $dlg.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
        $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
        $dlg.TopMost = $true; $dlg.ShowInTaskbar = $false
        $dlg.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
        $cw = $fp * 26; $m = [int]($fp * 0.7)
        $lbl = New-Object System.Windows.Forms.Label
        $lbl.Text = $ui.pnameHelp
        $lbl.AutoSize = $false
        $lbl.Bounds = New-Object System.Drawing.Rectangle($m, $m, ($cw - 2 * $m), [int]($fp * 4.2))
        $tb = New-Object System.Windows.Forms.TextBox
        $tb.MaxLength = 16
        $tb.Text = $script:playerName
        $tb.Bounds = New-Object System.Drawing.Rectangle($m, ($lbl.Bottom + $m), ($cw - 2 * $m), [int]($fp * 1.8))
        $bw = [int]($fp * 6.5); $bh = [int]($fp * 2.2)
        $ok = New-Object System.Windows.Forms.Button
        $ok.Text = $ui.noteOk; $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
        $ok.Bounds = New-Object System.Drawing.Rectangle(($cw - $m - 2 * $bw - $m), ($tb.Bottom + $m), $bw, $bh)
        $cancel = New-Object System.Windows.Forms.Button
        $cancel.Text = $ui.pnameCancel; $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
        $cancel.Bounds = New-Object System.Drawing.Rectangle(($cw - $m - $bw), ($tb.Bottom + $m), $bw, $bh)
        $dlg.Controls.AddRange(@($lbl, $tb, $ok, $cancel))
        $dlg.AcceptButton = $ok; $dlg.CancelButton = $cancel
        $dlg.ClientSize = New-Object System.Drawing.Size($cw, ($ok.Bottom + $m))
        $gb = Get-GameBox
        $dlg.Location = New-Object System.Drawing.Point([int]($gb[0] + $gb[2] * 0.04), [int]($gb[1] + $gb[3] * 0.12))
        $dlg.add_Shown({ $dlg.Activate(); [void]$tb.Focus(); $tb.SelectAll() })
        $text = $null
        try {
            if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $text = [string]$tb.Text }
        } finally {
            $dlg.Dispose(); $font.Dispose()
        }
        return $text
    }
    # (v71) Panel row "Commander name": ask, keep it in settings.json, and read the chapter file again with the
    # name filled in (same story and line: only texts change). Other chapter files read for "find the subtitle"
    # are read again too.
    function Set-PlayerName {
        if ($script:noteOpen -or $script:pickOpen) { return }
        $front = [OverlayForm]::Foreground()
        $v = $null
        $script:noteOpen = $true
        try { $v = Read-PlayerName } catch { Write-OcrLog ('ERROR (commander name): ' + $_.Exception.Message) }
        finally { $script:noteOpen = $false }
        if ($null -ne $v) {
            $v = Get-CleanName $v
            if ($v -ne $script:playerName) {
                $script:playerName = $v
                try {
                    Load-Chapter $pick
                    Build-Flat
                } catch { Write-OcrLog ('ERROR (commander name, reading the chapter again): ' + $_.Exception.Message) }
                $script:findCache = @{}
                $script:lastAll = $null; $script:fitKey = ''
                Write-OcrLog ('commander name set: ' + $v.Length + ' letters')
                Save-Settings
                $form.Invalidate()
            }
        }
        [void][OverlayForm]::FocusWindow($front)
    }

    $script:panelOn = $true
    # Normally the panel is docked: outside the game window, against its left border.
    # After the user drags it, it stays where it was put (fractions of the game window). Right-click docks it again.
    $script:panelFree = $null
    if ($settings) {
        if ($settings.panel -eq $false) { $script:panelOn = $false }
        $v = @($settings.panelFree)
        if ($v.Count -eq 2) { $script:panelFree = @([double]$v[0], [double]$v[1]) }
    }
    $script:panelPx = 14
    $script:panelDrag = $false
    $script:panelMoved = $false

    $pform = New-Object OverlayForm
    $pform.BackColor = [System.Drawing.Color]::FromArgb(16, 18, 24)
    if ($script:ocr) { [void]$pform.Handle; [void]$pform.HideFromCapture() }
    $script:stripOn = $true   # (v85) from here on the strip may be updated: it needs the panel and Get-GameBox
    $brushOn = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(80, 210, 120))
    $brushOff = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(120, 124, 132))
    $brushWarn = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(235, 180, 60))

    # Rows (v73): kind (head / toggle / choice / act), label, state text, state kind (on / off / warn / info /
    # idle), action, two lines (a long state goes on a second line). v74 groups by what a row is about (asked by
    # the user: "subtitle" and "dialogue" apart): "subtitle" (how the translated subtitle looks), "dialogue" (what is
    # read on the game screen), "tool" (screenshot), and "developer" in developer mode. (v73: "subtitle window" =
    # used while playing, "settings" = set once.) The game window is shown in the box and the shortcuts in the
    # hint under the rows (v73; v72 and before: a game window row first, keys on each row).
    # (v75) Why a switched-on row does nothing now: the choice cover and the typing along work only while the game
    # text is being read (asked by the user: names and states that match what the program really does; v74 and
    # before showed a green "on" then). Light grey "resting" with the reason, on a second line.
    function Get-ReadPause {
        if ($script:userHidden) { return $ui.pauseSubs }
        return $ui.pauseAuto
    }
    function Get-PanelRows {
        $rows = @()
        $rows += , @('head', $ui.grpSubs, '', '', '', $false)
        if ($script:mode -eq 'below') { $rows += , @('choice', $ui.layout, $ui.below, 'info', 'layout', $false) }
        else { $rows += , @('choice', $ui.layout, $ui.cover, 'info', 'layout', $false) }
        if (-not $script:typeOn) { $rows += , @('toggle', $ui.typing, $ui.off, 'off', 'typing', $false) }
        elseif (-not $script:ocr) { $rows += , @('toggle', $ui.typing, $ui.unavailable, 'warn', 'typing', $false) }
        elseif (-not $script:auto) { $rows += , @('toggle', $ui.typing, (Get-ReadPause), 'idle', 'typing', $true) }
        else { $rows += , @('toggle', $ui.typing, $ui.on, 'on', 'typing', $false) }
        if ($script:fitOn) { $rows += , @('toggle', $ui.fit, $ui.on, 'on', 'fit', $false) }
        else { $rows += , @('toggle', $ui.fit, $ui.off, 'off', 'fit', $false) }
        if ($script:moveOn) { $rows += , @('toggle', $ui.move, $ui.moveOn, 'warn', 'move', $true) }
        else { $rows += , @('toggle', $ui.move, $ui.off, 'off', 'move', $false) }

        $rows += , @('head', $ui.grpLines, '', '', '', $false)
        if (-not $script:ocr) { $rows += , @('toggle', $ui.auto, $ui.unavailable, 'warn', 'auto', $false) }
        elseif ($script:auto) { $rows += , @('toggle', $ui.auto, $ui.on, 'on', 'auto', $false) }
        elseif ($script:userHidden -and $script:autoResume) { $rows += , @('toggle', $ui.auto, $ui.pauseResume, 'idle', 'auto', $true) }
        else { $rows += , @('toggle', $ui.auto, $ui.off, 'off', 'auto', $false) }
        if (-not $script:ocr) { $rows += , @('toggle', $ui.choice, $ui.unavailable, 'warn', 'choice', $false) }
        elseif ($script:choiceOn -and -not $script:auto) { $rows += , @('toggle', $ui.choice, (Get-ReadPause), 'idle', 'choice', $true) }
        elseif ($script:choiceOn) { $rows += , @('toggle', $ui.choice, $ui.on, 'on', 'choice', $false) }
        else { $rows += , @('toggle', $ui.choice, $ui.off, 'off', 'choice', $false) }

        $rows += , @('head', $ui.grpTool, '', '', '', $false)
        # (v59) screenshot with the subtitle: what came of the last one, for 5 s
        if ($script:shotN -gt 0 -and ([DateTime]::Now - $script:shotT).TotalSeconds -lt 5) {
            if ($script:shotOk) { $rows += , @('act', $ui.capture, ($ui.shotSaved -f $script:shotN), 'on', 'capture', $true) }
            else { $rows += , @('act', $ui.capture, $ui.shotErr, 'warn', 'capture', $true) }
        }
        else { $rows += , @('act', $ui.capture, $ui.shotBtn, 'idle', 'capture', $false) }

        # (v53: the reading-area outlines and the problem marks only in developer mode)
        if ($script:devOn) {
            $rows += , @('head', $ui.grpDev, '', '', '', $false)
            if ($script:regionsOn) { $rows += , @('toggle', $ui.regions, $ui.on, 'on', 'regions', $false) }
            else { $rows += , @('toggle', $ui.regions, $ui.off, 'off', 'regions', $false) }
            if ($script:markN -gt 0 -and ([DateTime]::Now - $script:markT).TotalSeconds -lt 5) { $rows += , @('act', $ui.mark, ($ui.marked -f $script:markN), 'on', 'mark', $true) }
            else { $rows += , @('act', $ui.mark, $ui.markBtn, 'idle', 'mark', $false) }
        }

        return , $rows
    }

    # (v73) Row heights: a group name 1.95 units, a one-line row 2.0, a row with its state on a second line 3.1.
    function Get-PanelRowHeight($r) {
        if ($r[0] -eq 'head') { return [int]($script:panelPx * 1.95) }
        if ($r[5]) { return [int]($script:panelPx * 3.1) }
        return [int]($script:panelPx * 2.0)
    }
    # v36: a framed "game screen" box (asked by the user: make it easy to see where the game is): the chapter
    # read on the game screen and the story / line being followed, in bigger letters than before (they were
    # small grey lines). x, y, width, height. v39: right under the big subtitle button (v35~v38 had the
    # "find the place" switch row between them).
    # v58: under the "chapter and story" button (9.4 = its top 5.6 + 3.4 + 0.4; v39~v57: 5.6, under the subtitle button).
    function Get-PanelScreenBox {
        $pad = [int]($script:panelPx * 0.7)
        $bh = 6.2   # (v73: 5.0 -> 6.2, game window line)
        if ($script:chNote) { $bh = 8.9 }   # (v83) two lines of the amber note above the game window line
        return , @($pad, [int]($script:panelPx * 9.4), ($pform.ClientSize.Width - 2 * $pad), [int]($script:panelPx * $bh))
    }
    # v62: "find the subtitle" button under the game screen box (v39~v60 "find the place now" was there, v61 none).
    function Get-PanelFindButton {
        $sb = Get-PanelScreenBox
        return , @($sb[0], [int]($sb[1] + $sb[3] + $script:panelPx * 0.5), $sb[2], [int]($script:panelPx * 3.3))
    }
    # v71: "commander name" button under the "find the subtitle" button (asked by the user: a button of its own,
    # not a row of the list). Same size and look; amber frame and note while no name is set.
    function Get-PanelNameButton {
        $fdb = Get-PanelFindButton
        return , @($fdb[0], [int]($fdb[1] + $fdb[3] + $script:panelPx * 0.5), $fdb[2], $fdb[3])
    }
    function Get-PanelTop {
        $nmb = Get-PanelNameButton
        return [int]($nmb[1] + $nmb[3] + $script:panelPx * 0.7)
    }
    # (v73) Where each row is: @(row, y, height), from Get-PanelTop down. Paint, MouseUp and Update-Panel use it
    # (rows are not all the same height any more).
    function Get-PanelLayout {
        $out = @()
        $y = Get-PanelTop
        foreach ($r in (Get-PanelRows)) {
            $h = Get-PanelRowHeight $r
            $out += , @($r, $y, $h)
            $y += $h
        }
        return , $out
    }
    function Get-PanelRowsEnd {
        $lay = Get-PanelLayout
        if ($lay.Count -eq 0) { return (Get-PanelTop) }
        $last = $lay[$lay.Count - 1]
        return [int]($last[1] + $last[2])
    }
    # The small line in the button: a hint, or for 5 s what came of the last click. Text and brush.
    function Get-FindNote {
        if (-not $script:ocr) { return , @($ui.unavailable, $brushWarn) }
        if ($script:findRes -and ([DateTime]::Now - $script:findRes[2]).TotalSeconds -lt 5) {
            $b = $brushWarn
            if ($script:findRes[0] -eq 'ok') { $b = $brushOn } elseif ($script:findRes[0] -eq 'busy') { $b = $brushText }
            return , @([string]$script:findRes[1], $b)
        }
        if ($script:chNote) { return , @($ui.findIdleWarn, $brushWarn) }   # (v83)
        return , @($ui.findIdle, $brushScrDim)
    }
    # One line of panel text: smaller letters (down to 70%) when it does not fit the width, instead of
    # wrapping (v38: the room is one line high, so a wrapped end was cut off). $fmt may be $null.
    function Draw-PanelFit($g, $s, $sizePx, $brush, $rect, $fmt) {
        $px = [System.Drawing.GraphicsUnit]::Pixel
        $reg = [System.Drawing.FontStyle]::Regular
        $k = 1.0
        $f = New-Object System.Drawing.Font('Malgun Gothic', [single]$sizePx, $reg, $px)
        try {
            while ($k -gt 0.71 -and $g.MeasureString([string]$s, $f).Width -gt $rect.Width) {
                $k -= 0.05
                $f.Dispose()
                $f = New-Object System.Drawing.Font('Malgun Gothic', [single]($sizePx * $k), $reg, $px)
            }
            if ($fmt) { $g.DrawString([string]$s, $f, $brush, $rect, $fmt) } else { $g.DrawString([string]$s, $f, $brush, $rect) }
        } finally {
            $f.Dispose()
        }
    }
    # The big subtitle on / off button at the top of the panel: x, y, width, height.
    function Get-PanelButton {
        $pad = [int]($script:panelPx * 0.7)
        return , @($pad, [int]($script:panelPx * 1.8), ($pform.ClientSize.Width - 2 * $pad), [int]($script:panelPx * 3.4))
    }
    $brushBtnOn = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(36, 150, 84))
    $brushBtnWait = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(48, 100, 168))
    $brushBtnOff = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(62, 66, 78))
    $brushBtnSub = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(225, 232, 240))
    # v58: "chapter and story" button under the subtitle button, as big: blue with a light blue frame.
    function Get-PanelPickButton {
        $bt = Get-PanelButton
        return , @($bt[0], [int]($bt[1] + $bt[3] + $script:panelPx * 0.4), $bt[2], $bt[3])
    }
    $brushPickBtn = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(47, 74, 120))
    $penPickBtn = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(84, 136, 210), 1)
    $brushPickSub = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(220, 230, 245))
    # "Game screen" box (v36): dark blue inside, light blue frame (amber on a warning).
    $brushScrBox = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(26, 38, 60))
    $brushScrLabel = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(150, 190, 240))
    $brushScrDim = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(190, 198, 210))
    $penScrBox = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(84, 136, 210), 1)
    $penScrWarn = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(235, 180, 60), 1)
    # (v73) rows: the thin line after a group name, the ring / square of choice and one-click rows, the state on the right.
    $penHead = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(64, 150, 190, 240), 1)
    $penMark = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(150, 190, 240), 2)
    $fmtRowFar = New-Object System.Drawing.StringFormat
    $fmtRowFar.Alignment = [System.Drawing.StringAlignment]::Far
    $fmtRowFar.FormatFlags = [System.Drawing.StringFormatFlags]::NoWrap
    $fmtRowFar.Trimming = [System.Drawing.StringTrimming]::EllipsisCharacter
    # "Find the place now" button (v39): slate blue with a light blue frame, so the green / amber result reads.
    $brushLocBtn = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(40, 56, 84))
    $penLocBtn = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(84, 136, 210), 1)

    $pform.add_Paint({
        param($s, $e)
        $g = $e.Graphics
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
        $px = [System.Drawing.GraphicsUnit]::Pixel
        $fB = New-Object System.Drawing.Font('Malgun Gothic', [single]$script:panelPx, [System.Drawing.FontStyle]::Bold, $px)
        $fR = New-Object System.Drawing.Font('Malgun Gothic', [single]($script:panelPx * 0.9), [System.Drawing.FontStyle]::Regular, $px)
        $fS = New-Object System.Drawing.Font('Malgun Gothic', [single]([Math]::Max(10, $script:panelPx * 0.72)), [System.Drawing.FontStyle]::Regular, $px)
        $w = $pform.ClientSize.Width
        $pad = [int]($script:panelPx * 0.7)
        $g.DrawString($ui.title, $fS, $brushInfo, [single]$pad, [single]($script:panelPx * 0.5))

        # Big subtitle on / off button: green = on, grey = off.
        $bt = Get-PanelButton
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $bp = Get-RoundPath $bt[0] $bt[1] $bt[2] $bt[3] ([int]($script:panelPx * 0.6))
        if ($script:userHidden) { $bb = $brushBtnOff; $t1 = $ui.btnOff; $t2 = $ui.btnOffSub }
        elseif ($script:away -and -not $script:moveOn) { $bb = $brushBtnWait; $t1 = $ui.btnWait; $t2 = $ui.btnWaitSub }
        else { $bb = $brushBtnOn; $t1 = $ui.btnOn; $t2 = $ui.btnOnSub }
        # (v85) the strip's words, shorter
        if ($script:stripKind -eq 'note') { $t2 = $ui.btnNoteSub }
        elseif ($script:stripKind -eq 'lost') { $t2 = $ui.btnLostSub }
        elseif ($script:stripKind -eq 'aside') { $t2 = $ui.btnAsideSub }
        elseif ($script:stripKind -eq 'seek') { $t2 = $ui.btnSeekSub }
        $g.FillPath($bb, $bp)
        $bp.Dispose()
        $fBig = New-Object System.Drawing.Font('Malgun Gothic', [single]($script:panelPx * 1.45), [System.Drawing.FontStyle]::Bold, $px)
        $fmtC = New-Object System.Drawing.StringFormat
        $fmtC.Alignment = [System.Drawing.StringAlignment]::Center
        $r1 = New-Object System.Drawing.RectangleF([single]$bt[0], [single]($bt[1] + $script:panelPx * 0.35), [single]$bt[2], [single]($script:panelPx * 1.9))
        $g.DrawString($t1, $fBig, $brushText, $r1, $fmtC)
        $r2 = New-Object System.Drawing.RectangleF([single]$bt[0], [single]($bt[1] + $script:panelPx * 2.25), [single]$bt[2], [single]($script:panelPx * 1.1))
        Draw-PanelFit $g ([string]$t2) ($fS.Size) $brushBtnSub $r2 $fmtC   # (v85: was DrawString; longer words shrink)
        $fBig.Dispose(); $fmtC.Dispose()

        # v58: "chapter and story" button (opens Pick-Chapter).
        $pb = Get-PanelPickButton
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $pp = Get-RoundPath $pb[0] $pb[1] $pb[2] $pb[3] ([int]($script:panelPx * 0.6))
        $g.FillPath($brushPickBtn, $pp)
        $penPk = $penPickBtn
        if ($script:chNote) { $penPk = $penScrWarn }   # (v83)
        $penPk.Width = [single][Math]::Max(1.0, $script:panelPx * 0.1)
        if ($script:chNote) { $penPk.Width = [single][Math]::Max(1.5, $script:panelPx * 0.16) }
        $g.DrawPath($penPk, $pp)
        $pp.Dispose()
        $fPk = New-Object System.Drawing.Font('Malgun Gothic', [single]($script:panelPx * 1.3), [System.Drawing.FontStyle]::Bold, $px)
        $fmtP = New-Object System.Drawing.StringFormat
        $fmtP.Alignment = [System.Drawing.StringAlignment]::Center
        $fmtP.FormatFlags = [System.Drawing.StringFormatFlags]::NoWrap
        $fmtP.Trimming = [System.Drawing.StringTrimming]::EllipsisCharacter
        $rp1 = New-Object System.Drawing.RectangleF([single]$pb[0], [single]($pb[1] + $script:panelPx * 0.4), [single]$pb[2], [single]($script:panelPx * 1.9))
        $g.DrawString($ui.pickBtn, $fPk, $brushText, $rp1, $fmtP)
        $rp2 = New-Object System.Drawing.RectangleF([single]($pb[0] + $script:panelPx * 0.3), [single]($pb[1] + $script:panelPx * 2.25), [single]($pb[2] - $script:panelPx * 0.6), [single]($script:panelPx * 1.1))
        if ($script:chNote) { Draw-PanelFit $g ([string]$ui.pickBtnSubWarn) ([Math]::Max(10, $script:panelPx * 0.72)) $brushWarn $rp2 $fmtP }
        else { Draw-PanelFit $g ([string]$ui.pickBtnSub) ([Math]::Max(10, $script:panelPx * 0.72)) $brushPickSub $rp2 $fmtP }
        $fPk.Dispose(); $fmtP.Dispose()

        # v73: one row. Head: a small blue group name and a thin line. Toggle: a dot (green on, grey off, amber
        # warning). Choice: a blue ring. Act (one click does something): a small square. The name on the left, a short
        # state on the right, or a long one on a second line. (v72 and before: dot, name, key on the right, state under.)
        $fRow = New-Object System.Drawing.Font('Malgun Gothic', [single]($script:panelPx * 0.94), [System.Drawing.FontStyle]::Bold, $px)
        $fHd = New-Object System.Drawing.Font('Malgun Gothic', [single]([Math]::Max(10, $script:panelPx * 0.72)), [System.Drawing.FontStyle]::Bold, $px)
        $drawRow = {
            param($r, $y, $h)
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
            if ($r[0] -eq 'head') {
                $hy = [single]($y + $script:panelPx * 0.6)
                $g.DrawString([string]$r[1], $fHd, $brushScrLabel, [single]$pad, $hy)
                $lw = $g.MeasureString([string]$r[1], $fHd).Width
                $ly = [single]($hy + $script:panelPx * 0.62)
                $g.DrawLine($penHead, [single]($pad + $lw + $script:panelPx * 0.2), $ly, [single]($w - $pad), $ly)
                return
            }
            $b = $brushOff
            if ($r[3] -eq 'on') { $b = $brushOn } elseif ($r[3] -eq 'warn') { $b = $brushWarn }
            elseif ($r[3] -eq 'info') { $b = $brushScrLabel } elseif ($r[3] -eq 'idle') { $b = $brushScrDim }
            $d = [int]($script:panelPx * 0.7)
            $my = [int]($y + ($script:panelPx * 2.0 - $d) / 2)
            if ($r[0] -eq 'toggle') { $g.FillEllipse($b, $pad, $my, $d, $d) }
            else {
                $penMark.Color = $b.Color
                $penMark.Width = [single][Math]::Max(1.5, $script:panelPx * 0.13)
                if ($r[0] -eq 'choice') { $g.DrawEllipse($penMark, [single]($pad + 1), [single]($my + 1), [single]($d - 2), [single]($d - 2)) }
                else { $g.DrawRectangle($penMark, [single]($pad + 1), [single]($my + 1), [single]($d - 2), [single]($d - 2)) }
            }
            $tx = [single]($pad + $d + $script:panelPx * 0.5)
            $ty = [single]($y + $script:panelPx * 0.3)
            $g.DrawString([string]$r[1], $fRow, $brushText, $tx, $ty)
            if ($r[5]) {
                $rs = New-Object System.Drawing.RectangleF($tx, [single]($y + $script:panelPx * 1.75), [single]($w - $tx - 4), [single]($script:panelPx * 1.3))
                Draw-PanelFit $g ([string]$r[2]) ($script:panelPx * 0.85) $b $rs $null
            } else {
                $lw = $g.MeasureString([string]$r[1], $fRow).Width
                $sx = [single]($tx + $lw + $script:panelPx * 0.3)
                $sw = [single][Math]::Max($script:panelPx * 2, ($w - $pad) - $sx)
                $rs = New-Object System.Drawing.RectangleF([single](($w - $pad) - $sw), [single]($ty + $script:panelPx * 0.08), $sw, [single]($script:panelPx * 1.3))
                Draw-PanelFit $g ([string]$r[2]) ($script:panelPx * 0.82) $b $rs $fmtRowFar
            }
        }

        # "Game screen" box (v36): label and line count on top, then the chapter read on the game screen
        # (or the chapter of the loaded file, dimmer, before one was read), then the story being followed
        # (or a stage read on screen that has no subtitles, as a warning). Amber frame on a warning.
        $pst = $stories[$script:si]
        $fmtEll = New-Object System.Drawing.StringFormat
        $fmtEll.Trimming = [System.Drawing.StringTrimming]::EllipsisCharacter
        $fmtEll.FormatFlags = [System.Drawing.StringFormatFlags]::NoWrap
        if ($script:seenChapter -and $script:seenChapterOk) { $tc = $script:seenChapter; $bc = $brushText }
        elseif ($script:seenChapter) { $tc = ($ui.noFile -f $script:seenChapter); $bc = $brushWarn }
        else { $tc = [string]$chapter.title; $bc = $brushText }   # (v73: the loaded chapter, white; v36~v72 dim "chapter: ...")
        if ($script:stageMiss) { $ts = ($ui.noFile -f $script:stageMiss); $bs = $brushWarn }
        else {
            $ts = [string]$pst.title; $bs = $brushSpeaker
            # (v51: main or hidden not told yet: both titles)
            if ($script:altLo -ge 0) { $ts = $ts + ' / ' + [string]$stories[$flat[$script:altLo].si].title }
        }
        $sb = Get-PanelScreenBox
        $gameOk = ($script:gameProc -and $script:gameBox)
        $warnBox = (($script:seenChapter -and -not $script:seenChapterOk) -or $script:stageMiss -or -not $gameOk -or $script:chNote)
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $sp = Get-RoundPath $sb[0] $sb[1] $sb[2] $sb[3] ([int]($script:panelPx * 0.5))
        $g.FillPath($brushScrBox, $sp)
        $penBox = $penScrBox
        if ($warnBox) { $penBox = $penScrWarn }
        $penBox.Width = [single][Math]::Max(1.0, $script:panelPx * 0.1)
        $g.DrawPath($penBox, $sp)
        $sp.Dispose()
        $ix = [single]($sb[0] + $script:panelPx * 0.6)
        $iw = [single]($sb[2] - $script:panelPx * 1.2)
        $g.DrawString($ui.screen, $fS, $brushScrLabel, $ix, [single]($sb[1] + $script:panelPx * 0.3))
        $rLn = New-Object System.Drawing.RectangleF($ix, [single]($sb[1] + $script:panelPx * 0.25), $iw, [single]($script:panelPx * 1.2))
        $g.DrawString(($ui.line -f ($script:li + 1), @($pst.steps).Count), $fR, $brushText, $rLn, $fmtFar)
        $rCh = New-Object System.Drawing.RectangleF($ix, [single]($sb[1] + $script:panelPx * 1.35), $iw, [single]($script:panelPx * 1.5))
        $g.DrawString($tc, $fB, $bc, $rCh, $fmtEll)
        $fSt = New-Object System.Drawing.Font('Malgun Gothic', [single]($script:panelPx * 1.15), [System.Drawing.FontStyle]::Bold, $px)
        $rSt = New-Object System.Drawing.RectangleF($ix, [single]($sb[1] + $script:panelPx * 2.95), $iw, [single]($script:panelPx * 1.75))
        $g.DrawString($ts, $fSt, $bs, $rSt, $fmtEll)
        $fSt.Dispose()
        $fmtEll.Dispose()
        # (v83) not in the loaded chapter: two lines of amber note between the story and the game window line.
        if ($script:chNote) {
            $rGu = New-Object System.Drawing.RectangleF($ix, [single]($sb[1] + $script:panelPx * 4.75), $iw, [single]($script:panelPx * 2.5))
            $g.DrawString([string]$ui.chNote, $fS, $brushWarn, $rGu)
        }
        # v73: the game window at the bottom of the box (was the first row): a green dot and "name - width x height",
        # or an amber "not found" (the frame is amber then too). A click on this line takes the window in front as the game.
        $gy = [single]($sb[1] + $sb[3] - $script:panelPx * 1.35)   # (v82: from the bottom; was top + 4.85)
        $dg = [int]($script:panelPx * 0.45)
        if ($gameOk) {
            $g.FillEllipse($brushOn, [int]$ix, [int]($gy + $script:panelPx * 0.33), $dg, $dg)
            $rGm = New-Object System.Drawing.RectangleF([single]($ix + $dg + $script:panelPx * 0.35), $gy, [single]($iw - $dg - $script:panelPx * 0.35), [single]($script:panelPx * 1.2))
            Draw-PanelFit $g ([string]($ui.gameLine -f $script:gameProc, $script:gameBox[2], $script:gameBox[3])) ($script:panelPx * 0.72) $brushScrDim $rGm $null
        } else {
            $rGm = New-Object System.Drawing.RectangleF($ix, $gy, $iw, [single]($script:panelPx * 1.2))
            Draw-PanelFit $g ([string]$ui.gameMissing) ($script:panelPx * 0.72) $brushWarn $rGm $null
        }

        # v62: "find the subtitle" button under the box: its name, and under it a hint or the last result.
        $fdb = Get-PanelFindButton
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $lp = Get-RoundPath $fdb[0] $fdb[1] $fdb[2] $fdb[3] ([int]($script:panelPx * 0.5))
        if ($script:ocr) { $g.FillPath($brushLocBtn, $lp) } else { $g.FillPath($brushBtnOff, $lp) }
        $penFd = $penLocBtn
        if ($script:chNote) { $penFd = $penScrWarn }   # (v83)
        $penFd.Width = [single][Math]::Max(1.0, $script:panelPx * 0.1)
        if ($script:chNote) { $penFd.Width = [single][Math]::Max(1.5, $script:panelPx * 0.16) }
        $g.DrawPath($penFd, $lp)
        $lp.Dispose()
        $fmtLc = New-Object System.Drawing.StringFormat
        $fmtLc.Alignment = [System.Drawing.StringAlignment]::Center
        $fmtLc.FormatFlags = [System.Drawing.StringFormatFlags]::NoWrap
        $fmtLc.Trimming = [System.Drawing.StringTrimming]::EllipsisCharacter
        $rL1 = New-Object System.Drawing.RectangleF([single]$fdb[0], [single]($fdb[1] + $script:panelPx * 0.3), [single]$fdb[2], [single]($script:panelPx * 1.4))
        $g.DrawString($ui.findBtn, $fB, $brushText, $rL1, $fmtLc)
        $ln = Get-FindNote
        $rL2 = New-Object System.Drawing.RectangleF([single]($fdb[0] + $script:panelPx * 0.4), [single]($fdb[1] + $script:panelPx * 1.8), [single]($fdb[2] - $script:panelPx * 0.8), [single]($script:panelPx * 1.2))
        Draw-PanelFit $g $ln[0] ($script:panelPx * 0.8) $ln[1] $rL2 $fmtLc
        $fmtLc.Dispose()

        # v71: "commander name" button under it: its name, and under that the name set (light orange) or, while
        # empty, an amber note in an amber frame.
        $nmb = Get-PanelNameButton
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $np = Get-RoundPath $nmb[0] $nmb[1] $nmb[2] $nmb[3] ([int]($script:panelPx * 0.5))
        $g.FillPath($brushLocBtn, $np)
        if ($script:playerName) { $penNm = $penLocBtn } else { $penNm = $penScrWarn }
        $penNm.Width = [single][Math]::Max(1.0, $script:panelPx * 0.1)
        $g.DrawPath($penNm, $np)
        $np.Dispose()
        $fmtNm = New-Object System.Drawing.StringFormat
        $fmtNm.Alignment = [System.Drawing.StringAlignment]::Center
        $fmtNm.FormatFlags = [System.Drawing.StringFormatFlags]::NoWrap
        $fmtNm.Trimming = [System.Drawing.StringTrimming]::EllipsisCharacter
        $rN1 = New-Object System.Drawing.RectangleF([single]$nmb[0], [single]($nmb[1] + $script:panelPx * 0.3), [single]$nmb[2], [single]($script:panelPx * 1.4))
        $g.DrawString($ui.pname, $fB, $brushText, $rN1, $fmtNm)
        $rN2 = New-Object System.Drawing.RectangleF([single]($nmb[0] + $script:panelPx * 0.4), [single]($nmb[1] + $script:panelPx * 1.8), [single]($nmb[2] - $script:panelPx * 0.8), [single]($script:panelPx * 1.2))
        if ($script:playerName) { Draw-PanelFit $g ([string]$script:playerName) ($script:panelPx * 0.8) $brushSpeaker $rN2 $fmtNm }
        else { Draw-PanelFit $g ([string]$ui.pnameNone) ($script:panelPx * 0.8) $brushWarn $rN2 $fmtNm }
        $fmtNm.Dispose()

        foreach ($it in (Get-PanelLayout)) { & $drawRow $it[0] $it[1] $it[2] }
        # (v73) the hint lists the shortcuts (they were on the right of each row)
        $y = Get-PanelRowsEnd
        $rh = New-Object System.Drawing.RectangleF([single]$pad, [single]($y + $script:panelPx * 0.5), [single]($w - 2 * $pad), [single]($script:panelPx * 3.8))
        $g.DrawString($ui.hint, $fS, $brushInfo, $rh)
        $fB.Dispose(); $fR.Dispose(); $fS.Dispose(); $fRow.Dispose(); $fHd.Dispose()
    })

    # Size and place of the panel inside the game window.
    function Update-Panel {
        if ($script:stripOn) { Update-Strip }   # (v85)
        if (-not $script:panelOn) { if ($pform.Visible) { $pform.Visible = $false }; return }
        if (-not $script:panelDrag) {
            $gb = Get-GameBox
            $script:panelPx = [Math]::Max(13, [int]($gb[3] * 0.0155))
            $pw = [int]($script:panelPx * 16)
            $ph = (Get-PanelRowsEnd) + [int]($script:panelPx * 4.6)
            if ($script:panelFree) {
                $nx = [int]($gb[0] + $gb[2] * $script:panelFree[0]); $ny = [int]($gb[1] + $gb[3] * $script:panelFree[1])
            } else {
                # Docked: just outside the left border, top aligned. No room there: outside the right border.
                # No room on either side (game fills the screen): inside, at the left edge.
                $wa = [System.Windows.Forms.Screen]::FromRectangle((New-Object System.Drawing.Rectangle($gb[0], $gb[1], $gb[2], $gb[3]))).WorkingArea
                $nx = $gb[0] - $pw - 2
                if ($nx -lt $wa.Left) {
                    $nx = $gb[0] + $gb[2] + 2
                    if (($nx + $pw) -gt $wa.Right) { $nx = $gb[0] + 4 }
                }
                $ny = $gb[1]
                if (($ny + $ph) -gt $wa.Bottom) { $ny = [Math]::Max($wa.Top, $wa.Bottom - $ph) }
            }
            $nb = New-Object System.Drawing.Rectangle($nx, $ny, $pw, $ph)
            if ($pform.Bounds -ne $nb) { $pform.Bounds = $nb }
        }
        if (-not $pform.Visible) { $pform.Visible = $true }
        if (-not $script:pickOpen) { $pform.Raise() }   # (v58: the chapter and story window sits over the panel)
        $pform.Invalidate()
    }

    # Drag to move; a click without moving switches the row under the mouse.
    $pform.add_MouseDown({
        param($s, $e)
        if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Right) {
            # Right-click: back to the border of the game window.
            $script:panelFree = $null
            Save-Settings
            Update-Panel
            return
        }
        if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
        $script:panelDrag = $true; $script:panelMoved = $false
        $script:pm0 = [System.Windows.Forms.Cursor]::Position
        $script:pb0 = $pform.Location
    })
    $pform.add_MouseMove({
        param($s, $e)
        if (-not $script:panelDrag) { return }
        $p = [System.Windows.Forms.Cursor]::Position
        $dx = $p.X - $script:pm0.X; $dy = $p.Y - $script:pm0.Y
        if ([Math]::Abs($dx) + [Math]::Abs($dy) -gt 5) { $script:panelMoved = $true }
        if ($script:panelMoved) { $pform.Location = New-Object System.Drawing.Point(($script:pb0.X + $dx), ($script:pb0.Y + $dy)) }
    })
    $pform.add_MouseUp({
        param($s, $e)
        if (-not $script:panelDrag) { return }
        $script:panelDrag = $false
        if ($script:panelMoved) {
            $gb = Get-GameBox
            $script:panelFree = @((($pform.Left - $gb[0]) / $gb[2]), (($pform.Top - $gb[1]) / $gb[3]))
        } else {
            $bt = Get-PanelButton
            if ($e.X -ge $bt[0] -and $e.X -le ($bt[0] + $bt[2]) -and $e.Y -ge $bt[1] -and $e.Y -le ($bt[1] + $bt[3])) {
                Switch-Subs
                $form.Invalidate()
                Save-Settings
                Update-Panel
                return
            }
            # (v58) the "chapter and story" button
            $pb = Get-PanelPickButton
            if ($e.X -ge $pb[0] -and $e.X -le ($pb[0] + $pb[2]) -and $e.Y -ge $pb[1] -and $e.Y -le ($pb[1] + $pb[3])) {
                Pick-Chapter
                $form.Invalidate()
                Update-Panel
                return
            }
            # (v62) the "find the subtitle" button
            $fdb = Get-PanelFindButton
            if ($e.X -ge $fdb[0] -and $e.X -le ($fdb[0] + $fdb[2]) -and $e.Y -ge $fdb[1] -and $e.Y -le ($fdb[1] + $fdb[3])) {
                Request-FindNow
                Update-Panel
                return
            }
            # (v71) the "commander name" button (Set-PlayerName saves the settings itself)
            $nmb = Get-PanelNameButton
            if ($e.X -ge $nmb[0] -and $e.X -le ($nmb[0] + $nmb[2]) -and $e.Y -ge $nmb[1] -and $e.Y -le ($nmb[1] + $nmb[3])) {
                Set-PlayerName
                Update-Panel
                return
            }
            # (v73) the game window line at the bottom of the box: the window in front is the game (v72 and before: a row)
            $sb = Get-PanelScreenBox
            if ($e.X -ge $sb[0] -and $e.X -le ($sb[0] + $sb[2]) -and $e.Y -ge ($sb[1] + $sb[3] - $script:panelPx * 1.6) -and $e.Y -le ($sb[1] + $sb[3])) {
                [void](Set-GameFromFront $false)
                Save-Settings
                Update-Panel
                return
            }
            $hit = $null
            foreach ($it in (Get-PanelLayout)) {
                if ($e.Y -ge $it[1] -and $e.Y -lt ($it[1] + $it[2])) { $hit = $it[0] }
            }
            if ($hit -and $hit[4]) {
                switch ($hit[4]) {
                    'auto' { Switch-Auto }
                    'choice' { Switch-Choice }
                    'typing' { Switch-Typing }
                    'layout' { Switch-Layout }
                    'subs' { Switch-Subs }
                    'move' { Switch-Move }
                    'capture' { Save-SubShot }
                    'regions' { Switch-Regions }
                    'mark' { Add-Mark }
                    'game' { [void](Set-GameFromFront $false) }
                    'fit' { Switch-Fit }
                }
                $form.Invalidate()
            }
        }
        Save-Settings
        Update-Panel
    })

    # Keep the panel in place and its states fresh.
    $panelTimer = New-Object System.Windows.Forms.Timer
    $panelTimer.Interval = 1000
    $panelTimer.add_Tick({ try { Update-Panel; Update-Regions } catch { } })
    $panelTimer.Start()
    Update-Panel

    $form.add_FormClosing({
        Save-Settings
        foreach ($k in $hotkeys) { $form.RemoveHotkey([int]$k[0]) }
        try { $cform.Close() } catch { }
        try { $rform.Close() } catch { }
        try { $pform.Close() } catch { }
    })

    # Start quiet: only the status panel. The subtitle and the reading start when the "Subtitle window"
    # row is clicked (or Ctrl+Up).
    $script:autoResume = $script:auto
    $script:auto = $false
    $script:userHidden = $true
    Update-SubsVisible
    Update-Panel
    Write-Host 'Subtitles are OFF. Click "Subtitle window" in the status panel (or press Ctrl+Up) to start.'

    # Run without showing the subtitle window (Application.Run(form) would show it).
    $ctx = New-Object System.Windows.Forms.ApplicationContext
    $form.add_FormClosed({ $ctx.ExitThread() })
    [System.Windows.Forms.Application]::Run($ctx)
    exit 0
}
catch {
    Write-Host ''
    Write-Host 'ERROR:'
    Write-Host ($_ | Out-String)
    Write-Host $_.ScriptStackTrace
    exit 1
}
