// The launcher: one window for everything a player sets before the title starts.
//
//  - asks once for the folder of the player's own copy of the title (a folder is enough: the
//    executable in it is found);
//  - settings: resolution and console profile, DLSS, frame generation, display mode, the card's
//    memory limit, texture loading, frame-rate target, priority, log, further switches;
//  - before the title starts, behind a loading screen: the title's shaders are translated (once
//    per build of the layer and set of switches) and the pipelines earlier runs asked for are
//    compiled, with the very switches of the run;
//  - starts the title, makes its window what "Display" says, and stays in the background:
//    F1 while playing opens the settings (each marked "at once" or "after restart"), with
//    "Restart the game" and "Quit the game";
//  - makes a desktop shortcut on the first start.
//
// It only starts victory.exe (beside it) with environment switches; nothing of the title is in
// it. Settings: %LOCALAPPDATA%\OceanDrive\launcher.ini. Logs: %LOCALAPPDATA%\OceanDrive\logs.
//
// Built by scripts\build-launcher.ps1 with the C# compiler of the .NET Framework that every
// Windows 10/11 has (C# 5: no newer syntax here).
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Globalization;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32;

[assembly: AssemblyTitle("Ocean Drive by SpaYco")]
[assembly: AssemblyProduct("Ocean Drive")]
[assembly: AssemblyDescription("Ocean Drive launcher by SpaYco, with VIctory compatibility runtime")]
[assembly: AssemblyCompany("SpaYco")]
[assembly: AssemblyCopyright("SpaYco and upstream contributors; see Credits. GPL-3.0-or-later.")]
#if !AUTOMATED_RELEASE
[assembly: AssemblyVersion("0.1.5.0")]
[assembly: AssemblyFileVersion("0.1.5.0")]
#endif

namespace OceanDrive
{
    // The launcher reads no keys, changes no other program's window and starts no system tools: the
    // game's own window tells it of F1 and F2 (VICTORY_LAUNCHER_KEYS) and takes its display mode itself
    // (VICTORY_DISPLAY). Those things, done from outside the game, made antivirus programs flag it.
    static class Native
    {
        [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
        [DllImport("uxtheme.dll", CharSet = CharSet.Unicode)]
        public static extern int SetWindowTheme(IntPtr window, string theme, string classes);
        [DllImport("dwmapi.dll")]
        public static extern int DwmSetWindowAttribute(IntPtr window, int attribute, ref int value, int size);
        [DllImport("user32.dll")] public static extern bool ReleaseCapture();
        [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr window, int msg, int wParam, int lParam);
        [DllImport("user32.dll")] public static extern bool RedrawWindow(IntPtr window, IntPtr updateRect, IntPtr updateRgn, uint flags);
        [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
        [DllImport("dxgi.dll")] public static extern int CreateDXGIFactory1([In] ref Guid iid, out IDxgiFactory1 factory);
    }

    // DXGI's list of graphics adapters (only the calls the card choice makes; the others hold their
    // places in the interfaces' tables).
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct DxgiAdapterDesc1
    {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Description;
        public uint VendorId, DeviceId, SubSysId, Revision;
        public UIntPtr DedicatedVideoMemory, DedicatedSystemMemory, SharedSystemMemory;
        public uint LuidLow;
        public int LuidHigh;
        public uint Flags;
    }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("29038f61-3839-4626-91fd-086879011a05")]
    interface IDxgiAdapter1
    {
        void SetPrivateData(); void SetPrivateDataInterface(); void GetPrivateData(); void GetParent();
        void EnumOutputs(); void GetDesc(); void CheckInterfaceSupport();
        [PreserveSig] int GetDesc1(out DxgiAdapterDesc1 desc);
    }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("770aae78-f26f-4dba-a829-253c83d1b387")]
    interface IDxgiFactory1
    {
        void SetPrivateData(); void SetPrivateDataInterface(); void GetPrivateData(); void GetParent();
        void EnumAdapters(); void MakeWindowAssociation(); void GetWindowAssociation(); void CreateSwapChain(); void CreateSoftwareAdapter();
        [PreserveSig] int EnumAdapters1(uint index, out IDxgiAdapter1 adapter);
    }

    [ComImport, Guid("00021401-0000-0000-C000-000000000046")] class ShellLinkObject { }

