// Game-style categorized configuration page with interactive steppers and live option inspector.
// C# 5 compatible (.NET Framework 4.0 csc.exe).
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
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
            Rectangle titleRect = new Rectangle(14, 0, Math.Max(40, step.Left - 22), Height);
            TextRenderer.DrawText(g, option.Label, Scaling.Font("Segoe UI Semibold", 9.8f), titleRect,
                Enabled ? Theme.Text : Theme.Dim,
                TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);

            // Interactive stepper capsule
            Color pillBg = Enabled ? Theme.Panel : Theme.Surface;
            Color pillBorder = !Enabled ? Theme.Border : (hovered || inspected) ? Theme.Cyan : Theme.BorderBright;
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

            Color arrowColor = Enabled ? (hovered || inspected ? Theme.Cyan : Theme.Dim) : Theme.Muted;
            TextRenderer.DrawText(g, "\u25C2", Theme.Body, prevRect, arrowColor,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);
            TextRenderer.DrawText(g, "\u25B8", Theme.Body, nextRect, arrowColor,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix);

            string valueText = option.Names.Length > selectedIndex ? option.Names[selectedIndex] : "";
            Rectangle valRect = new Rectangle(prevRect.Right + 2, step.Top, Math.Max(20, nextRect.Left - prevRect.Right - 4), step.Height);
            TextRenderer.DrawText(g, valueText, Theme.Small, valRect, Enabled ? Theme.Text : Theme.Muted,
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
                    Color segColor = !Enabled ? Theme.Border : i == selectedIndex ? Theme.Cyan : Theme.Border;
                    using (SolidBrush sb = new SolidBrush(segColor))
                        g.FillRectangle(sb, sx, sy, segW, 3);
                    sx += segW + gap;
                }
            }
        }
    }

    class SettingsPage
    {
        static readonly string[] CategoryTitles = { "Display & Quality", "Upscaling & FG", "Controls & HUD", "System & Advanced" };
        static readonly string[][] CategoryKeys = {
            new string[] { "display", "resolution", "raytracing", "textures", "water", "ambient" },
            new string[] { "dlss", "framegen", "fg_unlocker", "vram" },
            new string[] { "input", "prompts", "perf_overlay", "profile" },
            new string[] { "priority", "build", "log" }
        };

        readonly Store store;
        readonly Card card;
        readonly Opt[] allOptions;
        readonly Dictionary<string, Opt> byKey = new Dictionary<string, Opt>();
        readonly Dictionary<string, SettingRow> rows = new Dictionary<string, SettingRow>();
        readonly List<NavButton> tabs = new List<NavButton>();
        readonly Panel[] categoryContainers = new Panel[4];
        readonly TextBox extraBox;

        // Right-side inspector card controls
        readonly Label inspectCategory;
        readonly Label inspectTitle;
        readonly PillBadge inspectValue;
        readonly TextBox inspectBody;
        readonly Label inspectTiming;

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

            // ---- Top Category Bar ----
            int tx = 0;
            for (int i = 0; i < CategoryTitles.Length; i++)
            {
                int idx = i;
                NavButton tab = new NavButton
                {
                    Text = CategoryTitles[i],
                    Location = new Point(tx, 2),
                    Size = new Size(162, 36),
                    AccessibleName = CategoryTitles[i]
                };
                tab.Click += delegate { SelectCategory(idx); };
                tabs.Add(tab);
                page.Controls.Add(tab);
                tx += 168;
            }

            Button recommend = Theme.Button("Recommended settings", false);
            recommend.Location = new Point(686, 3);
            recommend.Size = new Size(194, 34);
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
                    row.Size = new Size(500, 54);
                    row.SelectionChanged += delegate(object sender, EventArgs args) { OnPick((SettingRow)sender); };
                    row.Inspected += delegate(object sender, EventArgs args) { Inspect(((SettingRow)sender).Option); };
                    rows[opt.Key] = row;
                    catPanel.Controls.Add(row);
                    ry += 62;
                }

                if (c == 3)
                {
                    Label extraLabel = Theme.Label("Advanced runtime switches", Theme.CardTitle, Theme.Text);
                    extraLabel.Location = new Point(6, ry + 8);
                    catPanel.Controls.Add(extraLabel);

                    Label extraHint = Theme.Label("Optional. One NAME=value per line; overrides settings above.", Theme.Small, Theme.Dim);
                    extraHint.Location = new Point(6, ry + 34);
                    catPanel.Controls.Add(extraHint);

                    extraBox = new TextBox
                    {
                        Multiline = true,
                        ScrollBars = ScrollBars.Vertical,
                        BackColor = Theme.Surface,
                        ForeColor = Theme.Text,
                        BorderStyle = BorderStyle.FixedSingle,
                        Font = Scaling.Font("Consolas", 9f),
                        Location = new Point(6, ry + 60),
                        Size = new Size(496, 128)
                    };
                    extraBox.Text = store.Get("extra", "").Replace("\n", "\r\n");
                    extraBox.Leave += delegate { SaveExtra(); };
                    catPanel.Controls.Add(extraBox);
                    ry += 200;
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

            inspectTitle = Theme.Label("", Scaling.Font("Segoe UI Semibold", 14f), Theme.Text);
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
                Size = new Size(286, 294),
                Multiline = true,
                ReadOnly = true,
                ScrollBars = ScrollBars.Vertical,
                BorderStyle = BorderStyle.None,
                BackColor = Theme.Panel,
                ForeColor = Theme.Dim,
                Font = Theme.Body,
                TabStop = false
            };
            inspectCard.Controls.Add(inspectBody);

            Panel footRule = new Panel
            {
                BackColor = Theme.Border,
                Location = new Point(20, 480),
                Size = new Size(286, 1)
            };
            inspectCard.Controls.Add(footRule);

            inspectTiming = Theme.Label("", Theme.Small, Theme.Accent);
            inspectTiming.Location = new Point(20, 492);
            inspectCard.Controls.Add(inspectTiming);

            Label navTip = Theme.Label("Use < / > or Left / Right keys", Theme.Small, Theme.Muted);
            navTip.Location = new Point(20, 512);
            inspectCard.Controls.Add(navTip);

            page.Controls.Add(inspectCard);
            page.AutoScrollMinSize = new Size(0, listCard.Bottom + 12);

            Fill();
            SelectCategory(0);
        }

        public void SaveExtra()
        {
            if (extraBox == null) return;
            store.Set("extra", extraBox.Text.Replace("\r", ""));
            store.Save();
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
            store.Set(o.Key, o.Values[row.SelectedIndex]);
            string fgNow = store.Get("framegen", "0"), dlssNow = store.Get("dlss", "balanced");
            if (o.Key == "framegen" && (fgNow == "1" || fgNow == "3" || fgNow == "4") && dlssNow == "off" && Settings.DlssUsable(store, card))
                store.Set("dlss", "balanced");
            if (o.Key == "framegen" && (fgNow == "fsr" || fgNow == "lossless") && (dlssNow == "quality" || dlssNow == "dlaa"))
                store.Set("dlss", "balanced");
            store.Save();
            Fill();
            Inspect(o);
            if (Changed != null) Changed(o);
        }
    }
}
