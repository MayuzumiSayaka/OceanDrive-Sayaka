// Game-style categorized configuration page with interactive steppers and live option inspector.
// C# 5 compatible (.NET Framework 4.0 csc.exe).
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Web.Script.Serialization;
using System.Windows.Forms;

namespace OceanDrive
{
    class SettingRow : Control
    {
        readonly Opt option;
        int selectedIndex;
        bool inspected;
        bool hovered;
        int hoverZone; // 0 = body, -1 = prev arrow, 1 = next arrow

        public event EventHandler SelectionChanged;
        public event EventHandler Inspected;

        public SettingRow(Opt opt)
        {
            option = opt;
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint |
                ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw | ControlStyles.Selectable, true);
            Size = new Size(504, 54);
            Cursor = Cursors.Hand;
            TabStop = true;
            AccessibleName = opt.Label;
        }

        public Opt Option { get { return option; } }

        public int SelectedIndex
        {
            get { return selectedIndex; }
            set
            {
                if (option.Values.Length == 0) return;
                int clamped = Math.Max(0, Math.Min(option.Values.Length - 1, value));
                if (selectedIndex == clamped) return;
                selectedIndex = clamped;
                Invalidate();
            }
        }

        public bool IsInspected
        {
            get { return inspected; }
            set
            {
                if (inspected == value) return;
                inspected = value;
                Invalidate();
            }
        }

        Rectangle StepperRect
        {
            get
            {
                int w = Math.Min(274, Math.Max(180, Width / 2 + 18));
                return new Rectangle(Width - w - 12, 9, w, Height - 20);
            }
        }

        Rectangle PrevArrowRect
        {
            get { Rectangle s = StepperRect; return new Rectangle(s.Left, s.Top, 30, s.Height); }
        }

        Rectangle NextArrowRect
        {
            get { Rectangle s = StepperRect; return new Rectangle(s.Right - 30, s.Top, 30, s.Height); }
        }

        void Step(int delta)
        {
            if (!Enabled || option.Values.Length == 0) return;
            int next = (selectedIndex + delta + option.Values.Length) % option.Values.Length;
            if (next != selectedIndex)
            {
                selectedIndex = next;
                Invalidate();
                EventHandler handler = SelectionChanged;
                if (handler != null) handler(this, EventArgs.Empty);
            }
        }

        void RaiseInspected()
        {
            EventHandler handler = Inspected;
            if (handler != null) handler(this, EventArgs.Empty);
        }