    [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("000214F9-0000-0000-C000-000000000046")]
    interface IShellLinkW
    {
        void GetPath([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder file, int max, IntPtr data, uint flags);
        void GetIDList(out IntPtr list);
        void SetIDList(IntPtr list);
        void GetDescription([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder name, int max);
        void SetDescription([MarshalAs(UnmanagedType.LPWStr)] string name);
        void GetWorkingDirectory([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder dir, int max);
        void SetWorkingDirectory([MarshalAs(UnmanagedType.LPWStr)] string dir);
        void GetArguments([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder args, int max);
        void SetArguments([MarshalAs(UnmanagedType.LPWStr)] string args);
        void GetHotkey(out short key);
        void SetHotkey(short key);
        void GetShowCmd(out int cmd);
        void SetShowCmd(int cmd);
        void GetIconLocation([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder path, int max, out int index);
        void SetIconLocation([MarshalAs(UnmanagedType.LPWStr)] string path, int index);
        void SetRelativePath([MarshalAs(UnmanagedType.LPWStr)] string path, uint reserved);
        void Resolve(IntPtr window, uint flags);
        void SetPath([MarshalAs(UnmanagedType.LPWStr)] string file);
    }

    // launcher.ini: key=value lines; in a value a line break is written as \n, a backslash as two.
    class Store
    {
        public static readonly string Dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "OceanDrive");
        public static readonly string LogDir = Path.Combine(Dir, "logs");
        readonly Dictionary<string, string> values = new Dictionary<string, string>();
        static string File_ { get { return Path.Combine(Dir, "launcher.ini"); } }

        public static Store Load()
        {
            Store s = new Store();
            using (Stream defaults = Assembly.GetExecutingAssembly().GetManifestResourceStream("OceanDrive.DefaultSettings"))
            using (StreamReader reader = new StreamReader(defaults, Encoding.UTF8))
            {
                string line;
                while ((line = reader.ReadLine()) != null)
                {
                    int eq = line.IndexOf('=');
                    if (eq > 0) s.values[line.Substring(0, eq)] = line.Substring(eq + 1);
                }
            }
            try
            {
                foreach (string line in File.ReadAllLines(File_, Encoding.UTF8))
                {
                    int eq = line.IndexOf('=');
                    if (eq > 0) s.values[line.Substring(0, eq)] = Unescape(line.Substring(eq + 1));
                }
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
            return s;
        }

        // \\ is a backslash, \n a line break (a path may hold "\n" itself).
        static string Unescape(string v)
        {
            StringBuilder b = new StringBuilder(v.Length);
            for (int i = 0; i < v.Length; i++)
            {
                if (v[i] == '\\' && i + 1 < v.Length) { i++; b.Append(v[i] == 'n' ? '\n' : v[i]); }
                else b.Append(v[i]);
            }
            return b.ToString();
        }

        public string Get(string key, string otherwise)
        {
            string v;
            return values.TryGetValue(key, out v) ? v : otherwise;
        }

        public bool Has(string key) { return values.ContainsKey(key); }

        public void Set(string key, string value) { values[key] = value ?? ""; }

        public void Save()
        {
            try
            {
                Directory.CreateDirectory(Dir);
                List<string> lines = new List<string>();
                foreach (KeyValuePair<string, string> p in values) lines.Add(p.Key + "=" + p.Value.Replace("\r", "").Replace("\\", "\\\\").Replace("\n", "\\n"));
                lines.Sort(StringComparer.Ordinal);
                File.WriteAllLines(File_, lines.ToArray(), new UTF8Encoding(false));
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }
    }

    // Whether Windows can give programs the memory the game needs: RAM and page file together (the
    // commit limit). While the game runs the test PC commits about 48 GB in all (31 GB of RAM, the rest
    // in its page file); past the limit allocations fail and the title stops ("Failed to allocate ...").
    // A page file whose size Windows manages grows as needed: no warning then.
    // Windows 10's own Direct3D 12 refuses the root signatures every translated shader uses (descriptor
    // heaps indexed directly); victory.exe then loads Microsoft's newer runtime (the D3D12 Agility SDK)
    // from a D3D12 folder beside it (apps\victory\src\agility.rs). `victory get-d3d12` fetches it.
    static class D3d12Check
    {
        static bool Windows10()
        {
            try
            {
                using (RegistryKey k = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Microsoft\Windows NT\CurrentVersion"))
                {
                    int build;
                    return k != null && int.TryParse(Convert.ToString(k.GetValue("CurrentBuildNumber", "")), out build) && build < 22000;
                }
            }
            catch (Exception) { return false; }
        }

        // True on Windows 10 while D3D12\D3D12Core.dll is not beside victory.exe.
        public static bool Missing(string here)
        {
            return Windows10() && !File.Exists(Path.Combine(Path.Combine(here, "D3D12"), "D3D12Core.dll"));
        }

        public const string Question =
            "This is Windows 10. Its own Direct3D 12 refuses the root signatures the game's translated shaders need, and the game would stop at the start.\n\n" +
            "Microsoft's newer runtime (the D3D12 Agility SDK, D3D12Core.dll) takes them. Download it now from nuget.org (about 20 MB, once)?\n\n" +
            "It goes into the D3D12 folder beside victory.exe and is kept only when Microsoft signed it. It is Microsoft's, under Microsoft's licence (saved beside it).";
    }

    static class MemoryCheck
    {
        [StructLayout(LayoutKind.Sequential)]
        class Status
        {
            public uint Length = 64;
            public uint Load;
            public ulong TotalPhys, AvailPhys, TotalPageFile, AvailPageFile, TotalVirtual, AvailVirtual, AvailExtended;
        }

        [DllImport("kernel32.dll")] static extern bool GlobalMemoryStatusEx([In, Out] Status s);

        // RAM and page file at least, in GB.
        const double Needed = 52;

        // The PC's RAM in GB (0: not known).
        public static double RamGb()
        {
            Status s = new Status();
            return GlobalMemoryStatusEx(s) ? s.TotalPhys / 1073741824.0 : 0;
        }

        // Null when there is enough, else the warning's text.
        public static string Warning()
        {
            Status s = new Status();
            if (!GlobalMemoryStatusEx(s)) return null;
            double ram = s.TotalPhys / 1073741824.0;
            double most = MostPageFileGb();
            if (most < 0) return ManagedWarning(s, ram);
            if (ram + most >= Needed) return null;
            string file = most == 0 ? "no page file" : string.Format("a page file of at most {0:0} GB", most);
            return string.Format(
                "Windows can give programs at most {0:0} GB of memory on this PC: {1:0} GB of RAM and {2}.\n\n" +
                "While the game runs, the test PC uses about 48 GB of it. When Windows runs out, the game stops, often with \"Failed to allocate\".\n\n" +
                "Fix: Start, type \"View advanced system settings\", then Performance: Settings, Advanced, Virtual memory: Change. Tick \"Automatically manage paging file size for all drives\" (or set a maximum of at least {3:0} MB), then restart Windows.\n\n" +
                "Play anyway?",
                ram + most, ram, file, Math.Ceiling(Needed - ram) * 1024);
        }

        // For a page file whose size Windows manages: null when it can grow far enough, else the
        // warning's text. Windows grows such a file only as far as the drive's free space and its own
        // cap (three times the RAM or 4 GB, at most an eighth of the drive) let it. Issue #9: a PC with
        // 32 GB of RAM stood at a limit of 35 GB, 3.3 GB of it left, when the title stopped with
        // "Failed to allocate upload buffer" as its world loaded.
        static string ManagedWarning(Status s, double ram)
        {
            // (The commit limit less the RAM: the page files' present size.)
            return ManagedWarning(PagingFiles(), ram, Math.Max(0, (s.TotalPageFile - s.TotalPhys) / 1073741824.0), DriveGb);
        }

        // A drive's free space and size in GB, null when they cannot be read.
        static double[] DriveGb(string drive)
        {
            try
            {
                DriveInfo info = new DriveInfo(drive);
                return new double[] { info.AvailableFreeSpace / 1073741824.0, info.TotalSize / 1073741824.0 };
            }
            catch (Exception) { return null; }
        }

        // ManagedWarning for the page file entries `files`, `ram` and `now` GB of RAM and page files,
        // and drives as `readDrive` reads them (free space, size).
        static string ManagedWarning(string[] files, double ram, double now, Func<string, double[]> readDrive)
        {
            if (files == null) return null;
            List<string> drives = new List<string>();
            foreach (string f in files)
            {
                string[] p = f.Trim().Split(new char[] { ' ' }, StringSplitOptions.RemoveEmptyEntries);
                if (p.Length == 0) continue;
                long min = 0, max = 0;
                bool managed = p[0].StartsWith("?") || p.Length < 3
                    || (long.TryParse(p[1], out min) && long.TryParse(p[2], out max) && min == 0 && max == 0);
                if (!managed) return null;                                  // fixed and managed together: not judged
                if (!p[0].StartsWith("?") && (p[0].Length < 2 || p[0][1] != ':')) return null;
                string drive = p[0].StartsWith("?") ? (Environment.GetEnvironmentVariable("SystemDrive") ?? "C:") : p[0].Substring(0, 2);
                if (!drives.Contains(drive.ToUpperInvariant())) drives.Add(drive.ToUpperInvariant());
            }
            if (drives.Count == 0) return null;
            double free = 0, cap = 0;
            foreach (string d in drives)
            {
                double[] gb = readDrive(d);
                if (gb == null) return null;
                free += gb[0];
                cap += Math.Min(Math.Max(3 * ram, 4), gb[1] / 8);
            }
            double reach = ram + Math.Min(now + free, cap);
            if (reach >= Needed) return null;
            string where = string.Join(", ", drives.ToArray());
            // (Space freed helps only while Windows' own cap is far enough off.)
            bool byDisk = now + free < cap && ram + cap >= Needed;
            return string.Format(
                "Windows manages the page file's size, but it can grow only so far: Windows can give programs at most about {0:0} GB of memory on this PC ({1:0} GB of RAM, a page file of {2:0} GB now on {3}, {4}).\n\n" +
                "While the game runs, the test PC uses about 48 GB of it. When Windows runs out, the game stops, often with \"Failed to allocate\".\n\n" +
                "Fix: {5}, then restart Windows.\n\n" +
                "Play anyway?",
                reach, ram, now, where,
                byDisk ? string.Format("{0:0} GB free there", free) : string.Format("Windows grows it to at most {0:0} GB there", cap),
                byDisk
                    ? string.Format("free at least {0:0} GB on {1}, or put the page file on a drive with more free space (Start, type \"View advanced system settings\", then Performance: Settings, Advanced, Virtual memory: Change)", Math.Ceiling(Needed - reach), where)
                    : string.Format("set a page file of a fixed size instead (Start, type \"View advanced system settings\", then Performance: Settings, Advanced, Virtual memory: Change; untick \"Automatically manage\", choose \"Custom size\" with a maximum of at least {0:0} MB)", Math.Ceiling(Needed - ram) * 1024));
        }

        // The registry's page file entries ("path min max" in MB), null when they cannot be read.
        static string[] PagingFiles()
        {
            try
            {
                using (RegistryKey k = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management"))
                {
                    return k == null ? null : k.GetValue("PagingFiles") as string[];
                }
            }
            catch (Exception) { return null; }
        }

        // The most the page files may grow to, in GB: -1 when Windows manages a size (it grows as
        // needed, ManagedWarning) or the setting cannot be read.
        static double MostPageFileGb()
        {
            string[] files = PagingFiles();
            if (files == null) return -1;
            double sum = 0;
            foreach (string f in files)
            {
                string[] p = f.Trim().Split(new char[] { ' ' }, StringSplitOptions.RemoveEmptyEntries);
                if (p.Length == 0) continue;
                if (p[0].StartsWith("?") || p.Length < 3) return -1;    // managed by Windows
                long min, max;
                if (!long.TryParse(p[1], out min) || !long.TryParse(p[2], out max)) return -1;
                if (min == 0 && max == 0) return -1;                    // "System managed size"
                sum += max / 1024.0;
            }
            return sum;                                                 // 0: no page file
        }
    }

    // The graphics card a run uses, by the layer's rule: the first hardware adapter whose name holds
    // VICTORY_ADAPTER (a further switch or the environment), else the one with the most memory of its own.
    // The choice is DXGI's: the registry's figure for an integrated GPU can be larger than a graphics
    // card's (issue #14). The size is the registry's for the chosen card where it has one.
    class Card
    {
        public string Name = "";
        public double Gb;   // 0: not found
        public bool Nvidia { get { return Name.IndexOf("NVIDIA", StringComparison.OrdinalIgnoreCase) >= 0; } }
        // DLSS Multi Frame Generation (3x, 4x): GeForce RTX 50 cards.
        public bool Rtx50 { get { return Nvidia && System.Text.RegularExpressions.Regex.IsMatch(Name, @"RTX\s*50\d\d"); } }
        public bool Amd { get { return Name.IndexOf("AMD", StringComparison.OrdinalIgnoreCase) >= 0 || Name.IndexOf("Radeon", StringComparison.OrdinalIgnoreCase) >= 0; } }

        public static Card Detect()
        {
            string named = Environment.GetEnvironmentVariable("VICTORY_ADAPTER") ?? "";
            foreach (string raw in Store.Load().Get("extra", "").Split('\n'))
            {
                string line = raw.Trim();
                int eq = line.IndexOf('=');
                if (eq <= 0 || line.StartsWith("#")) continue;
                string key = line.Substring(0, eq).Trim().ToUpperInvariant();
                if (key == "VICTORY_ADAPTER" || key == "ADAPTER") named = line.Substring(eq + 1).Trim();
            }
            named = named.Trim();
            Card best = new Card();
            try
            {
                Guid iid = typeof(IDxgiFactory1).GUID;
                IDxgiFactory1 factory;
                if (Native.CreateDXGIFactory1(ref iid, out factory) == 0 && factory != null)
                {
                    long most = -1;
                    for (uint i = 0; i < 64; i++)
                    {
                        IDxgiAdapter1 a;
                        if (factory.EnumAdapters1(i, out a) != 0 || a == null) break;
                        DxgiAdapterDesc1 d;
                        int hr = a.GetDesc1(out d);
                        Marshal.ReleaseComObject(a);
                        if (hr != 0 || (d.Flags & 2) != 0) continue;   // 2: the software adapter
                        long own = (long)d.DedicatedVideoMemory.ToUInt64();
                        string name = (d.Description ?? "").Trim();
                        if (named.Length > 0 && name.IndexOf(named, StringComparison.OrdinalIgnoreCase) >= 0) { best.Name = name; best.Gb = own / 1073741824.0; break; }
                        if (own > most) { most = own; best.Name = name; best.Gb = own / 1073741824.0; }
                    }
                    Marshal.ReleaseComObject(factory);
                }
            }
            catch (Exception) { }
            if (best.Name.Length == 0) return FromRegistry(null);
            Card listed = FromRegistry(best.Name);
            if (listed.Gb > 0) best.Gb = listed.Gb;
            return best;
        }

        // The registry's cards: the one named (null: the one with the most memory).
        static Card FromRegistry(string only)
        {
            Card best = new Card();
            try
            {
                using (RegistryKey cls = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}"))
                {
                    if (cls == null) return best;
                    foreach (string sub in cls.GetSubKeyNames())
                    {
                        try
                        {
                            using (RegistryKey k = cls.OpenSubKey(sub))
                            {
                                if (k == null) continue;
                                object size = k.GetValue("HardwareInformation.qwMemorySize");
                                object name = k.GetValue("DriverDesc");
                                if (size == null || name == null) continue;
                                if (only != null && !string.Equals(name.ToString().Trim(), only, StringComparison.OrdinalIgnoreCase)) continue;
                                double gb = Convert.ToInt64(size) / 1073741824.0;
                                if (gb > best.Gb) { best.Gb = gb; best.Name = name.ToString(); }
                            }
                        }
                        catch (Exception) { }   // subkeys this user may not open
                    }
                }
            }
            catch (Exception) { }
            return best;
        }
    }

    class Opt
    {
        public string Key, Label, Otherwise, Hint;
        public string[] Values, Names;
        public bool Live;   // takes effect at once, in a running game
        public Opt(string key, string label, bool live, string otherwise, string[] values, string[] names, string hint)
        {
            Key = key; Label = label; Live = live; Otherwise = otherwise; Values = values; Names = names; Hint = hint;
        }
    }

    static class Settings
    {
        public static Opt[] Options(Card card)
        {
            string cardText = card.Gb > 0 ? string.Format("{0}, {1:0.#} GB", card.Name, card.Gb) : "not found";
            return new Opt[] {
                new Opt("resolution", "Resolution", false, "1080",
                    new string[] { "720", "936", "1080", "1440", "4k" },
                    new string[] { "720p: Series S profile", "936p: Series S profile", "1080p class: Series S profile (lightest)", "1440p: Series X profile (tested)", "4K: Series X profile" },
                    "The console profile the title is told it runs on, and its output size. Series S: 720p, 936p, or 1080p output, the lightest on the card's memory; for cards under 12 GB, with DLSS and Frame Generation as on Series X. 1440p on the Series X profile is the tested choice. 4K is the profile's stock output (scene 1440p unless DLSS sets it)."),
                new Opt("dlss", "DLSS", false, "off",
                    new string[] { "off", "dlaa", "quality", "balanced", "performance", "ultra_performance" },
                    new string[] { "Off (the title's own upscaling)", "DLAA (scene at full size)", "Quality (scene at 67%)", "Balanced (scene at 58%)", "Performance (scene at 50%)", "Ultra Performance (scene at 33%)" },
                    "Not recommended: using DLSS can cause the game to perform slower and is not actively worked on to improve. Leaving DLSS Off (the title's own upscaling) is recommended.\n\nNVIDIA RTX cards only (requires the bundled NVIDIA Streamline runtime or a compatible folder). Where the CPU or extra DLSS passes are the limit, DLSS can run slower than the title's built-in upscaler."),
                new Opt("framegen", "Frame Generation", false, "0",
                    card.Rtx50 ? new string[] { "0", "1", "3", "4", "fsr", "lossless" } : new string[] { "0", "1", "fsr", "lossless" },
                    card.Rtx50
                        ? new string[] { "Off", "2x (needs DLSS)", "3x (Multi Frame Generation)", "4x (Multi Frame Generation)", "AMD FSR 3, 2x", "Lossless Scaling (start it yourself)" }
                        : new string[] { "Off", "On (RTX 40+ or FG Unlocker, needs DLSS)", "AMD FSR 3, 2x", "Lossless Scaling (start it yourself)" },
                    "DLSS Frame Generation: frames between the title's are made by the card (smoother, not more responsive; best from 30 fps up). Needs DLSS on, hardware-accelerated GPU scheduling in Windows, and full screen (in a window it shows no extra frames). 3x and 4x (RTX 50 only) are DLSS Multi Frame Generation, not tested here. " +
                    "AMD FSR 3: frames between the title's made in the game from its depth and motion vectors, with the picture without the interface (any card; on the Series X profile it needs DLSS upscaling, and choosing it sets DLSS to Balanced). Needs AMD's FidelityFX files (amd_fidelityfx_loader_dx12.dll and amd_fidelityfx_framegeneration_dx12.dll from AMD's FidelityFX SDK, MIT licence) in a fidelityfx folder beside victory.exe. On the development PC: about 27 rendered and 54 shown a second, smoother, but with artefacts where frames differ most at this base rate (rain, hard edges such as binocular and letterbox borders, thin details); with DLSS Quality the whole PC froze after a few minutes of busy play, with Balanced not in 14 minutes. " +
                    "Lossless Scaling: the game is set up for the Lossless Scaling app's frame generation, which you start yourself (LSFG, X2 or Adaptive, then Scale and click the game): borderless full screen, DLSS Frame Generation off, frames shown at the next refresh. It sees the finished picture, so the interface and small bright details can smear, and it shares the card with the game: on the development PC busy scenes fell to 15 rendered and 30 shown a second. This choice sets the game up as in the one session that did not freeze there (a window, DLSS Balanced, 2.5 GB of the card left to the app, our helper threads at normal priority); with DLSS Quality and full screen two sessions froze the whole PC. " +
                    "Experimental: reports of the title stopping at its first loading with DLSS on: with the 60 fps frame rate (RTX 4090, RTX 5070 Ti), and with 30 fps on a PC whose memory for programs (RAM and page file) was nearly used up (RTX 5070, issue #9)."),
                new Opt("fg_unlocker", "FG Unlocker (RTX 20/30)", false, "0",
                    new string[] { "0", "1" },
                    new string[] { "Off (native NVIDIA)", "On (dlssg-to-fsr3 / OptiScaler)" },
                    "Enables Frame Generation on older RTX 20/30-series GPUs (and allows custom/unsigned Streamline or OptiScaler DLLs) via the bundled open-source dlssg-to-fsr3 runtime. Off keeps native NVIDIA Streamline untouched for RTX 40/50 cards."),
                new Opt("raytracing", "Ray Tracing", false, "auto",
                    new string[] { "auto", "ultra", "high", "low" },
                    new string[] { "Auto (console profile default)", "Ultra (max RT shadows & BVH)", "High (RT shadows on)", "Low (lighter RT shadows & BVH)" },
                    "Hardware DXR ray-tracing shadows and BVH quality. Auto leaves the console profile's own settings (Series X has full RT enabled). Can also be fine-tuned live in the F10 Settings menu."),
                new Opt("display", "Display", false, "fullscreen",
                    new string[] { "fullscreen", "borderless", "windowed" },
                    new string[] { "Fullscreen (borderless, fills the monitor)", "Borderless window", "Window with a title bar (shows fps)" },
                    "How the game's window is shown (the game sets it when it starts). Exclusive fullscreen is not available."),
                new Opt("input", "Input", false, "kbm",
                    new string[] { "kbm", "controller" },
                    new string[] { "Keyboard & Mouse (native, no aim assist)", "Controller (Xbox / PlayStation)" },
                    "Keyboard & Mouse: native RAGE keyboard bindings, raw mouse look without controller aim assist, and keyboard button prompts. Controller: native Xbox (XInput) and PlayStation (DualShock 4, DualSense, DualSense Edge) support with controller prompts."),
                new Opt("prompts", "Button prompts", false, "auto",
                    new string[] { "auto", "keyboard", "xbox", "ps" },
                    new string[] { "Auto (matches Input mode)", "Keyboard & Mouse", "Xbox", "PlayStation" },
                    "Choose the in-game button icons shown in prompts and HUD hints: Keyboard & Mouse keycaps, native Xbox icons, or PlayStation symbols (Cross, Circle, Square, Triangle, L1/R1/L2/R2)."),
                new Opt("vram", "VRAM limit", false, "auto",
                    new string[] { "auto", "6", "8", "10", "12", "16", "20", "24" },
                    new string[] { "Auto (what Windows gives; card: " + cardText + ")", "6 GB", "8 GB", "10 GB", "12 GB", "16 GB", "20 GB", "24 GB" },
                    "The most of the card's memory the layer plans with. Auto: the budget Windows reports. A lower limit leaves memory to other programs and keeps a small card from overflowing into the PC's memory (which is slow). The tested setup uses 11.6 GB at 1440p; under 12 GB choose the Series S profile."),
                new Opt("textures", "Texture loading", false, "auto",
                    new string[] { "auto", "sharp", "ondemand" },
                    new string[] { "Auto (all detail)", "All detail loaded (sharp)", "Detail on demand (less VRAM, blurry or missing textures)" },
                    "All detail loaded: every texture level is put on the card. On demand: levels are loaded as they are needed; less memory, but on a full card textures stay blurry or missing (Series S test at 6 GB, 2026-11-28). Auto: all detail on every card."),
                new Opt("water", "Water", false, "light",
                    new string[] { "light", "nopatches" },
                    new string[] { "With its light (dark patches can show)", "No dark patches (darker water, faster)" },
                    "The water's see-through light is made tile by tile by two of the game's programs whose translation for NVIDIA cards leaves some tiles black: dark patches around boats, people and floating objects. Leaving them out removes every patch and about 15 ms of the card's work a frame in water scenes, and the water looks darker and bluer (no teal glow). A real fix of the translation would bring the light back without the patches."),
                new Opt("ambient", "Dark areas", false, "0.8",
                    new string[] { "0.6", "0.8", "1.0", "1.3", "1.6" },
                    new string[] { "Darker (0.6)", "As tested (0.8)", "Brighter (1.0)", "Bright (1.3)", "Brightest (1.6)" },
                    "Ray tracing is off: an estimate stands in for the light that reaches rooms and shadows indirectly. This is the share of that estimate that is used; a higher value lifts dark rooms and shadows."),
                new Opt("profile", "Profile", false, "1",
                    new string[] { "1", "2", "3", "4" },
                    new string[] { "Profile 1 (the saves so far)", "Profile 2", "Profile 3", "Profile 4" },
                    "Separate players on one PC: each profile has its own saves and game settings (a data folder of its own under %LOCALAPPDATA%\victory), and its own name in the game (Player, Player 2, ...). Profile 1 is the folder every earlier version used."),
                new Opt("priority", "Process priority", true, "normal",
                    new string[] { "normal", "above", "high" },
                    new string[] { "Normal", "Above normal", "High" },
                    "The priority Windows gives the game's process. Changes at once. Higher can steady frame times when other programs are busy."),
                new Opt("build", "Layer build", false, "release",
                    new string[] { "release", "diag" },
                    new string[] { "Release", "Diagnostics (slower; F2 saves the frame)" },
                    "Diagnostics: for finding faults. Needs victory-diag.exe beside the launcher (built from the source with the diagnostics feature; not in the release). While playing, F2 saves the frame being drawn, with everything needed to look at it later, under %LOCALAPPDATA%\\OceanDrive\\captures (several GB each)."),
                new Opt("perf_overlay", "Performance Overlay", false, "0",
                    new string[] { "0", "1" },
                    new string[] { "Off (toggle in-game with F9)", "On (top-left benchmark HUD, F9)" },
                    "Shows the Ocean Drive top-left performance and benchmark HUD (FPS, Frame Gen, 1%/0.1% lows, CPU, GPU temp/power, RAM, VRAM, resolution, upscaler, Reflex). Toggle any time in-game with F9."),
                new Opt("log", "Log", false, "full",
                    new string[] { "full", "warn" },
                    new string[] { "Full (for bug reports)", "Warnings only" },
                    "What a run writes to its log file (about 50 MB an hour when full; the last 8 logs are kept)."),
            };
        }

        // The switch set tested on an RTX 4070 SUPER (see scripts\play-ocean-drive.ps1 for what each is).
        static readonly string[] Base = {
            "VICTORY_THIN=1", "VICTORY_JOIN_PARTS=16", "VICTORY_RELAY=2", "VICTORY_RELAY_COPY=1", "VICTORY_WIDE_BACK=1",
            "VICTORY_CARD_REHASH_RUNS=1", "VICTORY_JOIN_COPIES=1", "VICTORY_CARD_STEPS=2", "VICTORY_CARD_AWAKE=0",
            "VICTORY_NATIVE_SEND_SCATTER=1",
            "VICTORY_CARD_BUFFERS_MIN_KB=64", "VICTORY_INDIRECT_WINDOW=1", "VICTORY_INDIRECT_BATCH=1", "VICTORY_UPLOAD_AHEAD=1",
            "VICTORY_SHOW_AFTER=1", "VICTORY_MAP_THREADS=1", "VICTORY_WC_NO_BACK=1", "VICTORY_WC_NO_BACK_MIN_KB=64",
            "VICTORY_SOFT_VIEWS=copies", "VICTORY_TEXTURE_POOL=1", "VICTORY_RIPE_BLOCKS=0", "VICTORY_TEXTURE_NO_WAIT=1",
            "VICTORY_TEXTURE_CATCHUP=0", "VICTORY_TEXTURE_STAGE_MS=16", "VICTORY_LEVELS_ON_DEMAND=0", "VICTORY_PRELUDE_UPLOADS=1",
            "VICTORY_SHOW_NEW_LATER=1", "VICTORY_POOL_SMALL=0", "VICTORY_TABLED_REREAD=1", "VICTORY_QUEUE_HOST_TEXTURES=0",
            // A frame's texture passes within 8 ms together; helpers woken at each submission's start (PR #13).
            "VICTORY_TEXSPK_PASS_MS=8", "VICTORY_PASSES_HOT=1",
            // Submissions prepared while the one before is sent, the write watch asked beside the first steps,
            // card steps' slots on the sender (v0.8.2; measured with DLSS Balanced and 60 fps on an RTX 4070 SUPER).
            "VICTORY_SUBMIT_SPLIT=1", "VICTORY_ASK_FIRST=1", "VICTORY_OFF_LINE=1", "OCEAN_ASYNC_COMPUTE=1",
            // Write faults open guarded blocks without the guards' lock (issue #8): the title's threads
            // waited 13-17 ms a frame for it; frame time 2-3 % lower (runs mem5/mem6).
            "VICTORY_FAULT_UNLOCKED=1",
            // Stores of the title's into guarded memory done beside the guard, and blocks written again and again
            // left open for 50 ms (session opt1, 2026-11-28, 34 A/B phases: waits for the guards 8.7 -> 2.5 ms a
            // frame, changes of protection 14.3 -> 8.7 ms; on in every short launch after it, no fault seen).
            "VICTORY_STORE_BESIDE=1", "VICTORY_GUARD_HOT=50",
            "VICTORY_HEAP_SYNC_FIRST=1", "VICTORY_SYNC_IN_PLACE=1", "VICTORY_SPANS_QUICK=1", "VICTORY_SYNC_FINE=1",
            "VICTORY_HEAP_SYNC_AT_SUBMIT=1", "VICTORY_HELPER_PRIORITY=1", "VICTORY_AMBIENT=0.8", "VICTORY_AMBIENT_AIR=1.5",
            "VICTORY_AMBIENT_SPECULAR=0", "VICTORY_EARLY_DEPTH=1", "VICTORY_LEAVE_OUT=02384a60fda6f2d0,731a39171b568298",
            "VICTORY_PIPELINE_BOOK=1", "VICTORY_SCOPED_BUFFER_BARRIERS=1", "VICTORY_NATIVE_SEND_SCATTER=1",
            // Title-agnostic CPU/GPU fast-paths (compiled refresh/detile, indirect prep, native tables/draws, direct uploads).
            "VICTORY_COMPILED_REFRESH=1", "VICTORY_DISJOINT_REFRESH_FRONT=1", "VICTORY_PACKED_UPLOAD_FILLS=1",
            "VICTORY_PREPARE_INDIRECT=1", "VICTORY_PREPARE_SINGLE_INDIRECT=1", "VICTORY_PIPELINE_RECORD_AHEAD=1",
            "VICTORY_PIPELINE_SPECULATIVE=1", "VICTORY_COMPILED_DETILE=1", "VICTORY_DIRECT_TEXTURE_UPLOADS=1",
            "VICTORY_FRAGMENTED_TEXTURE_READS=1", "VICTORY_NATIVE_COMPUTE_TABLES=1", "VICTORY_NATIVE_SINGLE_GRAPHICS=1",
        };

        public static readonly string[] NativePerformance = {
            "VICTORY_NATIVE_ROOT_TABLES", "VICTORY_NATIVE_COMPUTE_TABLES", "VICTORY_NATIVE_DIRECT_DRAWS",
            "VICTORY_NATIVE_INDIRECT_DRAWS", "VICTORY_NATIVE_SINGLE_GRAPHICS",
            "VICTORY_PREPARE_INDIRECT", "VICTORY_PREPARE_SINGLE_INDIRECT", "VICTORY_PIPELINE_RECORD_AHEAD",
            "VICTORY_PIPELINE_SPECULATIVE",
            "VICTORY_COMPILED_REFRESH", "VICTORY_DISJOINT_REFRESH_FRONT",
            "VICTORY_COMPILED_DETILE", "VICTORY_DIRECT_TEXTURE_UPLOADS", "VICTORY_FRAGMENTED_TEXTURE_READS",
            "VICTORY_PACKED_UPLOAD_FILLS",
        };

        // Switches that do not change a shader's translation: left out of the stamp that decides
        // whether the shaders are gone through again.
        public static readonly string[] NotOfShaders = {
            "VICTORY_DLSS", "VICTORY_DLSS_MODE", "VICTORY_FRAMEGEN", "VICTORY_STREAMLINE_DIR", "VICTORY_VRAM_BUDGET_MB",
            "VICTORY_FRAME_INTERVAL_MS", "VICTORY_RECORD", "VICTORY_LOG", "VICTORY_GAME_DIR", "VICTORY_LEVELS_ON_DEMAND", "VICTORY_RIPE_BLOCKS",
            "VICTORY_AMBIENT", "VICTORY_AMBIENT_AIR", "VICTORY_AMBIENT_SPECULAR", "VICTORY_DISPLAY", "VICTORY_LAUNCHER_KEYS", "VICTORY_CONTROLS_FILE", "VICTORY_PC_CONTROLS", "VICTORY_ACTION_KEYS_FILE", "VICTORY_TITLE_BINDINGS", "VICTORY_KEY_PROMPTS", "VICTORY_PROMPT_STYLE",
            "VICTORY_PLACED_ORDER", "VICTORY_FRAMEGEN_FRAMES", "VICTORY_DATA_DIR", "VICTORY_GAMERTAG",
            "VICTORY_CARD_AWAKE", "VICTORY_GPU_RO_SKIP",
            "VICTORY_TABLE_CONSTANT_REUSE",
            "VICTORY_NATIVE_ROOT_TABLES",
            "VICTORY_NATIVE_COMPUTE_TABLES",
            "VICTORY_NATIVE_DIRECT_DRAWS",
            "VICTORY_NATIVE_INDIRECT_DRAWS",
            "VICTORY_PREPARE_INDIRECT", "VICTORY_PIPELINE_RECORD_AHEAD",
            "VICTORY_PIPELINE_SPECULATIVE",
            "VICTORY_GEOMETRY_CAPTURE", "VICTORY_DSTORAGE_LOG",
            "VICTORY_PC_TEXTURES", "VICTORY_PC_GEOMETRY", "VICTORY_PC_PACKED_TEXTURES",
            "VICTORY_DEFER_SOFT_COMMIT", "VICTORY_DEFER_TEXTURE_BACKING", "VICTORY_DEFER_GEOMETRY_BACKING",
            "VICTORY_GEOMETRY_GPU_UPLOAD",
            "VICTORY_GEOMETRY_ASYNC_UPLOAD",
            "VICTORY_NATIVE_TEXTURE_LAZY_STAGING",
            "VICTORY_STREAM_PREPARE_NATIVE_TEXTURES",
            "VICTORY_NATIVE_SEND_SCATTER",
            "VICTORY_SCOPED_BUFFER_BARRIERS",
            "VICTORY_PREPARE_SINGLE_INDIRECT",
            "VICTORY_INDIRECT_BUFFER_HINT",
            "VICTORY_BATCH_RESOURCE_RETIRE",
            "VICTORY_RECLAIM_IDLE_BUFFERS",
            "VICTORY_STAGE_FENCE_REUSE",
            "VICTORY_WINDOWS_BAR_MB",
            "VICTORY_RECHECK_ALIASED_TEXTURES",
            "VICTORY_NATIVE_SINGLE_GRAPHICS",
            "VICTORY_DIRECT_RENDERING",
            "VICTORY_COMPILED_REFRESH",
            "VICTORY_DISJOINT_REFRESH_FRONT",
            "VICTORY_JOURNAL_BATCHES",
            "VICTORY_STALL_BENCH",
            "VICTORY_TRANSLATE_TIMING",
            "VICTORY_PIPELINE_FIRST_USE_TIMING",
            "VICTORY_COMPILED_DETILE",
            "VICTORY_ARRAY_MIP_STAGING",
            "VICTORY_DIRECT_TEXTURE_UPLOADS",
            "VICTORY_FRAGMENTED_TEXTURE_READS",
            "VICTORY_PACKED_UPLOAD_FILLS",
            "VICTORY_STREAM_UPLOADS",
            "VICTORY_STREAM_TIMING",
            "VICTORY_TEXTURE_REUSE_FULL",
            "VICTORY_PERF_OVERLAY",
            "VICTORY_RESOLUTION", "VICTORY_UPSCALER", "VICTORY_UPSCALER_SCALE", "VICTORY_FRAME_GENERATION", "VICTORY_FRAME_GENERATOR",
            "VICTORY_BVH_QUALITY", "VICTORY_RT_DIRECTIONAL_SHADOWS", "VICTORY_RT_LOCAL_SHADOWS", "VICTORY_RT_LOD_LIGHT_SHADOWS", "VICTORY_RT_DYNAMIC_SHADOWS",
            "VICTORY_TEARING", "VICTORY_FSR_FRAMEGEN", "VICTORY_LEAVE_OUT", "VICTORY_HELPER_PRIORITY", "VICTORY_FG_RECT", "VICTORY_FG_BARS_CLEAR",
            "VICTORY_OWNED",
            "VICTORY_VRS", "VICTORY_VRS_SCOPE", "VICTORY_HALF_RES_GI", "VICTORY_HEAP_COALESCE",
            "VICTORY_SEND_AS_PREPARED", "VICTORY_SEND_AS_PREPARED_PARTS", "VICTORY_DIRECT_TABLES",
            "VICTORY_RT_FAST_TRACE", "VICTORY_DLSS_PRESET", "VICTORY_ALIAS_SHARE",
            "VICTORY_OPT_RELEASE_HELD", "VICTORY_VIEW_STRIPES", "VICTORY_OPT_VIEW_MIRROR",
            "VICTORY_PREWARM_MODE",
            "VICTORY_DLSS_REACTIVE", "VICTORY_DLSS_MIP_BIAS", "VICTORY_DLSS_AUTO_EXPOSURE",
            "VICTORY_DLSS_RR", "VICTORY_RR", "VICTORY_RR_PRESET", "VICTORY_RR_GBUFFER",
            "VICTORY_FRAME_WARP", "VICTORY_REFLEX_WARP", "VICTORY_FRAME_WARP_MAX_PX",
            "VICTORY_NATIVE_DLAA",
            "VICTORY_AUDIO_MMCSS",
        };

        public static bool SeriesS(Store s)
        {
            string res = s.Get("resolution", "1080");
            return res == "720" || res == "936" || res == "1080";
        }

        public static readonly string CaptureDir = Path.Combine(Store.Dir, "captures");

        public static bool DiagThere() { return File.Exists(Path.Combine(Path.GetDirectoryName(Application.ExecutablePath), "victory-diag.exe")); }

        public static bool Diag(Store s) { return s.Get("build", "release") == "diag" && DiagThere(); }

        public static string StreamlineDir(Store s)
        {
            string dir = s.Get("streamline_dir", "");
            if (dir.Length > 0 && File.Exists(Path.Combine(dir, "sl.interposer.dll"))) return dir;
            string exeDir = Path.GetDirectoryName(Application.ExecutablePath);
            string bundled = Path.Combine(exeDir, "streamline", "bin", "x64");
            if (File.Exists(Path.Combine(bundled, "sl.interposer.dll"))) return bundled;
            string direct = Path.Combine(exeDir, "streamline");
            return File.Exists(Path.Combine(direct, "sl.interposer.dll")) ? direct : "";
        }

        // Where the layer keeps its caches unless told otherwise (victory-core's default).
        public static readonly string DefaultCacheDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "victory", "cache");

        // The cache folder chosen in the launcher, if it is still there ("": the default).
        public static string CacheDir(Store s)
        {
            string dir = s.Get("cache_dir", "");
            return dir.Length > 0 && Directory.Exists(dir) ? dir : "";
        }

        // Default folder where the runtime keeps saves and player data for the active profile.
        public static string DefaultSavesDir(Store s)
        {
            string profile = s.Get("profile", "1");
            string folder = (profile == "2" || profile == "3" || profile == "4") ? "data-profile" + profile : "data";
            return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "victory", folder);
        }

        // The custom saves folder chosen in the launcher, if it is still there ("": the default).
        public static string SavesDir(Store s)
        {
            string dir = s.Get("saves_dir", "");
            return dir.Length > 0 && Directory.Exists(dir) ? dir : "";
        }

        public static bool DlssUsable(Store s, Card card)
        {
            return StreamlineDir(s).Length > 0 && (card.Nvidia || card.Gb == 0);
        }

        public static bool ConfirmEnableDlss(IWin32Window owner)
        {
            return MessageBox.Show(owner,
                "Using DLSS can cause the game to perform slower, is not recommended, and is not actively worked on to improve.\n\nLeave DLSS Off to use the title's own upscaling instead.\n\nEnable DLSS anyway?",
                "DLSS Warning", MessageBoxButtons.YesNo, MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2) == DialogResult.Yes;
        }

        public static bool ShouldWarnEnablingDlss(Store s, Card card, string key, string newValue)
        {
            string prevDlss = s.Get("dlss", "off");
            if (key == "dlss") return prevDlss == "off" && newValue != "off";
            if (key == "framegen") return (newValue == "1" || newValue == "3" || newValue == "4") && prevDlss == "off" && DlssUsable(s, card);
            return false;
        }

        public static Dictionary<string, string> Environment_(Store s, Card card, bool nativePerformance, bool packageArguments)
        {
            Dictionary<string, string> env = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            foreach (string kv in Base) { int eq = kv.IndexOf('='); env[kv.Substring(0, eq)] = kv.Substring(eq + 1); }
            string res = s.Get("resolution", "1080");
            switch (res)
            {
                case "720": env["VICTORY_RESOLUTION"] = "1280x720"; break;
                case "936": env["VICTORY_RESOLUTION"] = "1664x936"; break;
                case "1440":
                    env["VICTORY_RESOLUTION"] = "2560x1440";
                    env["VICTORY_NATIVE_1440P"] = "1";
                    break;
                case "4k": env["VICTORY_RESOLUTION"] = "3840x2160"; break;
                default: env["VICTORY_RESOLUTION"] = "1920x1080"; break;
            }
            string dlss = s.Get("dlss", "off");
            string fg = s.Get("framegen", "0");
            if (s.Get("fg_unlocker", "0") == "1")
            {
                env["VICTORY_FG_UNLOCKER"] = "1";
                env["VICTORY_ALLOW_UNSIGNED_STREAMLINE"] = "1";
            }
            if (dlss != "off" && DlssUsable(s, card))
            {
                env["VICTORY_DLSS"] = "1";
                env["VICTORY_DLSS_MODE"] = dlss;
                env["VICTORY_STREAMLINE_DIR"] = StreamlineDir(s);
                if (fg == "1" || fg == "3" || fg == "4")
                {
                    env["VICTORY_FRAMEGEN"] = "1";
                    env["VICTORY_FRAME_GENERATOR"] = "dlss";
                    // 3x and 4x: Multi Frame Generation, RTX 50 only (the layer asks no more than the card can).
                    if (fg != "1" && card.Rtx50) env["VICTORY_FRAMEGEN_FRAMES"] = fg;
                }
                else if (fg == "0")
                {
                    env["VICTORY_FRAMEGEN"] = "0";
                }
            }
            else if (dlss == "off")
            {
                env["VICTORY_DLSS"] = "0";
                if (fg == "0") env["VICTORY_FRAMEGEN"] = "0";
            }
            else if (fg == "0")
            {
                env["VICTORY_FRAMEGEN"] = "0";
            }
            if (s.Get("perf_overlay", "0") == "1") env["VICTORY_PERF_OVERLAY"] = "1";
            string rt = s.Get("raytracing", "auto");
            if (rt == "ultra" || rt == "high" || rt == "low")
            {
                env["VICTORY_BVH_QUALITY"] = rt;
                env["VICTORY_RT_DIRECTIONAL_SHADOWS"] = rt;
                env["VICTORY_RT_LOCAL_SHADOWS"] = rt;
                env["VICTORY_RT_LOD_LIGHT_SHADOWS"] = rt == "low" ? "off" : "on";
                env["VICTORY_RT_DYNAMIC_SHADOWS"] = rt == "low" ? "off" : "on";
            }
            double limit;
            if (double.TryParse(s.Get("vram", "auto"), out limit)) env["VICTORY_VRAM_BUDGET_MB"] = ((int)(limit * 1024)).ToString();
            string textures = s.Get("textures", "auto");
            // (auto was "on demand under 11 GB" until 2026-11-28: on a 6 GB card it left the opening's textures and
            // models missing, ~19,600 waiting; off, as the layer's default, they load)
            if (textures == "ondemand") env["VICTORY_LEVELS_ON_DEMAND"] = "1";
            env["VICTORY_AMBIENT"] = s.Get("ambient", "0.8");
            env["VICTORY_DISPLAY"] = s.Get("display", "fullscreen");
            // Water without its tiled light (the two programs that leave black tiles on NVIDIA).
            if (s.Get("water", "light") == "nopatches") env["VICTORY_LEAVE_OUT"] = env["VICTORY_LEAVE_OUT"] + ",5dc3b25986622949,6f225b641c5b0708";
            // Lossless Scaling (an app the player starts): DLSS Frame Generation off (the DLSS block above sets it only
            // for 1, 3 and 4), borderless full screen, and frames shown at the next refresh, so its capture of the
            // window gets whole frames.
            // AMD FSR 3 frame generation (the layer checks AMD's signatures; without the files it stays off and says so).
            if (s.Get("framegen", "0") == "fsr")
            {
                env["VICTORY_FSR_FRAMEGEN"] = "1";
                // Generation kept inside the picture, the letterbox and binocular bars cleared (VIctory-NVIDIA 12e9a1c9).
                env["VICTORY_FG_RECT"] = "auto";
                env["VICTORY_FG_BARS_CLEAR"] = "1";
            }
            if (s.Get("framegen", "0") == "lossless")
            {
                // As in the one Lossless Scaling session that did not freeze the development PC (2026-11-30): a window
                // (the app scales it), our helper threads at normal priority, frames at the next refresh, and 2.5 GB of
                // the card left to the app when the card's memory is set to automatic.
                env["VICTORY_DISPLAY"] = "windowed";
                env["VICTORY_TEARING"] = "0";
                env["VICTORY_HELPER_PRIORITY"] = "0";
                if (!env.ContainsKey("VICTORY_VRAM_BUDGET_MB") && card.Gb > 4) env["VICTORY_VRAM_BUDGET_MB"] = ((int)((card.Gb - 2.5) * 1024)).ToString();
            }
            string promptMode = s.Get("prompts", "auto");
            if (promptMode != "keyboard" && promptMode != "xbox" && promptMode != "ps")
                promptMode = s.Get("input", "kbm") == "controller" ? "xbox" : "keyboard";
            env["VICTORY_PROMPT_STYLE"] = promptMode;
            env["VICTORY_KEY_PROMPTS"] = (promptMode == "keyboard" || promptMode == "ps") ? "1" : "0";
            env["VICTORY_LAUNCHER_KEYS"] = "1";
            if (s.Get("input", "kbm") != "controller")
            {
                if (!File.Exists(ControlSet.FilePath)) new ControlSet().Save();
                env["VICTORY_CONTROLS_FILE"] = ControlSet.FilePath;
                env["VICTORY_PC_CONTROLS"] = "1";
                ActionBindings.EnsureFile();
                env["VICTORY_ACTION_KEYS_FILE"] = ActionBindings.FilePath;
                env["VICTORY_TITLE_BINDINGS"] = "1";
            }
            if (CacheDir(s).Length > 0) env["VICTORY_CACHE_DIR"] = CacheDir(s);
            // Always run uncapped regardless of saved fps setting.
            env["VICTORY_FRAME_INTERVAL_MS"] = "0";
            // Profiles 2-4: saves and settings in a data folder of their own (issue #11).
            string profile = s.Get("profile", "1");
            string customSaves = SavesDir(s);
            if (customSaves.Length > 0) env["VICTORY_DATA_DIR"] = customSaves;
            if (profile == "2" || profile == "3" || profile == "4")
            {
                if (customSaves.Length == 0) env["VICTORY_DATA_DIR"] = DefaultSavesDir(s);
                env["VICTORY_GAMERTAG"] = "Player " + profile;
            }
            if (s.Get("log", "full") == "warn") env["VICTORY_LOG"] = "warn";
            if (Diag(s)) env["VICTORY_RECORD"] = CaptureDir;
            bool softViewsExplicit = false;
            foreach (string raw in s.Get("extra", "").Split('\n'))
            {
                string line = raw.Trim();
                int eq = line.IndexOf('=');
                if (eq <= 0 || line.StartsWith("#")) continue;
                string name = line.Substring(0, eq).Trim();
                if (!name.StartsWith("VICTORY_", StringComparison.OrdinalIgnoreCase)) name = "VICTORY_" + name;
                if (name.Equals("VICTORY_SOFT_VIEWS", StringComparison.OrdinalIgnoreCase)) softViewsExplicit = true;
                env[name.ToUpperInvariant()] = line.Substring(eq + 1).Trim();
            }
            string textureRoot, geometryRoot;
            if (nativePerformance && !softViewsExplicit && (packageArguments
                || env.TryGetValue("VICTORY_PC_TEXTURES", out textureRoot) && textureRoot.Length != 0
                || env.TryGetValue("VICTORY_PC_GEOMETRY", out geometryRoot) && geometryRoot.Length != 0))
                env["VICTORY_SOFT_VIEWS"] = "1";
            env["VICTORY_OWNED"] = "9PN4LLBR8RCH";
            return env;
        }

        // The title's executable in a folder (or one folder below it); null: none or several.
        public static string FindExecutable(string folder)
        {
            try
            {
                string found = OneExecutable(folder);
                if (found != null) return found;
                foreach (string sub in Directory.GetDirectories(folder))
                {
                    found = OneExecutable(sub);
                    if (found != null) return found;
                }
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
            return null;
        }

        static string OneExecutable(string folder)
        {
            string[] exes;
            try { exes = Directory.GetFiles(folder, "*.exe"); }
            catch (IOException) { return null; }
            catch (UnauthorizedAccessException) { return null; }
            if (exes.Length == 1) return exes[0];
            string game = null;
            int games = 0;
            foreach (string e in exes)
                if (Path.GetFileName(e).StartsWith("game", StringComparison.OrdinalIgnoreCase)) { game = e; games++; }
            return games == 1 ? game : null;
        }
    }

    // The "Recommended settings" button: looks at the graphics card (model, memory), the monitor (pixels, refresh
    // rate), the RAM, the processor's threads and Windows' GPU scheduling, and picks the lists' values for the
    // highest frame rate that keeps the picture. Measured on one PC only (RTX 4070 SUPER 12 GB, 1440p, 32 GB,
    // 16 threads): what is chosen for other hardware follows the rules below, not tests, and the window says so.
    static class Recommended
    {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct DevMode
        {
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string DeviceName;
            public short SpecVersion, DriverVersion, Size, DriverExtra;
            public int Fields, PositionX, PositionY, DisplayOrientation, DisplayFixedOutput;
            public short Color, Duplex, YResolution, TTOption, Collate;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string FormName;
            public short LogPixels;
            public int BitsPerPel, PelsWidth, PelsHeight, DisplayFlags, DisplayFrequency;
            public int ICMMethod, ICMIntent, MediaType, DitherType, Reserved1, Reserved2, PanningWidth, PanningHeight;
        }

        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplaySettingsW(string device, int mode, ref DevMode dm);

        // The primary monitor's mode in real pixels (whatever Windows' scaling is) and its refresh rate; zeros: not known.
        public static void Monitor(out int width, out int height, out int hz)
        {
            width = height = hz = 0;
            try
            {
                DevMode dm = new DevMode();
                dm.Size = (short)Marshal.SizeOf(typeof(DevMode));
                if (EnumDisplaySettingsW(null, -1, ref dm)) { width = dm.PelsWidth; height = dm.PelsHeight; hz = dm.DisplayFrequency; }
            }
            catch (Exception) { }
        }

        // 20, 30, 40, 50 for a GeForce RTX card of that series; 0: another card.
        static int RtxSeries(Card card)
        {
            if (!card.Nvidia) return 0;
            System.Text.RegularExpressions.Match m = System.Text.RegularExpressions.Regex.Match(card.Name, @"RTX\s*(\d\d)\d\d");
            return m.Success ? int.Parse(m.Groups[1].Value) : 0;
        }

        // Windows' hardware-accelerated GPU scheduling, which DLSS Frame Generation needs: 1 on, 0 off, -1 not known.
        static int GpuScheduling()
        {
            try
            {
                using (RegistryKey k = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Control\GraphicsDrivers"))
                {
                    object v = k == null ? null : k.GetValue("HwSchMode");
                    if (v == null) return -1;
                    return Convert.ToInt32(v) == 2 ? 1 : 0;
                }
            }
            catch (Exception) { return -1; }
        }

        // What was found, the values to set (list key, value) in the lists' order, and what the user should know.
        public static List<KeyValuePair<string, string>> For(Store store, Card card, out string found, List<string> notes)
        {
            int width, height, hz;
            Monitor(out width, out height, out hz);
            double ram = MemoryCheck.RamGb();
            int threads = Environment.ProcessorCount;
            found = string.Format("Graphics card: {0}\nMonitor: {1}\nRAM: {2}\nProcessor: {3} threads",
                card.Gb > 0 ? string.Format("{0}, {1:0.#} GB", card.Name, card.Gb) : "not found",
                width > 0 ? string.Format("{0} x {1}{2}", width, height, hz > 1 ? ", " + hz + " Hz" : "") : "not found",
                // (Windows reports a little less than is installed: 31.2 of 32 GB.)
                ram > 0 ? string.Format("{0:0} GB", Math.Ceiling(ram)) : "not found",
                threads);
            List<KeyValuePair<string, string>> picks = new List<KeyValuePair<string, string>>();
            // The console profile and the output: by the card's memory, then by the monitor.
            string res = store.Get("resolution", "1080");
            if (card.Gb <= 0) notes.Add("No graphics card was found: the resolution is left as it is.");
            else if (card.Gb < 10)
            {
                res = "1080";
                notes.Add(string.Format("{0:0} GB of card memory: the Series S profile (1080p inside), the lightest on memory. Close other programs that use the graphics card.", card.Gb));
            }
            else if (card.Gb >= 15.5 && height >= 2160)
            {
                res = "4k";
                notes.Add("4K monitor and 16 GB or more of card memory: 4K output. Not tested on the development PC, which has a 1440p monitor.");
            }
            else
            {
                res = "1440";
                if (height > 0 && height < 1440) notes.Add(string.Format("The monitor is {0} x {1}: the 1440p picture is scaled to it.", width, height));
                else if (height >= 2160) notes.Add("4K monitor, but under 16 GB of card memory: 1440p, scaled to the monitor.");
            }
            picks.Add(new KeyValuePair<string, string>("resolution", res));
            // DLSS is left off by default: using it can cause the game to perform slower and is not actively improved.
            bool usable = Settings.DlssUsable(store, card);
            int series = RtxSeries(card);
            bool generate = false;
            picks.Add(new KeyValuePair<string, string>("dlss", "off"));
            if (usable)
            {
                notes.Add("DLSS is left off: using DLSS can cause the game to perform slower, is not recommended, and is not actively worked on to improve.");
                // Frame Generation: left off. On the tested PC (2026-11-29) it held the title at 14 fps (the present
                // call blocked about 67 ms a frame), cost 1.4 GB of card memory and smeared the interface when
                // the picture without it was missing.
                if (series >= 40)
                    notes.Add("Frame Generation is left off: on the tested PC it dropped the game to 14 fps and smeared the interface. It can still be turned on by hand.");
                picks.Add(new KeyValuePair<string, string>("framegen", generate ? "1" : "0"));
            }
            else if (card.Nvidia && series >= 20 && Settings.StreamlineDir(store).Length == 0)
                notes.Add("DLSS is not set up: choose the Streamline folder above, then press this button again.");
            notes.Add("Frame rate is uncapped.");
            picks.Add(new KeyValuePair<string, string>("vram", "auto"));
            picks.Add(new KeyValuePair<string, string>("textures", "auto"));
            picks.Add(new KeyValuePair<string, string>("ambient", "0.8"));
            // v0.8.2 fixed the water's dark blocks: its lighting is on again for everyone.
            picks.Add(new KeyValuePair<string, string>("water", "light"));
            if (card.Amd) notes.Add("AMD card: no DLSS; the game's own FidelityFX upscaling is used. AMD FSR 3 frame generation can be turned on by hand (smoother, some artefacts in rain and on edges).");
            if (generate) notes.Add("Frame rate 30 with Frame Generation: 60 frames a second are shown.");
            if (ram > 0 && ram < 30) notes.Add(string.Format("{0:0} GB of RAM: the tested PC has 32 GB, and the game uses about 48 GB of memory in all. The page file must cover the rest (Play warns when it cannot).", ram));
            if (threads < 12) notes.Add(string.Format("{0} processor threads (tested: 16): the processor is the limit in busy scenes, expect under 30 fps there.", threads));
            return picks;
        }

        // Shows what was found and what would change, and sets it if the user agrees. Whether anything was set.
        // `quiet`: nothing is shown when the settings are the recommended ones already (the first start's look).
        public static bool Ask(IWin32Window owner, Store store, Card card, bool quiet)
        {
            string found;
            List<string> notes = new List<string>();
            List<KeyValuePair<string, string>> picks = For(store, card, out found, notes);
            Opt[] options = Settings.Options(card);
            StringBuilder text = new StringBuilder();
            text.Append("Found on this PC\n").Append(found).Append("\n\nRecommended\n");
            int changes = 0;
            foreach (KeyValuePair<string, string> pick in picks)
            {
                Opt o = Array.Find(options, delegate(Opt x) { return x.Key == pick.Key; });
                if (o == null) continue;
                int to = Array.IndexOf(o.Values, pick.Value), from = Array.IndexOf(o.Values, store.Get(o.Key, o.Otherwise));
                if (to < 0) continue;
                text.Append(o.Label).Append(": ").Append(o.Names[to]);
                if (from != to) { changes++; text.Append("   (now: ").Append(from < 0 ? "?" : o.Names[from]).Append(")"); }
                text.Append("\n");
            }
            if (notes.Count > 0)
            {
                text.Append("\nNotes\n");
                foreach (string note in notes) text.Append("- ").Append(note).Append("\n");
            }
            text.Append("\nMeasured on one PC (RTX 4070 SUPER 12 GB, 1440p). For other hardware these are rules, not test results.");
            if (changes == 0)
            {
                if (quiet) return false;
                MessageBox.Show(owner, text + "\n\nThe settings are these already.", "Recommended settings", MessageBoxButtons.OK, MessageBoxIcon.Information);
                return false;
            }
            if (MessageBox.Show(owner, text + string.Format("\n\nSet {0}?", changes == 1 ? "this 1 setting" : "these " + changes + " settings"),
                    "Recommended settings", MessageBoxButtons.YesNo, MessageBoxIcon.Question) != DialogResult.Yes)
                return false;
            foreach (KeyValuePair<string, string> pick in picks) store.Set(pick.Key, pick.Value);
            store.Save();
            return true;
        }
    }

    static class Brand
    {
        public const string Name = "Ocean Drive";
        public const string Title = Name + " by SpaYco";
        public static readonly Icon AppIcon = Icon.ExtractAssociatedIcon(Assembly.GetExecutingAssembly().Location);
        public static readonly Font Wordmark = Scaling.Font("Bahnschrift", 27f, FontStyle.Bold);
    }

    // Display scaling (issue #38). The forms are laid out by hand in pixels of a 96-DPI screen, while their
    // fonts, given in points, grow with the display's scaling; at 150 % the text no longer fitted its places.
    // Each form's finished layout is scaled once by the display's DPI before it is shown (WinForms' own
    // automatic scaling is off, so nothing is scaled twice). OCEANDRIVE_TEST_DPI=<dpi> lays the windows out as
    // at that DPI on any screen (fonts made bigger to match), to check them without changing Windows.
    static class Scaling
    {
        static readonly float screen = ScreenDpi();
        public static readonly float Dpi = TestDpi() > 0 ? TestDpi() : screen;

        static float ScreenDpi()
        {
            try { using (Graphics g = Graphics.FromHwnd(IntPtr.Zero)) return g.DpiX > 0 ? g.DpiX : 96f; }
            catch (Exception) { return 96f; }
        }

        static float TestDpi()
        {
            float v;
            string t = Environment.GetEnvironmentVariable("OCEANDRIVE_TEST_DPI");
            return t != null && float.TryParse(t, NumberStyles.Float, CultureInfo.InvariantCulture, out v) && v >= 72f && v <= 480f ? v : 0f;
        }

        // A font of `points` as it looks at Dpi (the screen's own unless testing).
        public static Font Font(string name, float points)
        {
            return new Font(name, points * Dpi / screen);
        }

        public static Font Font(string name, float points, FontStyle style)
        {
            return new Font(name, points * Dpi / screen, style);
        }

        public static void Fit(Form f)
        {
            float k = Dpi / 96f;
            if (Math.Abs(k - 1f) < 0.01f) return;
            Point at = f.Location;
            Size before = f.ClientSize;
            f.Scale(new SizeF(k, k));
            f.Location = at;
            // Windows keeps a window within the screen: what does not fit is reached by scrolling.
            Size full = new Size((int)Math.Round(before.Width * k), (int)Math.Round(before.Height * k));
            Rectangle work = Screen.FromPoint(at).WorkingArea;
            int chromeW = f.Width - f.ClientSize.Width, chromeH = f.Height - f.ClientSize.Height;
            if (full.Width + chromeW > work.Width || full.Height + chromeH > work.Height)
            {
                f.Size = new Size(Math.Min(full.Width + chromeW, work.Width), Math.Min(full.Height + chromeH, work.Height));
                f.AutoScroll = true;
                f.AutoScrollMinSize = full;
            }
        }
    }

    class ScaledForm : Form
    {
        bool fitted;

        public ScaledForm()
        {
            DoubleBuffered = true;
        }

        protected override CreateParams CreateParams
        {
            get
            {
                CreateParams cp = base.CreateParams;
                if (!(this is IntroSplashForm)) cp.ExStyle |= 0x02000000; // WS_EX_COMPOSITED
                return cp;
            }
        }

        [StructLayout(LayoutKind.Sequential)]
        struct POINT
        {
            public int X;
            public int Y;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct MINMAXINFO
        {
            public POINT ptReserved;
            public POINT ptMaxSize;
            public POINT ptMaxPosition;
            public POINT ptMinTrackSize;
            public POINT ptMaxTrackSize;
        }

        protected override void WndProc(ref Message m)
        {
            const int WmGetMinMaxInfo = 0x0024;
            if (m.Msg == WmGetMinMaxInfo && FormBorderStyle == FormBorderStyle.None && IsHandleCreated)
            {
                Screen screen = Screen.FromHandle(Handle);
                Rectangle work = screen.WorkingArea;
                Rectangle bounds = screen.Bounds;
                MINMAXINFO info = (MINMAXINFO)Marshal.PtrToStructure(m.LParam, typeof(MINMAXINFO));
                info.ptMaxPosition.X = Math.Abs(work.Left - bounds.Left);
                info.ptMaxPosition.Y = Math.Abs(work.Top - bounds.Top);
                info.ptMaxSize.X = work.Width;
                info.ptMaxSize.Y = work.Height;
                Marshal.StructureToPtr(info, m.LParam, true);
                m.Result = IntPtr.Zero;
                return;
            }
            base.WndProc(ref m);
        }

        protected override void OnLoad(EventArgs e)
        {
            if (!fitted) { fitted = true; Scaling.Fit(this); }
            base.OnLoad(e);
        }

        protected override void OnVisibleChanged(EventArgs e)
        {
            base.OnVisibleChanged(e);
            if (Visible && IsHandleCreated && !(this is IntroSplashForm))
            {
                WindowChrome.ForceFullRepaint(this);
                try
                {
                    BeginInvoke(new Action(delegate
                    {
                        if (!IsDisposed && Visible) WindowChrome.ForceFullRepaint(this);
                    }));
                }
                catch (InvalidOperationException) { }
            }
        }
    }

    static class Theme
    {
        public static readonly Color Back = Color.FromArgb(11, 11, 18);
        public static readonly Color Surface = Color.FromArgb(18, 18, 28);
        public static readonly Color Panel = Color.FromArgb(26, 25, 39);
        public static readonly Color SurfaceAlt = Color.FromArgb(35, 33, 52);
        public static readonly Color Border = Color.FromArgb(54, 49, 76);
        public static readonly Color BorderBright = Color.FromArgb(92, 74, 118);
        public static readonly Color Text = Color.FromArgb(245, 243, 250);
        public static readonly Color Dim = Color.FromArgb(196, 192, 212);
        public static readonly Color Muted = Color.FromArgb(148, 144, 168);
        public static readonly Color Accent = Color.FromArgb(255, 72, 138);
        public static readonly Color AccentSoft = Color.FromArgb(62, 24, 46);
        public static readonly Color Cyan = Color.FromArgb(0, 218, 214);
        public static readonly Color CyanSoft = Color.FromArgb(16, 52, 62);
        public static readonly Color Good = Color.FromArgb(62, 214, 142);
        public static readonly Color Gold = Color.FromArgb(255, 194, 76);
        public static readonly Font Body = Scaling.Font("Segoe UI Semibold", 10f);
        public static readonly Font Small = Scaling.Font("Segoe UI Semibold", 9f);
        public static readonly Font Head = Scaling.Font("Bahnschrift SemiBold", 19f, FontStyle.Bold);
        public static readonly Font CardTitle = Scaling.Font("Segoe UI Semibold", 12f, FontStyle.Bold);
        public static readonly Font Kicker = Scaling.Font("Segoe UI", 8.5f, FontStyle.Bold);

        public static void StyleWindow(Form form)
        {
            form.Icon = Brand.AppIcon;
            form.HandleCreated += delegate
            {
                if (SystemInformation.HighContrast) return;
                int dark = 1;
                const int ImmersiveDarkMode = 20;
                const int WindowCornerPreference = 33;
                const int CornerRound = 2;
                Native.DwmSetWindowAttribute(form.Handle, ImmersiveDarkMode, ref dark, sizeof(int));
                int corner = CornerRound;
                try { Native.DwmSetWindowAttribute(form.Handle, WindowCornerPreference, ref corner, sizeof(int)); }
                catch (Exception) { }
            };
        }

        public static Button Button(string text, bool accent)
        {
            Button b = new Button();
            b.Text = text;
            b.UseMnemonic = false;
            b.FlatStyle = FlatStyle.Flat;
            b.FlatAppearance.BorderColor = accent ? Accent : Border;
            b.BackColor = accent ? Accent : Panel;
            b.ForeColor = accent ? Back : Text;
            b.FlatAppearance.MouseOverBackColor = accent ? Color.FromArgb(255, 110, 162) : SurfaceAlt;
            b.FlatAppearance.MouseDownBackColor = accent ? Color.FromArgb(228, 52, 118) : Border;
            b.Font = accent ? Scaling.Font("Segoe UI", 10.5f, FontStyle.Bold) : Body;
            b.Cursor = Cursors.Hand;
            b.Height = 34;
            b.EnabledChanged += delegate
            {
                b.BackColor = b.Enabled && accent ? Accent : Panel;
                b.ForeColor = !b.Enabled ? Muted : accent ? Back : Text;
                b.FlatAppearance.BorderColor = b.Enabled && accent ? Accent : Border;
            };
            b.Paint += delegate(object sender, PaintEventArgs e)
            {
                if (b.Enabled) return;
                Color background = SystemInformation.HighContrast ? SystemColors.Control : Panel;
                Color foreground = SystemInformation.HighContrast ? SystemColors.GrayText : Muted;
                using (SolidBrush fill = new SolidBrush(background)) e.Graphics.FillRectangle(fill, b.ClientRectangle);
                ControlPaint.DrawBorder(e.Graphics, b.ClientRectangle, Border, ButtonBorderStyle.Solid);
                TextRenderer.DrawText(e.Graphics, b.Text, b.Font, b.ClientRectangle, foreground,
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
            };
            return b;
        }

        public static void DrawOption(object sender, DrawItemEventArgs e)
        {
            ComboBox box = (ComboBox)sender;
            bool selected = (e.State & DrawItemState.Selected) != 0 && (e.State & DrawItemState.ComboBoxEdit) == 0;
            Color background = selected ? Accent : Panel;
            Color foreground = !box.Enabled ? Dim : selected ? Back : Text;
            if (SystemInformation.HighContrast)
            {
                background = selected ? SystemColors.Highlight : SystemColors.Window;
                foreground = !box.Enabled ? SystemColors.GrayText : selected ? SystemColors.HighlightText : SystemColors.WindowText;
            }
            using (SolidBrush fill = new SolidBrush(background)) e.Graphics.FillRectangle(fill, e.Bounds);
            if (e.Index >= 0)
            {
                Rectangle text = Rectangle.Inflate(e.Bounds, -3, 0);
                TextRenderer.DrawText(e.Graphics, box.GetItemText(box.Items[e.Index]), box.Font, text, foreground,
                    TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            }
            e.DrawFocusRectangle();
        }

        public static Label Label(string text, Font font, Color color)
        {
            Label l = new Label();
            l.Text = text; l.UseMnemonic = false; l.Font = font; l.ForeColor = color; l.BackColor = Color.Transparent; l.AutoSize = true;
            return l;
        }
    }

    // The rows of options: a label, a list, and (in the F1 menu) when a change takes effect.
    class OptionsPanel : Panel
    {
        readonly Store store;
        readonly Card card;
        readonly Opt[] options;
        readonly Dictionary<string, ComboBox> boxes = new Dictionary<string, ComboBox>();
        readonly Dictionary<string, string> atStart = new Dictionary<string, string>();
        bool filling;
        public Label Hint;
        public event Action<Opt> Changed;

        public OptionsPanel(Store store, Card card, bool menu, int width)
        {
            this.store = store; this.card = card;
            options = Settings.Options(card);
            BackColor = Theme.Back;
            Width = width;
            int y = 0, labelWidth = 130, tagWidth = menu ? 96 : 0;
            foreach (Opt o in options)
            {
                Label l = Theme.Label(o.Label, Theme.Body, Theme.Text);
                l.Location = new Point(0, y + 5);
                Controls.Add(l);
                ComboBox c = new ComboBox();
                c.DropDownStyle = ComboBoxStyle.DropDownList;
                c.FlatStyle = FlatStyle.Flat;
                c.BackColor = Theme.Panel; c.ForeColor = Theme.Text; c.Font = Theme.Body;
                c.DrawMode = DrawMode.OwnerDrawFixed;
                c.DrawItem += Theme.DrawOption;
                c.HandleCreated += delegate
                {
                    if (!SystemInformation.HighContrast) Native.SetWindowTheme(c.Handle, "DarkMode_Explorer", null);
                };
                c.Location = new Point(labelWidth, y);
                c.Width = width - labelWidth - tagWidth - (menu ? 10 : 0);
                c.Items.AddRange(o.Names);
                c.Tag = o;
                c.SelectedIndexChanged += OnPick;
                c.Enter += delegate(object sender, EventArgs e) { ShowHint((Opt)((ComboBox)sender).Tag); };
                Controls.Add(c);
                boxes[o.Key] = c;
                if (menu)
                {
                    Label tag = Theme.Label(o.Live ? "at once" : "after restart", Theme.Small, o.Live ? Theme.Good : Theme.Accent);
                    tag.Location = new Point(width - tagWidth, y + 6);
                    Controls.Add(tag);
                }
                y += 32;
            }
            Hint = new Label();
            Hint.Font = Theme.Small; Hint.ForeColor = Theme.Dim; Hint.BackColor = Theme.Back;
            Hint.Location = new Point(0, y + 4);
            Hint.Size = new Size(width, 64);
            Controls.Add(Hint);
            Height = y + 72;
            Fill();
            foreach (Opt o in options) atStart[o.Key] = store.Get(o.Key, o.Otherwise);
        }

        // Selections from the store; lists that cannot apply are greyed.
        public void Fill()
        {
            filling = true;
            foreach (Opt o in options)
            {
                ComboBox c = boxes[o.Key];
                int at = Array.IndexOf(o.Values, store.Get(o.Key, o.Otherwise));
                c.SelectedIndex = at < 0 ? Array.IndexOf(o.Values, o.Otherwise) : at;
            }
            bool dlss = Settings.DlssUsable(store, card);
            boxes["dlss"].Enabled = dlss;
            // (Lossless Scaling needs no DLSS: the choice stays open on every card.)
            boxes["framegen"].Enabled = true;
            boxes["build"].Enabled = Settings.DiagThere();
            filling = false;
        }

        // The options changed since this panel was made that need a restart.
        public int WaitingForRestart()
        {
            int n = 0;
            foreach (Opt o in options)
                if (!o.Live && atStart[o.Key] != store.Get(o.Key, o.Otherwise)) n++;
            return n;
        }

        void ShowHint(Opt o)
        {
            string more = "";
            if (o.Key == "dlss" && !Settings.DlssUsable(store, card) || o.Key == "framegen" && !Settings.DlssUsable(store, card) && store.Get("framegen", "0") != "lossless" && store.Get("framegen", "0") != "fsr")
                more = Settings.SeriesS(store) ? " (Not with the Series S profile.)"
                    : !card.Nvidia && card.Gb > 0 ? " (No NVIDIA card found.)" : " (Set the Streamline folder in the launcher window first.)";
            Hint.Text = o.Hint + more;
        }

        void OnPick(object sender, EventArgs e)
        {
            if (filling) return;
            ComboBox c = (ComboBox)sender;
            Opt o = (Opt)c.Tag;
            if (c.SelectedIndex < 0) return;
            string nextValue = o.Values[c.SelectedIndex];
            if (Settings.ShouldWarnEnablingDlss(store, card, o.Key, nextValue) && !Settings.ConfirmEnableDlss(c.FindForm()))
            {
                Fill();
                ShowHint(o);
                return;
            }
            store.Set(o.Key, nextValue);
            // Frame generation of AMD's or Lossless Scaling's with DLSS Quality froze the development PC; with Balanced not.
            // Turning DLSS Frame Generation on when DLSS was off switches DLSS to Balanced so framegen can run.
            string fgNow = store.Get("framegen", "0"), dlssNow = store.Get("dlss", "off");
            if (o.Key == "framegen" && (fgNow == "1" || fgNow == "3" || fgNow == "4") && dlssNow == "off" && Settings.DlssUsable(store, card)) store.Set("dlss", "balanced");
            if (o.Key == "framegen" && (fgNow == "fsr" || fgNow == "lossless") && (dlssNow == "quality" || dlssNow == "dlaa")) store.Set("dlss", "balanced");
            store.Save();
            Fill();
            ShowHint(o);
            if (Changed != null) Changed(o);
        }
    }

    class LoadingForm : ScaledForm
    {
        readonly Label stage, detail, percentLabel;
        readonly NeonProgressBar bar;
        readonly Button skip;
        public event Action Cancelled, Skipped;

        public LoadingForm()
        {
            SuspendLayout();
            Text = Brand.Title;
            Theme.StyleWindow(this);
            FormBorderStyle = FormBorderStyle.None;
            MaximizeBox = false; MinimizeBox = true; ControlBox = false;
            StartPosition = FormStartPosition.CenterScreen;
            BackColor = Theme.Panel;
            AutoScaleMode = AutoScaleMode.None;
            ClientSize = new Size(612, 264);
            WindowChrome.PaintFrameBorder(this, Theme.BorderBright);

            PictureBox mark = new PictureBox
            {
                Image = Brand.AppIcon.ToBitmap(),
                SizeMode = PictureBoxSizeMode.Zoom,
                Location = new Point(22, 18),
                Size = new Size(34, 34),
                BackColor = Theme.Panel
            };
            Controls.Add(mark);

            Label kicker = Theme.Label("PREPARING LAUNCH", Theme.Kicker, Theme.Cyan);
            kicker.Location = new Point(66, 17);
            Controls.Add(kicker);

            Label head = Theme.Label("OCEAN DRIVE", Scaling.Font("Bahnschrift SemiBold", 15f, FontStyle.Bold), Theme.Text);
            head.Location = new Point(66, 33);
            Controls.Add(head);

            WindowCaptionButton closeBtn = new WindowCaptionButton(WindowCaptionKind.Close)
            {
                Location = new Point(ClientSize.Width - 14 - 34, 14)
            };
            closeBtn.Click += delegate { if (Cancelled != null) Cancelled(); };
            Controls.Add(closeBtn);

            WindowCaptionButton minBtn = new WindowCaptionButton(WindowCaptionKind.Minimize)
            {
                Location = new Point(closeBtn.Left - 6 - 34, 14)
            };
            minBtn.Click += delegate { WindowState = FormWindowState.Minimized; };
            Controls.Add(minBtn);

            percentLabel = new Label
            {
                Location = new Point(332, 14),
                Size = new Size(184, 30),
                Font = Scaling.Font("Bahnschrift SemiBold", 13.5f, FontStyle.Bold),
                ForeColor = Theme.Cyan,
                BackColor = Theme.Panel,
                TextAlign = ContentAlignment.MiddleRight,
                Text = "WORKING..."
            };
            Controls.Add(percentLabel);
            WindowChrome.EnableDrag(this, false, this, mark, kicker, head, percentLabel);

            Panel rule = new Panel { BackColor = Theme.Border, Location = new Point(22, 66), Size = new Size(568, 1) };
            Controls.Add(rule);

            stage = new Label
            {
                Location = new Point(22, 80),
                Size = new Size(568, 26),
                Font = Scaling.Font("Segoe UI Semibold", 11.5f, FontStyle.Bold),
                ForeColor = Theme.Text,
                BackColor = Theme.Panel,
                AutoEllipsis = true
            };
            Controls.Add(stage);

            bar = new NeonProgressBar
            {
                Location = new Point(22, 114),
                Size = new Size(568, 24)
            };
            Controls.Add(bar);

            detail = new Label
            {
                Font = Theme.Body,
                ForeColor = Theme.Dim,
                BackColor = Theme.Panel,
                Location = new Point(22, 148),
                Size = new Size(568, 52),
                AutoEllipsis = true
            };
            Controls.Add(detail);

            skip = Theme.Button("Skip: compile while playing", false);
            skip.Location = new Point(22, 212);
            skip.Size = new Size(224, 34);
            skip.Visible = false;
            skip.Click += delegate { skip.Enabled = false; if (Skipped != null) Skipped(); };
            Controls.Add(skip);

            Button cancel = Theme.Button("Cancel", false);
            cancel.Location = new Point(486, 212);
            cancel.Size = new Size(104, 34);
            cancel.Click += delegate { if (Cancelled != null) Cancelled(); };
            Controls.Add(cancel);

            ResumeLayout(true);
            UiMotion.AttachEntrance(this, 120, 8);
            FormClosing += delegate { bar.StopAnimation(); };
        }

        // done < 0 or total <= 0: no known end (the bar runs to and fro).
        // The pipelines can be left to the run (it compiles what is missing while playing).
        public void CanSkip(bool can) { skip.Visible = can; skip.Enabled = can; }

        public void Show_(string stageText, string detailText, int done, int total)
        {
            stage.Text = stageText;
            detail.Text = detailText;
            bar.SetProgress(done, total);
            if (total > 0 && done >= 0)
            {
                int pct = (int)Math.Min(100, (long)done * 100 / total);
                percentLabel.Text = pct + "%  (" + Math.Min(done, total) + "/" + total + ")";
                percentLabel.ForeColor = pct >= 100 ? Theme.Good : Theme.Cyan;
            }
            else
            {
                percentLabel.Text = "PREPARING";
                percentLabel.ForeColor = Theme.Accent;
            }
        }
    }

    // The settings while playing (F1).
    // The Ocean Drive controls use a separate file to keep bindings independent of launcher settings. The game reads it
    // (VICTORY_CONTROLS_FILE) when it starts and again within half a second of every change.
    // Lines "<function> <key> <key>" (virtual keys in hex, 0 for none), "mouse 0|1",
    // "sensitivity <x>", "invert_y 0|1", "deadzone <x>". A gamepad works beside them.
    class ControlSet
    {
        public static readonly string FilePath = Path.Combine(Store.Dir, "ocean-drive-controls.txt");
        public static readonly string[] Names = {
            "menu", "view", "a", "b", "x", "y", "up", "down", "left", "right", "lb", "rb",
            "ls", "rs", "lt", "rt", "move_up", "move_down", "move_left", "move_right",
            "look_up", "look_down", "look_left", "look_right",
        };
        public static readonly string[] Labels = {
            "Pause (Menu)", "Map (View)", "Jump / handbrake (A)", "Crouch (B)", "Melee (X)", "Interact / vehicle (Y)", "D-pad up", "D-pad down", "D-pad left", "D-pad right",
            "Weapon wheel (LB)", "Cover (RB)", "Sprint (LS)", "Look behind (RS)",
            "Aim / brake (LT)", "Shoot / accelerate (RT)", "Forward / accelerate", "Back / reverse", "Move / steer left", "Move / steer right",
            "Look up", "Look down", "Look left", "Look right",
        };
        // The same as the runtime launcher preset (gameinput.rs, launcher_defaults).
        static readonly int[] Defaults = {
            0x1B, 0, 0x4D, 0, 0x0D, 0x20, 0x11, 0x08, 0x58, 0, 0x46, 0, 0x26, 0, 0x28, 0, 0x25, 0, 0x27, 0,
            0x04, 0x09, 0x51, 0, 0x10, 0x05, 0x48, 0, 0x5A, 0x02, 0x43, 0x01,
            0x57, 0, 0x53, 0, 0x41, 0, 0x44, 0, 0x49, 0, 0x4B, 0, 0x4A, 0, 0x4C, 0,
        };
        public readonly int[] Keys = new int[48];
        public bool Mouse = true;
        public double Sensitivity = 2.5;
        public bool InvertY;
        public double Deadzone = 0.2;

        public ControlSet() { Reset(); }

        public void Reset()
        {
            Array.Copy(Defaults, Keys, Keys.Length);
            Mouse = true; Sensitivity = 2.5; InvertY = false; Deadzone = 0.2;
        }

        public static ControlSet Load()
        {
            ControlSet c = new ControlSet();
            if (!File.Exists(FilePath)) return c;
            try
            {
                foreach (string line in File.ReadAllLines(FilePath))
                {
                    string[] w = line.Split(new char[] { ' ', '\t' }, StringSplitOptions.RemoveEmptyEntries);
                    if (w.Length < 2) continue;
                    double v;
                    if (w[0] == "mouse") c.Mouse = w[1] != "0";
                    else if (w[0] == "invert_y") c.InvertY = w[1] == "1";
                    else if (w[0] == "sensitivity" && double.TryParse(w[1], NumberStyles.Float, CultureInfo.InvariantCulture, out v) && !double.IsNaN(v) && !double.IsInfinity(v)) c.Sensitivity = Math.Max(0.1, Math.Min(20.0, v));
                    else if (w[0] == "deadzone" && double.TryParse(w[1], NumberStyles.Float, CultureInfo.InvariantCulture, out v)) c.Deadzone = v;
                    else
                    {
                        int i = Array.IndexOf(Names, w[0]);
                        if (i < 0) continue;
                        for (int k = 0; k < 2; k++)
                        {
                            int key = 0;
                            if (k + 1 < w.Length) int.TryParse(w[k + 1], NumberStyles.HexNumber, CultureInfo.InvariantCulture, out key);
                            c.Keys[2 * i + k] = key & 0xFF;
                        }
                    }
                }
            }
            catch (IOException) { }
            return c;
        }

        public void Save()
        {
            StringBuilder b = new StringBuilder();
            for (int i = 0; i < Names.Length; i++)
                b.AppendFormat(CultureInfo.InvariantCulture, "{0} {1:X2} {2:X2}\n", Names[i], Keys[2 * i], Keys[2 * i + 1]);
            b.AppendFormat(CultureInfo.InvariantCulture, "mouse {0}\nsensitivity {1:0.##}\ninvert_y {2}\ndeadzone {3:0.##}\n",
                Mouse ? 1 : 0, Sensitivity, InvertY ? 1 : 0, Deadzone);
            try { Directory.CreateDirectory(Store.Dir); File.WriteAllText(FilePath, b.ToString()); }
            catch (IOException) { }
        }

        public static string KeyName(int vk)
        {
            switch (vk)
            {
                case 0: return "-";
                case 0x01: return "Mouse left";
                case 0x02: return "Mouse right";
                case 0x04: return "Mouse middle";
                case 0x05: return "Mouse 4 (Back)";
                case 0x06: return "Mouse 5 (Forward)";
                case 0x08: return "Backspace";
                case 0x09: return "Tab";
                case 0x0D: return "Enter";
                case 0x10: return "Shift";
                case 0x11: return "Ctrl";
                case 0x12: return "Alt";
                case 0x14: return "Caps Lock";
                case 0x1B: return "Esc";
                case 0x20: return "Space";
                case 0x21: return "Page Up";
                case 0x22: return "Page Down";
                case 0x23: return "End";
                case 0x24: return "Home";
                case 0x25: return "Left";
                case 0x26: return "Up";
                case 0x27: return "Right";
                case 0x28: return "Down";
                case 0x2D: return "Insert";
                case 0x2E: return "Delete";
            }
            if ((vk >= 0x30 && vk <= 0x39) || (vk >= 0x41 && vk <= 0x5A)) return ((char)vk).ToString();
            if (vk >= 0x60 && vk <= 0x69) return "Num " + (vk - 0x60);
            if (vk >= 0x70 && vk <= 0x87) return "F" + (vk - 0x6F);
            return ((Keys)vk).ToString();
        }
    }

    class ActionBindings
    {
        public static readonly string FilePath = Path.Combine(Store.Dir, "ocean-drive-action-bindings.txt");
        public static readonly string[] Groups = { "On foot", "Driving", "Flying", "Menus" };

        internal class Binding
        {
            public readonly string Id, Label, Actions, Prompt;
            public readonly int Group, Primary, Secondary;

            public Binding(int group, string id, string label, int primary, int secondary, string actions, string prompt = "")
            {
                Id = id; Label = label; Group = group; Primary = primary; Secondary = secondary; Actions = actions; Prompt = prompt;
            }
        }

        // Vehicle and flight actions precede general actions when the game has both enabled.
        static readonly Binding[] Presets = {
            new Binding(2, "pitch_up", "Pitch nose up", 0x62, 0, "INPUT_VEH_FLY_PITCH_UP_ONLY,INPUT_VEH_PLANE_PITCH_UP_ONLY,INPUT_VEH_FLY_PITCH_UD+,INPUT_VEH_PLANE_PITCH_UD+"),
            new Binding(2, "pitch_down", "Pitch nose down", 0x68, 0, "INPUT_VEH_FLY_PITCH_DOWN_ONLY,INPUT_VEH_PLANE_PITCH_DOWN_ONLY,INPUT_VEH_FLY_PITCH_UD-,INPUT_VEH_PLANE_PITCH_UD-"),
            new Binding(2, "roll_left", "Roll left", 0x41, 0, "INPUT_VEH_FLY_ROLL_LEFT_ONLY,INPUT_VEH_PLANE_ROLL_LEFT_ONLY,INPUT_VEH_FLY_ROLL_LR-,INPUT_VEH_PLANE_ROLL_LR-"),
            new Binding(2, "roll_right", "Roll right", 0x44, 0, "INPUT_VEH_FLY_ROLL_RIGHT_ONLY,INPUT_VEH_PLANE_ROLL_RIGHT_ONLY,INPUT_VEH_FLY_ROLL_LR+,INPUT_VEH_PLANE_ROLL_LR+"),
            new Binding(2, "yaw_left", "Yaw left (rudder)", 0x64, 0, "INPUT_VEH_FLY_YAW_LEFT,INPUT_VEH_PLANE_YAW_LEFT"),
            new Binding(2, "yaw_right", "Yaw right (rudder)", 0x66, 0, "INPUT_VEH_FLY_YAW_RIGHT,INPUT_VEH_PLANE_YAW_RIGHT"),
            new Binding(2, "throttle_up", "Increase throttle", 0x57, 0, "INPUT_VEH_PLANE_THROTTLE_UP,INPUT_VEH_FLY_THROTTLE_UP"),
            new Binding(2, "throttle_down", "Decrease throttle", 0x53, 0, "INPUT_VEH_PLANE_THROTTLE_DOWN,INPUT_VEH_FLY_THROTTLE_DOWN"),
            new Binding(2, "fly_attack", "Aircraft fire", 0x01, 0, "INPUT_VEH_PLANE_ATTACK"),
            new Binding(2, "vertical_flight", "Vertical flight mode", 0x45, 0, "INPUT_VEH_FLY_VERTICAL_FLIGHT_MODE"),
            new Binding(1, "accelerate", "Accelerate", 0x57, 0, "INPUT_VEH_CAR_ACCELERATE,INPUT_VEH_BOAT_ACCELERATE,INPUT_VEH_ACCELERATE,INPUT_VEH_PUSHBIKE_PEDAL_ALT"),
            new Binding(1, "brake", "Brake / reverse", 0x53, 0, "INPUT_VEH_CAR_BRAKE,INPUT_VEH_BOAT_BRAKE,INPUT_VEH_BRAKE,INPUT_VEH_PUSHBIKE_REAR_BRAKE"),
            new Binding(1, "steer_left", "Steer left", 0x41, 0, "INPUT_VEH_CAR_TURN_LEFT_ONLY,INPUT_VEH_BOAT_TURN_LEFT_ONLY,INPUT_VEH_MOVE_LEFT_ONLY,INPUT_VEH_CAR_TURN_LR-,INPUT_VEH_BOAT_TURN_LR-,INPUT_VEH_MOVE_LR-"),
            new Binding(1, "steer_right", "Steer right", 0x44, 0, "INPUT_VEH_CAR_TURN_RIGHT_ONLY,INPUT_VEH_BOAT_TURN_RIGHT_ONLY,INPUT_VEH_MOVE_RIGHT_ONLY,INPUT_VEH_CAR_TURN_LR+,INPUT_VEH_BOAT_TURN_LR+,INPUT_VEH_MOVE_LR+"),
            new Binding(1, "handbrake", "Handbrake", 0x20, 0, "INPUT_VEH_HANDBRAKE,INPUT_VEH_JUMP"),
            new Binding(1, "exit", "Exit vehicle", 0x46, 0, "INPUT_VEH_EXIT"),
            new Binding(1, "vehicle_attack", "Drive-by fire", 0x01, 0, "INPUT_VEH_CAR_ATTACK,INPUT_VEH_BOAT_ATTACK,INPUT_VEH_ATTACK,INPUT_VEH_PASSENGER_ATTACK"),
            new Binding(1, "vehicle_aim", "Aim from vehicle", 0x02, 0, "INPUT_VEH_CAR_AIM,INPUT_VEH_BOAT_AIM,INPUT_VEH_PLANE_AIM,INPUT_VEH_AIM,INPUT_VEH_PASSENGER_AIM"),
            new Binding(1, "horn", "Horn", 0x45, 0, "INPUT_VEH_HORN"),
            new Binding(1, "radio", "Radio", 0x51, 0, "INPUT_VEH_NEXT_RADIO"),
            new Binding(0, "forward", "Walk forward", 0x57, 0, "INPUT_MOVE_UP_ONLY,INPUT_PARACHUTE_PITCH_UP_ONLY,INPUT_SCRIPT_PAD_UP", "move_up"),
            new Binding(0, "back", "Walk backward", 0x53, 0, "INPUT_MOVE_DOWN_ONLY,INPUT_PARACHUTE_PITCH_DOWN_ONLY,INPUT_SCRIPT_PAD_DOWN", "move_down"),
            new Binding(0, "left", "Move left", 0x41, 0, "INPUT_MOVE_LEFT_ONLY,INPUT_PARACHUTE_TURN_LEFT_ONLY,INPUT_SCRIPT_PAD_LEFT", "move_left"),
            new Binding(0, "right", "Move right", 0x44, 0, "INPUT_MOVE_RIGHT_ONLY,INPUT_PARACHUTE_TURN_RIGHT_ONLY,INPUT_SCRIPT_PAD_RIGHT", "move_right"),
            new Binding(0, "enter", "Enter vehicle / interact", 0x46, 0, "INPUT_ENTER,INPUT_PARACHUTE_DEPLOY,INPUT_PARACHUTE_DETACH", "y"),
            new Binding(0, "jump", "Jump", 0x20, 0, "INPUT_JUMP,INPUT_MELEE_BLOCK", "a"),
            new Binding(0, "sprint", "Sprint", 0x10, 0x05, "INPUT_SPRINT,INPUT_VEH_PUSHBIKE_SPRINT_ALT", "ls"),
            new Binding(0, "melee", "Melee / use (X)", 0x01, 0x58, "INPUT_MELEE_ATTACK_LIGHT,INPUT_MELEE_ATTACK,INPUT_MELEE_GRAPPLE", "x"),
            new Binding(0, "fire", "Fire weapon", 0x01, 0x43, "INPUT_ATTACK,INPUT_SKIP_CUTSCENE", "rt"),
            new Binding(0, "aim", "Aim weapon", 0x02, 0, "INPUT_AIM,INPUT_MELEE_STRAFE", "lt"),
            new Binding(0, "wheel", "Weapon wheel", 0x04, 0x09, "INPUT_OPEN_WHEEL_MENU,INPUT_VEH_SELECT_NEXT_WEAPON", "lb"),
            new Binding(0, "cover", "Take cover", 0x51, 0, "INPUT_COVER,INPUT_COVER_AIM,INPUT_CONTEXT_SECONDARY", "rb"),
            new Binding(0, "duck", "Crouch", 0x11, 0, "INPUT_DUCK,INPUT_VEH_DUCK"),
            new Binding(0, "reload", "Reload", 0x52, 0, "INPUT_RELOAD,INPUT_VEH_RELOAD"),
            new Binding(0, "context", "Context action", 0x45, 0, "INPUT_CONTEXT,INPUT_TALK", "right"),
            new Binding(0, "phone", "Phone", 0x26, 0, "INPUT_PHONE", "up"),
            new Binding(0, "look_behind", "Focus mode / look behind", 0x48, 0, "INPUT_LOOK_BEHIND,INPUT_FOCUS_CAM,INPUT_FOCUS_CAM_HOLD,INPUT_SPECIAL_ABILITY", "rs"),
            new Binding(3, "pause", "Pause", 0x1B, 0, "INPUT_FRONTEND_PAUSE | INPUT_MAP_MENU_CANCEL,INPUT_GAME_MENU_CANCEL,INPUT_FRONTEND_CANCEL,INPUT_FRONTEND_PAUSE", "menu"),
            new Binding(3, "map", "Open map", 0x4D, 0, "INPUT_MAP,INPUT_FRONTEND_SELECT | INPUT_MAP_MENU_CANCEL,INPUT_GAME_MENU_CANCEL", "view"),
            new Binding(3, "accept", "Accept / skip cutscene", 0x0D, 0x20, "INPUT_SKIP_CUTSCENE,INPUT_FRONTEND_ACCEPT | INPUT_MAP_MENU_ACCEPT,INPUT_GAME_MENU_ACCEPT,INPUT_FRONTEND_ACCEPT"),
            new Binding(3, "cancel", "Back", 0x08, 0x02, " | INPUT_MAP_MENU_CANCEL,INPUT_GAME_MENU_CANCEL,INPUT_FRONTEND_CANCEL"),
            new Binding(3, "up", "Navigate up", 0x26, 0x57, " | INPUT_FRONTEND_MAP_MOVE_UD-,INPUT_GAME_MENU_STICK_UP,INPUT_GAME_MENU_UP,INPUT_FRONTEND_UP"),
            new Binding(3, "down", "Navigate down", 0x28, 0x53, " | INPUT_FRONTEND_MAP_MOVE_UD+,INPUT_GAME_MENU_STICK_DOWN,INPUT_GAME_MENU_DOWN,INPUT_FRONTEND_DOWN"),
            new Binding(3, "menu_left", "Navigate left", 0x25, 0x41, " | INPUT_FRONTEND_MAP_MOVE_LR-,INPUT_GAME_MENU_STICK_LEFT,INPUT_GAME_MENU_LEFT,INPUT_FRONTEND_LEFT"),
            new Binding(3, "menu_right", "Navigate right", 0x27, 0x44, " | INPUT_FRONTEND_MAP_MOVE_LR+,INPUT_GAME_MENU_STICK_RIGHT,INPUT_GAME_MENU_RIGHT,INPUT_FRONTEND_RIGHT"),
            new Binding(3, "prev_tab", "Previous tab", 0x51, 0, " | INPUT_GAME_MENU_TAB_LEFT,INPUT_FRONTEND_LB"),
            new Binding(3, "next_tab", "Next tab", 0x45, 0, " | INPUT_GAME_MENU_TAB_RIGHT,INPUT_FRONTEND_RB"),
            new Binding(3, "options", "Menu options", 0x52, 0, " | INPUT_MAP_MENU_OPTION,INPUT_GAME_MENU_OPTION,INPUT_FRONTEND_X"),
            new Binding(4, "phone_back", "Phone back / close", 0x08, 0, " | INPUT_GAME_MENU_CANCEL,INPUT_FRONTEND_CANCEL", "b"),
            new Binding(4, "phone_up", "Phone navigate up", 0x26, 0, ""),
            new Binding(4, "phone_down", "Phone navigate down", 0x28, 0, "", "down"),
            new Binding(4, "phone_left", "Phone navigate left", 0x25, 0, "", "left"),
            new Binding(4, "phone_right", "Phone navigate right", 0x27, 0, ""),
            new Binding(4, "sniper_zoom_in", "Sniper zoom in", 0x21, 0, "INPUT_SNIPER_ZOOM-,INPUT_SNIPER_ZOOM_IN_ONLY,INPUT_SNIPER_ZOOM_IN_SECONDARY"),
            new Binding(4, "sniper_zoom_out", "Sniper zoom out", 0x22, 0, "INPUT_SNIPER_ZOOM+,INPUT_SNIPER_ZOOM_OUT_ONLY,INPUT_SNIPER_ZOOM_OUT_SECONDARY"),
            new Binding(4, "reveal_hud", "Reveal HUD / expand radar", 0x5A, 0, "INPUT_REVEAL_HUD,INPUT_SELECT_RADAR_MODE"),
            new Binding(4, "item_wheel", "Select item wheel", 0x51, 0x56, "INPUT_SELECT_ITEM_WHEEL,INPUT_SELECT_NEXT_WHEEL"),
            new Binding(4, "emote_wheel", "Open emote wheel", 0x47, 0, "INPUT_OPEN_EMOTE_WHEEL"),
            new Binding(4, "headlights", "Vehicle headlights", 0x4C, 0, "INPUT_VEH_HEADLIGHT,INPUT_VEH_HEADLIGHT_NEXT"),
        };

        public static readonly Binding[] Rows = WithActionCatalog();

        static Binding[] WithActionCatalog()
        {
            List<Binding> rows = new List<Binding>(Presets);
            HashSet<string> covered = new HashSet<string>(StringComparer.Ordinal);
            foreach (Binding row in Presets)
                foreach (string action in row.Actions.Split(',', '|'))
                    covered.Add(action.Trim().TrimEnd('+', '-'));

            using (StreamReader reader = new StreamReader(typeof(ActionBindings).Assembly.GetManifestResourceStream("OceanDrive.ActionCatalog")))
            {
                string line;
                while ((line = reader.ReadLine()) != null)
                {
                    if (!line.StartsWith("INPUT_", StringComparison.Ordinal)) continue;
                    string[] fields = line.Split(' ');
                    string name = fields[0];
                    if (!covered.Add(name)) continue;
                    string label = CultureInfo.InvariantCulture.TextInfo.ToTitleCase(name.Substring(6).Replace('_', ' ').ToLowerInvariant());
                    bool menu = name.StartsWith("INPUT_FRONTEND_", StringComparison.Ordinal)
                        || name.StartsWith("INPUT_GAME_MENU_", StringComparison.Ordinal)
                        || name.StartsWith("INPUT_MAP_MENU_", StringComparison.Ordinal);
                    string action = menu ? " | " + name : name;
                    string pad = fields[1];
                    int half = int.Parse(fields[2], CultureInfo.InvariantCulture);
                    bool vertical = pad.EndsWith("Y", StringComparison.Ordinal);
                    if (half == 2 && (pad == "LX" || pad == "LY" || pad == "RX" || pad == "RY"))
                    {
                        rows.Add(new Binding(4, name + "-", label + (vertical ? " up" : " left"), DefaultKey(pad, 1, menu), 0, action + "-"));
                        rows.Add(new Binding(4, name + "+", label + (vertical ? " down" : " right"), DefaultKey(pad, 0, menu), 0, action + "+"));
                    }
                    else
                    {
                        if (half == 2) action += "+";
                        int key = name == "INPUT_LOOT3" ? 0x46 : DefaultKey(pad, half, menu);
                        rows.Add(new Binding(4, name, label, key, 0, action));
                    }
                }
            }
            return rows.ToArray();
        }

        // Preserve the stock contextual groupings for actions without a custom preset.
        static int DefaultKey(string pad, int half, bool menu)
        {
            switch (pad)
            {
                case "A": return menu ? 0x0D : 0x20;
                case "B": return menu ? 0x08 : 0x11;
                case "X": return 0x58;
                case "Y": return 0x46;
                case "LB": return 0x09;
                case "RB": return 0x51;
                case "LT": return 0x02;
                case "RT": return 0x01;
                case "L3": return 0x10;
                case "R3": return 0x48;
                case "DUp": return 0x26;
                case "DDown": return 0x28;
                case "DLeft": return 0x25;
                case "DRight": return 0x27;
                case "Menu": return 0x1B;
                case "View": return 0x4D;
                case "LX": return half == 1 ? 0x41 : 0x44;
                case "LY": return half == 1 ? 0x57 : 0x53;
                case "RX": return half == 1 ? 0x4A : 0x4C;
                case "RY": return half == 1 ? 0x49 : 0x4B;
                default: throw new InvalidDataException("Unknown stock control " + pad);
            }
        }

        const string DefaultCatalog = "# default-catalog 8";

        public readonly int[] Keys = new int[Rows.Length * 2];

        public ActionBindings() { Reset(); }

        public void Reset()
        {
            for (int i = 0; i < Rows.Length; i++)
            {
                Keys[2 * i] = Rows[i].Primary;
                Keys[2 * i + 1] = Rows[i].Secondary;
            }
        }

        public static ActionBindings Load()
        {
            return File.Exists(FilePath) ? Load(File.ReadAllLines(FilePath)) : new ActionBindings();
        }

        static ActionBindings Load(string[] lines)
        {
            ActionBindings set = new ActionBindings();
            bool upgradeProfile = Array.IndexOf(lines, DefaultCatalog) < 0;
            bool fromCatalogFive = Array.IndexOf(lines, "# default-catalog 5") >= 0;
            bool fromCatalogSix = Array.IndexOf(lines, "# default-catalog 6") >= 0;
            bool upgradeLoot = upgradeProfile && !fromCatalogFive && !fromCatalogSix && Array.IndexOf(lines, "# default-catalog 7") < 0 && Array.IndexOf(lines, "# default-catalog 3") < 0 && Array.IndexOf(lines, "# default-catalog 4") < 0;
            foreach (string line in lines)
            {
                if (!line.StartsWith("# bind ", StringComparison.Ordinal)) continue;
                string[] parts = line.Substring(7).Split(' ');
                if (parts.Length != 3) continue;
                int row = Array.FindIndex(Rows, delegate(Binding b) { return b.Id == parts[0]; });
                byte a, bkey;
                if (row >= 0 && byte.TryParse(parts[1], NumberStyles.HexNumber, CultureInfo.InvariantCulture, out a)
                    && byte.TryParse(parts[2], NumberStyles.HexNumber, CultureInfo.InvariantCulture, out bkey))
                {
                    bool oldMelee = upgradeProfile && fromCatalogFive && parts[0] == "melee" && a == 0x58 && bkey == 0;
                    bool oldLoot = upgradeLoot && parts[0] == "INPUT_LOOT3" && a == 0x20 && bkey == 0;
                    bool oldItemWheel = upgradeProfile && (fromCatalogSix || fromCatalogFive) && parts[0] == "item_wheel" && a == 0x56 && bkey == 0;
                    set.Keys[row * 2] = oldMelee || oldLoot || oldItemWheel ? Rows[row].Primary : a;
                    set.Keys[row * 2 + 1] = oldMelee || oldItemWheel ? Rows[row].Secondary : bkey;
                }
            }
            return set;
        }

        public static void EnsureFile()
        {
            if (!File.Exists(FilePath))
            {
                new ActionBindings().Save();
                return;
            }
            string[] lines = File.ReadAllLines(FilePath);
            if (Array.IndexOf(lines, DefaultCatalog) < 0) Load(lines).Save();
        }

        string Serialize()
        {
            StringBuilder content = new StringBuilder("# Ocean Drive game action bindings\n" + DefaultCatalog + "\n");
            List<string>[] play = new List<string>[256], menu = new List<string>[256];
            for (int i = 0; i < Rows.Length; i++)
            {
                Binding row = Rows[i];
                int a = Keys[2 * i], b = Keys[2 * i + 1];
                if (a != 0 || b != 0 || row.Primary != 0 || row.Secondary != 0)
                    content.AppendFormat(CultureInfo.InvariantCulture, "# bind {0} {1:X2} {2:X2}\n", row.Id, a, b);
                if (row.Prompt.Length > 0)
                    content.AppendFormat(CultureInfo.InvariantCulture, "# prompt {0} {1:X2}\n", row.Prompt, a != 0 ? a : b);
                string[] actions = row.Actions.Split('|');
                string scope = row.Group == 2 ? "fly" : "";
                switch (row.Id)
                {
                    case "accelerate": case "brake": case "steer_left": case "steer_right": case "handbrake":
                        scope = "drive"; break;
                    case "forward": case "back": case "left": case "right": case "enter": case "jump":
                        scope = "foot"; break;
                }
                string playActions = scope.Length == 0 ? actions[0] : scope + ":" + actions[0].Replace(",", "," + scope + ":");
                Add(play, a, playActions);
                if (a != b) Add(play, b, playActions);
                if (actions.Length > 1)
                {
                    Add(menu, a, actions[1]);
                    if (a != b) Add(menu, b, actions[1]);
                }
            }
            // These are implicit mouse menu shortcuts; explicit bindings take priority.
            Add(menu, 0x01, "INPUT_MAP_MENU_ACCEPT,INPUT_GAME_MENU_ACCEPT,INPUT_FRONTEND_ACCEPT");
            for (int key = 1; key < 256; key++)
            {
                if (play[key] == null && menu[key] == null) continue;
                content.AppendFormat(CultureInfo.InvariantCulture, "{0:X2} = {1} | {2}\n", key,
                    play[key] == null ? "" : string.Join(",", play[key]), menu[key] == null ? "" : string.Join(",", menu[key]));
            }
            return content.ToString();
        }

        public void Save()
        {
            Directory.CreateDirectory(Store.Dir);
            string temporary = FilePath + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try
            {
                File.WriteAllText(temporary, Serialize());
                if (File.Exists(FilePath)) File.Replace(temporary, FilePath, null);
                else File.Move(temporary, FilePath);
            }
            finally
            {
                if (File.Exists(temporary)) File.Delete(temporary);
            }
        }

        static void Add(List<string>[] table, int key, string actions)
        {
            if (key == 0 || actions.Trim().Length == 0) return;
            if (table[key] == null) table[key] = new List<string>();
            table[key].Add(actions.Trim());
        }
    }

    // Each game action has two keys. Camera settings stay in the legacy mouse profile.
    class ControlsForm : ScaledForm
    {
        readonly ControlSet set = ControlSet.Load();
        readonly ActionBindings bindings = ActionBindings.Load();
        readonly Button[] cells = new Button[ActionBindings.Rows.Length * 2];
        readonly Button[] catalogKeys = new Button[2];
        ListBox catalogActions;
        readonly Label hint;
        readonly ToggleSwitch mouse, invert;
        readonly TrackBar sensitivity;
        readonly Label sensitivityValue;
        readonly List<NavButton> formTabs = new List<NavButton>();
        readonly List<Panel> formTabPages = new List<Panel>();
        System.Windows.Forms.Timer tabAnimTimer;
        readonly Stopwatch tabAnimClock = new Stopwatch();
        Panel animTabPage;
        int tabBaseTop = -1;
        Button listening;
        bool justBound;
        bool filling;   // (setting the boxes saves nothing)

        public ControlsForm(bool overGame)
        {
            Text = Brand.Name + " controls";
            Theme.StyleWindow(this);
            ClientSize = new Size(928, 600);
            WindowChrome.AttachDialogChrome(this, false, delegate { Close(); });
            ShowInTaskbar = false; TopMost = overGame; KeyPreview = true;
            StartPosition = FormStartPosition.CenterParent;
            BackColor = Theme.Back; ForeColor = Theme.Text; Font = Theme.Body;
            AutoScaleMode = AutoScaleMode.None;
            Label head = Theme.Label("Keybindings & mouse look", Theme.Head, Theme.Text);
            head.Location = new Point(24, 16);
            hint = Theme.Label("Click any binding, then press a key or mouse button. Press Delete to clear.", Theme.Small, Theme.Dim);
            hint.Location = new Point(26, 54);
            Label vehicleHint = Theme.Label("Walking, driving, and flying controls switch automatically in-game.", Theme.Small, Theme.Cyan);
            vehicleHint.Location = new Point(26, 75);
            Controls.AddRange(new Control[] { head, hint, vehicleHint });
            WindowChrome.EnableDrag(this, false, head, hint, vehicleHint);

            // Gamified category tab bar
            int tabCount = ActionBindings.Groups.Length + 1;
            int tabW = (880 - (tabCount - 1) * 8) / tabCount;
            GamingCard card = new GamingCard
            {
                Location = new Point(24, 146),
                Size = new Size(880, 366),
                AccentStripe = Theme.Cyan,
                TopStripe = true
            };
            Controls.Add(card);

            for (int group = 0; group < ActionBindings.Groups.Length; group++)
            {
                int tabIdx = group;
                NavButton tb = new NavButton
                {
                    Text = ActionBindings.Groups[group],
                    Location = new Point(24 + group * (tabW + 8), 102),
                    Size = new Size(tabW, 36),
                    AccessibleName = ActionBindings.Groups[group]
                };
                tb.Click += delegate { SelectFormTab(tabIdx); };
                formTabs.Add(tb);
                Controls.Add(tb);

                Panel page = new Panel
                {
                    Location = new Point(12, 14),
                    Size = new Size(856, 340),
                    BackColor = Theme.Panel,
                    Visible = false
                };
                formTabPages.Add(page);
                card.Controls.Add(page);

                int position = 0;
                for (int i = 0; i < ActionBindings.Rows.Length; i++)
                {
                    ActionBindings.Binding action = ActionBindings.Rows[i];
                    if (action.Group != group) continue;
                    int x = 10 + (position / 9) * 428, y = 4 + (position % 9) * 37;
                    position++;
                    Label label = Theme.Label(action.Label, Theme.Body, Theme.Text);
                    label.Location = new Point(x, y + 6);
                    page.Controls.Add(label);
                    for (int k = 0; k < 2; k++)
                    {
                        Button b = Theme.Button("", false);
                        b.Height = 28; b.Width = 114;
                        b.Location = new Point(x + 172 + k * 122, y);
                        b.Tag = 2 * i + k;
                        b.AccessibleName = action.Label + (k == 0 ? ", primary key" : ", secondary key");
                        b.Click += delegate(object sender, EventArgs e) { Clicked((Button)sender); };
                        b.MouseDown += delegate(object sender, MouseEventArgs e) { Pressed((Button)sender, e); };
                        cells[2 * i + k] = b;
                        page.Controls.Add(b);
                    }
                }
            }
            AddActionCatalog(card, tabCount - 1, 24 + (tabCount - 1) * (tabW + 8), tabW);
            SelectFormTab(0);

            int my = card.Bottom + 14;
            GamingCard mouseCard = new GamingCard
            {
                Location = new Point(24, my),
                Size = new Size(880, 96),
                AccentStripe = Theme.Accent
            };
            Controls.Add(mouseCard);

            mouse = new ToggleSwitch { Location = new Point(20, 14), OnColor = Theme.Cyan, AccessibleName = "Raw mouse look" };
            mouse.CheckedChanged += delegate { if (filling) return; set.Mouse = mouse.Checked; set.Save(); };
            Label mouseLbl = Theme.Label("Raw mouse look (cursor hidden over game)", Theme.Body, Theme.Text);
            mouseLbl.Location = new Point(76, 17);

            invert = new ToggleSwitch { Location = new Point(468, 14), OnColor = Theme.Gold, AccessibleName = "Invert vertical" };
            invert.CheckedChanged += delegate { if (filling) return; set.InvertY = invert.Checked; set.Save(); };
            Label invLbl = Theme.Label("Invert vertical", Theme.Body, Theme.Text);
            invLbl.Location = new Point(524, 17);

            Label sl = Theme.Label("Sensitivity", Theme.Body, Theme.Text);
            sl.Location = new Point(20, 56);
            sensitivity = new TrackBar();
            sensitivity.Minimum = 0; sensitivity.Maximum = 100;
            sensitivity.SmallChange = 1; sensitivity.LargeChange = 10; sensitivity.TickStyle = TickStyle.None;
            sensitivity.AutoSize = false; sensitivity.Size = new Size(275, 28);
            sensitivity.Location = new Point(110, 51);
            sensitivity.BackColor = Theme.Panel;
            sensitivity.AccessibleName = "Mouse sensitivity";
            sensitivityValue = Theme.Label("", Theme.Body, Theme.Cyan);
            sensitivityValue.Location = new Point(394, 56);
            sensitivityValue.Click += delegate { sensitivity.Focus(); };
            sensitivity.ValueChanged += delegate
            {
                if (filling) return;
                set.Sensitivity = Math.Round(0.1 * Math.Pow(200.0, sensitivity.Value / 100.0), 2);
                ShowSensitivity();
                set.Save();
            };

            Button defaults = Theme.Button("Reset bindings", false);
            defaults.Size = new Size(134, 34); defaults.Location = new Point(588, 48);
            defaults.Click += delegate
            {
                StopListening();
                bindings.Reset();
                SaveBindings("Default keys restored.");
                Fill();
            };
            Button done = Theme.Button("Done", true);
            done.Size = new Size(124, 34); done.Location = new Point(734, 48);
            done.Click += delegate { Close(); };
            mouseCard.Controls.AddRange(new Control[] { mouse, mouseLbl, invert, invLbl, sl, sensitivity, sensitivityValue, defaults, done });
            ClientSize = new Size(24 + 880 + 24, mouseCard.Bottom + 20);
            Fill();
            FormClosing += delegate { SnapFormTabAnim(); if (tabAnimTimer != null) { tabAnimTimer.Dispose(); tabAnimTimer = null; } };
        }

        void SnapFormTabAnim()
        {
            if (tabAnimTimer != null) tabAnimTimer.Stop();
            if (animTabPage != null && tabBaseTop >= 0) animTabPage.Top = tabBaseTop;
            animTabPage = null;
        }

        void SelectFormTab(int index)
        {
            StopListening();
            if (tabBaseTop < 0 && formTabPages.Count > 0) tabBaseTop = formTabPages[0].Top;
            SnapFormTabAnim();
            for (int i = 0; i < formTabs.Count; i++)
            {
                bool active = i == index;
                formTabs[i].Selected = active;
                formTabPages[i].Visible = active;
            }
            if (Visible && index >= 0 && index < formTabPages.Count && tabBaseTop >= 0)
            {
                const int DurationMs = 100;
                const int SlidePx = 10;
                animTabPage = formTabPages[index];
                animTabPage.Top = tabBaseTop + SlidePx;
                if (tabAnimTimer == null)
                {
                    tabAnimTimer = new System.Windows.Forms.Timer { Interval = 15 };
                    tabAnimTimer.Tick += delegate
                    {
                        if (IsDisposed || animTabPage == null) { if (tabAnimTimer != null) tabAnimTimer.Stop(); return; }
                        double t = Math.Min(1.0, tabAnimClock.Elapsed.TotalMilliseconds / DurationMs);
                        double e = UiMotion.EaseOutCubic(t);
                        animTabPage.Top = tabBaseTop + (int)Math.Round(SlidePx * (1.0 - e));
                        if (t >= 1.0) SnapFormTabAnim();
                    };
                }
                tabAnimClock.Reset();
                tabAnimClock.Start();
                tabAnimTimer.Start();
            }
        }

        void AddActionCatalog(GamingCard card, int tabIndex, int tabX, int tabW)
        {
            NavButton tb = new NavButton
            {
                Text = "All actions",
                Location = new Point(tabX, 102),
                Size = new Size(tabW, 36),
                AccessibleName = "All actions"
            };
            tb.Click += delegate { SelectFormTab(tabIndex); };
            formTabs.Add(tb);
            Controls.Add(tb);

            Panel page = new Panel
            {
                Location = new Point(12, 14),
                Size = new Size(856, 340),
                BackColor = Theme.Panel,
                Visible = false
            };
            formTabPages.Add(page);
            card.Controls.Add(page);

            Label searchLabel = Theme.Label("Search actions", Theme.Body, Theme.Text);
            searchLabel.Location = new Point(14, 15);
            TextBox search = new TextBox { Location = new Point(122, 12), Width = 432, BackColor = Theme.Surface,
                ForeColor = Theme.Text, BorderStyle = BorderStyle.FixedSingle, AccessibleName = "Search actions" };
            catalogActions = new ListBox { Location = new Point(14, 48), Size = new Size(540, 280),
                BackColor = Theme.Surface, ForeColor = Theme.Text, BorderStyle = BorderStyle.FixedSingle,
                AccessibleName = "Game actions", IntegralHeight = false };
            page.Controls.AddRange(new Control[] { searchLabel, search, catalogActions });
            for (int i = 0; i < catalogKeys.Length; i++)
            {
                Button b = Theme.Button("", false);
                b.Location = new Point(574, 54 + i * 44);
                b.Width = 256;
                b.AccessibleName = i == 0 ? "Primary binding" : "Secondary binding";
                b.Click += delegate(object sender, EventArgs e) { Clicked((Button)sender); };
                b.MouseDown += delegate(object sender, MouseEventArgs e) { Pressed((Button)sender, e); };
                catalogKeys[i] = b;
                page.Controls.Add(b);
            }
            Label usage = Theme.Label("Choose an action and a key slot.\nRestart to load native binding changes.", Theme.Small, Theme.Dim);
            usage.Location = new Point(574, 151);
            page.Controls.Add(usage);
            catalogActions.SelectedIndexChanged += delegate { RefreshCatalogKeys(); };
            search.TextChanged += delegate { FilterCatalog(search.Text); };
            FilterCatalog("");
        }

        sealed class CatalogItem
        {
            public readonly int Index;
            public CatalogItem(int index) { Index = index; }
            public override string ToString() { return ActionBindings.Rows[Index].Label; }
        }

        void FilterCatalog(string text)
        {
            catalogActions.BeginUpdate();
            catalogActions.Items.Clear();
            string match = text.Trim();
            for (int i = 0; i < ActionBindings.Rows.Length; i++)
            {
                ActionBindings.Binding row = ActionBindings.Rows[i];
                if (row.Label.IndexOf(match, StringComparison.OrdinalIgnoreCase) >= 0
                    || row.Actions.IndexOf(match, StringComparison.OrdinalIgnoreCase) >= 0)
                    catalogActions.Items.Add(new CatalogItem(i));
            }
            if (catalogActions.Items.Count > 0) catalogActions.SelectedIndex = 0;
            catalogActions.EndUpdate();
            RefreshCatalogKeys();
        }

        void RefreshCatalogKeys()
        {
            StopListening();
            CatalogItem selected = catalogActions.SelectedItem as CatalogItem;
            for (int i = 0; i < catalogKeys.Length; i++)
            {
                Button key = catalogKeys[i];
                key.Enabled = selected != null;
                if (selected == null)
                {
                    key.Text = i == 0 ? "Primary key" : "Secondary key";
                    key.Tag = null;
                    continue;
                }
                int slot = selected.Index * 2 + i;
                key.Tag = slot;
                key.Text = ControlSet.KeyName(bindings.Keys[slot]);
            }
        }

        void Fill()
        {
            filling = true;
            for (int n = 0; n < cells.Length; n++)
                if (cells[n] != null) cells[n].Text = ControlSet.KeyName(bindings.Keys[n]);
            RefreshCatalogKeys();
            mouse.Checked = set.Mouse;
            sensitivity.Value = (int)Math.Round(100.0 * Math.Log(set.Sensitivity / 0.1, 200.0));
            ShowSensitivity();
            invert.Checked = set.InvertY;
            filling = false;
        }

        void ShowSensitivity()
        {
            sensitivityValue.Text = set.Sensitivity.ToString("0.##", CultureInfo.InvariantCulture) + "x";
        }

        void Clicked(Button b)
        {
            if (justBound) { justBound = false; return; }
            StopListening();
            listening = b;
            b.Text = "press a key...";
        }

        void StopListening()
        {
            if (listening == null) return;
            listening.Text = ControlSet.KeyName(bindings.Keys[(int)listening.Tag]);
            listening = null;
        }

        // While a key is being chosen, a mouse button pressed over it is the choice.
        void Pressed(Button b, MouseEventArgs e)
        {
            if (listening == null) return;
            int vk = e.Button == MouseButtons.Left ? 0x01 : e.Button == MouseButtons.Right ? 0x02 : e.Button == MouseButtons.Middle ? 0x04
                : e.Button == MouseButtons.XButton1 ? 0x05 : e.Button == MouseButtons.XButton2 ? 0x06 : 0;
            if (vk == 0) return;
            justBound = e.Button == MouseButtons.Left;
            Bind(vk);
        }

        void Bind(int vk)
        {
            int n = (int)listening.Tag;
            bindings.Keys[n] = vk;
            StopListening();
            string also = "";
            for (int m = 0; m < cells.Length; m++)
                if (vk != 0 && m / 2 != n / 2 && bindings.Keys[m] == vk
                    && ActionBindings.Rows[m / 2].Group == ActionBindings.Rows[n / 2].Group)
                    also += (also.Length > 0 ? ", " : "") + ActionBindings.Rows[m / 2].Label;
            if (cells[n] != null) cells[n].Text = ControlSet.KeyName(vk);
            RefreshCatalogKeys();
            SaveBindings(also.Length > 0 ? "Saved. " + ControlSet.KeyName(vk) + " also binds " + also + "." : "Saved.");
        }

        void SaveBindings(string message)
        {
            try { bindings.Save(); hint.Text = message; }
            catch (IOException e) { hint.Text = "Could not save controls. " + e.Message; }
            catch (UnauthorizedAccessException e) { hint.Text = "Could not save controls. " + e.Message; }
        }

        protected override bool ProcessCmdKey(ref Message msg, Keys keyData)
        {
            if (listening != null)
            {
                Keys k = keyData & System.Windows.Forms.Keys.KeyCode;
                if (k == System.Windows.Forms.Keys.F1 || k == System.Windows.Forms.Keys.F2)
                {
                    hint.Text = "F1 opens settings and F2 captures a frame.";
                    return true;
                }
                if ((int)k >= 0x7c && (int)k <= 0x80)
                {
                    hint.Text = "F13-F17 are reserved for mouse buttons.";
                    return true;
                }
                Bind(k == System.Windows.Forms.Keys.Delete ? 0 : (int)k & 0xFF);
                return true;
            }
            return base.ProcessCmdKey(ref msg, keyData);
        }
    }

    class MenuForm : ScaledForm
    {
        readonly Store store;
        readonly Card card;
        readonly List<Opt> trackedOptions = new List<Opt>();
        readonly Dictionary<string, string> atStart = new Dictionary<string, string>();
        readonly Dictionary<string, string> extraAtStart;
        readonly List<LauncherPage> pages = new List<LauncherPage>();
        readonly SettingsPage settingsPage;
        readonly ControlsPage controlsPage;
        readonly Panel shellSidebar, shellFooter, sidebarRule, headerRule, footerRule;
        readonly Label pageTitle, pageSubtitle, waiting, versionLabel;
        readonly PlayCtaButton backButton;
        readonly WindowCaptionButton closeButton;
        System.Windows.Forms.Timer pageAnimTimer;
        readonly Stopwatch pageAnimClock = new Stopwatch();
        Panel animPage;
        int currentPage = -1;
        int pageBaseTop;
        int titleBaseLeft;
        int subBaseLeft;
        bool layoutBasesCaptured;

        public event Action Back, Restart, Quit;
        public event Action<Opt> Changed;

        public MenuForm(Store store, Card card)
        {
            this.store = store;
            this.card = card;
            foreach (Opt o in Settings.Options(card))
            {
                if (!o.Live)
                {
                    trackedOptions.Add(o);
                    atStart[o.Key] = store.Get(o.Key, o.Otherwise);
                }
            }
            extraAtStart = ParseExtraMap(store.Get("extra", ""));

            SuspendLayout();
            Text = Brand.Name + " settings";
            Theme.StyleWindow(this);
            FormBorderStyle = FormBorderStyle.None;
            ShowInTaskbar = false; TopMost = true; KeyPreview = true;
            StartPosition = FormStartPosition.Manual;
            BackColor = Theme.Back;
            AutoScaleMode = AutoScaleMode.None;
            ClientSize = new Size(1180, 740);
            WindowChrome.PaintFrameBorder(this, Theme.BorderBright);

            Panel sidebar = new Panel { BackColor = Theme.Surface, Location = new Point(1, 1), Size = new Size(220, 738) };
            shellSidebar = sidebar;
            PictureBox mark = new PictureBox
            {
                Image = Brand.AppIcon.ToBitmap(),
                SizeMode = PictureBoxSizeMode.Zoom,
                Location = new Point(18, 20),
                Size = new Size(32, 32)
            };
            sidebar.Controls.Add(mark);
            Label name = Theme.Label("OCEAN DRIVE", Scaling.Font("Bahnschrift SemiBold", 13.5f, FontStyle.Bold), Theme.Text);
            name.Location = new Point(58, 18); sidebar.Controls.Add(name);
            Label byline = Theme.Label("IN-GAME MENU", Theme.Kicker, Theme.Cyan);
            byline.Location = new Point(60, 42); sidebar.Controls.Add(byline);
            Panel brandRule = new Panel { BackColor = Theme.Border, Location = new Point(16, 68), Size = new Size(188, 1) };
            sidebar.Controls.Add(brandRule);

            int navY = 82;
            Label menuGroup = Theme.Label("MENU", Theme.Kicker, Theme.Muted);
            menuGroup.Location = new Point(20, navY);
            sidebar.Controls.Add(menuGroup);
            navY += 20;

            string[] pageDefs = {
                "graphics|Graphics & system|\u2699|Tune display, upscaling, ray tracing, and live performance options.",
                "controls|Controls|\u2328|Test controller/keyboard input and customize keybindings."
            };
            for (int i = 0; i < pageDefs.Length; i++)
            {
                string[] parts = pageDefs[i].Split('|');
                int selected = i;
                NavButton nav = new NavButton
                {
                    Text = parts[1],
                    Glyph = parts[2],
                    Location = new Point(16, navY),
                    Size = new Size(188, 36),
                    AccessibleName = parts[1]
                };
                nav.Click += delegate { SelectPage(selected); };
                sidebar.Controls.Add(nav);

                Panel content = new Panel
                {
                    Location = new Point(252, 98),
                    Size = new Size(900, 548),
                    BackColor = Theme.Back,
                    AutoScroll = true,
                    Visible = false
                };
                Controls.Add(content);

                pages.Add(new LauncherPage
                {
                    Key = parts[0],
                    Title = parts[1],
                    Subtitle = parts[3],
                    Glyph = parts[2],
                    Button = nav,
                    Content = content
                });
                navY += 42;
            }

            Panel toolsRule = new Panel { BackColor = Theme.Border, Location = new Point(16, navY + 10), Size = new Size(188, 1) };
            sidebar.Controls.Add(toolsRule);
            Label sessionLabel = Theme.Label("SESSION", Theme.Kicker, Theme.Muted);
            sessionLabel.Location = new Point(20, navY + 22);
            sidebar.Controls.Add(sessionLabel);
            int actionY = navY + 46;

            SidebarActionButton restart = new SidebarActionButton
            {
                Text = "Restart game",
                Glyph = "\u21BB",
                AccentColor = Theme.Gold,
                Location = new Point(16, actionY),
                Size = new Size(188, 36),
                AccessibleName = "Restart the game"
            };
            restart.Click += delegate
            {
                if (Ask("Restart the game now?\n\nSettings marked \"after restart\" take effect. Progress since the title's last save is lost.") && Restart != null)
                    Restart();
            };
            sidebar.Controls.Add(restart);

            SidebarActionButton quit = new SidebarActionButton
            {
                Text = "Quit game",
                Glyph = "\u2715",
                AccentColor = Theme.Accent,
                Location = new Point(16, actionY + 42),
                Size = new Size(188, 36),
                AccessibleName = "Quit the game"
            };
            quit.Click += delegate
            {
                if (Ask("Quit the game?\n\nProgress since the title's last save is lost.") && Quit != null)
                    Quit();
            };
            sidebar.Controls.Add(quit);

            versionLabel = Theme.Label("Ocean Drive v" + Updates.Version, Theme.Small, Theme.Muted);
            versionLabel.Location = new Point(20, 700);
            sidebar.Controls.Add(versionLabel);
            Controls.Add(sidebar);

            sidebarRule = new Panel { BackColor = Theme.Border, Location = new Point(221, 2), Size = new Size(1, 736) };
            Controls.Add(sidebarRule);

            pageTitle = Theme.Label("Graphics & system", Theme.Head, Theme.Text);
            pageTitle.Location = new Point(252, 18); Controls.Add(pageTitle);
            pageSubtitle = Theme.Label("", Theme.Body, Theme.Dim);
            pageSubtitle.Location = new Point(254, 54); Controls.Add(pageSubtitle);
            headerRule = new Panel { BackColor = Theme.Border, Location = new Point(252, 86), Size = new Size(900, 1) };
            Controls.Add(headerRule);

            closeButton = new WindowCaptionButton(WindowCaptionKind.Close) { Location = new Point(1134, 12) };
            closeButton.Click += delegate { if (Back != null) Back(); };
            Controls.Add(closeButton);
            closeButton.BringToFront();
            WindowChrome.EnableDrag(this, false, this, sidebar, mark, name, byline, pageTitle, pageSubtitle);

            settingsPage = new SettingsPage(store, card, pages[0].Content);
            settingsPage.Changed += delegate(Opt o) { Count(); if (Changed != null) Changed(o); };
            settingsPage.RecommendRequested += delegate
            {
                if (Recommended.Ask(this, store, card, false))
                {
                    settingsPage.Fill();
                    Count();
                    if (Changed != null) Changed(null);
                }
            };

            controlsPage = new ControlsPage(this, store, pages[1].Content);
            controlsPage.InputModeChanged += delegate { settingsPage.Fill(); Count(); };

            Panel footer = new Panel { BackColor = Theme.Surface, Location = new Point(222, 661), Size = new Size(957, 78) };
            shellFooter = footer;
            footerRule = new Panel { BackColor = Theme.Border, Location = Point.Empty, Size = new Size(957, 1) };
            footer.Controls.Add(footerRule);
            waiting = new Label
            {
                Font = Theme.Small,
                ForeColor = Theme.Dim,
                BackColor = Theme.Surface,
                Location = new Point(30, 14),
                Size = new Size(630, 50),
                TextAlign = ContentAlignment.MiddleLeft
            };
            footer.Controls.Add(waiting);
            backButton = new PlayCtaButton { Text = "Back to game", Sublabel = "F1 OR ESC", Location = new Point(682, 11), Size = new Size(246, 56) };
            backButton.Click += delegate { if (Back != null) Back(); };
            footer.Controls.Add(backButton);
            Controls.Add(footer);
            AcceptButton = backButton;

            SelectPage(0);
            KeyDown += delegate(object sender, KeyEventArgs e) { if ((e.KeyCode == Keys.Escape || e.KeyCode == Keys.F1) && Back != null) Back(); };
            FormClosing += delegate
            {
                SnapPageAnim();
                settingsPage.SaveExtra();
                controlsPage.StopPolling();
                if (pageAnimTimer != null) { pageAnimTimer.Dispose(); pageAnimTimer = null; }
            };
            settingsPage.Fill();
            Count();
            ResumeLayout(true);
            UiMotion.AttachEntrance(this, 120, 8);
        }

        protected override void OnLoad(EventArgs e)
        {
            base.OnLoad(e);
            ApplyLayout();
        }

        void ApplyLayout()
        {
            if (shellSidebar == null || shellFooter == null || pages.Count == 0) return;
            SnapPageAnim();
            if (!layoutBasesCaptured)
            {
                layoutBasesCaptured = true;
                pageBaseTop = pages[0].Content.Top;
                titleBaseLeft = pageTitle.Left;
                subBaseLeft = pageSubtitle.Left;
            }
            SuspendLayout();
            AutoScroll = false; AutoScrollMinSize = Size.Empty;
            shellSidebar.Height = Math.Max(120, ClientSize.Height - 2);
            shellSidebar.Top = 1;
            if (versionLabel != null)
                versionLabel.Top = Math.Max(80, shellSidebar.Height - Math.Max(36, versionLabel.Height * 2 + 6));
            sidebarRule.Left = shellSidebar.Right;
            sidebarRule.Top = 2;
            sidebarRule.Height = Math.Max(120, ClientSize.Height - 4);
            shellFooter.Left = sidebarRule.Right;
            shellFooter.Top = Math.Max(80, ClientSize.Height - shellFooter.Height - 1);
            shellFooter.Width = Math.Max(160, ClientSize.Width - shellFooter.Left - 1);
            footerRule.Width = shellFooter.Width;

            int gap = Math.Max(18, shellSidebar.Width / 8);
            int capPad = Math.Max(10, closeButton.Width / 3);
            closeButton.Top = Math.Max(8, closeButton.Height / 3);
            closeButton.Left = Math.Max(capPad, ClientSize.Width - capPad - closeButton.Width);

            int headerRightLimit = Math.Max(200, closeButton.Left - gap / 2);
            pageTitle.MaximumSize = new Size(Math.Max(120, headerRightLimit - pageTitle.Left), 0);
            backButton.Left = shellFooter.Width - gap - backButton.Width;
            backButton.Top = Math.Max(6, (shellFooter.Height - backButton.Height) / 2);
            waiting.Width = Math.Max(40, backButton.Left - waiting.Left - gap);
            headerRule.Width = Math.Max(160, ClientSize.Width - headerRule.Left - gap);
            foreach (LauncherPage entry in pages)
            {
                entry.Content.Height = Math.Max(80, shellFooter.Top - entry.Content.Top - gap / 2);
                entry.Content.Width = Math.Max(160, ClientSize.Width - entry.Content.Left - gap);
            }
            pageSubtitle.AutoSize = false; pageSubtitle.AutoEllipsis = true;
            pageSubtitle.Size = new Size(Math.Max(120, Math.Min(pages[0].Content.Width, headerRightLimit - pageSubtitle.Left)), Math.Max(24, gap));
            ResumeLayout(true);
            Invalidate();
        }

        void SnapPageAnim()
        {
            if (pageAnimTimer != null) pageAnimTimer.Stop();
            if (layoutBasesCaptured)
            {
                if (animPage != null) animPage.Top = pageBaseTop;
                pageTitle.Left = titleBaseLeft;
                pageSubtitle.Left = subBaseLeft;
            }
            animPage = null;
        }

        public void SelectPage(int selected)
        {
            bool changed = selected != currentPage;
            currentPage = selected;
            if (layoutBasesCaptured) SnapPageAnim();
            for (int i = 0; i < pages.Count; i++)
            {
                bool active = i == selected;
                pages[i].Content.Visible = active;
                pages[i].Button.Selected = active;
            }
            pageTitle.Text = pages[selected].Title;
            pageSubtitle.Text = pages[selected].Subtitle;
            if (controlsPage != null) controlsPage.SetActive(Visible && pages[selected].Key == "controls");

            if (Visible && changed && layoutBasesCaptured)
            {
                const int DurationMs = 115;
                const int SlideY = 14;
                const int SlideX = 10;
                animPage = pages[selected].Content;
                animPage.Top = pageBaseTop + SlideY;
                pageTitle.Left = titleBaseLeft + SlideX;
                pageSubtitle.Left = subBaseLeft + SlideX;
                if (pageAnimTimer == null)
                {
                    pageAnimTimer = new System.Windows.Forms.Timer { Interval = 15 };
                    pageAnimTimer.Tick += delegate
                    {
                        if (IsDisposed || animPage == null) { if (pageAnimTimer != null) pageAnimTimer.Stop(); return; }
                        double t = Math.Min(1.0, pageAnimClock.Elapsed.TotalMilliseconds / DurationMs);
                        double e = UiMotion.EaseOutCubic(t);
                        animPage.Top = pageBaseTop + (int)Math.Round(SlideY * (1.0 - e));
                        int dx = (int)Math.Round(SlideX * (1.0 - e));
                        pageTitle.Left = titleBaseLeft + dx;
                        pageSubtitle.Left = subBaseLeft + dx;
                        if (t >= 1.0) SnapPageAnim();
                    };
                }
                pageAnimClock.Reset();
                pageAnimClock.Start();
                pageAnimTimer.Start();
            }
        }

        bool Ask(string text)
        {
            return MessageBox.Show(this, text, Brand.Name, MessageBoxButtons.YesNo, MessageBoxIcon.Question, MessageBoxDefaultButton.Button2) == DialogResult.Yes;
        }

        static Dictionary<string, string> ParseExtraMap(string raw)
        {
            Dictionary<string, string> map = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            foreach (string lineRaw in (raw ?? "").Split('\n'))
            {
                string line = lineRaw.Trim();
                int eq = line.IndexOf('=');
                if (eq <= 0 || line.StartsWith("#")) continue;
                string name = line.Substring(0, eq).Trim();
                if (!name.StartsWith("VICTORY_", StringComparison.OrdinalIgnoreCase)) name = "VICTORY_" + name;
                map[name.ToUpperInvariant()] = line.Substring(eq + 1).Trim();
            }
            return map;
        }

        void Count()
        {
            int n = 0;
            foreach (Opt o in trackedOptions)
                if (atStart[o.Key] != store.Get(o.Key, o.Otherwise)) n++;
            Dictionary<string, string> extraNow = ParseExtraMap(store.Get("extra", ""));
            foreach (KeyValuePair<string, string> p in extraAtStart)
            {
                string nowVal;
                extraNow.TryGetValue(p.Key, out nowVal);
                if (!string.Equals(p.Value, nowVal ?? "", StringComparison.OrdinalIgnoreCase)) n++;
            }
            foreach (KeyValuePair<string, string> p in extraNow)
            {
                if (!extraAtStart.ContainsKey(p.Key) && p.Value.Length > 0) n++;
            }
            if (n == 0)
            {
                waiting.Text = "Press F1 or Esc to return to the game. Live changes apply immediately.";
                waiting.ForeColor = Theme.Dim;
            }
            else
            {
                waiting.Text = n == 1
                    ? "1 changed setting takes effect after restarting the game."
                    : n + " changed settings take effect after restarting the game.";
                waiting.ForeColor = Theme.Gold;
            }
        }

        public void PrepareOpen()
        {
            Opacity = 1.0;
            SelectPage(0);
            Refill();
            if (controlsPage != null) controlsPage.SyncInputMode();
        }

        public void OnHide()
        {
            SnapPageAnim();
            settingsPage.SaveExtra();
            if (controlsPage != null) controlsPage.SetActive(false);
        }

        public void Refill() { settingsPage.Fill(); Count(); }
    }

    class CreditsForm : ScaledForm
    {
        public CreditsForm()
        {
            Text = "Ocean Drive - Credits";
            Theme.StyleWindow(this);
            BackColor = Theme.Back;
            ForeColor = Theme.Text;
            Font = Theme.Body;
            StartPosition = FormStartPosition.CenterParent;
            MinimumSize = new Size(560, 420);
            ClientSize = new Size(680, 600);
            WindowChrome.AttachDialogChrome(this, false, delegate { Close(); });
            Label heading = Theme.Label("Ocean Drive by SpaYco", Theme.Head, Theme.Text);
            heading.Location = new Point(24, 20); heading.AutoSize = true;
            WindowChrome.EnableDrag(this, false, heading);
            RichTextBox text = new RichTextBox();
            text.Location = new Point(24, 64); text.Size = new Size(632, 470);
            text.Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right;
            text.BackColor = Theme.Panel; text.ForeColor = Theme.Text; text.Font = Theme.Body;
            text.BorderStyle = BorderStyle.None; text.ReadOnly = true; text.DetectUrls = true;
            text.AccessibleName = "Contributors and third-party credits";
            using (Stream stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("OceanDrive.Credits"))
            using (StreamReader reader = new StreamReader(stream, Encoding.UTF8)) text.Text = reader.ReadToEnd();
            text.LinkClicked += delegate(object sender, LinkClickedEventArgs e)
            {
                Uri link;
                if (Uri.TryCreate(e.LinkText, UriKind.Absolute, out link) && link.Scheme == Uri.UriSchemeHttps)
                    Process.Start(new ProcessStartInfo(link.AbsoluteUri) { UseShellExecute = true });
            };
            Button close = Theme.Button("Close", false);
            close.Location = new Point(556, 550); close.Size = new Size(100, 30);
            close.Anchor = AnchorStyles.Bottom | AnchorStyles.Right;
            close.Click += delegate { Close(); };
            CancelButton = close;
            Controls.AddRange(new Control[] { heading, text, close });
        }
    }

    class MainForm : ScaledForm
    {
        readonly Store store = Store.Load();
        readonly Card card = Card.Detect();
        readonly string here = Path.GetDirectoryName(Application.ExecutablePath);
        readonly TextBox gameBox, streamlineBox, cacheBox, savesBox;
        readonly Label status;
        readonly SettingsPage settingsPage;
        readonly ControlsPage controlsPage;
        readonly List<LauncherPage> pages = new List<LauncherPage>();
        readonly List<NavButton> navigation = new List<NavButton>();
        readonly Panel shellSidebar, shellFooter, sidebarRule, headerRule, footerRule;
        readonly Label pageTitle, pageSubtitle, libraryState, libraryPath, versionLabel;
        readonly WindowCaptionButton winMinButton, winMaxButton, winCloseButton;
        readonly HeroBanner heroBanner;
        readonly PillBadge badgeRes, badgeUpscaler, badgeFg, badgeRt, badgeTrainer, badgeProfile;
        readonly Label updateStatus, updateVersion;
        readonly TextBox feedBox, releaseNotes;
        readonly ComboBox channelBox;
        readonly Button checkUpdates, installUpdate;
        readonly PlayCtaButton playButton;
        readonly NavButton updatesNav, trainerNav;
        readonly TrainerPage trainerHub;
        readonly ProgressBar updateProgress;
        System.Windows.Forms.Timer pageAnimTimer;
        readonly Stopwatch pageAnimClock = new Stopwatch();
        Panel animPage;
        int currentPage = -1;
        int pageBaseTop;
        int titleBaseLeft;
        int subBaseLeft;
        bool layoutBasesCaptured;
        ReleaseUpdate availableUpdate;
        bool updateBusy;
        bool installingUpdate;
        volatile bool cancelUpdate;
        readonly System.Windows.Forms.Timer watch = new System.Windows.Forms.Timer();

        CreditsForm credits;
        LoadingForm loading;
        MenuForm menu;
        Process game;          // the running title
        Process tool;          // a preparing tool
        volatile bool cancelled;
        StreamWriter log;
        string logPath = "";
        IntPtr window = IntPtr.Zero;
        bool quitting;

        string Victory { get { return Path.Combine(here, Settings.Diag(store) ? "victory-diag.exe" : "victory.exe"); } }

        readonly bool playAtOnce;
        readonly bool prepareOnly;
        readonly bool vehicleTrace;
        readonly bool titleBindings;
        readonly bool inputAudit;
        readonly bool saveAudit;
        readonly bool victyx;
        readonly bool reuseTableConstants;
        readonly bool nativeRootTables;
        readonly bool nativeComputeTables;
        readonly bool nativeIndirectDraws;
        readonly bool prepareSingleIndirect;
        readonly bool indirectBufferHint;
        readonly bool batchResourceRetire;
        readonly bool nativeSingleGraphics;
        readonly bool directRendering;
        readonly bool compiledRefresh;
        readonly bool disjointRefreshFront;
        readonly bool journalBatches;
        readonly bool stallBenchmark;
        readonly bool translateTiming;
        readonly bool nativePerformance;
        readonly bool syncGeometryUpload;
        readonly bool asyncGeometryUpload;
        readonly string texturePackage;
        readonly string geometryPackage;
        readonly string geometryCapture;
        readonly string nativeAssets;
        readonly bool compiledDetile;
        readonly bool directTextureUploads;
        readonly bool fragmentedTextureReads;
        readonly bool packedUploadFills;
        readonly bool streamUploads;
        readonly bool reuseVramBlocks;

        // Arguments: --game <folder or executable> sets the game folder; --play starts at once
        // with the saved settings (for a shortcut that skips this window); --prepare translates the
        // shaders and compiles the pipelines with the saved settings, then closes without starting
        // the game.
        public MainForm(string[] args)
        {
            for (int n = 0; n < args.Length; n++)
            {
                if (args[n] == "--play") playAtOnce = true;
                else if (args[n] == "--vehicle-trace") vehicleTrace = true;
                else if (args[n] == "--title-bindings") titleBindings = true;
                else if (args[n] == "--input-audit") inputAudit = true;
                else if (args[n] == "--save-audit") saveAudit = true;
                else if (args[n] == "--victyx") victyx = true;
                else if (args[n] == "--reuse-table-constants") reuseTableConstants = true;
                else if (args[n] == "--native-root-tables") nativeRootTables = true;
                else if (args[n] == "--native-compute-tables") nativeComputeTables = true;
                else if (args[n] == "--native-indirect-draws") nativeIndirectDraws = true;
                else if (args[n] == "--prepare-single-indirect") prepareSingleIndirect = true;
                else if (args[n] == "--indirect-buffer-hint") indirectBufferHint = true;
                else if (args[n] == "--batch-resource-retire") batchResourceRetire = true;
                else if (args[n] == "--native-single-graphics") nativeSingleGraphics = true;
                else if (args[n] == "--direct-rendering") directRendering = true;
                else if (args[n] == "--compiled-refresh") compiledRefresh = true;
                else if (args[n] == "--disjoint-refresh-front") disjointRefreshFront = true;
                else if (args[n] == "--journal-batches") journalBatches = true;
                else if (args[n] == "--stall-benchmark") stallBenchmark = true;
                else if (args[n] == "--translate-timing") translateTiming = true;
                else if (args[n] == "--native-performance") nativePerformance = true;
                else if (args[n] == "--native-assets")
                {
                    nativeAssets = n + 1 < args.Length && !args[n + 1].StartsWith("--", StringComparison.Ordinal) ? args[++n] : "";
                    nativePerformance = true;
                }
                else if (args[n] == "--sync-geometry-upload") syncGeometryUpload = true;
                else if (args[n] == "--async-geometry-upload") asyncGeometryUpload = true;
                else if (args[n] == "--texture-package" && n + 1 < args.Length) texturePackage = args[++n];
                else if (args[n] == "--geometry-package" && n + 1 < args.Length) geometryPackage = args[++n];
                else if (args[n] == "--geometry-capture")
                    geometryCapture = n + 1 < args.Length && !args[n + 1].StartsWith("--", StringComparison.Ordinal) ? args[++n] : "";
                else if (args[n] == "--compiled-detile") compiledDetile = true;
                else if (args[n] == "--direct-texture-uploads") directTextureUploads = true;
                else if (args[n] == "--fragmented-texture-reads") fragmentedTextureReads = true;
                else if (args[n] == "--packed-upload-fills") packedUploadFills = true;
                else if (args[n] == "--stream-uploads") streamUploads = true;
                else if (args[n] == "--reuse-vram-blocks") reuseVramBlocks = true;
                else if (args[n] == "--prepare") { playAtOnce = true; prepareOnly = true; }
                else if (args[n] == "--game" && n + 1 < args.Length)
                {
                    string given = args[++n];
                    string exe = File.Exists(given) ? given : Directory.Exists(given) ? Settings.FindExecutable(given) : null;
                    if (exe != null) { store.Set("game_exe", Path.GetFullPath(exe)); store.Save(); }
                }
            }
            SuspendLayout();
            Text = Brand.Title;
            Theme.StyleWindow(this);
            FormBorderStyle = FormBorderStyle.None;
            MaximizeBox = true;
            MinimizeBox = true;
            StartPosition = FormStartPosition.CenterScreen;
            BackColor = Theme.Back;
            AutoScaleMode = AutoScaleMode.None;
            ClientSize = new Size(1240, 820);
            MinimumSize = new Size(980, 640);
            WindowChrome.PaintFrameBorder(this, Theme.BorderBright);
            Panel sidebar = new Panel { BackColor = Theme.Surface, Location = Point.Empty, Size = new Size(248, 820) };
            shellSidebar = sidebar;
            PictureBox mark = new PictureBox { Image = Brand.AppIcon.ToBitmap(), SizeMode = PictureBoxSizeMode.Zoom,
                Location = new Point(20, 22), Size = new Size(34, 34) };
            sidebar.Controls.Add(mark);
            Label name = Theme.Label("OCEAN DRIVE", Scaling.Font("Bahnschrift SemiBold", 14f, FontStyle.Bold), Theme.Text);
            name.Location = new Point(62, 20); sidebar.Controls.Add(name);
            Label byline = Theme.Label("by SpaYco", Theme.Small, Theme.Dim);
            byline.Location = new Point(64, 44); sidebar.Controls.Add(byline);
            Panel brandRule = new Panel { BackColor = Theme.Border, Location = new Point(18, 72), Size = new Size(212, 1) };
            sidebar.Controls.Add(brandRule);

            int navY = 86;
            string[] pageDefs = {
                "play|MAIN|Play|\u25B6|Your game library, live hardware status, and quick launch.",
                "graphics|CUSTOMIZE|Graphics & system|\u2699|Configure display, upscaling, HUD, and performance presets.",
                "controls|CUSTOMIZE|Controls|\u2328|Test your controller, keyboard & mouse, and customize keybindings.",
                "trainer|CUSTOMIZE|Trainer|\u26A1|Kerosene Mod Menu & Trainer (ACDevkit) \u2014 F7 in-game.",
                "files|SYSTEM|Files|\u25A3|Manage your game folder, Streamline, cache, and shortcuts.",
                "updates|SYSTEM|Updates|\u21BB|Check for signed launcher and runtime releases.",
                "changelog|SYSTEM|Changelog|\u2630|Recent changes and milestones in Ocean Drive."
            };
            string currentGroup = "";
            for (int i = 0; i < pageDefs.Length; i++)
            {
                string[] parts = pageDefs[i].Split('|');
                if (parts[1] != currentGroup)
                {
                    if (currentGroup.Length > 0) navY += 10;
                    currentGroup = parts[1];
                    Label grp = Theme.Label(currentGroup, Theme.Kicker, Theme.Muted);
                    grp.Location = new Point(22, navY);
                    sidebar.Controls.Add(grp);
                    navY += 20;
                }

                int selected = i;
                NavButton nav = new NavButton();
                nav.Text = parts[2];
                nav.Glyph = parts[3];
                nav.Location = new Point(18, navY);
                nav.Size = new Size(212, 36);
                nav.AccessibleName = parts[2];
                nav.Click += delegate { SelectPage(selected); };
                navigation.Add(nav);
                sidebar.Controls.Add(nav);
                if (parts[0] == "updates") updatesNav = nav;
                if (parts[0] == "trainer") trainerNav = nav;

                Panel content = new Panel
                {
                    Location = new Point(284, 108),
                    Size = new Size(920, 600),
                    BackColor = Theme.Back,
                    AutoScroll = true,
                    Visible = false
                };
                Controls.Add(content);

                pages.Add(new LauncherPage
                {
                    Key = parts[0],
                    Group = parts[1],
                    Title = parts[2],
                    Subtitle = parts[4],
                    Glyph = parts[3],
                    Button = nav,
                    Content = content
                });
                navY += 40;
            }

            Panel toolsRule = new Panel { BackColor = Theme.Border, Location = new Point(18, navY + 8), Size = new Size(212, 1) };
            sidebar.Controls.Add(toolsRule);
            Label toolsLabel = Theme.Label("TOOLS & LINKS", Theme.Kicker, Theme.Muted);
            toolsLabel.Location = new Point(22, navY + 20);
            sidebar.Controls.Add(toolsLabel);
            int toolY = navY + 42;

            SidebarActionButton uploadLogs = new SidebarActionButton
            {
                Text = "Upload logs",
                Glyph = "\u2191",
                AccentColor = Theme.Good,
                Location = new Point(18, toolY),
                Size = new Size(212, 34),
                AccessibleName = "Upload logs"
            };
            uploadLogs.Click += delegate { using (UploadLogsForm f = new UploadLogsForm(store, card)) f.ShowDialog(this); };
            sidebar.Controls.Add(uploadLogs);

            SidebarActionButton creditsButton = new SidebarActionButton
            {
                Text = "Credits",
                Glyph = "\u2605",
                AccentColor = Theme.Gold,
                Location = new Point(18, toolY + 40),
                Size = new Size(212, 34),
                AccessibleName = "Credits"
            };
            creditsButton.Click += delegate { ShowCredits(); };
            sidebar.Controls.Add(creditsButton);

            SidebarActionButton follow = new SidebarActionButton
            {
                Text = "Follow SpaYco on X",
                Glyph = "X",
                AccentColor = Theme.Accent,
                Location = new Point(18, toolY + 80),
                Size = new Size(212, 34),
                AccessibleName = "Follow SpaYco on X"
            };
            follow.Click += delegate { Process.Start("https://x.com/SpaYco"); };
            sidebar.Controls.Add(follow);

            LogoLinkCard stopKillingGames = new LogoLinkCard
            {
                Text = "Stop Killing Games",
                Logo = Draw.LoadResourceImage("OceanDrive.StopKillingGamesLogo"),
                AccentColor = Theme.Gold,
                Location = new Point(18, toolY + 122),
                Size = new Size(212, 62),
                AccessibleName = "Visit Stop Killing Games"
            };
            stopKillingGames.Click += delegate { Process.Start("https://www.stopkillinggames.com/"); };
            sidebar.Controls.Add(stopKillingGames);

            LogoLinkCard freePalestine = new LogoLinkCard
            {
                Text = "Free Palestine",
                Logo = Draw.LoadResourceImage("OceanDrive.FreePalestineLogo"),
                AccentColor = Theme.Good,
                Location = new Point(18, toolY + 192),
                Size = new Size(212, 62),
                AccessibleName = "Free Palestine \u2014 Support Palestinian Humanitarian Aid (PCRF)"
            };
            freePalestine.Click += delegate { Process.Start("https://www.pcrf.net/"); };
            sidebar.Controls.Add(freePalestine);
            Label version = Theme.Label("Ocean Drive v" + Updates.Version, Theme.Small, Theme.Muted);
            version.Location = new Point(22, 778); sidebar.Controls.Add(version);
            versionLabel = version;
            Controls.Add(sidebar);

            sidebarRule = new Panel { BackColor = Theme.Border, Location = new Point(248, 0), Size = new Size(1, 820) };
            Controls.Add(sidebarRule);

            pageTitle = Theme.Label("Play", Theme.Head, Theme.Text);
            pageTitle.Location = new Point(284, 22); Controls.Add(pageTitle);
            pageSubtitle = Theme.Label("", Theme.Body, Theme.Dim);
            pageSubtitle.Location = new Point(286, 58); Controls.Add(pageSubtitle);
            headerRule = new Panel { BackColor = Theme.Border, Location = new Point(284, 92), Size = new Size(920, 1) };
            Controls.Add(headerRule);

            winCloseButton = new WindowCaptionButton(WindowCaptionKind.Close) { Location = new Point(1192, 12) };
            winCloseButton.Click += delegate { Close(); };
            winMaxButton = new WindowCaptionButton(WindowCaptionKind.Maximize) { Location = new Point(1152, 12) };
            winMaxButton.Click += delegate
            {
                WindowState = WindowState == FormWindowState.Maximized ? FormWindowState.Normal : FormWindowState.Maximized;
            };
            winMinButton = new WindowCaptionButton(WindowCaptionKind.Minimize) { Location = new Point(1112, 12) };
            winMinButton.Click += delegate { WindowState = FormWindowState.Minimized; };
            Controls.AddRange(new Control[] { winMinButton, winMaxButton, winCloseButton });
            winMinButton.BringToFront();
            winMaxButton.BringToFront();
            winCloseButton.BringToFront();
            WindowChrome.EnableDrag(this, true, this, sidebar, mark, name, byline, pageTitle, pageSubtitle);

            // Page 0: Home / Play
            Panel homePage = pages[0].Content;
            heroBanner = new HeroBanner
            {
                Location = new Point(0, 2),
                Size = new Size(880, 186),
                VersionText = Updates.Version,
                GpuText = card.Name.Length > 0 ? card.Name : "Graphics adapter not detected"
            };
            homePage.Controls.Add(heroBanner);

            GamingCard libraryCard = new GamingCard
            {
                Location = new Point(0, 204),
                Size = new Size(880, 112),
                AccentStripe = Theme.Accent
            };
            libraryState = Theme.Label("", Scaling.Font("Segoe UI Semibold", 13.5f, FontStyle.Bold), Theme.Text);
            libraryState.Location = new Point(22, 18); libraryCard.Controls.Add(libraryState);
            libraryPath = new Label
            {
                Font = Theme.Body, ForeColor = Theme.Dim, BackColor = Theme.Panel,
                Location = new Point(22, 48), Size = new Size(630, 44), AutoEllipsis = true
            };
            libraryCard.Controls.Add(libraryPath);
            Button chooseGame = Theme.Button("Change game folder", false);
            chooseGame.Location = new Point(676, 38); chooseGame.Size = new Size(182, 36);
            chooseGame.Click += delegate { PickGame(); }; libraryCard.Controls.Add(chooseGame);
            homePage.Controls.Add(libraryCard);

            GamingCard setupCard = new GamingCard
            {
                Location = new Point(0, 332),
                Size = new Size(880, 192),
                AccentStripe = Theme.Cyan
            };
            Label setupHeading = Theme.Label("ACTIVE CONFIGURATION", Theme.Kicker, Theme.Cyan);
            setupHeading.Location = new Point(22, 18); setupCard.Controls.Add(setupHeading);
            Button tuneButton = Theme.Button("Tune graphics", false);
            tuneButton.Location = new Point(590, 12); tuneButton.Size = new Size(130, 28);
            tuneButton.Click += delegate { SelectPageByKey("graphics"); }; setupCard.Controls.Add(tuneButton);
            Button openTrainerButton = Theme.Button("Open trainer", false);
            openTrainerButton.Location = new Point(728, 12); openTrainerButton.Size = new Size(130, 28);
            openTrainerButton.Click += delegate { SelectPageByKey("trainer"); }; setupCard.Controls.Add(openTrainerButton);

            badgeRes = new PillBadge { Location = new Point(22, 52), Size = new Size(270, 54) };
            badgeUpscaler = new PillBadge { Location = new Point(305, 52), Size = new Size(270, 54) };
            badgeFg = new PillBadge { Location = new Point(588, 52), Size = new Size(270, 54) };
            badgeRt = new PillBadge { Location = new Point(22, 118), Size = new Size(270, 54) };
            badgeTrainer = new PillBadge { Location = new Point(305, 118), Size = new Size(270, 54) };
            badgeProfile = new PillBadge { Location = new Point(588, 118), Size = new Size(270, 54) };
            setupCard.Controls.AddRange(new Control[] { badgeRes, badgeUpscaler, badgeFg, badgeRt, badgeTrainer, badgeProfile });
            homePage.Controls.Add(setupCard);
            homePage.AutoScrollMinSize = new Size(0, setupCard.Bottom + 18);

            if (!store.Has("resolution") && card.Gb > 0 && card.Gb < 11) store.Set("resolution", "1080");
            if (!store.Has("dlss") && Settings.StreamlineDir(store).Length == 0) FindStreamline();

            // Page 1: Graphics & System
            settingsPage = new SettingsPage(store, card, pages[1].Content);
            settingsPage.Changed += delegate { ShowPaths(); };
            settingsPage.RecommendRequested += delegate
            {
                if (Recommended.Ask(this, store, card, false)) { settingsPage.Fill(); ShowPaths(); status.Text = "Recommended settings applied."; }
            };

            // Page 2: Controls Hub
            controlsPage = new ControlsPage(this, store, pages[2].Content);
            controlsPage.InputModeChanged += delegate { settingsPage.Fill(); ShowPaths(); };

            // Page 3: Trainer Hub
            trainerHub = new TrainerPage(store, pages[3].Content);
            trainerHub.Changed += delegate { RefreshDashboard(); };

            // Page 4: Files
            Panel filesPage = pages[4].Content;
            GamingCard pathsCard = new GamingCard { Location = new Point(0, 4), Size = new Size(880, 434), AccentStripe = Theme.Cyan, TopStripe = true };
            Label pathsHead = Theme.Label("STORAGE & DIRECTORIES", Theme.Kicker, Theme.Cyan);
            pathsHead.Location = new Point(22, 16); pathsCard.Controls.Add(pathsHead);
            gameBox = PathRow("Game folder", 22, 44, 836, PickGame, pathsCard);
            streamlineBox = PathRow("NVIDIA Streamline", 22, 132, 836, PickStreamline, pathsCard);
            cacheBox = PathRow("Shader & pipeline cache", 22, 220, 836, PickCache, pathsCard);
            savesBox = PathRow("Saves folder", 22, 308, 836, PickSaves, pathsCard);
            Label ownCopy = Theme.Label("Ocean Drive updates never include or replace your game files.", Theme.Small, Theme.Dim);
            ownCopy.Location = new Point(22, 396); pathsCard.Controls.Add(ownCopy);
            filesPage.Controls.Add(pathsCard);

            GamingCard actionsCard = new GamingCard { Location = new Point(0, 452), Size = new Size(880, 96), AccentStripe = Theme.Accent };
            Label actionsHead = Theme.Label("QUICK ACTIONS", Theme.Kicker, Theme.Accent);
            actionsHead.Location = new Point(22, 14); actionsCard.Controls.Add(actionsHead);

            SidebarActionButton logs = new SidebarActionButton
            {
                Text = "Open logs folder",
                Glyph = "\u2261",
                AccentColor = Theme.Cyan,
                Location = new Point(22, 40),
                Size = new Size(266, 40),
                AccessibleName = "Open logs folder"
            };
            logs.Click += delegate { Directory.CreateDirectory(Store.LogDir); Process.Start("explorer.exe", "\"" + Store.LogDir + "\""); };
            actionsCard.Controls.Add(logs);

            SidebarActionButton openSaves = new SidebarActionButton
            {
                Text = "Open saves folder",
                Glyph = "\u25A3",
                AccentColor = Theme.Good,
                Location = new Point(304, 40),
                Size = new Size(266, 40),
                AccessibleName = "Open saves folder"
            };
            openSaves.Click += delegate
            {
                string savesDir = Settings.SavesDir(store);
                if (savesDir.Length == 0) savesDir = Settings.DefaultSavesDir(store);
                Directory.CreateDirectory(savesDir);
                Process.Start("explorer.exe", "\"" + savesDir + "\"");
            };
            actionsCard.Controls.Add(openSaves);

            SidebarActionButton shortcut = new SidebarActionButton
            {
                Text = "Create desktop shortcut",
                Glyph = "\u2605",
                AccentColor = Theme.Gold,
                Location = new Point(586, 40),
                Size = new Size(272, 40),
                AccessibleName = "Create desktop shortcut"
            };
            shortcut.Click += delegate { status.Text = MakeShortcut() ? "Desktop shortcut created." : "Could not create the shortcut. Try moving Ocean Drive to a writable folder."; };
            actionsCard.Controls.Add(shortcut);
            filesPage.Controls.Add(actionsCard);
            filesPage.AutoScrollMinSize = new Size(0, actionsCard.Bottom + 16);

            // Page 5: Updates
            Panel updatesPage = pages[5].Content;
            GamingCard updateCard = new GamingCard { Location = new Point(0, 4), Size = new Size(880, 338), AccentStripe = Theme.Accent, TopStripe = true };
            Label updateHead = Theme.Label("RELEASE STATUS", Theme.Kicker, Theme.Accent);
            updateHead.Location = new Point(22, 16); updateCard.Controls.Add(updateHead);
            updateVersion = Theme.Label("Installed: Ocean Drive " + Updates.Version, Scaling.Font("Segoe UI Semibold", 14.5f, FontStyle.Bold), Theme.Text);
            updateVersion.Location = new Point(22, 40); updateCard.Controls.Add(updateVersion);
            updateStatus = new Label { Font = Theme.Body, ForeColor = Theme.Dim, BackColor = Theme.Panel, Location = new Point(22, 72), Size = new Size(836, 42),
                Text = "Check for a newer release. Your settings and game files stay in place." };
            updateCard.Controls.Add(updateStatus);
            checkUpdates = Theme.Button("Check for updates", false);
            checkUpdates.Location = new Point(22, 124); checkUpdates.Size = new Size(176, 36);
            checkUpdates.Click += delegate { CheckForUpdates(false); }; updateCard.Controls.Add(checkUpdates);
            installUpdate = Theme.Button("Download & install", true);
            installUpdate.Location = new Point(212, 124); installUpdate.Size = new Size(196, 36); installUpdate.Enabled = false;
            installUpdate.Click += delegate
            {
                if (installingUpdate) { cancelUpdate = true; installUpdate.Enabled = false; updateStatus.Text = "Canceling download..."; }
                else DownloadUpdate();
            };
            updateCard.Controls.Add(installUpdate);
            updateProgress = new ProgressBar { Location = new Point(22, 170), Size = new Size(836, 6), Visible = false };
            updateCard.Controls.Add(updateProgress);
            Label notesHead = Theme.Label("RELEASE NOTES", Theme.Kicker, Theme.Muted);
            notesHead.Location = new Point(22, 186); updateCard.Controls.Add(notesHead);
            releaseNotes = new TextBox { Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Vertical,
                BorderStyle = BorderStyle.FixedSingle, Font = Theme.Body, BackColor = Theme.Surface, ForeColor = Theme.Text,
                Location = new Point(22, 208), Size = new Size(836, 112), Text = "Release notes will appear here when an update is available." };
            updateCard.Controls.Add(releaseNotes);
            updatesPage.Controls.Add(updateCard);

            GamingCard feedCard = new GamingCard { Location = new Point(0, 356), Size = new Size(880, 224), AccentStripe = Theme.Cyan };
            Label channelLabel = Theme.Label("RELEASE CHANNEL", Theme.Kicker, Theme.Cyan);
            channelLabel.Location = new Point(22, 16); feedCard.Controls.Add(channelLabel);
            channelBox = new ComboBox
            {
                DropDownStyle = ComboBoxStyle.DropDownList,
                DrawMode = DrawMode.OwnerDrawFixed,
                FlatStyle = FlatStyle.Flat,
                Location = new Point(22, 40),
                Size = new Size(260, 30),
                BackColor = Theme.Surface,
                ForeColor = Theme.Text,
                Font = Theme.Body,
                AccessibleName = "Release channel"
            };
            channelBox.DrawItem += Theme.DrawOption;
            channelBox.Items.AddRange(new object[] { "Stable (recommended)", "Beta (latest builds)" });
            channelBox.SelectedIndex = Updates.CurrentChannel(store) == Updates.ChannelBeta ? 1 : 0;
            channelBox.SelectedIndexChanged += delegate
            {
                string channel = channelBox.SelectedIndex == 1 ? Updates.ChannelBeta : Updates.ChannelStable;
                store.Set("update_channel", channel);
                string nextFeed = Updates.FeedForChannel(feedBox.Text.Trim(), channel);
                feedBox.Text = nextFeed;
                store.Set("update_feed", nextFeed);
                store.Save();
                if (!updateBusy && Visible) CheckForUpdates(false);
            };
            feedCard.Controls.Add(channelBox);
            Label channelHint = new Label { Text = "Stable tracks tagged stable releases. Beta always tracks the latest build.",
                Font = Theme.Small, ForeColor = Theme.Dim, BackColor = Theme.Panel, Location = new Point(296, 46), Size = new Size(562, 24) };
            feedCard.Controls.Add(channelHint);
            Label feedLabel = Theme.Label("UPDATE FEED", Theme.Kicker, Theme.Cyan);
            feedLabel.Location = new Point(22, 82); feedCard.Controls.Add(feedLabel);
            feedBox = new TextBox { Location = new Point(22, 106), Size = new Size(836, 28), BackColor = Theme.Surface,
                ForeColor = Theme.Text, Font = Theme.Body, Text = Updates.CurrentFeed(store), AccessibleName = "Trusted HTTPS update feed" };
            feedCard.Controls.Add(feedBox);
            Label feedHint = new Label { Text = "Use SpaYco's official feed, or a mirror you trust. The feed controls which software is installed.",
                Font = Theme.Small, ForeColor = Theme.Dim, BackColor = Theme.Panel, Location = new Point(22, 142), Size = new Size(836, 24) };
            feedCard.Controls.Add(feedHint);
            ToggleSwitch autoUpdates = new ToggleSwitch { Location = new Point(22, 180), OnColor = Theme.Cyan,
                Checked = store.Get("auto_updates", "1") == "1", AccessibleName = "Check for updates when launcher opens" };
            autoUpdates.CheckedChanged += delegate { store.Set("auto_updates", autoUpdates.Checked ? "1" : "0"); store.Save(); };
            feedCard.Controls.Add(autoUpdates);
            Label autoUpdatesLabel = Theme.Label("Auto-check for updates when Ocean Drive opens", Theme.Body, Theme.Text);
            autoUpdatesLabel.Location = new Point(78, 183); feedCard.Controls.Add(autoUpdatesLabel);
            updatesPage.Controls.Add(feedCard);
            updatesPage.AutoScrollMinSize = new Size(0, feedCard.Bottom + 16);

            // Page 6: Changelog
            BuildChangelog(pages[6].Content);

            // Bottom Play Dock
            Panel footer = new Panel { BackColor = Theme.Surface, Location = new Point(249, 728), Size = new Size(991, 92) };
            shellFooter = footer;
            footerRule = new Panel { BackColor = Theme.Border, Location = Point.Empty, Size = new Size(991, 1) };
            footer.Controls.Add(footerRule);
            status = new Label { Font = Theme.Small, ForeColor = Theme.Dim, BackColor = Theme.Surface,
                Location = new Point(36, 18), Size = new Size(640, 56),
                Text = "Settings save automatically. Press F1 while playing to tune live options." };
            footer.Controls.Add(status);
            playButton = new PlayCtaButton { Text = "Play game", Sublabel = "", Location = new Point(700, 18), Size = new Size(256, 56) };
            playButton.Click += delegate { Play(); }; footer.Controls.Add(playButton);
            Controls.Add(footer); AcceptButton = playButton;
            SelectPage(0);
            watch.Interval = 40;
            watch.Tick += delegate { Watch(); };
            Shown += delegate { FirstStart(); };
            FormClosing += delegate(object sender, FormClosingEventArgs e)
            {
                SnapPageAnim();
                settingsPage.SaveExtra();
                if (installingUpdate) { e.Cancel = true; status.Text = "Please wait for the update operation to finish."; }
                else if (game != null && !quitting) { e.Cancel = true; controlsPage.SetActive(false); Hide(); }
                else
                {
                    controlsPage.StopPolling();
                    if (pageAnimTimer != null) { pageAnimTimer.Dispose(); pageAnimTimer = null; }
                }
            };
            ShowPaths();
            settingsPage.Fill();
            ResumeLayout(true);
            UiMotion.AttachEntrance(this, 140, 10);
        }

        void ShowCredits()
        {
            if (credits == null || credits.IsDisposed) { credits = new CreditsForm(); credits.Show(this); }
            else credits.Activate();
        }

        void ApplyShellLayout()
        {
            if (shellSidebar == null || shellFooter == null || pages.Count == 0) return;
            SnapPageAnim();
            if (!layoutBasesCaptured)
            {
                layoutBasesCaptured = true;
                pageBaseTop = pages[0].Content.Top;
                titleBaseLeft = pageTitle.Left;
                subBaseLeft = pageSubtitle.Left;
            }
            SuspendLayout();
            AutoScroll = false; AutoScrollMinSize = Size.Empty;
            shellSidebar.Height = Math.Max(120, ClientSize.Height - 2);
            shellSidebar.Top = 1;
            if (versionLabel != null)
                versionLabel.Top = Math.Max(80, shellSidebar.Height - Math.Max(42, versionLabel.Height * 2 + 8));
            sidebarRule.Left = shellSidebar.Right;
            sidebarRule.Top = 2;
            sidebarRule.Height = Math.Max(120, ClientSize.Height - 4);
            shellFooter.Left = sidebarRule.Right;
            shellFooter.Top = Math.Max(80, ClientSize.Height - shellFooter.Height - 1);
            shellFooter.Width = Math.Max(160, ClientSize.Width - shellFooter.Left - 1);
            footerRule.Width = shellFooter.Width;
            int gap = Math.Max(20, shellSidebar.Width / 7);
            int btnGap = Math.Max(4, winCloseButton.Width / 5);
            int capPad = Math.Max(10, winCloseButton.Width / 3);
            winCloseButton.Top = Math.Max(8, winCloseButton.Height / 3);
            winMaxButton.Top = winCloseButton.Top;
            winMinButton.Top = winCloseButton.Top;
            winCloseButton.Left = Math.Max(capPad, ClientSize.Width - capPad - winCloseButton.Width);
            winMaxButton.Left = winCloseButton.Left - btnGap - winMaxButton.Width;
            winMinButton.Left = winMaxButton.Left - btnGap - winMinButton.Width;
            winMaxButton.Kind = WindowState == FormWindowState.Maximized ? WindowCaptionKind.Restore : WindowCaptionKind.Maximize;

            int headerRightLimit = Math.Max(200, winMinButton.Left - gap / 2);
            pageTitle.MaximumSize = new Size(Math.Max(120, headerRightLimit - pageTitle.Left), 0);
            playButton.Left = shellFooter.Width - gap - playButton.Width;
            status.Width = Math.Max(40, playButton.Left - status.Left - gap);
            headerRule.Width = Math.Max(160, ClientSize.Width - headerRule.Left - gap);
            foreach (LauncherPage entry in pages)
            {
                entry.Content.Height = Math.Max(80, shellFooter.Top - entry.Content.Top - gap / 2);
                entry.Content.Width = Math.Max(160, ClientSize.Width - entry.Content.Left - gap);
            }
            pageSubtitle.AutoSize = false; pageSubtitle.AutoEllipsis = true;
            pageSubtitle.Size = new Size(Math.Max(120, Math.Min(pages[0].Content.Width, headerRightLimit - pageSubtitle.Left)), Math.Max(24, gap));
            shellSidebar.AutoScroll = true;
            ResumeLayout(true);
            Invalidate();
        }

        protected override void OnLoad(EventArgs e)
        {
            base.OnLoad(e);
            // Scale once, then fit the shell to the actual work area. Scroll the pages,
            // rather than hiding the Play button below a whole-window scrollbar.
            ApplyShellLayout();
        }

        protected override void OnSizeChanged(EventArgs e)
        {
            base.OnSizeChanged(e);
            ApplyShellLayout();
        }

        static void BuildChangelog(Panel page)
        {
            string[][] releases = new string[][] {
                new string[] {
                    "v0.9.42",
                    "Local RT Shadow & Headlight Fixes, GPU/Audio Upgrades, Radeon Safeguards (Beta Release)",
                    "- Local RT shadows & headlights: Fixed 8x8 blocky shadow edges (poolTex1 linear/4:4 encoding), checkerboard headlight stippling & missing linear poolTex1 writes (559d9f01, 4e816e1e), and moving-light 9-tap denoiser 1/9 normalization (b1eb5db3, c0782359).\n" +
                    "- Shaders & GPU runtime: Added exact dynamic mesh output counts (VICTORY_MESH_EXACT), bit-exact fast SM 6.6 FP16 narrowing (VICTORY_F16_NATIVE), opt-in submit-ahead & deferred command lists, zero-copy GPU_UPLOAD heapfeed/buffers, GPU compute BC detiling, culling pipeline sync guard, Blackwell Tier 2 Adaptive VRS, and opt-in DLSS-RR / Reflex 2 / XeSS / XeFG hooks.\n" +
                    "- AMD Radeon compatibility: Unified generation policy, D3D12 PSO SEH crash safeguard for amdxc64.dll, remap copy sync, car-glass generation gating, and Wave32 local RT shadow reduction fixes.\n" +
                    "- Audio & Launcher: Hardened audio under heavy load (MMCSS Pro Audio, parallel XMA decode, zero-alloc Opus, SoA DSP), added the Experiments settings tab, and defaulted DLSS Off with a performance warning when enabling.\n" +
                    "- Note: Because victory-shader and shader replacements were updated, first launch may re-translate affected cached shaders once. Published to the Beta channel (Stable remains on v0.9.41)."
                },
                new string[] {
                    "v0.9.41",
                    "Free Palestine Sidebar Link & Shader Safety Promotion (Stable Release)",
                    "- Launcher: Added a clickable Free Palestine card below Stop Killing Games with embedded logo linking to Palestine Children's Relief Fund (pcrf.net).\n" +
                    "- Includes the v0.9.40 victory-shader narrow_raw_loads unreachable-block / lane-shift safety fix (f6a13e2).\n" +
                    "- Promoted to the Stable release channel."
                },
                new string[] {
                    "v0.9.40",
                    "Shader Narrow-Load Safety Fix (Beta Release)",
                    "- victory-shader: Fixed narrow_raw_loads (f6a13e2) to skip unreachable blocks and guard lane shifts (lane >= lane_shift[src]), eliminating potential debug underflow panics and release lane-index wraps during shader translation.\n" +
                    "- Note: Because victory-shader was updated, first launch may re-translate affected cached shaders once. All 111 live-verified shader replacements remain intact. Published to the Beta channel (Stable remains on v0.9.39)."
                },
                new string[] {
                    "v0.9.39",
                    "Always-On Ultimate Edition (Stable Release)",
                    "- Launcher: Always launches the game with the Ultimate Edition entitlement (VICTORY_OWNED=9PN4LLBR8RCH), excluded from the shader translation cache stamp so existing shader caches remain intact.\n" +
                    "- GPU diagnostics: Added opt-in VICTORY_PIX_MARKERS=1 D3D12 event markers (348b728; zero overhead when unset).\n" +
                    "- Promoted to the Stable release channel."
                },
                new string[] {
                    "v0.9.38",
                    "LDS Barrier Elision & Upstream Stability Promotion (Stable Release)",
                    "- victory-shader: Generalized Wave64->32 LDS phase barrier elision (LdsPhase 4-state CFG lattice) and automatic own_barriers qualification, eliminating redundant group barriers across phased LDS compute shaders (up to 4.9x faster on heavy LDS compute passes) with smoother 1% lows and frame pacing.\n" +
                    "- Includes all verified v0.9.37 upstream larp / larpcity (GPL-3.0-or-later) stability, frame-pacing, and shader ports (#5145, #4584, #4293, #4014, #4477, #4434, #4178, #4726).\n" +
                    "- Note: Because victory-shader was updated, first launch may re-translate affected cached shaders once. All 111 live-verified shader replacements remain intact. Promoted to the Stable release channel."
                },
                new string[] {
                    "v0.9.37",
                    "Upstream Stability, Frame-Pacing & Shader Ports (Beta Release)",
                    "- Stability & correctness (ported from upstream larp / larpcity under GPL-3.0-or-later): Clear retired staged descriptors and descriptor shifts before returning slots to the heap (#5145), honor f16 interpolation op_sel[3]/clamp/omod modifiers in v_interp_p2_f16 (#4584), refuse VALU scalar destination codes >= 128 cleanly in IR building (#4293), and preserve all four DirectStorage priority classes including realtime (#4014).\n" +
                    "- Performance & frame-pacing (ported from upstream larp / larpcity under GPL-3.0-or-later): Replace the title's busy-wait fence spin with WaitOnAddress woken by WakeByAddressAll (#4477), deduplicate new shader compilation across host pipeline workers (#4434), and cache heap_buffers published spans while tracking unwatched copies monotonically per shadow without leaking stale snapshots (#4178, #4726).\n" +
                    "- Note: Because victory-shader was updated, first launch may re-translate affected cached shaders once. All 111 live-verified shader replacements remain intact. Published to the Beta channel (Stable remains on v0.9.36)."
                },
                new string[] {
                    "v0.9.36",
                    "Crouch & KBM Input Fixes + Gamified Launcher Promotion (Stable Release)",
                    "- Input & Crouch fix: Restored Crouch (Ctrl / B), left/right modifier matching (Ctrl/Shift/Alt), vehicle/aircraft context handling, radial wheel mouse/scroll navigation, and mouselook improvements.\n" +
                    "- Includes all verified v0.9.32-v0.9.35 upgrades: shader compiler & GPU queue optimizations, frameless gamified launcher & F1 overlay, controller F1 support, resumable HTTP Range updates with automatic folder cleanup, and shareable JSON settings.\n" +
                    "- Promoted to the Stable release channel."
                },
                new string[] {
                    "v0.9.35",
                    "Shareable JSON Settings Export & Import (Beta Release)",
                    "- Graphics & system: Added Copy JSON, Paste JSON, Save JSON..., and Import JSON... controls (in both the launcher and the in-game F1 overlay) so players can easily share and apply settings.\n" +
                    "- Safe portability: Exports all graphics/system options and VICTORY_* tuning switches while automatically stripping machine-local paths (game folder, Streamline, cache, saves) and validating imported values.\n" +
                    "- Published to the Beta channel."
                },
                new string[] {
                    "v0.9.34",
                    "Frameless Gamified UI, Resumable Updates & Controller F1 Overlay (Beta Release)",
                    "- Updater: Added HTTP Range resume and automatic retry for interrupted downloads (progress is saved so drops never restart from 0%), plus automatic cleanup of old update staging and backup folders.\n" +
                    "- Frameless gamified chrome: Replaced stock Windows frames with in-app Minimize, Maximize/Restore, and Close controls across the main launcher, unified Play loading screen, and dialogs, with composited rendering and snappy entrance/page animations.\n" +
                    "- In-game F1 overlay: Fixed F1 not opening when playing on controller, and redesigned the F1 overlay to match the launcher UI (Graphics & system + Controls). Published to the Beta channel."
                },
                new string[] {
                    "v0.9.33",
                    "Shader Compiler & GPU Queue Optimizations (Beta Release)",
                    "- victory-shader: Added post-descriptor-placement raw load coalescing, skipped wave_base() LDS setup for <=32-thread groups, and enabled automatic wave_local Wave32 lowering (9ab93c2).\n" +
                    "- victory-gpu: Tightened root signature static flags, triple-buffered swapchain with early copy-fence kickoff and behind_copies/twin_in guards, raised MOST_PENDING_CLOSES to 256, and merged redundant intra-call global barriers (9ab93c2, 58d4718).\n" +
                    "- Keeps all 111 live-verified shader replacements untouched; first launch re-translates affected cached pipelines once. Published to the Beta channel."
                },
                new string[] {
                    "v0.9.32",
                    "Re-add Live-Verified Groups 1-5 HLSL Replacements (Beta Release)",
                    "- Re-added the 28 live-verified Groups 1-5 HLSL shader replacements on top of the clean v0.9.31 baseline (111 active .dxil replacements total), covering DoF/tiled-light rects, cloud/water/tile classification, GI/material masks, foliage/prop/mesh G-buffer passes, and optimized RT compute (96ccb14e, 6d7fe774).\n" +
                    "- Built with the v0.9.31 build.rs/package-ocean-drive.ps1 pruning fixes so zero stale or reverted .dxil files are included.\n" +
                    "- Published to the Beta channel for testing while Stable remains on v0.9.31."
                },
                new string[] {
                    "v0.9.31",
                    "Fix Stale Shader-Replace Packaging & OneDrive Precheck Support (Stable Release)",
                    "- Fixed build.rs and package-ocean-drive.ps1 so deleted shaders are automatically purged from target/shader-replace and never re-packaged into release ZIPs (shipping only the verified 85 v0.9.22 .dxil replacements).\n" +
                    "- Fixed launcher update and pre-launch shader cleanup (Updates.cs) on Windows OneDrive folders by checking Win32 reparse tags (blocking real symlinks/junctions while allowing OneDrive Cloud Files folders).\n" +
                    "- Updating to v0.9.31 automatically removes all leftover post-v0.9.22 .dxil files.\n" +
                    "- Promoted to the Stable release channel."
                },
                new string[] {
                    "v0.9.30",
                    "Clean Visuals: Restore Verified v0.9.22 Shader-Replace Baseline (Stable Release)",
                    "- Restored shaders/replace/ to the verified v0.9.22 baseline after live A/B testing on v0.9.29 confirmed that post-v0.9.22 HLSL replacements caused red silhouette bloom flares, sky tile artifacts, and missing prop geometry (such as plant pots).\n" +
                    "- Launcher automatic stale shader-replace cleanup removes all reverted .dxil files automatically on update.\n" +
                    "- Retains all victory-gpu architecture gains, safe victory-shader DXIL optimizations (with strict FP/legacy_mul safety), and launcher improvements.\n" +
                    "- Promoted to the Stable release channel."
                },
                new string[] {
                    "v0.9.29",
                    "Fix HDR NaN/Inf Bloom Squares & Pink Specular Fireflies (Stable Release)",
                    "- Disabled unsafe FAST_MUL_LEGACY (256) and FAST_FP (512) default flags in victory-shader so v_mul_legacy_f32 (0 * Inf/NaN -> 0), med3 NaN, and strict IEEE FP guards are always preserved on translated shaders, fixing pink/magenta specular fireflies and dark-magenta/black bloom squares on glass, water, and bright highlights.\n" +
                    "- Kept all safe bitcode::opt::ALL DXIL optimization passes enabled (FAST_MUL_LEGACY and FAST_FP remain opt-in via VICTORY_SHADER_OPT).\n" +
                    "- Note: first launch re-translates cached shaders once due to the updated default shader flags.\n" +
                    "- Promoted to the Stable release channel."
                },
                new string[] {
                    "v0.9.28",
                    "Hotfix: Remove Blocky Sky, Volumetric Light & Shadow Shader Regressions (Stable Release)",
                    "- Removed the five v0.9.27 compute shader replacements (776d835da5ffa646, e71c92f2a86c8760, 6697dff15287e544, 888af37a584acf98, 47608b6c13152cd1) that caused blocky/noisy night sky and clouds, blocky distant streetlights, and fast-movement shadow artifacts.\n" +
                    "- Kept the launcher automatic stale shader-replace cleanup so updating to v0.9.28 automatically removes those five .dxil files.\n" +
                    "- Kept Milestone 1A branchless listed_shift and DXIL compiler optimizations in victory-shader.\n" +
                    "- Promoted to the Stable release channel."
                },
                new string[] {
                    "v0.9.27",
                    "Stale Shader-Replace Cleanup & Native HLSL / DXIL Performance (Stable Release)",
                    "- Automatic stale shader-replace cleanup in the launcher: both in-app updates and launcher startup/play now remove obsolete shader-replace files (and emptied legacy shader-replace folders) not listed in SHA256SUMS.txt.\n" +
                    "- Added Milestone 1A branchless listed_shift lowering and safe DXIL optimization passes in victory-shader (+1.00 FPS / -0.68 ms at 4K native).\n" +
                    "- Added verified native HLSL shader replacements for 888af37a, 776d835d, Batch B passes, and factored volumetric_froxel_march / 6697dff15287e544 (116 active replacements).\n" +
                    "- Promoted to the Stable release channel."
                },
                new string[] {
                    "v0.9.26",
                    "Foliage Meshlet Fix, Upload Stability & DXIL Performance (Stable Release)",
                    "- Fixed distant and LOD foliage/plant geometry stretching and jumping (adc5c689, 89a62261, a6a6702e) by resolving packed meshlet primitive and vertex slots independently under packShift, clamping descriptor heap lookups, wrap-guarding buffer addresses, fixing skinned bind-pose wind projection, and guarding grass gust NaNs/underflows.\n" +
                    "- Disabled unannounced heapfeed gap bridging in victory-gpu so stale CPU memory cannot overwrite active GPU upload snapshots.\n" +
                    "- Included Phase A1 DXIL peephole and shader-cache optimizations in victory-shader and victory-gpu (+0.71 FPS / -0.38 ms GPU graphics queue at 4K native).\n" +
                    "- Promoted to the Stable release channel."
                },
                new string[] {
                    "v0.9.25",
                    "Stable & Beta Release Channels",
                    "- Added a Release Channel dropdown (Stable / Beta) on the Updates page.\n" +
                    "- Stable tracks the tagged stable release (currently 0.9.22); Beta always tracks the latest published build.\n" +
                    "- Enabled switching channels directly from the launcher, including moving between Beta and Stable."
                },
                new string[] {
                    "v0.9.24",
                    "Visual Stability Fix, DXR/Shader Optimizations & GPU Command-List Coalescing",
                    "- Restored strict FP/NaN safety in victory-shader (strict_fp_insts and guarded legacy_mul/med3/max_min) eliminating black NaN blotches and color streaks while keeping safe DXIL optimization passes.\n" +
                    "- Cleaned and live-verified 111 shader-replace/ HLSL overrides, including RAY_FLAG_SKIP_PROCEDURAL_PRIMITIVES, u252 atomic stripping on 6d7fe774, Wave32 LDS/load optimization on 96ccb14e, and zero-GS TOPO(19) rect shaders.\n" +
                    "- Major victory-gpu architecture upgrades: PREFER_FAST_TRACE + LiveSlab + Load4 RT builds + scoped barriers; sendprep submission splitting, early copy-fence signaling, coalesced heapfeed, and sharded command-list recording; OwnedSlab, sweepfree reaper, TargetViews cache, ROOT_CACHE, and sharded descriptors; zero-GS TOPO(19) rect expansion; and command-list coalescing (fold_barriers, SubmissionTail/pending_close, GPU_TWIN_SYNCED, merge_copies, lazy flush_replay, VICTORY_COLD_SKIP).\n" +
                    "- Note: first launch re-translates cached shaders once due to the updated shader compiler passes.\n" +
                    "- Upstream GPL-3.0-or-later adaptations credited to skuza-oss/vodka, gamingwithhomie/larp, and GIMZZY (see CREDITS.txt)."
                },
                new string[] {
                    "v0.9.23",
                    "Native 1.0x Default Upscaler Scale & HUD Labeling",
                    "- Changed the default upscaler render scale from 0.5x (540p at 1080p) to 1.0x (native/DLAA).\n" +
                    "- Renamed the fallback console TAAU HUD label from \"Native\" / \"Native TAAU\" to \"Game TAAU\" to distinguish it from 1:1 native rendering."
                },
                new string[] {
                    "v0.9.22",
                    "Changelog Backfill for Recent Releases",
                    "- Backfilled launcher changelog entries for v0.9.18 through v0.9.21.\n" +
                    "- Documented the release changelog requirement in the local build and release guide."
                },
                new string[] {
                    "v0.9.21",
                    "Particle Billboard Shader Compiler Fix",
                    "- Fixed Module::narrow_guarded_selects in victory-shader skipping dead Select instructions so stale single-use counts no longer corrupt live particle billboard pixel shaders (eliminating bright orange/peach rectangular flashes around fire, explosions, and muzzle flashes).\n" +
                    "- Added regression test coverage in victory-shader (narrow_guarded_selects_skips_dead_selects)."
                },
                new string[] {
                    "v0.9.20",
                    "Signed Release Updater Package Fix",
                    "- Allowed any safe relative file inside signed release packages during self-updates."
                },
                new string[] {
                    "v0.9.19",
                    "RecompLauncher Manifest Logs Fix",
                    "- Fixed folders.logs entry format in recomplauncher.json."
                },
                new string[] {
                    "v0.9.18",
                    "RecompLauncher Support, sRGB Placed Textures & Direct Table Guardrails",
                    "- Added RecompLauncher manifest (recomplauncher.json), Easy Setup support, and release packaging.\n" +
                    "- Kept sRGB SRV formats on placed textures and tracked event slot writes.\n" +
                    "- Restricted direct_table to persistent tables and added the VICTORY_DIRECT_TABLES toggle."
                },
                new string[] {
                    "v0.9.17",
                    "Direct GPU Descriptor Tables, CPU Bind Fast Paths & RDNA2 / Shader Fixes",
                    "- Replaced legacy SLOT_TABLES descriptor staging with persistent direct GPU descriptor tables (direct_table / try_direct_tables) across graphics draws and compute dispatches.\n" +
                    "- Added zero-check State::bind reuse fast paths, dirty-slot partial root binding, SlotTable::alt dual-layout caching, batched Host::copy_send uploads, and LATE_MOST=512.\n" +
                    "- Enabled async graphics PSO compilation for depth-tested geometry while keeping non-depth passes synchronous to preserve lighting and color grading.\n" +
                    "- Added AMD RDNA2 generation/driver workarounds, FSR/shader compiler improvements, updated RT shadow-ray replacement shaders, xmem/gameinput fixes, and a gamified NeonProgressBar loading dialog."
                },
                new string[] {
                    "v0.9.16",
                    "Launcher Redesign, Kerosene Trainer Hub & Live Controller Tester",
                    "- Redesigned the Ocean Drive launcher (1240x820) with a modular gaming shell, neon-noir cards, Bahnschrift headlines, hinted Segoe UI Semibold body text, gamified sidebar tiles, clickable Stop Killing Games banner, and an 80s synthwave startup sting + sunset splash animation.\n" +
                    "- Integrated ACDevkit/Kerosene (MIT) in the Trainer hub with embedded logo, one-click install/uninstall/toggle into %LOCALAPPDATA%\\victory\\mods, startup auto-updates from GitHub Releases, and open-source credits.\n" +
                    "- Replaced graphics dropdowns and raw runtime switch text with categorized AAA-style steppers, live Option Details inspector, and no-code Runtime Tuning switches.\n" +
                    "- Moved Controls under Customize with a unified Keyboard & Mouse / Controller mode switcher, inline mouse/sensitivity controls, gamified keybinding editor, live XInput controller diagram + vibration test, and configurable Saves folder under Files."
                },
                new string[] {
                    "v0.9.15",
                    "Bundled AMD FidelityFX FSR 3 Runtime & Auto-Discovery",
                    "- Bundled AMD FidelityFX DX12 DLLs (amd_fidelityfx_dx12.dll, amd_fidelityfx_framegeneration_dx12.dll, amd_fidelityfx_upscaler_dx12.dll, MIT license) under streamline/unlocker/.\n" +
                    "- Auto-discovered the FidelityFX runtime across VICTORY_FSR_PATH, fidelityfx\\, streamline\\unlocker\\, and the executable folder so AMD FSR 3 Frame Generation works out of the box on RTX 20/30, AMD, and Intel GPUs without setting VICTORY_FSR_PATH."
                },
                new string[] {
                    "v0.9.14",
                    "Button Prompt Selector (Xbox, PlayStation, Keyboard)",
                    "- Added a Button prompts dropdown in the launcher (Auto, Keyboard & Mouse, Xbox, PlayStation) to switch in-game button icons independently of input mode.\n" +
                    "- Added PlayStation vector prompts (Cross, Circle, Square, Triangle, L1/R1/L2/R2/L3/R3, OPT/PAD) while keeping native Xbox icons and Ocean Drive keycaps selectable without re-translating shaders."
                },
                new string[] {
                    "v0.9.11",
                    "Frame Generation Unlocker (RTX 20/30) & README Benchmarks",
                    "- Bundled open-source dlssg-to-fsr3 and OptiScaler under streamline/unlocker/ with a new FG Unlocker (RTX 20/30) launcher option (Off by default so RTX 40/50 cards use native NVIDIA Streamline untouched).\n" +
                    "- Allowed custom/unsigned Streamline and unlocker DLLs when the unlocker is enabled, and preserved user OptiScaler.ini and root override DLLs across in-app updates.\n" +
                    "- Updated README.md benchmarks with 0.9.10 native 1080p RT results (55.8 FPS median without DLSS/FG)."
                }
            };
            int y = 4;
            Font titleFont = Scaling.Font("Segoe UI Semibold", 14f, FontStyle.Bold);
            Font subFont = Scaling.Font("Segoe UI Semibold", 11f, FontStyle.Bold);
            Color[] accents = { Theme.Accent, Theme.Cyan, Theme.Gold };
            for (int i = 0; i < releases.Length; i++)
            {
                string[] entry = releases[i];
                Color stripe = accents[i % accents.Length];
                GamingCard card = new GamingCard { Location = new Point(0, y), Width = 880, AccentStripe = stripe, TopStripe = true };
                Label ver = Theme.Label(entry[0], titleFont, stripe);
                ver.Location = new Point(22, 18);
                card.Controls.Add(ver);
                Label sub = Theme.Label(entry[1], subFont, Theme.Text);
                sub.Location = new Point(22 + ver.PreferredWidth + 14, 21);
                card.Controls.Add(sub);
                Panel rule = new Panel { BackColor = Theme.Border, Location = new Point(22, 50), Size = new Size(836, 1) };
                card.Controls.Add(rule);
                Label notes = new Label
                {
                    Text = entry[2],
                    Font = Theme.Body,
                    ForeColor = Theme.Dim,
                    BackColor = Theme.Panel,
                    Location = new Point(22, 62),
                    MaximumSize = new Size(836, 0),
                    AutoSize = true
                };
                card.Controls.Add(notes);
                card.Height = notes.Location.Y + notes.PreferredHeight + 18;
                page.Controls.Add(card);
                y = card.Bottom + 14;
            }
            page.AutoScrollMinSize = new Size(0, y + 12);
        }

        void SelectPageByKey(string key)
        {
            for (int i = 0; i < pages.Count; i++)
            {
                if (pages[i].Key == key) { SelectPage(i); return; }
            }
        }

        void SnapPageAnim()
        {
            if (pageAnimTimer != null) pageAnimTimer.Stop();
            if (layoutBasesCaptured)
            {
                if (animPage != null) animPage.Top = pageBaseTop;
                pageTitle.Left = titleBaseLeft;
                pageSubtitle.Left = subBaseLeft;
            }
            animPage = null;
        }

        void SelectPage(int selected)
        {
            bool changed = selected != currentPage;
            currentPage = selected;
            if (layoutBasesCaptured) SnapPageAnim();
            for (int i = 0; i < pages.Count; i++)
            {
                bool active = i == selected;
                pages[i].Content.Visible = active;
                pages[i].Button.Selected = active;
                pages[i].Button.AccessibleDescription = active ? "Selected page" : "Open page";
            }
            pageTitle.Text = pages[selected].Title;
            pageSubtitle.Text = pages[selected].Subtitle;
            AcceptButton = pages[selected].Key == "updates" ? (IButtonControl)checkUpdates : playButton;
            if (controlsPage != null) controlsPage.SetActive(pages[selected].Key == "controls");

            if (Visible && changed && layoutBasesCaptured)
            {
                const int DurationMs = 115;
                const int SlideY = 14;
                const int SlideX = 10;
                animPage = pages[selected].Content;
                animPage.Top = pageBaseTop + SlideY;
                pageTitle.Left = titleBaseLeft + SlideX;
                pageSubtitle.Left = subBaseLeft + SlideX;
                if (pageAnimTimer == null)
                {
                    pageAnimTimer = new System.Windows.Forms.Timer { Interval = 15 };
                    pageAnimTimer.Tick += delegate
                    {
                        if (IsDisposed || animPage == null) { if (pageAnimTimer != null) pageAnimTimer.Stop(); return; }
                        double t = Math.Min(1.0, pageAnimClock.Elapsed.TotalMilliseconds / DurationMs);
                        double e = UiMotion.EaseOutCubic(t);
                        animPage.Top = pageBaseTop + (int)Math.Round(SlideY * (1.0 - e));
                        int dx = (int)Math.Round(SlideX * (1.0 - e));
                        pageTitle.Left = titleBaseLeft + dx;
                        pageSubtitle.Left = subBaseLeft + dx;
                        if (t >= 1.0) SnapPageAnim();
                    };
                }
                pageAnimClock.Reset();
                pageAnimClock.Start();
                pageAnimTimer.Start();
            }
        }

        void RefreshDashboard()
        {
            string exe = store.Get("game_exe", "");
            bool exists = File.Exists(exe);
            libraryState.Text = exists ? "Game folder connected" : "Connect your game folder";
            libraryState.ForeColor = exists ? Theme.Good : Theme.Accent;
            libraryPath.Text = exists ? Path.GetDirectoryName(exe) : "Choose the folder containing your own copy to get started.";
            heroBanner.SetStatus(exists ? "READY TO LAUNCH" : "SETUP REQUIRED", exists ? Theme.Good : Theme.Gold);

            string res = store.Get("resolution", "1080");
            string resLabel = res == "4k" ? "4K UHD" : res + "p";
            string disp = store.Get("display", "fullscreen");
            badgeRes.Set("Display", resLabel + " \u2022 " + (disp == "borderless" ? "Borderless" : disp == "windowed" ? "Windowed" : "Fullscreen"), Theme.Cyan);

            string dlss = store.Get("dlss", "off");
            badgeUpscaler.Set("Upscaler", dlss == "off" ? "Native (Off)" : "DLSS " + CultureInfo.InvariantCulture.TextInfo.ToTitleCase(dlss),
                dlss == "off" ? Theme.Dim : Theme.Cyan);

            string fg = store.Get("framegen", "0");
            string fgLabel = fg == "0" ? "Off" : fg == "1" ? "DLSS 2x" : fg == "3" ? "DLSS 3x MFG" : fg == "4" ? "DLSS 4x MFG"
                : fg == "fsr" ? "AMD FSR 3" : fg == "lossless" ? "Lossless" : fg;
            badgeFg.Set("Frame Gen", fgLabel, fg == "0" ? Theme.Muted : Theme.Good);

            string rt = store.Get("raytracing", "auto");
            badgeRt.Set("Ray Tracing", CultureInfo.InvariantCulture.TextInfo.ToTitleCase(rt), Theme.Accent);

            bool trainerInstalled = trainerHub != null && trainerHub.IsInstalled;
            bool trainerEnabled = trainerHub != null && trainerHub.IsEnabled;
            bool trainerUpdate = trainerHub != null && trainerHub.HasUpdate;
            string trainerVer = trainerHub != null ? trainerHub.InstalledVersion : "";
            badgeTrainer.Set("Kerosene Trainer",
                !trainerInstalled ? "Not Installed"
                : trainerUpdate ? "Update Ready"
                : trainerEnabled ? ("Active (" + trainerVer + ")")
                : ("Disabled (" + trainerVer + ")"),
                trainerUpdate ? Theme.Accent : trainerEnabled ? Theme.Good : trainerInstalled ? Theme.Gold : Theme.Muted);
            if (trainerNav != null)
                trainerNav.SetBadge(trainerUpdate ? "UPD" : trainerEnabled ? "ON" : "",
                    trainerUpdate ? Theme.Accent : Theme.Cyan);

            string profile = store.Get("profile", "1");
            string inputMode = store.Get("input", "kbm") == "controller" ? "Pad" : "KBM";
            badgeProfile.Set("Input & Save", inputMode + " \u2022 Slot " + profile, Theme.Gold);
        }

        TextBox PathRow(string label, int x, int y, int w, Action pick, Control parent)
        {
            Label l = Theme.Label(label, Scaling.Font("Segoe UI Semibold", 11f, FontStyle.Bold), Theme.Text);
            l.Location = new Point(x, y);
            TextBox t = new TextBox();
            t.ReadOnly = true; t.BackColor = Theme.Surface; t.ForeColor = Theme.Text; t.BorderStyle = BorderStyle.FixedSingle;
            t.Font = Theme.Body; t.AccessibleName = label;
            t.Location = new Point(x, y + 30); t.Width = w - 114;
            Button b = Theme.Button("Browse...", false);
            b.Location = new Point(x + w - 102, y + 26); b.Size = new Size(102, 34);
            b.AccessibleName = "Browse " + label;
            b.Click += delegate { pick(); };
            parent.Controls.AddRange(new Control[] { l, t, b });
            return t;
        }

        void RecoverDomain(string feed, string problem)
        {
            if (game != null || loading != null || !Visible) return;
            using (DomainRecoveryForm form = new DomainRecoveryForm(feed, problem))
                if (form.ShowDialog(this) == DialogResult.OK)
                {
                    store.Set("update_feed", form.Feed); store.Save(); feedBox.Text = form.Feed;
                    BeginInvoke(new Action(delegate { CheckForUpdates(false); }));
                }
        }

        void CheckForUpdates(bool quiet)
        {
            if (updateBusy || game != null || loading != null) return;
            string feed = feedBox.Text.Trim();
            try { Updates.Https(feed); }
            catch (Exception error) { updateStatus.Text = error.Message; return; }
            store.Set("update_feed", feed); store.Save();
            updateBusy = true; availableUpdate = null;
            checkUpdates.Enabled = false; installUpdate.Enabled = false;
            updateStatus.Text = "Checking for a new release...";
            ThreadPool.QueueUserWorkItem(delegate
            {
                ReleaseUpdate release = null;
                Exception failure = null;
                try { release = Updates.Check(feed); }
                catch (Exception error) { failure = error; }
                Ui(delegate
                {
                    updateBusy = false; checkUpdates.Enabled = true;
                    if (failure != null)
                    {
                        updateStatus.Text = "Could not check for updates: " + failure.Message;
                        if (failure is System.Net.WebException || failure is TimeoutException)
                            RecoverDomain(feed, failure.Message);
                        return;
                    }
                    Version remote = new Version(release.version);
                    Version local = new Version(Updates.Version);
                    bool newer = remote > local;
                    bool different = remote != local;
                    string channel = Updates.CurrentChannel(store);
                    string channelLabel = channel == Updates.ChannelBeta ? "Beta" : "Stable";
                    availableUpdate = different ? release : null;
                    updateVersion.Text = "Installed: " + Updates.Version + (newer ? "  /  Available (" + channelLabel + "): " + release.version
                        : different ? "  /  " + channelLabel + ": " + release.version : "  /  Up to date (" + channelLabel + ")");
                    updateStatus.Text = newer
                        ? "A signed " + channelLabel.ToLowerInvariant() + " release is ready. Download it when you are done playing; the launcher will restart after installation."
                        : different
                            ? "The " + channelLabel + " channel is currently on " + release.version + ". Click Install to switch to it."
                            : "You have the latest " + channelLabel.ToLowerInvariant() + " version on this feed.";
                    releaseNotes.Text = string.IsNullOrEmpty(release.notes) ? "No release notes provided." : release.notes.Replace("\n", "\r\n");
                    installUpdate.Text = !newer && different ? "Switch to " + release.version : "Download & install";
                    installUpdate.Enabled = different;
                    if (newer)
                    {
                        if (updatesNav != null) updatesNav.SetBadge("NEW", Theme.Accent);
                        if (quiet) status.Text = "Ocean Drive " + release.version + " (" + channelLabel + ") is available in Updates.";
                    }
                });
            });
        }

        void DownloadUpdate()
        {
            if (updateBusy || availableUpdate == null || game != null || loading != null) return;
            ReleaseUpdate release = availableUpdate;
            updateBusy = true; installingUpdate = true; cancelUpdate = false; checkUpdates.Enabled = false;
            installUpdate.Text = "Cancel download"; playButton.Enabled = false;
            updateProgress.Visible = true; updateProgress.Value = 0;
            updateStatus.Text = "Downloading Ocean Drive " + release.version + "...";
            ThreadPool.QueueUserWorkItem(delegate
            {
                bool handoff = false;
                string stage = null;
                try
                {
                    long last = -1;
                    stage = Updates.Download(release, delegate(long bytes)
                    {
                        if (cancelUpdate) throw new OperationCanceledException("Download canceled. Your installed version is unchanged.");
                        long percent = bytes * 100 / release.size;
                        if (percent == last) return;
                        last = percent;
                        Ui(delegate
                        {
                            updateProgress.Value = (int)Math.Min(100, percent);
                            updateStatus.Text = string.Format("Downloading {0}: {1:0.0} / {2:0.0} MB. Your installed version is unchanged until verification finishes.",
                                release.version, bytes / 1048576.0, release.size / 1048576.0);
                        });
                    });
                    if (cancelUpdate) throw new OperationCanceledException("Update canceled. Your installed version is unchanged.");
                    // Never replace files while a title or preparation tool is using them.
                    if (game != null || loading != null || tool != null) throw new IOException("Close the game before installing the update.");
                    Updates.Install(stage, here);
                    handoff = true;
                    Ui(delegate { updateBusy = false; installingUpdate = false; quitting = true; Close(); });
                }
                catch (Exception error)
                {
                    Ui(delegate
                    {
                        updateStatus.Text = "Update not installed: " + error.Message;
                        if (error is System.Net.WebException) RecoverDomain(feedBox.Text.Trim(), error.Message);
                    });
                }
                finally
                {
                    if (!handoff && stage != null)
                    {
                        try { Updates.Discard(stage); } catch (IOException) { } catch (UnauthorizedAccessException) { }
                    }
                    if (!handoff) Ui(delegate
                    {
                        updateBusy = false; installingUpdate = false; checkUpdates.Enabled = true; installUpdate.Enabled = true;
                        installUpdate.Text = "Download & install";
                        playButton.Enabled = true; updateProgress.Visible = false;
                    });
                }
            });
        }

        void ShowPaths()
        {
            string exe = store.Get("game_exe", "");
            gameBox.Text = exe.Length > 0 ? Path.GetDirectoryName(exe) : "(not set)";
            string sl = Settings.StreamlineDir(store);
            streamlineBox.Text = sl.Length > 0 ? sl : "(not set: no DLSS)";
            string cache = Settings.CacheDir(store);
            cacheBox.Text = cache.Length > 0 ? cache : "(default: " + Settings.DefaultCacheDir + ")";
            string saves = Settings.SavesDir(store);
            savesBox.Text = saves.Length > 0 ? saves : "(default: " + Settings.DefaultSavesDir(store) + ")";
            if (controlsPage != null) controlsPage.SyncInputMode();
            RefreshDashboard();
        }

        void FirstStart()
        {
            if (!File.Exists(Victory))
            {
                status.Text = "victory.exe is not beside this launcher. Keep the files of the release together.";
                return;
            }
            ThreadPool.QueueUserWorkItem(delegate
            {
                try { Updates.PruneStaleShaderReplacements(here); } catch { }
                Thread.Sleep(1500);
                try { Updates.CleanupOldUpdateFolders(); } catch { }
            });
            bool hasGame = File.Exists(store.Get("game_exe", ""));
            if (!hasGame)
            {
                MessageBox.Show(this, "Welcome.\n\nChoose the folder that holds your own copy of the title (the folder with its .exe). It is asked once.", Brand.Name, MessageBoxButtons.OK, MessageBoxIcon.Information);
                PickGame();
                hasGame = File.Exists(store.Get("game_exe", ""));
            }
            bool underRecompLauncher = Environment.GetEnvironmentVariable("RECOMPLAUNCHER") == "1";
            if (hasGame && !underRecompLauncher && store.Get("ocean_drive_shortcut_made", "0") != "1")
            {
                if (MakeShortcut()) status.Text = "A shortcut to this launcher was put on the desktop.";
                store.Set("ocean_drive_shortcut_made", "1");
                store.Save();
            }
            if (playAtOnce && hasGame) Play();
            else
            {
                if (!underRecompLauncher && store.Get("auto_updates", "1") == "1") CheckForUpdates(true);
                if (!playAtOnce)
                {
                    trainerHub.AutoCheckAndUpdate(
                        delegate { return game == null && loading == null && tool == null; },
                        delegate(string msg) { status.Text = msg; });
                }
            }
        }

        void PickGame()
        {
            while (true)
            {
                using (FolderBrowserDialog d = new FolderBrowserDialog())
                {
                    d.Description = "The folder that holds your own copy of the title (the folder with its .exe).";
                    d.ShowNewFolderButton = false;
                    string now = store.Get("game_exe", "");
                    if (now.Length > 0) d.SelectedPath = Path.GetDirectoryName(now);
                    if (d.ShowDialog(this) != DialogResult.OK) return;
                    string exe = Settings.FindExecutable(d.SelectedPath);
                    if (exe != null)
                    {
                        store.Set("game_exe", exe);
                        store.Save();
                        ShowPaths();
                        status.Text = "";
                        return;
                    }
                    if (MessageBox.Show(this, "The title's executable was not found in\n" + d.SelectedPath + "\n(nor one folder below). Choose another folder?", Brand.Name, MessageBoxButtons.RetryCancel, MessageBoxIcon.Warning) != DialogResult.Retry) return;
                }
            }
        }

        // The folder of sl.interposer.dll: the folder given, or below it (an SDK's bin\x64).
        static string InterposerFolder(string folder, int depth)
        {
            try
            {
                if (File.Exists(Path.Combine(folder, "sl.interposer.dll"))) return folder;
                if (depth == 0) return null;
                foreach (string sub in Directory.GetDirectories(folder))
                {
                    string name = Path.GetFileName(sub).ToLowerInvariant();
                    if (name == "development" || name == "arm64" || name == "x86") continue;   // unsigned or other builds
                    string found = InterposerFolder(sub, depth - 1);
                    if (found != null) return found;
                }
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
            return null;
        }

        void FindStreamline()
        {
            foreach (string guess in new string[] { Environment.GetEnvironmentVariable("VICTORY_STREAMLINE_DIR"), Path.Combine(here, "streamline") })
            {
                if (string.IsNullOrEmpty(guess) || !Directory.Exists(guess)) continue;
                string found = InterposerFolder(guess, 3);
                if (found != null) { store.Set("streamline_dir", found); return; }
            }
            if (!store.Has("dlss")) store.Set("dlss", "off");
        }

        // The folder of the translated shaders and pipelines (several GB): another drive when C: is full.
        void PickCache()
        {
            using (FolderBrowserDialog d = new FolderBrowserDialog())
            {
                d.Description = "A folder for the launcher caches (translated shaders, pipelines: several GB). They are made again there on the next start (once). The old folder (" + Settings.DefaultCacheDir + " unless changed before) can then be deleted by hand. Choose the default folder to go back.";
                d.ShowNewFolderButton = true;
                if (d.ShowDialog(this) != DialogResult.OK) return;
                string chosen = Path.GetFullPath(d.SelectedPath);
                bool isDefault = string.Equals(chosen.TrimEnd(Path.DirectorySeparatorChar), Settings.DefaultCacheDir.TrimEnd(Path.DirectorySeparatorChar), StringComparison.OrdinalIgnoreCase);
                store.Set("cache_dir", isDefault ? "" : chosen);
                store.Save();
                ShowPaths();
            }
        }

        void PickSaves()
        {
            using (FolderBrowserDialog d = new FolderBrowserDialog())
            {
                string defaultDir = Settings.DefaultSavesDir(store);
                d.Description = "A folder for your game saves and profile data. Choose the default folder (" + defaultDir + ") to go back.";
                d.ShowNewFolderButton = true;
                string active = Settings.SavesDir(store);
                if (active.Length > 0) d.SelectedPath = active;
                else if (Directory.Exists(defaultDir)) d.SelectedPath = defaultDir;
                if (d.ShowDialog(this) != DialogResult.OK) return;
                string chosen = Path.GetFullPath(d.SelectedPath);
                bool isDefault = string.Equals(chosen.TrimEnd(Path.DirectorySeparatorChar), defaultDir.TrimEnd(Path.DirectorySeparatorChar), StringComparison.OrdinalIgnoreCase);
                store.Set("saves_dir", isDefault ? "" : chosen);
                store.Save();
                ShowPaths();
            }
        }

        void PickStreamline()
        {
            using (FolderBrowserDialog d = new FolderBrowserDialog())
            {
                d.Description = "The folder of NVIDIA's Streamline SDK (the bundled runtime or your own compatible SDK; bin\\x64 holds sl.interposer.dll).";
                d.ShowNewFolderButton = false;
                if (d.ShowDialog(this) != DialogResult.OK) return;
                string found = InterposerFolder(d.SelectedPath, 3);
                if (found == null)
                {
                    MessageBox.Show(this, "No sl.interposer.dll in that folder or below it.", Brand.Name, MessageBoxButtons.OK, MessageBoxIcon.Warning);
                    return;
                }
                store.Set("streamline_dir", found);
                store.Save();
                ShowPaths();
                settingsPage.Fill();
            }
        }

        bool MakeShortcut()
        {
            try
            {
                string path = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory), Brand.Name + ".lnk");
                IShellLinkW link = (IShellLinkW)new ShellLinkObject();
                link.SetPath(Application.ExecutablePath);
                link.SetWorkingDirectory(here);
                link.SetDescription(Brand.Title);
                ((System.Runtime.InteropServices.ComTypes.IPersistFile)link).Save(path, false);
                return true;
            }
            catch (Exception) { return false; }
        }

        // ---- preparing and starting ----

        void Play()
        {
            if (game != null || loading != null || installingUpdate) return;
            if (syncGeometryUpload && asyncGeometryUpload)
            {
                status.Text = "Choose one geometry upload mode.";
                return;
            }
            string selectedTextures = texturePackage, selectedGeometry = geometryPackage;
            if (nativeAssets != null)
            {
                if (selectedTextures != null || selectedGeometry != null)
                {
                    status.Text = "Use --native-assets on its own to select both packages.";
                    return;
                }
                try
                {
                    string cache = Settings.CacheDir(store);
                    string root = nativeAssets.Length == 0
                        ? Path.Combine(cache.Length == 0 ? Settings.DefaultCacheDir : cache, "native-assets")
                        : Path.GetFullPath(nativeAssets);
                    string marker = Path.Combine(root, "native-assets.complete");
                    selectedTextures = Path.Combine(root, "textures");
                    selectedGeometry = Path.Combine(root, "geometry");
                    if (!Directory.Exists(selectedTextures) || !Directory.Exists(selectedGeometry)
                        || !File.Exists(marker) || File.ReadAllText(marker) != "Ocean Drive native assets 1\n")
                    {
                        status.Text = "No completed native asset package at " + root + ".";
                        return;
                    }
                }
                catch (Exception error)
                {
                    status.Text = "Could not open the native asset package. " + error.Message;
                    return;
                }
            }
            settingsPage.SaveExtra();
            if (!File.Exists(Victory)) { status.Text = "victory.exe is not beside this launcher."; return; }
            try { Updates.PruneStaleShaderReplacements(here); } catch { }
            string exe = store.Get("game_exe", "");
            if (exe.Length == 0 || !File.Exists(exe)) { PickGame(); exe = store.Get("game_exe", ""); if (exe.Length == 0 || !File.Exists(exe)) return; }
            string memory = MemoryCheck.Warning();
            if (memory != null && MessageBox.Show(this, memory, Brand.Name, MessageBoxButtons.YesNo, MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2) != DialogResult.Yes) return;
            bool fetchD3d12 = D3d12Check.Missing(here);
            if (fetchD3d12 && MessageBox.Show(this, D3d12Check.Question, Brand.Name, MessageBoxButtons.YesNo, MessageBoxIcon.Question) != DialogResult.Yes)
            {
                status.Text = "On Windows 10 the game needs Microsoft's Direct3D 12 runtime beside victory.exe.";
                return;
            }
            Dictionary<string, string> env = Settings.Environment_(store, card, nativePerformance, selectedTextures != null || selectedGeometry != null);
            if (selectedTextures != null) env["VICTORY_PC_TEXTURES"] = Path.GetFullPath(selectedTextures);
            if (selectedGeometry != null) env["VICTORY_PC_GEOMETRY"] = Path.GetFullPath(selectedGeometry);
            if (geometryCapture != null)
            {
                try
                {
                    if (geometryCapture.Length == 0) { status.Text = "Choose a path for the geometry capture log."; return; }
                    string path = Path.GetFullPath(geometryCapture);
                    if (File.Exists(path) || Directory.Exists(path) || !Directory.Exists(Path.GetDirectoryName(path)))
                    {
                        status.Text = "Choose a new geometry capture log in an existing folder.";
                        return;
                    }
                    env["VICTORY_GEOMETRY_CAPTURE"] = "1";
                    env["VICTORY_DSTORAGE_LOG"] = path;
                }
                catch (Exception error)
                {
                    status.Text = "Could not open the geometry capture path. " + error.Message;
                    return;
                }
            }
            if (nativePerformance)
            {
                foreach (string name in Settings.NativePerformance)
                    if (!env.ContainsKey(name)) env[name] = "1";
                string textureRoot, geometryRoot;
                bool textures = env.TryGetValue("VICTORY_PC_TEXTURES", out textureRoot) && textureRoot.Length != 0;
                bool geometry = env.TryGetValue("VICTORY_PC_GEOMETRY", out geometryRoot) && geometryRoot.Length != 0;
                if ((textures || geometry) && !env.ContainsKey("VICTORY_DEFER_SOFT_COMMIT")) env["VICTORY_DEFER_SOFT_COMMIT"] = "1";
                if (textures)
                {
                    if (!env.ContainsKey("VICTORY_PC_PACKED_TEXTURES")) env["VICTORY_PC_PACKED_TEXTURES"] = "1";
                    if (!env.ContainsKey("VICTORY_DEFER_TEXTURE_BACKING")) env["VICTORY_DEFER_TEXTURE_BACKING"] = "1";
                    if (!env.ContainsKey("VICTORY_STREAM_UPLOADS")) env["VICTORY_STREAM_UPLOADS"] = "1";
                    if (!env.ContainsKey("VICTORY_STREAM_PREPARE_NATIVE_TEXTURES")) env["VICTORY_STREAM_PREPARE_NATIVE_TEXTURES"] = "1";
                    if (!env.ContainsKey("VICTORY_NATIVE_TEXTURE_LAZY_STAGING")) env["VICTORY_NATIVE_TEXTURE_LAZY_STAGING"] = "1";
                }
                if (geometry)
                {
                    if (!env.ContainsKey("VICTORY_DEFER_GEOMETRY_BACKING")) env["VICTORY_DEFER_GEOMETRY_BACKING"] = "1";
                }
            }
            if (syncGeometryUpload)
            {
                env["VICTORY_RELAY"] = "0";
                env["VICTORY_LATE_WAIT"] = "0";
                if (!env.ContainsKey("VICTORY_GEOMETRY_GPU_UPLOAD")) env["VICTORY_GEOMETRY_GPU_UPLOAD"] = "1";
            }
            else if (asyncGeometryUpload)
            {
                if (!env.ContainsKey("VICTORY_LATE_WAIT")) env["VICTORY_LATE_WAIT"] = "3";
                if (!env.ContainsKey("VICTORY_GEOMETRY_GPU_UPLOAD")) env["VICTORY_GEOMETRY_GPU_UPLOAD"] = "1";
                if (!env.ContainsKey("VICTORY_GEOMETRY_ASYNC_UPLOAD")) env["VICTORY_GEOMETRY_ASYNC_UPLOAD"] = "1";
            }
            if (titleBindings) env["VICTORY_TITLE_BINDINGS"] = "1";
            if (directRendering) env["VICTORY_DIRECT_RENDERING"] = "1";
            if (reuseTableConstants && !env.ContainsKey("VICTORY_TABLE_CONSTANT_REUSE")) env["VICTORY_TABLE_CONSTANT_REUSE"] = "1";
            if (nativeRootTables && !env.ContainsKey("VICTORY_NATIVE_ROOT_TABLES")) env["VICTORY_NATIVE_ROOT_TABLES"] = "1";
            if (nativeComputeTables && !env.ContainsKey("VICTORY_NATIVE_COMPUTE_TABLES")) env["VICTORY_NATIVE_COMPUTE_TABLES"] = "1";
            if (nativeIndirectDraws && !env.ContainsKey("VICTORY_NATIVE_INDIRECT_DRAWS")) env["VICTORY_NATIVE_INDIRECT_DRAWS"] = "1";
            if (prepareSingleIndirect && !env.ContainsKey("VICTORY_PREPARE_SINGLE_INDIRECT")) env["VICTORY_PREPARE_SINGLE_INDIRECT"] = "1";
            if (indirectBufferHint && !env.ContainsKey("VICTORY_INDIRECT_BUFFER_HINT")) env["VICTORY_INDIRECT_BUFFER_HINT"] = "1";
            if (batchResourceRetire && !env.ContainsKey("VICTORY_BATCH_RESOURCE_RETIRE")) env["VICTORY_BATCH_RESOURCE_RETIRE"] = "1";
            if (nativeSingleGraphics && !env.ContainsKey("VICTORY_NATIVE_SINGLE_GRAPHICS")) env["VICTORY_NATIVE_SINGLE_GRAPHICS"] = "1";
            if (compiledRefresh && !env.ContainsKey("VICTORY_COMPILED_REFRESH")) env["VICTORY_COMPILED_REFRESH"] = "1";
            if (disjointRefreshFront && !env.ContainsKey("VICTORY_DISJOINT_REFRESH_FRONT")) env["VICTORY_DISJOINT_REFRESH_FRONT"] = "1";
            if (journalBatches && !env.ContainsKey("VICTORY_JOURNAL_BATCHES")) env["VICTORY_JOURNAL_BATCHES"] = "1";
            if (translateTiming) env["VICTORY_TRANSLATE_TIMING"] = "1";
            if (stallBenchmark) {
                env["VICTORY_STALL_BENCH"] = "1";
                env["VICTORY_STREAM_TIMING"] = "1";
                env["VICTORY_PIPELINE_FIRST_USE_TIMING"] = "1";
                env["VICTORY_FRAMEGEN"] = "0";
                env["VICTORY_FSR_FRAMEGEN"] = "0";
                env.Remove("VICTORY_FRAMEGEN_FRAMES");
            }
            if (compiledDetile && !env.ContainsKey("VICTORY_COMPILED_DETILE")) env["VICTORY_COMPILED_DETILE"] = "1";
            if (directTextureUploads && !env.ContainsKey("VICTORY_DIRECT_TEXTURE_UPLOADS")) env["VICTORY_DIRECT_TEXTURE_UPLOADS"] = "1";
            if (fragmentedTextureReads && !env.ContainsKey("VICTORY_FRAGMENTED_TEXTURE_READS")) env["VICTORY_FRAGMENTED_TEXTURE_READS"] = "1";
            if (packedUploadFills && !env.ContainsKey("VICTORY_PACKED_UPLOAD_FILLS")) env["VICTORY_PACKED_UPLOAD_FILLS"] = "1";
            if (streamUploads && !env.ContainsKey("VICTORY_STREAM_UPLOADS")) env["VICTORY_STREAM_UPLOADS"] = "1";
            if (reuseVramBlocks && !env.ContainsKey("VICTORY_TEXTURE_REUSE_FULL")) env["VICTORY_TEXTURE_REUSE_FULL"] = "1";
            if (victyx)
            {
                if (!env.ContainsKey("VICTORY_PLACED_ORDER")) env["VICTORY_PLACED_ORDER"] = "1";
                if (!env.ContainsKey("VICTORY_PLACED_READS")) env["VICTORY_PLACED_READS"] = "1";
                if (card.Nvidia && !env.ContainsKey("VICTORY_RAW_TWIN_OFF16")) env["VICTORY_RAW_TWIN_OFF16"] = "3";
            }
            if (inputAudit)
            {
                env["VICTORY_INPUT_AUDIT"] = "1";
                string filter;
                if (!env.TryGetValue("VICTORY_LOG", out filter)) filter = "info";
                env["VICTORY_LOG"] = filter + ",victory_loader::action_keys::title_bindings=info,victory_hle::modules::gameinput=info";
            }
            if (saveAudit)
            {
                env["VICTORY_SAVE_AUDIT"] = "1";
                string filter;
                if (!env.TryGetValue("VICTORY_LOG", out filter)) filter = "info";
                env["VICTORY_LOG"] = filter + ",victory_hle::modules::xgamesave=info";
            }
            if (vehicleTrace)
            {
                env["VICTORY_VEHICLE_TRACE"] = "1";
                string filter;
                if (!env.TryGetValue("VICTORY_LOG", out filter)) filter = "info";
                env["VICTORY_LOG"] = filter + ",victory_hle::modules::gameinput=info,victory_hle::modules::lifecycle=info";
            }
            env["VICTORY_GAME_DIR"] = Path.GetDirectoryName(exe);
            string console = Settings.SeriesS(store) ? "series-s" : "series-x";
            cancelled = false;
            loading = new LoadingForm();
            loading.Skipped += delegate { EndProcess(tool); };
            loading.Cancelled += delegate { cancelled = true; EndProcess(tool); EndProcess(game); };
            loading.Show();
            Hide();
            Thread t = new Thread(delegate() { Prepare(exe, console, env, fetchD3d12); });
            t.IsBackground = true;
            t.Start();
        }

        void Ui(Action a)
        {
            try { if (IsHandleCreated) BeginInvoke(a); }
            catch (InvalidOperationException) { }
        }

        void Stage(string stage, string detail, int done, int total)
        {
            Ui(delegate { if (loading != null) loading.Show_(stage, detail, done, total); });
        }

        void EnsureNvProfile()
        {
            if (!card.Nvidia || !File.Exists(Victory)) return;
            try
            {
                ProcessStartInfo check = new ProcessStartInfo(Victory, "nvprofile");
                check.UseShellExecute = false;
                check.CreateNoWindow = true;
                check.WorkingDirectory = here;
                int code = -1;
                using (Process p = Process.Start(check))
                {
                    if (p != null && p.WaitForExit(5000)) code = p.ExitCode;
                }
                if (code == 2)
                {
                    Stage("Setting NVIDIA driver shader heap profile", "Windows may ask for administrator permission once.", -1, 0);
                    ProcessStartInfo elev = new ProcessStartInfo(Victory, "nvprofile");
                    elev.UseShellExecute = true;
                    elev.Verb = "runas";
                    elev.WorkingDirectory = here;
                    using (Process p = Process.Start(elev))
                    {
                        if (p != null) p.WaitForExit(15000);
                    }
                }
            }
            catch (System.ComponentModel.Win32Exception) { }
            catch (Exception) { }
        }

        // (Worker thread.) Shaders, pipelines, then the title.
        void Prepare(string exe, string console, Dictionary<string, string> env, bool fetchD3d12)
        {
            try
            {
                Directory.CreateDirectory(Store.LogDir);
                EnsureNvProfile();
                if (fetchD3d12)
                {
                    Stage("Fetching Microsoft's Direct3D 12 runtime", "Windows 10 needs it: about 20 MB from nuget.org, once.", -1, 0);
                    int got = RunTool("get-d3d12", env, Path.Combine(Store.LogDir, "get-d3d12.log"), delegate(string line) { });
                    if (cancelled) { Ui(delegate { BackToLauncher("Cancelled."); }); return; }
                    if (got != 0 || D3d12Check.Missing(here)) { Ui(delegate { BackToLauncher("Microsoft's Direct3D 12 runtime could not be fetched (see get-d3d12.log under Logs)."); }); return; }
                }
                Dictionary<string, string> toolEnv = new Dictionary<string, string>(env, StringComparer.OrdinalIgnoreCase);
                // The tools cannot ask the card as a run does: NVIDIA and Intel cards run waves of
                // 32 lanes, AMD cards the console's 64.
                if (!card.Amd) toolEnv["VICTORY_HOST_WAVE"] = "32";
                FileInfo layer = new FileInfo(Victory);
                List<string> parts = new List<string>();
                foreach (KeyValuePair<string, string> p in toolEnv)
                    if (!p.Key.StartsWith("VICTORY_TRAINER", StringComparison.OrdinalIgnoreCase)
                        && Array.IndexOf(Settings.NotOfShaders, p.Key.ToUpperInvariant()) < 0) parts.Add(p.Key + "=" + p.Value);
                parts.Sort(StringComparer.Ordinal);
                string stamp = layer.Length + " " + layer.LastWriteTimeUtc.Ticks + " " + Path.GetDirectoryName(exe) + " " + string.Join(" ", parts.ToArray());
                string stampFile = Path.Combine(Store.Dir, "prepared.txt");
                string before = File.Exists(stampFile) ? File.ReadAllText(stampFile) : "";
                string prepLog = Path.Combine(Store.LogDir, "prepare.log");
                File.WriteAllText(prepLog, "");
                if (prepareOnly)
                {
                    Stage("Preparing the Windows image", "Applying the selected graphics and display settings.", -1, 0);
                    int imageCode = RunTool("run \"" + exe + "\" --console " + console + " --prepare-image", env, prepLog, delegate(string line) { });
                    if (cancelled) { Ui(delegate { BackToLauncher("Cancelled."); }); return; }
                    if (imageCode != 0)
                    {
                        Ui(delegate { BackToLauncher("The Windows image could not be prepared. See prepare.log under Logs."); });
                        return;
                    }
                }
                DateTime began = DateTime.Now;
                if (before != stamp)
                {
                    int total = 0;
                    int.TryParse(store.Get("shader_total", "0"), out total);
                    // The title 1.0.2.1 has 25,758 (before a first pass has counted them here).
                    if (total == 0) total = 25758;
                    int last = 0;
                    Stage("Translating the title's shaders", "Once per version of the compatibility layer and set of switches: a few minutes.", -1, 0);
                    int code = RunTool("shaders \"" + Path.GetDirectoryName(exe) + "\"", toolEnv, prepLog, delegate(string line)
                    {
                        Match m = Regex.Match(line, @"^(\d+) shaders in the cache");
                        if (!m.Success) return;
                        last = int.Parse(m.Groups[1].Value);
                        Stage("Translating the title's shaders", string.Format("{0:N0} shaders done, {1:0} s. Once per version of the compatibility layer and set of switches.", last, (DateTime.Now - began).TotalSeconds), last, total);
                    });
                    if (cancelled) { Ui(delegate { BackToLauncher("Cancelled."); }); return; }
                    if (code != 0) { Ui(delegate { BackToLauncher("The shaders could not be translated (see prepare.log under Logs). Is the game folder right?"); }); return; }
                    File.WriteAllText(stampFile, stamp);
                    if (last > 0) { int t = last; Ui(delegate { store.Set("shader_total", t.ToString()); store.Save(); }); }
                }
                began = DateTime.Now;
                Stage("Compiling pipelines", "Those earlier runs asked for. Seconds; much longer after an update of the compatibility layer or graphics driver.", -1, 0);
                int known = -1;
                int warmRemaining = -1;
                Ui(delegate { if (loading != null) loading.CanSkip(true); });
                int warmCode = RunTool("warm --used", toolEnv, prepLog, delegate(string line)
                {
                    Match k = Regex.Match(line, @"^(\d+) pipelines known");
                    if (k.Success) known = int.Parse(k.Groups[1].Value);
                    Match result = Regex.Match(line, @"^pipeline warm result .* remaining=(\d+)$");
                    if (result.Success) warmRemaining = int.Parse(result.Groups[1].Value);
                    Match m = Regex.Match(line, @"^(\d+) of (\d+), ");
                    if (!m.Success) return;
                    int done = int.Parse(m.Groups[1].Value), all = int.Parse(m.Groups[2].Value);
                    double spent = (DateTime.Now - began).TotalSeconds;
                    double left = done > 0 ? spent * (all - done) / done : 0;
                    string rest = left >= 90 ? string.Format("about {0:0} minutes left", left / 60) : string.Format("about {0:0} s left", left);
                    string slow = left >= 600 ? " The graphics driver is compiling them anew (after an update, or the first time from this folder). Skip starts the game now; they are then compiled as scenes need them, with a slow picture at first." : "";
                    Stage("Compiling pipelines", string.Format("{0:N0} of {1:N0}, {2}.", done, all, rest) + slow, done, all);
                });
                Ui(delegate { if (loading != null) loading.CanSkip(false); });
                if (cancelled) { Ui(delegate { BackToLauncher("Cancelled."); }); return; }
                if (prepareOnly)
                {
                    Ui(delegate { if (loading != null) { loading.Close(); loading = null; } Environment.ExitCode = warmCode; Application.Exit(); });
                    return;
                }
                Stage("Starting the title", warmCode != 0
                    ? (warmRemaining >= 0 ? string.Format("Pipeline warm-up stopped with {0:N0} left. They can still compile during play. Details are in prepare.log.", warmRemaining)
                        : "Pipeline warm-up stopped early. Some pipelines may compile during play. Details are in prepare.log.")
                    : known == 0
                    ? "First run on this PC: every scene compiles its pipelines the first time it is shown. The first scene keeps the loading picture while they are made (up to two minutes); later ones can be slow and miss objects for about a minute. This is remembered; the next start compiles them here, ahead. F1 while playing: settings."
                    : "The window appears in about half a minute. F1 while playing: settings, restart, quit.", -1, 0);
                Ui(delegate { Start(exe, console, env); });
            }
            catch (Exception e)
            {
                string text = e.Message;
                Ui(delegate { BackToLauncher("Could not prepare: " + text); });
            }
        }

        static ProcessStartInfo Info(string exe, string arguments, string folder, Dictionary<string, string> env)
        {
            ProcessStartInfo i = new ProcessStartInfo(exe, arguments);
            i.UseShellExecute = false; i.CreateNoWindow = true;
            i.RedirectStandardOutput = true; i.RedirectStandardError = true;
            i.StandardOutputEncoding = Encoding.UTF8; i.StandardErrorEncoding = Encoding.UTF8;
            i.WorkingDirectory = folder;
            // Switches left over in this session do not reach the run.
            List<string> old = new List<string>();
            foreach (System.Collections.DictionaryEntry e in i.EnvironmentVariables)
                if (e.Key.ToString().StartsWith("VICTORY_", StringComparison.OrdinalIgnoreCase)
                    && !e.Key.ToString().StartsWith("VICTORY_RECORD", StringComparison.OrdinalIgnoreCase)) old.Add(e.Key.ToString());
            foreach (string k in old) i.EnvironmentVariables.Remove(k);
            foreach (KeyValuePair<string, string> p in env) i.EnvironmentVariables[p.Key] = p.Value;
            return i;
        }

        int RunTool(string arguments, Dictionary<string, string> env, string logFile, Action<string> line)
        {
            object gate = new object();
            using (StreamWriter w = new StreamWriter(logFile, true, new UTF8Encoding(false)))
            using (Process p = new Process())
            {
                w.AutoFlush = true;
                p.StartInfo = Info(Victory, arguments, here, env);
                DataReceivedEventHandler on = delegate(object sender, DataReceivedEventArgs e)
                {
                    if (e.Data == null) return;
                    lock (gate) { w.WriteLine(e.Data); }
                    line(e.Data);
                };
                p.OutputDataReceived += on;
                p.ErrorDataReceived += on;
                lock (gate) { w.WriteLine("> victory.exe " + arguments); }
                p.Start();
                tool = p;
                p.BeginOutputReadLine(); p.BeginErrorReadLine();
                p.WaitForExit();
                tool = null;
                return p.ExitCode;
            }
        }

        // Ends a tool or the game. The processes `victory warm` starts end by themselves at their
        // next line once the one that started them is gone.
        static void EndProcess(Process p)
        {
            if (p == null) return;
            try
            {
                if (p.HasExited) return;
                p.Kill();
                p.WaitForExit(5000);
            }
            catch (Exception) { }
        }

        void Start(string exe, string console, Dictionary<string, string> env)
        {
            if (cancelled) { BackToLauncher("Cancelled."); return; }
            try
            {
                // The last 8 logs are kept.
                string[] old = Directory.GetFiles(Store.LogDir, "ocean-drive-*.log");
                Array.Sort(old, StringComparer.Ordinal);
                for (int n = 0; n < old.Length - 7; n++) { try { File.Delete(old[n]); } catch (IOException) { } }
                // A capture trigger left by an earlier run (the layer watches the file and does not remove it) would
                // capture this run's first frame, and a run takes one capture: F2 then did nothing (2026-11-29).
                try { File.Delete(Path.Combine(Settings.CaptureDir, "go")); } catch (IOException) { } catch (UnauthorizedAccessException) { }
                logPath = Path.Combine(Store.LogDir, "ocean-drive-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + ".log");
                log = new StreamWriter(logPath, false, new UTF8Encoding(false));
                log.AutoFlush = true;
                List<string> parts = new List<string>();
                foreach (KeyValuePair<string, string> p in env)
                    if (p.Key != "VICTORY_GAME_DIR" && p.Key != "VICTORY_DSTORAGE_LOG") parts.Add(p.Key + "=" + p.Value);
                parts.Sort(StringComparer.Ordinal);
                log.WriteLine("# launcher " + Application.ProductVersion + "; card: " + card.Name + string.Format(" {0:0.#} GB", card.Gb) + "; console=" + console + "; display=" + store.Get("display", "fullscreen") + "; switches: " + string.Join(" ", parts.ToArray()));
                Process p2 = new Process();
                p2.StartInfo = Info(Victory, "run \"" + exe + "\" --console " + console + " --execute", here, env);
                StreamWriter w = log;
                DataReceivedEventHandler on = delegate(object sender, DataReceivedEventArgs e)
                {
                    if (e.Data == null) return;
                    if (e.Data.StartsWith("victory-key ", StringComparison.Ordinal))
                    {
                        string key = e.Data.Substring(12).Trim();
                        Ui(delegate { GameKey(key); });
                    }
                    Match startup = Regex.Match(e.Data, @"^startup-pipelines (\d+) (\d+) (\d+)$");
                    if (startup.Success)
                    {
                        int done = int.Parse(startup.Groups[1].Value), total = int.Parse(startup.Groups[2].Value);
                        if (done == total) Stage("Starting the title", startup.Groups[3].Value + " pipelines ready for this session. Waiting for the game window.", -1, 0);
                        else Stage("Preparing pipelines for this session", done + " of " + total + "; " + startup.Groups[3].Value + " ready. The game starts after preparation.", done, total);
                    }
                    lock (w) { try { w.WriteLine(e.Data); } catch (ObjectDisposedException) { } }
                };
                p2.OutputDataReceived += on;
                p2.ErrorDataReceived += on;
                p2.Start();
                p2.BeginOutputReadLine(); p2.BeginErrorReadLine();
                game = p2;
                SetPriority();
                window = IntPtr.Zero;
                watch.Start();
            }
            catch (Exception e)
            {
                BackToLauncher("The title could not be started: " + e.Message);
            }
        }

        void BackToLauncher(string text)
        {
            watch.Stop();
            if (loading != null) { loading.Close(); loading = null; }
            if (menu != null) { menu.Close(); menu = null; }
            if (game != null) { try { game.Dispose(); } catch (Exception) { } game = null; }
            if (log != null) { lock (log) { log.Dispose(); } log = null; }
            window = IntPtr.Zero;
            status.Text = text;
            settingsPage.Fill();
            Opacity = 1.0;
            Show();
            Activate();
            ApplyShellLayout();
            WindowChrome.ForceFullRepaint(this);
        }

        // The last "Error: ..." line the game wrote, with a space in front; "" if none.
        string LastError()
        {
            try
            {
                // The game's output is read to its end first.
                if (game != null) game.WaitForExit();
                string found = "";
                using (FileStream f = new FileStream(logPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                using (StreamReader r = new StreamReader(f))
                {
                    string line;
                    while ((line = r.ReadLine()) != null)
                        if (line.StartsWith("Error: ", StringComparison.Ordinal)) found = line.Substring(7);
                }
                return found.Length > 0 ? "\n\n" + found + "\n\n" : "";
            }
            catch (Exception) { return ""; }
        }

        // ---- while the title runs (every 40 ms) ----

        void Watch()
        {
            if (game == null) return;
            if (game.HasExited)
            {
                int code = 0;
                try { code = game.ExitCode; } catch (InvalidOperationException) { }
                if (quitting) { Application.Exit(); return; }
                BackToLauncher(window == IntPtr.Zero
                    ? "The title ended before its window appeared (code " + code + ")." + LastError() + " The rest is at the end of the newest log (Logs)."
                    : "The title ended (code " + code + "). Log: " + Path.GetFileName(logPath));
                return;
            }
            if (window == IntPtr.Zero)
            {
                game.Refresh();
                IntPtr h = game.MainWindowHandle;
                if (h == IntPtr.Zero) return;
                window = h;
                if (loading != null) { loading.Close(); loading = null; }
            }
        }

        // A key the game's window was given (its line "victory-key F1" on standard output).
        void GameKey(string key)
        {
            if (game == null) return;
            if (key == "F1")
            {
                if (menu != null && menu.Visible) CloseMenu();
                else OpenMenu();
            }
            // F2 (diagnostics build): the frame being drawn is saved.
            else if (key == "F2" && Settings.Diag(store))
            {
                try
                {
                    Directory.CreateDirectory(Settings.CaptureDir);
                    File.WriteAllText(Path.Combine(Settings.CaptureDir, "go"), "go");
                    File.AppendAllText(Path.Combine(Settings.CaptureDir, "notes.txt"), DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " F2, log " + Path.GetFileName(logPath) + "\r\n");
                }
                catch (IOException) { }
            }
        }

        void SetPriority()
        {
            if (game == null) return;
            try
            {
                string p = store.Get("priority", "normal");
                game.PriorityClass = p == "high" ? ProcessPriorityClass.High : p == "above" ? ProcessPriorityClass.AboveNormal : ProcessPriorityClass.Normal;
            }
            catch (Exception) { }
        }

        void OpenMenu()
        {
            if (menu == null)
            {
                menu = new MenuForm(store, card);
                menu.Back += CloseMenu;
                menu.Changed += delegate(Opt o)
                {
                    if (o != null && o.Key == "priority") SetPriority();
                };
                menu.Restart += delegate { RestartGame(); };
                menu.Quit += delegate { quitting = true; EndGame(); };
            }
            bool firstShow = !menu.IsHandleCreated;
            menu.PrepareOpen();
            if (firstShow) menu.Opacity = 0.0;
            PlaceMenu();
            menu.Show();
            menu.Activate();
            WindowChrome.ForceFullRepaint(menu);
        }

        void PlaceMenu()
        {
            Rectangle m = window != IntPtr.Zero ? Screen.FromHandle(window).Bounds : Screen.PrimaryScreen.Bounds;
            menu.Location = new Point(m.Left + (m.Width - menu.Width) / 2, m.Top + (m.Height - menu.Height) / 2);
        }

        void CloseMenu()
        {
            if (menu != null)
            {
                menu.OnHide();
                menu.Hide();
            }
            if (window != IntPtr.Zero) Native.SetForegroundWindow(window);
        }

        // Asks the window to close, then ends the process (the title has no way out of its own).
        void EndGame()
        {
            if (menu != null)
            {
                menu.OnHide();
                menu.Hide();
            }
            Process p = game;
            if (p == null) return;
            try
            {
                if (!p.HasExited) { p.CloseMainWindow(); if (!p.WaitForExit(2500)) EndProcess(p); p.WaitForExit(5000); }
            }
            catch (Exception) { }
        }

        void RestartGame()
        {
            EndGame();
            BackToLauncher("");
            Play();
        }
    }

    static class Program
    {
        [STAThread]
        static void Main(string[] args)
        {
            Native.SetProcessDPIAware();
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            if (Updates.ApplyMode(args)) return;
            bool first;
            using (Mutex one = new Mutex(true, "OceanDriveLauncher-7c1e", out first))
            {
                if (!first)
                {
                    MessageBox.Show(Brand.Name + " is running already (press F1 in the game for its settings).", Brand.Name, MessageBoxButtons.OK, MessageBoxIcon.Information);
                    return;
                }
                IntroSplash.ShowIfInteractive(args);
                Application.Run(new MainForm(args));
            }
        }
    }
}