        protected override void OnMouseEnter(EventArgs e)
        {
            hovered = true;
            RaiseInspected();
            Invalidate();
            base.OnMouseEnter(e);
        }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            int zone = PrevArrowRect.Contains(e.Location) ? -1 : NextArrowRect.Contains(e.Location) ? 1 : 0;
            if (zone != hoverZone)
            {
                hoverZone = zone;
                Invalidate();
            }
            base.OnMouseMove(e);
        }

        protected override void OnMouseLeave(EventArgs e)
        {
            hovered = false;
            hoverZone = 0;
            Invalidate();
            base.OnMouseLeave(e);
        }

        protected override void OnGotFocus(EventArgs e)
        {
            RaiseInspected();
            Invalidate();
            base.OnGotFocus(e);
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            Focus();
            RaiseInspected();
            if (e.Button == MouseButtons.Left && Enabled)
            {
                if (PrevArrowRect.Contains(e.Location)) Step(-1);
                else if (NextArrowRect.Contains(e.Location) || StepperRect.Contains(e.Location)) Step(1);
            }
            base.OnMouseDown(e);
        }

        protected override void OnKeyDown(KeyEventArgs e)
        {
            if (e.KeyCode == Keys.Left) { Step(-1); e.Handled = true; }
            else if (e.KeyCode == Keys.Right || e.KeyCode == Keys.Enter || e.KeyCode == Keys.Space) { Step(1); e.Handled = true; }
            base.OnKeyDown(e);
        }

        protected override void OnPaintBackground(PaintEventArgs e)
        {
            Color bg = Parent != null ? Parent.BackColor : Theme.Panel;
            using (SolidBrush b = new SolidBrush(bg))
                e.Graphics.FillRectangle(b, ClientRectangle);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            Rectangle rect = new Rectangle(0, 0, Width - 1, Height - 1);

            Color rowBg = inspected ? Theme.SurfaceAlt : hovered ? Color.FromArgb(31, 29, 46) : Theme.Surface;
            Color rowBorder = inspected ? Theme.BorderBright : hovered ? Theme.BorderBright : Theme.Border;
            using (SolidBrush fill = new SolidBrush(rowBg))
                Draw.FillRoundRect(g, fill, rect, 8);
            using (Pen border = new Pen(rowBorder, 1f))
                Draw.DrawRoundRect(g, border, rect, 8);

            if (inspected)
            {
                Rectangle bar = new Rectangle(2, 10, 3, Math.Max(10, Height - 20));
                using (SolidBrush barBrush = new SolidBrush(Theme.Accent))
                    Draw.FillRoundRect(g, barBrush, bar, 2);
            }

            Rectangle step = StepperRect;
            Rectangle titleRect = new Rectangle(14, 0, Math.Max(40, step.Left - 20), Height);
            TextRenderer.DrawText(g, option.Label, Scaling.Font("Segoe UI Semibold", 10.2f, FontStyle.Bold), titleRect,
                Enabled ? Theme.Text : Theme.Dim,
                TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            // Interactive stepper capsule (calm when idle, bright cyan highlight when active/hovered)
            Color pillBg = Enabled ? Theme.Panel : Theme.Surface;
            Color pillBorder = !Enabled ? Theme.Border : (hovered || inspected) ? Theme.Cyan : Theme.Border;
            using (SolidBrush pbg = new SolidBrush(pillBg))
                Draw.FillRoundRect(g, pbg, step, 6);
            using (Pen pbp = new Pen(pillBorder, 1f))
                Draw.DrawRoundRect(g, pbp, step, 6);

            Rectangle prevRect = PrevArrowRect;
            Rectangle nextRect = NextArrowRect;
            if (Enabled && hoverZone == -1)
            {
                using (SolidBrush hb = new SolidBrush(Color.FromArgb(45, Theme.Cyan)))
                    Draw.FillRoundRect(g, hb, Rectangle.Inflate(prevRect, -2, -2), 4);
            }
            else if (Enabled && hoverZone == 1)
            {
                using (SolidBrush hb = new SolidBrush(Color.FromArgb(45, Theme.Cyan)))
                    Draw.FillRoundRect(g, hb, Rectangle.Inflate(nextRect, -2, -2), 4);
            }

            Font arrowFont = Scaling.Font("Segoe UI", 11.5f, FontStyle.Bold);
            Color arrowColor = Enabled ? (hovered || inspected ? Theme.Cyan : Theme.Dim) : Theme.Muted;
            TextRenderer.DrawText(g, "\u25C2", arrowFont, prevRect, arrowColor,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
            TextRenderer.DrawText(g, "\u25B8", arrowFont, nextRect, arrowColor,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);

            string rawName = option.Names.Length > selectedIndex ? option.Names[selectedIndex] : "";
            string valueText = ShortValue(rawName);
            Rectangle valRect = new Rectangle(prevRect.Right + 2, step.Top, Math.Max(20, nextRect.Left - prevRect.Right - 4), step.Height);
            TextRenderer.DrawText(g, valueText, Scaling.Font("Segoe UI Semibold", 9.8f, FontStyle.Bold), valRect,
                Enabled ? Theme.Text : Theme.Muted,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            // Segmented pip bar under the stepper
            int count = option.Values.Length;
            if (count > 1 && count <= 8)
            {
                int gap = 4;
                int segW = Math.Max(8, (step.Width - (count - 1) * gap) / count);
                int totalW = count * segW + (count - 1) * gap;
                int sx = step.Left + (step.Width - totalW) / 2;
                int sy = step.Bottom + 4;
                for (int i = 0; i < count; i++)
                {
                    Color segColor = !Enabled ? Theme.Border : i == selectedIndex ? (inspected || hovered ? Theme.Cyan : Theme.Accent) : Theme.Border;
                    using (SolidBrush sb = new SolidBrush(segColor))
                        g.FillRectangle(sb, sx, sy, segW, 3);
                    sx += segW + gap;
                }
            }
        }

        static string ShortValue(string full)
        {
            if (string.IsNullOrEmpty(full)) return "";
            int paren = full.IndexOf(" (", StringComparison.Ordinal);
            string trimmed = paren > 0 ? full.Substring(0, paren).Trim() : full.Trim();
            trimmed = trimmed.Replace(": ", " \u2022 ");
            return trimmed;
        }
    }

    class SettingsPage
    {
        static readonly string[] CategoryTitles = { "Display & Quality", "Upscaling & FG", "Controls & HUD", "System & Advanced", "Experiments" };
        static readonly int[] CategoryWidths = { 144, 128, 132, 154, 118 };
        static readonly string[][] CategoryKeys = {
            new string[] { "display", "resolution", "raytracing", "textures", "water", "ambient" },
            new string[] { "dlss", "framegen", "fg_unlocker", "vram" },
            new string[] { "input", "prompts", "perf_overlay", "profile" },
            new string[] { "priority", "build", "log" },
            new string[0]
        };

        static readonly Opt[] AdvancedSwitches = new Opt[] {
            new Opt("extra:VICTORY_AMBIENT_AIR", "Outdoor air light", false, "__default__",
                new string[] { "__default__", "0.8", "1.2", "1.5", "2.0" },
                new string[] { "Default (1.5)", "Low (0.8 — deeper contrast)", "Medium (1.2)", "Standard (1.5)", "High (2.0 — bright haze)" },
                "Adjusts indirect sky and air scatter brightness when full ray-traced global illumination is limited.\n\nAllowed values:\n• Default (1.5): Balanced outdoor clarity.\n• 0.8: Darker shadows and richer street contrast.\n• 1.2: Slightly toned down daylight bounce.\n• 2.0: Brighter hazy atmosphere and indoor bounce."),
            new Opt("extra:VICTORY_AMBIENT_SPECULAR", "Ambient reflections", false, "__default__",
                new string[] { "__default__", "0", "0.5", "1.0" },
                new string[] { "Default (Off / 0)", "Off (0 — clean matte)", "Subtle (0.5)", "Full (1.0)" },
                "Controls fallback specular bounce on glossy surfaces when full RT reflections are off.\n\nAllowed values:\n• Default / Off (0): Cleanest look without grainy fake sheen.\n• 0.5: Subtle indirect reflection sheen.\n• 1.0: Full ambient specular bounce."),
            new Opt("extra:OCEAN_ASYNC_COMPUTE", "Async compute queue", false, "__default__",
                new string[] { "__default__", "1", "0" },
                new string[] { "Default (On / 1)", "On (1 — parallel GPU work)", "Off (0 — serial queue)" },
                "Overlaps compute shaders alongside graphics rendering on the GPU.\n\nAllowed values:\n• Default / On (1): Fast path for RTX 30/40/50 and AMD RDNA GPUs.\n• Off (0): Runs compute sequentially; use only to diagnose driver hangs."),
            new Opt("extra:VICTORY_TEARING", "Tearing / V-Sync", false, "__default__",
                new string[] { "__default__", "1", "0" },
                new string[] { "Default (Auto)", "Allow tearing (1 — low lag)", "V-Sync on (0 — tear free)" },
                "Controls whether presented frames wait for vertical blank in borderless/fullscreen modes.\n\nAllowed values:\n• Default (Auto): Follows Display and Frame Gen mode.\n• 1 (Allow tearing): Lowest input latency for G-Sync / FreeSync / VRR.\n• 0 (V-Sync on): Prevents tearing (automatically used by Lossless Scaling)."),
            new Opt("extra:VICTORY_EARLY_DEPTH", "Early depth culling", false, "__default__",
                new string[] { "__default__", "1", "0" },
                new string[] { "Default (On / 1)", "On (1 — faster shading)", "Off (0 — debug fallback)" },
                "Uses hardware early-Z rejection so hidden geometry behind cars and walls is skipped early.\n\nAllowed values:\n• Default / On (1): Recommended GPU optimization.\n• Off (0): Compatibility fallback if occluded surfaces look wrong."),
            new Opt("extra:VICTORY_HELPER_PRIORITY", "Worker thread priority", false, "__default__",
                new string[] { "__default__", "1", "0" },
                new string[] { "Default (Boosted / 1)", "Boosted (1 — low stutter)", "Normal (0 — share CPU)" },
                "Sets Windows thread scheduling priority for background asset and command-list workers.\n\nAllowed values:\n• Default / 1: Keeps background work responsive during fast driving.\n• 0 (Normal): Leaves CPU headroom for screen recorders or Lossless Scaling."),
            new Opt("extra:VICTORY_FG_BARS_CLEAR", "FSR letterbox clear", false, "__default__",
                new string[] { "__default__", "1", "0" },
                new string[] { "Default (On / 1)", "On (1 — crisp edges)", "Off (0 — raw bars)" },
                "Clears top/bottom cutscene letterbox and binocular bars during AMD FSR 3 Frame Generation.\n\nAllowed values:\n• Default / On (1): Prevents ghosting or smearing along black borders.\n• Off (0): Leaves letterbox margins untouched."),
            new Opt("extra:VICTORY_PIPELINE_BOOK", "Pipeline pre-compile", false, "__default__",
                new string[] { "__default__", "1", "0" },
                new string[] { "Default (On / 1)", "On (1 — reduce hitches)", "Off (0 — on demand)" },
                "Compiles previously seen DX12 pipeline states ahead of gameplay so streaming new neighborhoods stays smooth.\n\nAllowed values:\n• Default / On (1): Recommended smooth playback.\n• Off (0): Skips pipeline book pre-compilation.")
        };

        static readonly Opt[] ExperimentSwitches = new Opt[] {
            new Opt("extra:VICTORY_VRS", "Hardware VRS", false, "__default__",
                new string[] { "__default__", "off", "split-hq", "split-4x2", "split", "hybrid", "adaptive", "adaptive-4x2" },
                new string[] {
                    "Default (Off / 1x1)",
                    "Off (Full 1x1 native)",
                    "Split HQ (2x1 geom, 2x2 HDR)",
                    "Split 4x2 (2x2 geom, 4x2 HDR)",
                    "Split Max (2x2 geom, 4x4 HDR)",
                    "Hybrid (2x2 + SRI HDR)",
                    "Adaptive (1x1-2x2 SRI)",
                    "Adaptive 4x2 (1x1-4x2 SRI)"
                },
                "Controls DX12 Hardware Variable Rate Shading (Tier 1 per-draw and Tier 2 16x16 SRI) while keeping HUD, UI, and depth-only passes at crisp 1x1.\n\nAllowed values:\n• Default / Off: Native 1x1 full-rate shading for sharpest image and clean DLSS input.\n• Split HQ / Split 4x2 / Split Max: Lower shading rate on geometry/HDR for extra FPS.\n• Hybrid / Adaptive / Adaptive 4x2: Uses Tier 2 screen-space contrast SRI to keep sharp edges finer."),
            new Opt("extra:VICTORY_VRS_SCOPE", "VRS pass scope", false, "__default__",
                new string[] { "__default__", "geom", "world" },
                new string[] { "Default (Auto by mode)", "Geometry only (geom)", "World + HDR lighting (world)" },
                "Selects which rendering passes receive hardware VRS when using constant or adaptive modes.\n\nAllowed values:\n• Default (Auto): World for Adaptive/Hybrid, Geometry for constant modes.\n• Geometry only (geom): Restricts VRS to depth-tested geometry passes.\n• World + HDR lighting (world): Extends VRS across HDR lighting and sky passes."),
            new Opt("extra:VICTORY_HEAP_COALESCE", "Heap write coalescing", false, "__default__",
                new string[] { "__default__", "1", "0" },
                new string[] { "Default (On)", "On (2 MiB upload slabs)", "Off (Per-write copies)" },
                "Batches thousands of tiny fed-heap small writes into coalesced 2 MiB upload slabs to reduce CopyBufferRegion overhead and queue bubbles.\n\nAllowed values:\n• Default / On: Coalesces contiguous small writes.\n• Off: Issues individual copy regions per write."),
            new Opt("extra:VICTORY_SEND_AS_PREPARED", "Send as prepared", false, "__default__",
                new string[] { "__default__", "1", "0", "report" },
                new string[] { "Default (On / Live)", "On (Early group submit)", "Off (Single batch)", "Report only (No split)" },
                "Splits large immediate submissions at dependency-closed list boundaries so the GPU can execute early groups while the CPU prepares later ones.\n\nAllowed values:\n• Default / On: Submits prepared groups early.\n• Off: Submits the entire batch together.\n• Report only: Plans and times splits without changing submission."),
            new Opt("extra:VICTORY_DIRECT_TABLES", "Direct descriptor tables", false, "__default__",
                new string[] { "__default__", "1", "0" },
                new string[] { "Default (On)", "On (Direct host tables)", "Off (Staged tables)" },
                "Binds shader view tables directly against the host heap's persistent SLOT_TABLES word array when no half-view twins or dynamic offsets are needed.\n\nAllowed values:\n• Default / On: Skips extra descriptor table staging.\n• Off: Falls back to per-draw staged descriptor tables."),
            new Opt("extra:VICTORY_RT_FAST_TRACE", "RT fast-trace BVH", false, "__default__",
                new string[] { "__default__", "1", "0" },
                new string[] { "Default (On)", "On (Prefer fast trace)", "Off (Title build flags)" },
                "Overrides top-level and static bottom-level DXR acceleration structures with PREFER_FAST_TRACE for faster ray traversal.\n\nAllowed values:\n• Default / On: Prioritizes ray-tracing traversal speed.\n• Off: Uses the title's original BVH build flags."),
            new Opt("extra:VICTORY_DLSS_PRESET", "DLSS model preset", false, "__default__",
                new string[] { "__default__", "K", "L", "M", "J", "E", "C" },
                new string[] {
                    "Default (Auto: K/M/L)",
                    "Preset K (Transformer v1)",
                    "Preset L (Transformer UltraPerf)",
                    "Preset M (Transformer v2)",
                    "Preset J (Transformer)",
                    "Preset E (CNN sharp)",
                    "Preset C (CNN low ghosting)"
                },
                "Selects the NVIDIA Streamline DLSS Super Resolution model preset.\n\nAllowed values:\n• Default (Auto): Official NVIDIA DLSS 4.5 recommendations (K for DLAA/Quality/Balanced, M for Performance, L for Ultra Performance).\n• Preset K / L / M / J: Override all modes to a specific Transformer preset.\n• Presets E / C: Classic lightweight CNN presets."),
            new Opt("extra:VICTORY_DLSS_REACTIVE", "DLSS reactive mask", false, "__default__",
                new string[] { "__default__", "1", "0" },
                new string[] { "Default (Off)", "On (Feed bias mask)", "Off (Ignore mask)" },
                "Optionally passes the title's FidelityFX reactive mask into DLSS.Input.Bias.Current.Color.Mask. Off by default because FSR's mask encoding can produce dark tiles under DLSS Transformer presets.\n\nAllowed values:\n• Default / Off: Leaves bias mask unbound for clean Transformer shading.\n• On: Experimental opt-in for particles/transparency."),
            new Opt("extra:VICTORY_DLSS_MIP_BIAS", "DLSS texture mip bias", false, "__default__",
                new string[] { "__default__", "off", "-0.5", "-0.75", "-1.0" },
                new string[] {
                    "Default (Auto by scale)",
                    "Off (Console mip bias)",
                    "Fixed -0.5 (Subtle crispness)",
                    "Fixed -0.75 (Balanced sharpness)",
                    "Fixed -1.0 (Max texture detail)"
                },
                "Applies negative MipLODBias (log2(render/output), clamped to [-1.0, 0.0]) strictly to wrapping mipmapped world material samplers when DLSS scales below native, without increasing anisotropy cost or biasing CLAMP/shadow/GI samplers.\n\nAllowed values:\n• Default (Auto): Computes safe negative bias per DLSS scale while respecting existing negative biases.\n• Off: Keeps the title's original mip bias.\n• Fixed: Forces a constant negative mip bias."),
            new Opt("extra:VICTORY_DLSS_AUTO_EXPOSURE", "DLSS auto exposure", false, "__default__",
                new string[] { "__default__", "1", "0" },
                new string[] { "Default (Title/Auto)", "On (Force DLSS auto)", "Off (Prefer title texture)" },
                "Controls whether DLSS computes scene exposure internally from color or reads the title's ExposureTexture.\n\nAllowed values:\n• Default (Title/Auto): Uses title auto-exposure flag or fallback if texture missing.\n• On: Forces DLSS internal auto-exposure.\n• Off: Prefers the title's exposure texture."),
            new Opt("extra:VICTORY_AUDIO_MMCSS", "Pro Audio priority", false, "__default__",
                new string[] { "__default__", "1", "0" },
                new string[] { "Default (On / MMCSS)", "On (Pro Audio MMCSS)", "Off (Normal priority)" },
                "Boosts the audio mixer, XMA decoder workers, and Opus/DSP paths using Windows MMCSS \"Pro Audio\" priority to prevent audio crackles or dropouts under heavy CPU/GPU load.\n\nAllowed values:\n• Default / On: Real-time Pro Audio scheduling.\n• Off: Standard OS thread scheduling."),
            new Opt("extra:VICTORY_ALIAS_SHARE", "Alias pool sharing", false, "__default__",
                new string[] { "__default__", "1", "0" },
                new string[] { "Default (Auto by VRAM)", "On (Share alias heaps)", "Off (Dedicated host copies)" },
                "Controls whether host copies of the title's aliased memory pool share underlying D3D12 heaps.\n\nAllowed values:\n• Default (Auto): Shares automatically under 10 GB VRAM budget.\n• On: Always share alias heaps to save VRAM.\n• Off: Keep dedicated host copies for isolation."),
            new Opt("extra:VICTORY_OPT_RELEASE_HELD", "Async resource reaper", false, "__default__",
                new string[] { "__default__", "1", "0" },
                new string[] { "Default (Off)", "On (Background free)", "Off (Immediate free)" },
                "Offloads D3D12 resource ComPtr release onto a background reaper thread once GPU fences retire.\n\nAllowed values:\n• Default / Off: Frees retired resources inline.\n• On: Releases held resources asynchronously to avoid CPU spikes."),
            new Opt("extra:VICTORY_VIEW_STRIPES", "Striped view locks", false, "__default__",
                new string[] { "__default__", "1", "0" },
                new string[] { "Default (Off)", "On (64-way striped locks)", "Off (Single mutex)" },
                "Replaces the descriptor registry's single global key mutex with 64 cache-line-aligned striped locks.\n\nAllowed values:\n• Default / Off: Uses a single mutex.\n• On: Reduces cross-thread lock contention during descriptor updates."),
            new Opt("extra:VICTORY_OPT_VIEW_MIRROR", "View stride mirror", false, "__default__",
                new string[] { "__default__", "1", "0" },
                new string[] { "Default (Off)", "On (Skip redundant writes)", "Off (Direct writes)" },
                "Mirrors descriptor stride and buffer flags in host memory to skip redundant write-combined GPU writes when values have not changed.\n\nAllowed values:\n• Default / Off: Writes descriptor words directly.\n• On: Deduplicates unchanged WC writes."),
            new Opt("extra:VICTORY_PREWARM_MODE", "Pipeline prewarm mode", false, "__default__",
                new string[] { "__default__", "full", "lazy" },
                new string[] { "Default (Full prewarm)", "Full (Precompile known)", "Lazy (Compile on first use)" },
                "Controls whether recorded DX12 pipelines are compiled during startup prewarm or on demand when first drawn.\n\nAllowed values:\n• Default / Full: Precompiles known pipelines upfront.\n• Lazy: Skips startup prewarm for instant launch (stutters on first encounter).")
        };

        readonly Store store;
        readonly Card card;
        readonly Opt[] allOptions;
        readonly Dictionary<string, Opt> byKey = new Dictionary<string, Opt>();
        readonly Dictionary<string, SettingRow> rows = new Dictionary<string, SettingRow>();
        readonly List<NavButton> tabs = new List<NavButton>();
        readonly Panel[] categoryContainers = new Panel[CategoryTitles.Length];

        // Right-side inspector card controls
        readonly Label inspectCategory;
        readonly Label inspectTitle;
        readonly PillBadge inspectValue;
        readonly TextBox inspectBody;
        readonly Label inspectTiming;
        readonly Label shareStatus;

        static readonly string[] BlockedTuningKeys = new string[] {
            "VICTORY_GAME_DIR", "VICTORY_DATA_DIR", "VICTORY_CACHE_DIR",
            "VICTORY_DSTORAGE_LOG", "VICTORY_CONTROLS_FILE", "VICTORY_ACTION_KEYS_FILE",
            "VICTORY_PC_TEXTURES", "VICTORY_PC_GEOMETRY", "VICTORY_RECORD"
        };

        int activeCategory;
        bool filling;
        string inspectedKey = "";

        public event Action<Opt> Changed;
        public event EventHandler RecommendRequested;

        public SettingsPage(Store store, Card card, Panel page)
        {
            this.store = store;
            this.card = card;
            this.allOptions = Settings.Options(card);
            foreach (Opt o in allOptions) byKey[o.Key] = o;
            foreach (Opt adv in AdvancedSwitches) byKey[adv.Key] = adv;
            foreach (Opt exp in ExperimentSwitches) byKey[exp.Key] = exp;

            // ---- Top Category Bar ----
            int tx = 0;
            for (int i = 0; i < CategoryTitles.Length; i++)
            {
                int idx = i;
                int w = CategoryWidths[i];
                NavButton tab = new NavButton
                {
                    Text = CategoryTitles[i],
                    Location = new Point(tx, 2),
                    Size = new Size(w, 36),
                    AccessibleName = CategoryTitles[i]
                };
                tab.Click += delegate { SelectCategory(idx); };
                tabs.Add(tab);
                page.Controls.Add(tab);
                tx += w + 5;
            }

            Button recommend = Theme.Button("Recommended settings", false);
            recommend.Location = new Point(706, 3);
            recommend.Size = new Size(174, 34);
            recommend.Click += delegate
            {
                EventHandler h = RecommendRequested;
                if (h != null) h(this, EventArgs.Empty);
            };
            page.Controls.Add(recommend);

            // ---- Left Column: Setting Steppers Card ----
            GamingCard listCard = new GamingCard
            {
                Location = new Point(0, 50),
                Size = new Size(540, 536),
                AccentStripe = Theme.Accent
            };

            for (int c = 0; c < CategoryTitles.Length; c++)
            {
                Panel catPanel = new Panel
                {
                    Location = new Point(12, 12),
                    Size = new Size(516, 512),
                    BackColor = Theme.Panel,
                    AutoScroll = true,
                    Visible = false
                };
                categoryContainers[c] = catPanel;

                int ry = 2;
                string[] keys = CategoryKeys[c];
                for (int k = 0; k < keys.Length; k++)
                {
                    Opt opt;
                    if (!byKey.TryGetValue(keys[k], out opt)) continue;

                    SettingRow row = new SettingRow(opt);
                    row.Location = new Point(4, ry);
                    row.Size = new Size(488, 54);
                    row.SelectionChanged += delegate(object sender, EventArgs args) { OnPick((SettingRow)sender); };
                    row.Inspected += delegate(object sender, EventArgs args) { Inspect(((SettingRow)sender).Option); };
                    rows[opt.Key] = row;
                    catPanel.Controls.Add(row);
                    ry += 62;
                }

                if (c == 3)
                {
                    Panel advRule = new Panel
                    {
                        BackColor = Theme.Border,
                        Location = new Point(4, ry + 4),
                        Size = new Size(488, 1)
                    };
                    catPanel.Controls.Add(advRule);

                    Label advLabel = Theme.Label("RUNTIME TUNING (OPTIONAL)", Theme.Kicker, Theme.Cyan);
                    advLabel.Location = new Point(4, ry + 16);
                    catPanel.Controls.Add(advLabel);

                    Button resetAdv = Theme.Button("Reset tuning", false);
                    resetAdv.Location = new Point(378, ry + 10);
                    resetAdv.Size = new Size(114, 26);
                    resetAdv.Click += delegate { ResetAdvanced(); };
                    catPanel.Controls.Add(resetAdv);

                    ry += 44;
                    foreach (Opt adv in AdvancedSwitches)
                    {
                        SettingRow advRow = new SettingRow(adv);
                        advRow.Location = new Point(4, ry);
                        advRow.Size = new Size(488, 54);
                        advRow.SelectionChanged += delegate(object sender, EventArgs args) { OnPick((SettingRow)sender); };
                        advRow.Inspected += delegate(object sender, EventArgs args) { Inspect(((SettingRow)sender).Option); };
                        rows[adv.Key] = advRow;
                        catPanel.Controls.Add(advRow);
                        ry += 62;
                    }
                }

                if (c == 4)
                {
                    Label expLabel = Theme.Label("EXPERIMENTAL GPU & RUNTIME FEATURES", Theme.Kicker, Theme.Gold);
                    expLabel.Location = new Point(4, ry + 6);
                    catPanel.Controls.Add(expLabel);

                    Label expSub = Theme.Label("Toggle experimental renderer features without rebuilding shaders.", Theme.Small, Theme.Dim);
                    expSub.Location = new Point(4, ry + 26);
                    catPanel.Controls.Add(expSub);

                    Button resetExp = Theme.Button("Reset experiments", false);
                    resetExp.Location = new Point(358, ry + 4);
                    resetExp.Size = new Size(134, 26);
                    resetExp.Click += delegate { ResetExperiments(); };
                    catPanel.Controls.Add(resetExp);

                    Panel expRule = new Panel
                    {
                        BackColor = Theme.Border,
                        Location = new Point(4, ry + 48),
                        Size = new Size(488, 1)
                    };
                    catPanel.Controls.Add(expRule);

                    ry += 60;
                    foreach (Opt exp in ExperimentSwitches)
                    {
                        SettingRow expRow = new SettingRow(exp);
                        expRow.Location = new Point(4, ry);
                        expRow.Size = new Size(488, 54);
                        expRow.SelectionChanged += delegate(object sender, EventArgs args) { OnPick((SettingRow)sender); };
                        expRow.Inspected += delegate(object sender, EventArgs args) { Inspect(((SettingRow)sender).Option); };
                        rows[exp.Key] = expRow;
                        catPanel.Controls.Add(expRow);
                        ry += 62;
                    }
                }

                catPanel.AutoScrollMinSize = new Size(0, ry + 8);
                listCard.Controls.Add(catPanel);
            }
            page.Controls.Add(listCard);

            // ---- Right Column: Live Option Inspector Card ----
            GamingCard inspectCard = new GamingCard
            {
                Location = new Point(554, 50),
                Size = new Size(326, 536),
                AccentStripe = Theme.Cyan,
                TopStripe = true
            };

            inspectCategory = Theme.Label("OPTION DETAILS", Theme.Kicker, Theme.Cyan);
            inspectCategory.Location = new Point(20, 18);
            inspectCard.Controls.Add(inspectCategory);

            inspectTitle = Theme.Label("", Scaling.Font("Segoe UI Semibold", 14.5f, FontStyle.Bold), Theme.Text);
            inspectTitle.Location = new Point(20, 42);
            inspectTitle.MaximumSize = new Size(286, 0);
            inspectCard.Controls.Add(inspectTitle);

            inspectValue = new PillBadge
            {
                Location = new Point(20, 82),
                Size = new Size(286, 52)
            };
            inspectCard.Controls.Add(inspectValue);

            Label descHeader = Theme.Label("EXPLANATION", Theme.Kicker, Theme.Muted);
            descHeader.Location = new Point(20, 150);
            inspectCard.Controls.Add(descHeader);

            inspectBody = new TextBox
            {
                Location = new Point(20, 174),
                Size = new Size(286, 196),
                Multiline = true,
                ReadOnly = true,
                ScrollBars = ScrollBars.Vertical,
                BorderStyle = BorderStyle.None,
                BackColor = Theme.Panel,
                ForeColor = Theme.Text,
                Font = Theme.Body,
                TabStop = false
            };
            inspectCard.Controls.Add(inspectBody);

            Panel footRule = new Panel
            {
                BackColor = Theme.Border,
                Location = new Point(20, 378),
                Size = new Size(286, 1)
            };
            inspectCard.Controls.Add(footRule);

            inspectTiming = Theme.Label("", Theme.Small, Theme.Accent);
            inspectTiming.Location = new Point(20, 386);
            inspectTiming.Size = new Size(286, 20);
            inspectCard.Controls.Add(inspectTiming);

            Panel shareRule = new Panel
            {
                BackColor = Theme.Border,
                Location = new Point(20, 412),
                Size = new Size(286, 1)
            };
            inspectCard.Controls.Add(shareRule);

            Label shareLabel = Theme.Label("SHARE SETTINGS (JSON)", Theme.Kicker, Theme.Cyan);
            shareLabel.Location = new Point(20, 420);
            inspectCard.Controls.Add(shareLabel);

            Button copyJson = Theme.Button("Copy JSON", false);
            copyJson.Location = new Point(20, 442);
            copyJson.Size = new Size(138, 30);
            copyJson.Click += delegate { CopySettingsJson(); };
            inspectCard.Controls.Add(copyJson);

            Button pasteJson = Theme.Button("Paste JSON", false);
            pasteJson.Location = new Point(168, 442);
            pasteJson.Size = new Size(138, 30);
            pasteJson.Click += delegate { PasteSettingsJson(); };
            inspectCard.Controls.Add(pasteJson);

            Button saveJson = Theme.Button("Save JSON...", false);
            saveJson.Location = new Point(20, 478);
            saveJson.Size = new Size(138, 30);
            saveJson.Click += delegate { SaveSettingsJsonFile(); };
            inspectCard.Controls.Add(saveJson);

            Button importJson = Theme.Button("Import JSON...", false);
            importJson.Location = new Point(168, 478);
            importJson.Size = new Size(138, 30);
            importJson.Click += delegate { ImportSettingsJsonFile(); };
            inspectCard.Controls.Add(importJson);

            shareStatus = new Label
            {
                Location = new Point(20, 512),
                Size = new Size(286, 18),
                Font = Theme.Small,
                ForeColor = Theme.Muted,
                BackColor = Theme.Panel,
                AutoEllipsis = true,
                Text = "Use < / > or Left / Right keys"
            };
            inspectCard.Controls.Add(shareStatus);

            page.Controls.Add(inspectCard);
            page.AutoScrollMinSize = new Size(0, listCard.Bottom + 12);

            Fill();
            SelectCategory(0);
        }

        static Opt[] AllExtraSwitches()
        {
            Opt[] all = new Opt[AdvancedSwitches.Length + ExperimentSwitches.Length];
            AdvancedSwitches.CopyTo(all, 0);
            ExperimentSwitches.CopyTo(all, AdvancedSwitches.Length);
            return all;
        }

        static int FindValueIndex(string[] values, string val)
        {
            if (val == null) return -1;
            for (int i = 0; i < values.Length; i++)
                if (string.Equals(values[i], val, StringComparison.OrdinalIgnoreCase))
                    return i;
            return -1;
        }

        public void SaveExtra()
        {
            Opt[] extraSwitches = AllExtraSwitches();
            Dictionary<string, Opt> managed = new Dictionary<string, Opt>(StringComparer.OrdinalIgnoreCase);
            foreach (Opt sw in extraSwitches) managed[sw.Key.Substring(6)] = sw;

            List<string> lines = new List<string>();
            foreach (string raw in store.Get("extra", "").Split('\n'))
            {
                string trimmed = raw.Trim();
                if (trimmed.Length == 0) continue;
                int eq = trimmed.IndexOf('=');
                if (eq > 0 && !trimmed.StartsWith("#"))
                {
                    string name = trimmed.Substring(0, eq).Trim();
                    if (!name.StartsWith("VICTORY_", StringComparison.OrdinalIgnoreCase) && managed.ContainsKey("VICTORY_" + name))
                        name = "VICTORY_" + name;
                    if (managed.ContainsKey(name)) continue;
                }
                lines.Add(trimmed);
            }

            foreach (Opt sw in extraSwitches)
            {
                SettingRow row;
                if (!rows.TryGetValue(sw.Key, out row)) continue;
                string val = sw.Values[row.SelectedIndex];
                if (val == "__default__") continue;
                lines.Add(sw.Key.Substring(6) + "=" + val);
            }

            store.Set("extra", string.Join("\n", lines.ToArray()));
            store.Save();
        }

        void ResetAdvanced()
        {
            filling = true;
            foreach (Opt adv in AdvancedSwitches)
            {
                SettingRow row;
                if (rows.TryGetValue(adv.Key, out row)) row.SelectedIndex = 0;
            }
            filling = false;
            SaveExtra();
            if (byKey.ContainsKey(inspectedKey)) Inspect(byKey[inspectedKey]);
            if (Changed != null) Changed(null);
        }

        void ResetExperiments()
        {
            filling = true;
            foreach (Opt exp in ExperimentSwitches)
            {
                SettingRow row;
                if (rows.TryGetValue(exp.Key, out row)) row.SelectedIndex = 0;
            }
            filling = false;
            SaveExtra();
            if (byKey.ContainsKey(inspectedKey)) Inspect(byKey[inspectedKey]);
            if (Changed != null) Changed(null);
        }

        public void Fill()
        {
            filling = true;
            foreach (Opt o in allOptions)
            {
                SettingRow row;
                if (!rows.TryGetValue(o.Key, out row)) continue;
                int at = Array.IndexOf(o.Values, store.Get(o.Key, o.Otherwise));
                row.SelectedIndex = at < 0 ? Array.IndexOf(o.Values, o.Otherwise) : at;
            }

            Dictionary<string, string> extraMap = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            foreach (string raw in store.Get("extra", "").Split('\n'))
            {
                string line = raw.Trim();
                int eq = line.IndexOf('=');
                if (eq <= 0 || line.StartsWith("#")) continue;
                string name = line.Substring(0, eq).Trim();
                extraMap[name] = line.Substring(eq + 1).Trim();
            }
            foreach (Opt sw in AllExtraSwitches())
            {
                SettingRow row;
                if (!rows.TryGetValue(sw.Key, out row)) continue;
                string envName = sw.Key.Substring(6);
                string val;
                if (!extraMap.TryGetValue(envName, out val) && envName.StartsWith("VICTORY_", StringComparison.OrdinalIgnoreCase))
                    extraMap.TryGetValue(envName.Substring(8), out val);
                int at = FindValueIndex(sw.Values, val);
                row.SelectedIndex = at < 0 ? 0 : at;
            }

            bool dlss = Settings.DlssUsable(store, card);
            if (rows.ContainsKey("dlss")) rows["dlss"].Enabled = dlss;
            if (rows.ContainsKey("framegen")) rows["framegen"].Enabled = true;
            if (rows.ContainsKey("build")) rows["build"].Enabled = Settings.DiagThere();
            filling = false;

            Opt current;
            if (inspectedKey.Length > 0 && byKey.TryGetValue(inspectedKey, out current))
                Inspect(current);
        }

        void SelectCategory(int index)
        {
            activeCategory = index;
            for (int i = 0; i < CategoryTitles.Length; i++)
            {
                bool active = i == index;
                tabs[i].Selected = active;
                categoryContainers[i].Visible = active;
            }
            string[] keys = CategoryKeys[index];
            if (keys.Length > 0 && byKey.ContainsKey(keys[0]))
                Inspect(byKey[keys[0]]);
            else if (index == 4 && ExperimentSwitches.Length > 0)
                Inspect(ExperimentSwitches[0]);
        }

        void Inspect(Opt o)
        {
            inspectedKey = o.Key;
            foreach (KeyValuePair<string, SettingRow> pair in rows)
                pair.Value.IsInspected = pair.Key == o.Key;

            inspectCategory.Text = CategoryTitles[activeCategory].ToUpperInvariant();
            inspectTitle.Text = o.Label;

            int idx = rows.ContainsKey(o.Key) ? rows[o.Key].SelectedIndex : 0;
            string currentName = idx >= 0 && idx < o.Names.Length ? o.Names[idx] : "";
            inspectValue.Set("Selected Parameter", currentName, rows.ContainsKey(o.Key) && rows[o.Key].Enabled ? Theme.Cyan : Theme.Muted);

            string more = "";
            if (o.Key == "dlss" && !Settings.DlssUsable(store, card)
                || o.Key == "framegen" && !Settings.DlssUsable(store, card) && store.Get("framegen", "0") != "lossless" && store.Get("framegen", "0") != "fsr")
            {
                more = Settings.SeriesS(store) ? " (Not available on the Series S profile.)"
                    : !card.Nvidia && card.Gb > 0 ? " (Requires an NVIDIA RTX GPU.)"
                    : " (Select the NVIDIA Streamline folder under Files first.)";
            }
            inspectBody.Text = (o.Hint + more).Replace("\n", "\r\n");

            inspectTiming.Text = o.Live ? "\u25CF Applies immediately" : "\u25CF Applies on next launch";
            inspectTiming.ForeColor = o.Live ? Theme.Good : Theme.Accent;
        }

        void OnPick(SettingRow row)
        {
            if (filling) return;
            Opt o = row.Option;
            if (o.Key.StartsWith("extra:", StringComparison.Ordinal))
            {
                SaveExtra();
                Inspect(o);
                if (Changed != null) Changed(o);
                return;
            }
            string nextValue = o.Values[row.SelectedIndex];
            if (Settings.ShouldWarnEnablingDlss(store, card, o.Key, nextValue) && !Settings.ConfirmEnableDlss(row.FindForm()))
            {
                Fill();
                Inspect(o);
                return;
            }
            store.Set(o.Key, nextValue);
            string fgNow = store.Get("framegen", "0"), dlssNow = store.Get("dlss", "off");
            if (o.Key == "framegen" && (fgNow == "1" || fgNow == "3" || fgNow == "4") && dlssNow == "off" && Settings.DlssUsable(store, card))
                store.Set("dlss", "balanced");
            if (o.Key == "framegen" && (fgNow == "fsr" || fgNow == "lossless") && (dlssNow == "quality" || dlssNow == "dlaa"))
                store.Set("dlss", "balanced");
            store.Save();
            Fill();
            Inspect(o);
            if (Changed != null) Changed(o);
        }

        static bool IsBlockedTuningKey(string key)
        {
            for (int i = 0; i < BlockedTuningKeys.Length; i++)
                if (string.Equals(BlockedTuningKeys[i], key, StringComparison.OrdinalIgnoreCase))
                    return true;
            return false;
        }

        static string FormatJson(string raw)
        {
            if (string.IsNullOrEmpty(raw)) return "{}";
            StringBuilder sb = new StringBuilder(raw.Length * 2);
            int indent = 0;
            bool inString = false;
            bool escaped = false;
            for (int i = 0; i < raw.Length; i++)
            {
                char ch = raw[i];
                if (inString)
                {
                    sb.Append(ch);
                    if (escaped) escaped = false;
                    else if (ch == '\\') escaped = true;
                    else if (ch == '"') inString = false;
                    continue;
                }
                if (ch == '"')
                {
                    inString = true;
                    sb.Append(ch);
                }
                else if (ch == '{' || ch == '[')
                {
                    sb.Append(ch);
                    int next = i + 1;
                    while (next < raw.Length && char.IsWhiteSpace(raw[next])) next++;
                    char close = ch == '{' ? '}' : ']';
                    if (next < raw.Length && raw[next] == close)
                    {
                        sb.Append(close);
                        i = next;
                    }
                    else
                    {
                        indent++;
                        sb.AppendLine();
                        sb.Append(' ', indent * 2);
                    }
                }
                else if (ch == '}' || ch == ']')
                {
                    indent = Math.Max(0, indent - 1);
                    sb.AppendLine();
                    sb.Append(' ', indent * 2);
                    sb.Append(ch);
                }
                else if (ch == ',')
                {
                    sb.Append(ch);
                    sb.AppendLine();
                    sb.Append(' ', indent * 2);
                }
                else if (ch == ':')
                {
                    sb.Append(": ");
                }
                else if (!char.IsWhiteSpace(ch))
                {
                    sb.Append(ch);
                }
            }
            return sb.ToString();
        }

        public string ExportJson()
        {
            SaveExtra();
            Dictionary<string, string> settingsMap = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (Opt o in allOptions)
                settingsMap[o.Key] = store.Get(o.Key, o.Otherwise);

            Dictionary<string, string> tuningMap = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (string raw in store.Get("extra", "").Split('\n'))
            {
                string trimmed = raw.Trim();
                if (trimmed.Length == 0 || trimmed.StartsWith("#")) continue;
                int eq = trimmed.IndexOf('=');
                if (eq <= 0) continue;
                string key = trimmed.Substring(0, eq).Trim();
                string val = trimmed.Substring(eq + 1).Trim();
                if (!Regex.IsMatch(key, "\\A[A-Za-z0-9_]+\\z")) continue;
                if (!key.StartsWith("VICTORY_", StringComparison.OrdinalIgnoreCase)) key = "VICTORY_" + key;
                key = key.ToUpperInvariant();
                if (IsBlockedTuningKey(key)) continue;
                tuningMap[key] = val;
            }

            Dictionary<string, object> root = new Dictionary<string, object>(StringComparer.Ordinal);
            root["format"] = "oceandrive-settings-v1";
            root["launcherVersion"] = Updates.Version;
            root["settings"] = settingsMap;
            root["tuning"] = tuningMap;

            JavaScriptSerializer json = new JavaScriptSerializer { MaxJsonLength = 262144 };
            return FormatJson(json.Serialize(root));
        }

        public int ImportJson(string jsonText, out int tuningApplied, out int skipped)
        {
            tuningApplied = 0;
            skipped = 0;
            if (string.IsNullOrEmpty(jsonText) || jsonText.Length > 262144)
                throw new InvalidDataException("Settings JSON is empty or too large.");

            JavaScriptSerializer serializer = new JavaScriptSerializer { MaxJsonLength = 262144 };
            Dictionary<string, object> root = serializer.DeserializeObject(jsonText.Trim()) as Dictionary<string, object>;
            if (root == null)
                throw new InvalidDataException("Clipboard or file does not contain a JSON settings object.");

            Dictionary<string, object> settingsObj = root;
            if (root.ContainsKey("settings"))
            {
                settingsObj = root["settings"] as Dictionary<string, object>;
                if (settingsObj == null)
                    throw new InvalidDataException("Invalid \"settings\" section in JSON.");
            }

            int applied = 0;
            foreach (KeyValuePair<string, object> pair in settingsObj)
            {
                if (string.IsNullOrEmpty(pair.Key) ||
                    string.Equals(pair.Key, "format", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(pair.Key, "launcherVersion", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(pair.Key, "tuning", StringComparison.OrdinalIgnoreCase))
                    continue;
                if (pair.Key.StartsWith("extra:", StringComparison.OrdinalIgnoreCase)) { skipped++; continue; }

                Opt opt;
                if (!byKey.TryGetValue(pair.Key, out opt))
                {
                    skipped++;
                    continue;
                }
                string rawVal = pair.Value == null ? "" : Convert.ToString(pair.Value, System.Globalization.CultureInfo.InvariantCulture);
                string matched = null;
                for (int i = 0; i < opt.Values.Length; i++)
                {
                    if (string.Equals(opt.Values[i], rawVal, StringComparison.OrdinalIgnoreCase))
                    {
                        matched = opt.Values[i];
                        break;
                    }
                }
                if (matched == null)
                {
                    skipped++;
                    continue;
                }
                store.Set(opt.Key, matched);
                applied++;
            }

            object rawTuningObj;
            if (root.TryGetValue("tuning", out rawTuningObj))
            {
                Dictionary<string, object> tuningObj = rawTuningObj as Dictionary<string, object>;
                if (tuningObj == null)
                    throw new InvalidDataException("Invalid \"tuning\" section in JSON.");

                List<string> lines = new List<string>();
                foreach (KeyValuePair<string, object> pair in tuningObj)
                {
                    string key = (pair.Key ?? "").Trim();
                    string val = pair.Value == null ? "" : Convert.ToString(pair.Value, System.Globalization.CultureInfo.InvariantCulture).Trim();
                    if (!Regex.IsMatch(key, "\\A[A-Za-z0-9_]+\\z") || val.IndexOf('\n') >= 0 || val.IndexOf('\r') >= 0)
                    {
                        skipped++;
                        continue;
                    }
                    if (!key.StartsWith("VICTORY_", StringComparison.OrdinalIgnoreCase)) key = "VICTORY_" + key;
                    key = key.ToUpperInvariant();
                    if (IsBlockedTuningKey(key))
                    {
                        skipped++;
                        continue;
                    }
                    lines.Add(key + "=" + val);
                    tuningApplied++;
                }
                store.Set("extra", string.Join("\n", lines.ToArray()));
            }

            if (applied == 0 && tuningApplied == 0)
                throw new InvalidDataException("No recognized Ocean Drive settings were found in that JSON.");

            store.Save();
            Fill();
            if (Changed != null) Changed(null);
            return applied;
        }

        void SetShareStatus(string text, Color color)
        {
            shareStatus.Text = text;
            shareStatus.ForeColor = color;
        }

        void ApplyImportedJson(string text, string sourceLabel)
        {
            try
            {
                int tuning, skipped;
                int count = ImportJson(text, out tuning, out skipped);
                string summary = string.Format("Imported {0} settings{1}{2}.",
                    count,
                    tuning > 0 ? " + " + tuning + " tuning" : "",
                    skipped > 0 ? " (" + skipped + " skipped)" : "");
                SetShareStatus(summary, Theme.Good);
            }
            catch (Exception error)
            {
                SetShareStatus(sourceLabel + ": " + error.Message, Theme.Accent);
            }
        }

        void CopySettingsJson()
        {
            try
            {
                Clipboard.SetText(ExportJson());
                SetShareStatus("Copied settings JSON to clipboard.", Theme.Good);
            }
            catch (Exception error)
            {
                SetShareStatus("Clipboard failed: " + error.Message, Theme.Accent);
            }
        }

        void PasteSettingsJson()
        {
            try
            {
                string text = Clipboard.ContainsText() ? Clipboard.GetText() : "";
                if (string.IsNullOrEmpty(text))
                {
                    SetShareStatus("Clipboard has no settings JSON text.", Theme.Accent);
                    return;
                }
                ApplyImportedJson(text, "Paste failed");
            }
            catch (Exception error)
            {
                SetShareStatus("Clipboard failed: " + error.Message, Theme.Accent);
            }
        }

        void SaveSettingsJsonFile()
        {
            using (SaveFileDialog d = new SaveFileDialog())
            {
                d.Title = "Save Ocean Drive settings JSON";
                d.Filter = "JSON files (*.json)|*.json|All files (*.*)|*.*";
                d.FileName = "oceandrive-settings.json";
                if (d.ShowDialog() != DialogResult.OK) return;
                try
                {
                    File.WriteAllText(d.FileName, ExportJson(), new UTF8Encoding(false));
                    SetShareStatus("Saved " + Path.GetFileName(d.FileName) + ".", Theme.Good);
                }
                catch (Exception error)
                {
                    SetShareStatus("Save failed: " + error.Message, Theme.Accent);
                }
            }
        }

        void ImportSettingsJsonFile()
        {
            using (OpenFileDialog d = new OpenFileDialog())
            {
                d.Title = "Import Ocean Drive settings JSON";
                d.Filter = "JSON files (*.json)|*.json|All files (*.*)|*.*";
                if (d.ShowDialog() != DialogResult.OK) return;
                try
                {
                    FileInfo info = new FileInfo(d.FileName);
                    if (info.Length > 262144) throw new InvalidDataException("File exceeds 256 KB.");
                    string text = File.ReadAllText(d.FileName, Encoding.UTF8);
                    ApplyImportedJson(text, "Import failed");
                }
                catch (Exception error)
                {
                    SetShareStatus("Import failed: " + error.Message, Theme.Accent);
                }
            }
        }
    }
}
